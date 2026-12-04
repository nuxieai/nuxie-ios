import Foundation

private final class RequestDeadlineRace<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var pendingResult: Result<Value, Error>?
    private var tasks: [Task<Void, Never>] = []
    private var resolved = false

    func install(_ continuation: CheckedContinuation<Value, Error>) {
        lock.lock()
        if let pendingResult {
            self.pendingResult = nil
            lock.unlock()
            continuation.resume(with: pendingResult)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func register(_ task: Task<Void, Never>) {
        lock.lock()
        if resolved {
            lock.unlock()
            task.cancel()
        } else {
            tasks.append(task)
            lock.unlock()
        }
    }

    func resolve(_ result: Result<Value, Error>) {
        lock.lock()
        guard !resolved else {
            lock.unlock()
            return
        }
        resolved = true
        let continuation = continuation
        self.continuation = nil
        if continuation == nil { pendingResult = result }
        let tasks = tasks
        self.tasks.removeAll()
        lock.unlock()

        tasks.forEach { $0.cancel() }
        continuation?.resume(with: result)
    }
}

func raceRequestAgainstDeadline<Value: Sendable>(
    nanoseconds: UInt64,
    operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    let race = RequestDeadlineRace<Value>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            race.install(continuation)
            let operationTask = Task {
                do {
                    race.resolve(.success(try await operation()))
                } catch {
                    race.resolve(.failure(error))
                }
            }
            race.register(operationTask)
            let deadlineTask = Task {
                do {
                    try await Task.sleep(nanoseconds: nanoseconds)
                    race.resolve(.failure(NuxieNetworkError.timeout))
                } catch {
                    // The winning operation or parent cancellation stopped us.
                }
            }
            race.register(deadlineTask)
        }
    } onCancel: {
        race.resolve(.failure(CancellationError()))
    }
}

/// Main API client for Nuxie SDK - fully async/await
actor NuxieApi: NuxieApiProtocol {

    private static let maximumProfileResponseBytes = 24 * 1_024 * 1_024
    static let profileAppIdHeader = "Nuxie-App-Id"
    static let profileAppEnvironmentHeader = "Nuxie-App-Environment"

    // MARK: - Configuration
    
    private let baseURL: URL
    private let apiKey: String
    private let session: URLSession
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder
    private let useGzipCompression: Bool
    
    // MARK: - Initialization
    
    init(apiKey: String, baseURL: URL = URL(string: "https://i.nuxie.ai")!, useGzipCompression: Bool = false, urlSession: URLSession? = nil) {
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.useGzipCompression = useGzipCompression
        
        // Use provided URLSession or create default one
        if let urlSession = urlSession {
            self.session = urlSession
        } else {
            // Configure URLSession
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 60
            var headers: [String: String] = [
                "Content-Type": "application/json",
                "Accept-Encoding": "gzip",
                "User-Agent": "Nuxie-iOS-SDK/\(SDKVersion.current)"
            ]
            if useGzipCompression {
                headers["Content-Encoding"] = "gzip"
            }
            config.httpAdditionalHeaders = headers
            self.session = URLSession(configuration: config)
        }
        
        // Configure JSON handling
        self.decoder = JSONDecoder()
        self.decoder.dateDecodingStrategy = .iso8601
        
        self.encoder = JSONEncoder()
        self.encoder.dateEncodingStrategy = .iso8601
    }
    
    // MARK: - Request execution

    private struct RequestOptions {
        var timeout: TimeInterval?
        var compressBody: Bool

        static func standard(compressBody: Bool) -> Self {
            Self(timeout: nil, compressBody: compressBody)
        }
    }

    private func transport(
        _ request: URLRequest,
        overallTimeout: TimeInterval?,
        maximumResponseBytes: Int? = nil
    ) async throws -> (Data, URLResponse) {
        guard let overallTimeout else {
            if let maximumResponseBytes {
                return try await Self.boundedTransport(
                    request,
                    using: session,
                    maximumBytes: maximumResponseBytes
                )
            }
            return try await session.data(for: request)
        }
        guard overallTimeout.isFinite, overallTimeout > 0 else {
            throw NuxieNetworkError.timeout
        }

        let maximumTimeout = TimeInterval(UInt64.max / 1_000_000_000)
        guard overallTimeout <= maximumTimeout else {
            throw NuxieNetworkError.timeout
        }
        let nanoseconds = UInt64(overallTimeout * 1_000_000_000)
        let timeoutSession = makeTimeoutSession(timeout: overallTimeout)
        defer { timeoutSession.invalidateAndCancel() }
        let result = try await raceRequestAgainstDeadline(nanoseconds: nanoseconds) {
            if let maximumResponseBytes {
                return UncheckedSendable(try await Self.boundedTransport(
                    request,
                    using: timeoutSession,
                    maximumBytes: maximumResponseBytes
                ))
            }
            return UncheckedSendable(try await timeoutSession.data(for: request))
        }
        return result.value
    }

    private static func boundedTransport(
        _ request: URLRequest,
        using session: URLSession,
        maximumBytes: Int
    ) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        var completed = false
        defer {
            if !completed { bytes.task.cancel() }
        }
        if response.expectedContentLength != NSURLSessionTransferSizeUnknown,
           response.expectedContentLength > Int64(maximumBytes) {
            throw NuxieNetworkError.invalidResponse
        }
        var data = Data()
        data.reserveCapacity(min(
            maximumBytes,
            max(0, Int(response.expectedContentLength))
        ))
        for try await byte in bytes {
            guard data.count < maximumBytes else {
                throw NuxieNetworkError.invalidResponse
            }
            data.append(byte)
        }
        completed = true
        return (data, response)
    }

    /// Match the former custom-timeout path: its resource timeout bounded the
    /// whole transfer and could be longer than the shared session's default.
    private func makeTimeoutSession(timeout: TimeInterval) -> URLSession {
        let source = session.configuration
        let configuration: URLSessionConfiguration
        if let protocolClasses = source.protocolClasses {
            configuration = .ephemeral
            configuration.protocolClasses = protocolClasses
        } else {
            configuration = .default
        }
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.httpAdditionalHeaders = source.httpAdditionalHeaders
        return URLSession(configuration: configuration)
    }
    
    private func performRequest(
        endpoint: APIEndpoint,
        body: Encodable? = nil,
        options: RequestOptions? = nil,
        additionalHeaders: [String: String] = [:]
    ) async throws -> (Data, HTTPURLResponse) {
        let options = options ?? .standard(compressBody: useGzipCompression)
        let url = baseURL.appendingPathComponent(endpoint.path)
        var request = URLRequest(url: url)
        request.httpMethod = endpoint.method.rawValue
        request.timeoutInterval = options.timeout ?? session.configuration.timeoutIntervalForRequest
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("Nuxie-iOS-SDK/\(SDKVersion.current)", forHTTPHeaderField: "User-Agent")
        for (name, value) in additionalHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }
        
        // Handle request body
        if let body = body {
            var payloadData: Data
            if let sheet = body as? JourneyResponseSave {
                payloadData = try sheet.encodedForTransport(apiKey: apiKey)
            } else {
                payloadData = try (body as? BatchRequest)?.encodedForTransport() ?? encoder.encode(body)
                if var json = try JSONSerialization.jsonObject(with: payloadData) as? [String: Any] {
                    json["apiKey"] = apiKey
                    payloadData = try JSONSerialization.data(withJSONObject: json)
                }
            }

            if options.compressBody {
                request.httpBody = try payloadData.gzipped()
                request.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
            } else {
                request.httpBody = payloadData
            }
        } else {
            // Body-less POST that still needs apiKey in body
            let body = try JSONSerialization.data(withJSONObject: ["apiKey": apiKey], options: [])
            if options.compressBody {
                request.httpBody = try body.gzipped()
                request.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
            } else {
                request.httpBody = body
            }
        }
        
        // Perform request
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport(
                request,
                overallTimeout: options.timeout,
                maximumResponseBytes: endpoint.isProfile
                    ? Self.maximumProfileResponseBytes
                    : nil
            )
        } catch let error as URLError where error.code == .timedOut {
            throw NuxieNetworkError.timeout
        } catch {
            throw error
        }
        
        // Check HTTP response
        guard let httpResponse = response as? HTTPURLResponse else {
            throw NuxieNetworkError.invalidResponse
        }
        return (data, httpResponse)
    }

    /// `POST /nux`: the body with the app's key added, and the reply as it
    /// arrived, whatever its status ([`NuxReply`] says what each means).
    func nux(_ body: NuxRequestBody) async throws -> NuxHTTPReply {
        let (data, response) = try await performRequest(endpoint: .nux, body: body)
        return NuxHTTPReply(status: response.statusCode, data: data)
    }

    func sendResponseSave(_ sheet: JourneyResponseSave) async throws -> JourneyResponseSaveReply {
        let (data, _) = try await performRequest(endpoint: .responseSave, body: sheet)
        return JourneyResponseSaveReply.decode(data, attemptedSequence: sheet.sequence)
    }

    private func requireSuccess(_ response: HTTPURLResponse, data: Data) throws {
        guard 200...299 ~= response.statusCode else {
            // Log the raw response for debugging
            if let responseString = String(data: data, encoding: .utf8) {
                LogError(
                    "HTTP \(response.statusCode, privacy: .publicValue) response body: \(responseString)"
                )
            }

            let errorResponse = try? decoder.decode(APIErrorResponse.self, from: data)
            throw NuxieNetworkError.httpError(
                statusCode: response.statusCode,
                message: errorResponse?.message ?? "Unknown error",
                retryAfter: response.value(forHTTPHeaderField: "Retry-After"),
                code: errorResponse?.code
            )
        }
    }

    private func decode<T: Codable>(
        _ responseType: T.Type,
        from data: Data,
        endpoint: APIEndpoint
    ) throws -> T {
        do {
            if endpoint.isProfile {
                try StrictJSONDuplicateKeyValidator.validate(data)
            }
            return try decoder.decode(responseType, from: data)
        } catch {
            throw NuxieNetworkError.decodingError(error)
        }
    }

    private func decodeProfile(from data: Data) throws -> ProfileResponse {
        do {
            return ProfileResponse(
                planeProfile: try JourneyPlaneProfile.decode(data)
            )
        } catch let error as NuxieNetworkError {
            throw error
        } catch {
            throw NuxieNetworkError.decodingError(error)
        }
    }

    private func requestProfile(
        _ request: ProfileRequest,
        options: RequestOptions? = nil
    ) async throws -> ProfileResponse {
        let (data, response) = try await performRequest(
            endpoint: .profile(request),
            body: request,
            options: options
        )
        try requireSuccess(response, data: data)
        let profile = try decodeProfile(from: data)
        _ = try Self.requireProfileAuthority(
            for: profile,
            response: response
        )
        return profile
    }

    private func request<T: Codable>(
        endpoint: APIEndpoint,
        body: Encodable? = nil,
        responseType: T.Type,
        options: RequestOptions? = nil
    ) async throws -> T {
        let (data, response) = try await performRequest(
            endpoint: endpoint,
            body: body,
            options: options
        )
        try requireSuccess(response, data: data)
        return try decode(responseType, from: data, endpoint: endpoint)
    }

    private static func profileValidator(
        from response: HTTPURLResponse,
        resourceScope: String,
        authority: ProfileDeliveryAuthority?
    ) -> ProfileCacheValidator? {
        guard let raw = response.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespaces),
              !raw.isEmpty,
              raw.utf8.count <= 256,
              !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        let opaque = raw.hasPrefix("W/") ? String(raw.dropFirst(2)) : raw
        guard opaque.count >= 2, opaque.first == "\"", opaque.last == "\"" else { return nil }
        return ProfileCacheValidator(
            rawValue: raw,
            resourceScope: resourceScope,
            authority: authority
        )
    }

    private static func requireProfileAuthority(
        for profile: ProfileResponse,
        response: HTTPURLResponse
    ) throws -> ProfileDeliveryAuthority {
        let authority = try profileAuthority(from: response)
        guard authority != nil else {
            throw NuxieNetworkError.invalidResponse
        }
        return authority!
    }

    private static func profileAuthority(
        from response: HTTPURLResponse
    ) throws -> ProfileDeliveryAuthority? {
        let appId = response.value(forHTTPHeaderField: profileAppIdHeader)
        let environment = response.value(
            forHTTPHeaderField: profileAppEnvironmentHeader
        )
        guard appId != nil || environment != nil else { return nil }
        guard let appId,
              let environment else {
            throw NuxieNetworkError.invalidResponse
        }
        let authority = ProfileDeliveryAuthority(
            appId: appId,
            environment: environment
        )
        guard authority.isValid else { throw NuxieNetworkError.invalidResponse }
        return authority
    }

}

// MARK: - Public API Methods (All Async)

extension NuxieApi {
    
    // MARK: - Profile

    /// Fetch user profile with locale for server-side content resolution
    public func fetchProfile(for distinctId: String, locale: String? = nil) async throws -> ProfileResponse {
        let request = ProfileRequest(distinctId: distinctId, locale: locale)
        return try await requestProfile(request)
    }

    func fetchProfile(
        for distinctId: String,
        locale: String?,
        revalidating validator: ProfileCacheValidator?
    ) async throws -> ProfileFetchResult {
        try await fetchProfile(for: distinctId, locale: locale, revalidating: validator, nux: nil)
    }

    /// The conditional profile fetch, carrying `nux`'s fields when a Nux
    /// runner said them ([`ProfileRequest.Nux`]).
    func fetchProfile(
        for distinctId: String,
        locale: String?,
        revalidating validator: ProfileCacheValidator?,
        nux: ProfileRequest.Nux?
    ) async throws -> ProfileFetchResult {
        let request = ProfileRequest(distinctId: distinctId, locale: locale, nux: nux)
        let resourceScope = baseURL
            .appendingPathComponent(APIEndpoint.profile(request).path)
            .absoluteString
        let scopedValidator = validator?.resourceScope == resourceScope ? validator : nil
        let (data, response) = try await performRequest(
            endpoint: .profile(request),
            body: request,
            additionalHeaders: scopedValidator.map { ["If-None-Match": $0.rawValue] } ?? [:]
        )
        if response.statusCode == 304 {
            guard let scopedValidator else {
                throw NuxieNetworkError.invalidResponse
            }
            if let expectedAuthority = scopedValidator.authority {
                let returnedAuthority = try Self.profileAuthority(from: response)
                let returnedValidator = Self.profileValidator(
                    from: response,
                    resourceScope: resourceScope,
                    authority: returnedAuthority
                )
                guard returnedAuthority == expectedAuthority,
                      returnedValidator?.rawValue == scopedValidator.rawValue else {
                    throw NuxieNetworkError.invalidResponse
                }
            }
            return .notModified
        }
        try requireSuccess(response, data: data)
        let profile = try decodeProfile(from: data)
        let authority = try Self.requireProfileAuthority(
            for: profile,
            response: response
        )
        let nextValidator = Self.profileValidator(
            from: response,
            resourceScope: resourceScope,
            authority: authority
        )
        guard nextValidator != nil else {
            throw NuxieNetworkError.invalidResponse
        }
        return .modified(
            profile,
            validator: nextValidator
        )
    }

    /// Fetch user profile with custom timeout (for fast cache checks)
    public func fetchProfileWithTimeout(for distinctId: String, locale: String? = nil, timeout: TimeInterval) async throws -> ProfileResponse {
        let request = ProfileRequest(distinctId: distinctId, locale: locale)
        return try await requestProfile(
            request,
            options: RequestOptions(timeout: timeout, compressBody: useGzipCompression)
        )
    }
    
    // MARK: - Batch Events
    
    /// Send batch of events (protocol conformance)
    public func sendBatch(events: [BatchEventItem]) async throws -> BatchResponse {
        let request = BatchRequest(events: events)
        LogDebug("[sendBatch] Sending batch of \(events.count) events (gzipped)")
        let result: BatchResponse = try await self.request(
            endpoint: .batch(request),
            body: request,
            responseType: BatchResponse.self,
            options: RequestOptions(timeout: nil, compressBody: true)
        )
        LogInfo("Batch sent successfully: \(result.processed) processed, \(result.failed) failed")
        return result
    }
    
    // MARK: - Event Tracking

    /// Track a single event
    public func trackEvent(
        event: String,
        distinctId: String,
        properties: sending [String: Any]? = nil,
        value: Double? = nil,
        entityId: String? = nil
    ) async throws -> EventResponse {
        let request = EventRequest(
            event: event,
            distinctId: distinctId,
            timestamp: Date(),
            properties: properties,
            idempotencyKey: UUID.v7().uuidString,
            value: value,
            entityId: entityId
        )

        return try await self.request(
            endpoint: .event(request),
            body: request,
            responseType: EventResponse.self
        )
    }

    public func trackEvent(_ event: NuxieEvent) async throws -> EventResponse {
        let request = EventRequest(event: event)

        return try await self.request(
            endpoint: .event(request),
            body: request,
            responseType: EventResponse.self
        )
    }

    func consumeFeature(_ input: FeatureConsumeRequest) async throws -> EventResponse {
        let response: FeatureConsumeResponse = try await request(
            endpoint: .consumeFeature, body: input, responseType: FeatureConsumeResponse.self
        )
        guard response.operationId == input.operationId, response.customerId == input.customerId,
              response.featureId == input.featureId, response.quantity == input.quantity else {
            throw NuxieNetworkError.invalidResponse
        }
        return response.journalResponse
    }

    // MARK: - Feature Check

    /// Check if a customer has access to a feature (real-time server check)
    public func checkFeature(
        customerId: String,
        featureId: String,
        requiredBalance: Double? = nil,
        entityId: String? = nil
    ) async throws -> FeatureCheckResult {
        let request = FeatureCheckRequest(
            customerId: customerId,
            featureId: featureId,
            requiredBalance: requiredBalance,
            entityId: entityId
        )

        return try await self.request(
            endpoint: .checkFeature(request),
            body: request,
            responseType: FeatureCheckResult.self
        )
    }

    // MARK: - Transaction Sync

    /// Sync an App Store transaction with the backend
    /// Called after StoreKit 2 purchase completes to provision entitlements
    public func syncTransaction(
        _ request: PurchaseRequest
    ) async throws -> PurchaseResponse {
        try await self.request(
            endpoint: .purchase(request),
            body: request,
            responseType: PurchaseResponse.self
        )
    }

    func grantTestStorePurchase(
        productId: String,
        transactionId: String,
        distinctId: String
    ) async throws -> PurchaseResponse {
        let request = TestStorePurchaseRequest(
            productId: productId,
            transactionId: transactionId,
            distinctId: distinctId
        )
        return try await self.request(
            endpoint: .testStorePurchase,
            body: request,
            responseType: PurchaseResponse.self
        )
    }

    func useFeatureWithPurchase(
        _ request: PurchaseBackedFeatureUseRequest
    ) async throws -> PurchaseBackedFeatureUseResponse {
        struct Evidence: Encodable {
            let type = "appstore"
            let signedTransaction: String
        }
        struct Command: Encodable {
            let customerId: String
            let featureId: String
            let operationId: String
            let quantity: Double
            let entityId: String?
            let purchase: Evidence
            let customerKind: PurchaseCustomerKind?
        }
        let input = Command(customerId: request.customerId, featureId: request.featureId,
            operationId: request.purchase.eventId, quantity: request.eventData.value, entityId: request.entityId,
            purchase: Evidence(signedTransaction: request.purchase.transactionJwt),
            customerKind: request.customerKind)
        let response: FeatureConsumeResponse = try await self.request(endpoint: .consumeFeature,
            body: input, responseType: FeatureConsumeResponse.self)
        guard response.accepted, response.operationId == input.operationId,
              response.customerId == input.customerId, response.featureId == input.featureId,
              response.quantity == input.quantity, let type = response.type else {
            throw NuxieNetworkError.invalidResponse
        }
        return PurchaseBackedFeatureUseResponse(customerId: response.customerId, featureId: response.featureId,
            code: response.code, allowed: response.active, unlimited: response.unlimited, balance: response.balance,
            type: type, idempotentReplay: response.idempotentReplay, consumptionReceipt: response)
    }

    func appStoreIntroEligibilityToken(
        distinctId: String,
        journeyId: String,
        experienceVersionId: String,
        legId: String,
        descriptorSha256: String,
        placementId: String,
        transactionId: String
    ) async throws -> String {
        let request = AppStoreIntroEligibilityRequest(
            distinctId: distinctId,
            journeyId: journeyId,
            experienceVersionId: experienceVersionId,
            legId: legId,
            descriptorSha256: descriptorSha256,
            placementId: placementId,
            transactionId: transactionId
        )
        let response: AppStoreIntroEligibilityResponse = try await self.request(
            endpoint: .appStoreIntroEligibility(request),
            body: request,
            responseType: AppStoreIntroEligibilityResponse.self
        )
        return response.token
    }

}
