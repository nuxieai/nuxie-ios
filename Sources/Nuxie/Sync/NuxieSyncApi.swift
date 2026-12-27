import Foundation

// MARK: - Sync API Errors

package enum IdentityProofHeader: Equatable, Sendable {
    /// Attach the active in-memory proof from `identityProofProvider`, if present.
    case automatic
    /// Explicitly omit `X-Nuxie-Identity-Proof` (for example on an anonymous or prior-user batch).
    case none
    /// Attach this exact proof string as `X-Nuxie-Identity-Proof`.
    case proof(String)
}

package enum NuxieSyncApiError: LocalizedError, Equatable, Sendable {
    case invalidURL
    case invalidResponse
    case timeout
    case badRequest(message: String)
    case unauthorized(message: String)
    case signedInCustomerRequired(message: String)
    case identityProofRequired(message: String)
    case invalidIdentityProof(message: String)
    case customDataAccessDenied(message: String)
    case notFound(message: String)
    case syncGap(taken: Int64, message: String)
    case syncFirstRequired(message: String)
    case conflict(message: String, region: Int? = nil, home: URL? = nil)
    case gone(message: String)
    case previewSessionEnded(reason: PreviewSessionEndedReason, message: String)
    case previewOverrideDisabled(message: String)
    case previewSessionRequired(message: String)
    case draftBuildRequired(message: String)
    case payloadTooLarge(message: String)
    case moved(region: Int, home: URL, message: String)
    case rateLimited(retryAfter: TimeInterval?, message: String)
    case draftSnapshotUnavailable(retryAfter: TimeInterval?, message: String)
    case serviceUnavailable(retryAfter: TimeInterval?, message: String)
    case httpError(statusCode: Int, message: String, retryAfter: TimeInterval?)
    case decodingError(String)
    case transportError(String)

    package var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid sync API URL"
        case .invalidResponse:
            return "Invalid HTTP response from sync API"
        case .timeout:
            return "Sync API request timed out"
        case .badRequest(let message):
            return "Bad request (400): \(message)"
        case .unauthorized(let message):
            return "Unauthorized (401): \(message)"
        case .signedInCustomerRequired(let message):
            return "Signed-in customer required (401): \(message)"
        case .identityProofRequired(let message):
            return "Identity proof required (401): \(message)"
        case .invalidIdentityProof(let message):
            return "Invalid identity proof (401): \(message)"
        case .customDataAccessDenied(let message):
            return "Custom data access denied (403): \(message)"
        case .notFound(let message):
            return "Not found (404): \(message)"
        case .syncGap(let taken, let message):
            return "Sync gap at taken=\(taken) (409): \(message)"
        case .syncFirstRequired(let message):
            return "Sync first required (409): \(message)"
        case .conflict(let message, _, _):
            return "Conflict (409): \(message)"
        case .gone(let message):
            return "Install gone (410): \(message)"
        case .previewSessionEnded(let reason, _):
            return "Preview session ended (\(reason.rawValue), 410): \(reason.displayMessage)"
        case .previewOverrideDisabled(let message):
            return "Preview override disabled (403): \(message)"
        case .previewSessionRequired(let message):
            return "Preview session required (403): \(message)"
        case .draftBuildRequired(let message):
            return "Draft build required (409): \(message)"
        case .payloadTooLarge(let message):
            return "Payload too large (413): \(message)"
        case .moved(let region, let home, let message):
            return "Moved to region \(region) at \(home.absoluteString) (421): \(message)"
        case .rateLimited(_, let message):
            return "Rate limited (429): \(message)"
        case .draftSnapshotUnavailable(_, let message):
            return "Draft snapshot unavailable (503): \(message)"
        case .serviceUnavailable(_, let message):
            return "Service unavailable (503): \(message)"
        case .httpError(let statusCode, let message, _):
            return "HTTP \(statusCode): \(message)"
        case .decodingError(let description):
            return "Failed to decode sync API response: \(description)"
        case .transportError(let description):
            return "Transport error: \(description)"
        }
    }

    package var retryAfter: TimeInterval? {
        switch self {
        case .rateLimited(let retryAfter, _),
             .draftSnapshotUnavailable(let retryAfter, _),
             .serviceUnavailable(let retryAfter, _),
             .httpError(_, _, let retryAfter):
            return retryAfter
        default:
            return nil
        }
    }

    /// `true` when an HTTP response was received from the server (including
    /// non-2xx error statuses such as `409`, `413`, `421`, `503`), as opposed
    /// to local request construction, non-HTTP responses, or pre-response
    /// transport/timeout errors.
    package var receivedHTTPResponse: Bool {
        switch self {
        case .invalidURL, .invalidResponse, .timeout, .transportError:
            return false
        case .badRequest, .unauthorized, .signedInCustomerRequired,
             .identityProofRequired, .invalidIdentityProof, .customDataAccessDenied,
             .notFound, .syncGap,
             .syncFirstRequired, .conflict, .gone, .previewSessionEnded,
             .previewOverrideDisabled, .previewSessionRequired, .draftBuildRequired,
             .payloadTooLarge, .moved,
             .rateLimited, .draftSnapshotUnavailable, .serviceUnavailable, .httpError, .decodingError:
            return true
        }
    }
}

// MARK: - Transport Metrics Probe

/// Scoped task-local transport probe used by `SyncCoordinator` to record HTTP
/// network round trips at the transport boundary (before JSON decoding) and
/// exclude responses served purely from `URLCache`.
package final class SyncRoundTripProbe: @unchecked Sendable {
    @TaskLocal package static var current: SyncRoundTripProbe?

    private let lock = NSLock()
    private let onHTTPResponse: (@Sendable (Int) -> Void)?
    private var observedTransport = false

    package init(onHTTPResponse: (@Sendable (Int) -> Void)? = nil) {
        self.onHTTPResponse = onHTTPResponse
    }

    package func recordHTTPResponse(networkTransactionCount: Int) {
        lock.withLock {
            observedTransport = true
        }
        if networkTransactionCount > 0 {
            onHTTPResponse?(networkTransactionCount)
        }
    }

    package var didObserveTransport: Bool {
        lock.withLock { observedTransport }
    }
}

private final class SyncTaskMetricsDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var networkCount = 1

    var networkResponseCount: Int {
        lock.withLock { networkCount }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        let transactions = metrics.transactionMetrics
        let count: Int
        if transactions.isEmpty {
            count = 1
        } else {
            let localCacheCount = transactions.filter { $0.resourceFetchType == .localCache }.count
            if localCacheCount == transactions.count {
                count = 0
            } else {
                let explicitNetworkCount = transactions.filter {
                    ($0.resourceFetchType == .networkLoad || $0.resourceFetchType == .serverPush)
                        && $0.response != nil
                }.count
                if explicitNetworkCount > 0 {
                    count = explicitNetworkCount
                } else {
                    // Custom URLProtocol mocks report `.unknown` fetchType.
                    count = max(1, transactions.count - localCacheCount)
                }
            }
        }
        lock.withLock {
            networkCount = count
        }
    }
}

// MARK: - Protocol

package protocol NuxieSyncApiProtocol: Sendable {
    var apiKey: String { get }
    var baseURL: URL { get }

    func sync(_ request: SyncRequest, baseURL: URL?) async throws -> SyncResponse
    func sync(_ request: SyncRequest, baseURL: URL?, identityProof: IdentityProofHeader) async throws -> SyncResponse
    func purchase(_ request: SyncPurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse
    func testStorePurchase(_ request: SyncTestStorePurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse
    func spend(_ request: SyncSpendRequest, baseURL: URL?) async throws -> SyncSpendResponse
    func spend(_ request: SyncSpendRequest, baseURL: URL?, identityProof: IdentityProofHeader) async throws -> SyncSpendResponse
    func call(_ request: SyncCallRequest, baseURL: URL?) async throws -> SyncCallResponse
    func call(_ request: SyncCallRequest, baseURL: URL?, identityProof: IdentityProofHeader) async throws -> SyncCallResponse
    func wait(install: UUID, revision: Int64, baseURL: URL?) async throws -> SyncWaitResponse
    func wait(install: UUID, revision: Int64, baseURL: URL?, identityProof: IdentityProofHeader) async throws -> SyncWaitResponse
    func fetchCustomData(
        install: UUID,
        filter: SdkCustomDataFilter?,
        identityProof: IdentityProofHeader,
        baseURL: URL?
    ) async throws -> SdkCustomerCustomData
    func sendEvents(_ request: SyncEventsBatchRequest) async throws -> SyncEventsBatchResponse
    func fetchPublished(ifNoneMatch: String?) async throws -> SyncPublishedFetchResult
    func redeemPreviewSession(_ request: PreviewRedeemRequest) async throws -> PreviewRedeemResponse
    func previewHeartbeat() async throws -> PreviewHeartbeatResponse
    func resetPreviewSession(_ request: PreviewResetRequest) async throws -> PreviewResetResponse
    func simulatePreviewPurchase(_ request: PreviewSimulatePurchaseRequest, baseURL: URL?) async throws -> PreviewSimulatePurchaseResponse
}

package extension NuxieSyncApiProtocol {
    func sync(_ request: SyncRequest) async throws -> SyncResponse {
        try await sync(request, baseURL: nil, identityProof: .automatic)
    }

    func sync(_ request: SyncRequest, baseURL: URL?, identityProof: IdentityProofHeader) async throws -> SyncResponse {
        try await sync(request, baseURL: baseURL)
    }

    func purchase(_ request: SyncPurchaseRequest) async throws -> SyncPurchaseResponse {
        try await purchase(request, baseURL: nil)
    }

    func testStorePurchase(_ request: SyncTestStorePurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
        throw NuxieSyncApiError.notFound(message: "Test Store purchase endpoint not implemented")
    }

    func testStorePurchase(_ request: SyncTestStorePurchaseRequest) async throws -> SyncPurchaseResponse {
        try await testStorePurchase(request, baseURL: nil)
    }

    func spend(_ request: SyncSpendRequest) async throws -> SyncSpendResponse {
        try await spend(request, baseURL: nil, identityProof: .automatic)
    }

    func spend(_ request: SyncSpendRequest, baseURL: URL?, identityProof: IdentityProofHeader) async throws -> SyncSpendResponse {
        try await spend(request, baseURL: baseURL)
    }

    func call(_ request: SyncCallRequest) async throws -> SyncCallResponse {
        try await call(request, baseURL: nil, identityProof: .automatic)
    }

    func call(_ request: SyncCallRequest, baseURL: URL?, identityProof: IdentityProofHeader) async throws -> SyncCallResponse {
        try await call(request, baseURL: baseURL)
    }

    func wait(install: UUID, revision: Int64) async throws -> SyncWaitResponse {
        try await wait(install: install, revision: revision, baseURL: nil, identityProof: .automatic)
    }

    func wait(install: UUID, revision: Int64, baseURL: URL?, identityProof: IdentityProofHeader) async throws -> SyncWaitResponse {
        try await wait(install: install, revision: revision, baseURL: baseURL)
    }

    func fetchCustomData(
        install: UUID,
        filter: SdkCustomDataFilter?,
        identityProof: IdentityProofHeader,
        baseURL: URL?
    ) async throws -> SdkCustomerCustomData {
        throw NuxieSyncApiError.notFound(message: "Custom data endpoint not implemented")
    }

    func fetchCustomData(
        install: UUID,
        filter: SdkCustomDataFilter? = nil,
        proof: String? = nil,
        baseURL: URL? = nil
    ) async throws -> SdkCustomerCustomData {
        let header: IdentityProofHeader = IdentityService.normalizeIdentityProof(proof).map { .proof($0) } ?? .automatic
        return try await fetchCustomData(
            install: install,
            filter: filter,
            identityProof: header,
            baseURL: baseURL
        )
    }

    func redeemPreviewSession(_ request: PreviewRedeemRequest) async throws -> PreviewRedeemResponse {
        throw NuxieSyncApiError.notFound(message: "Preview redeem endpoint not implemented")
    }

    func previewHeartbeat() async throws -> PreviewHeartbeatResponse {
        throw NuxieSyncApiError.notFound(message: "Preview heartbeat endpoint not implemented")
    }

    func resetPreviewSession(_ request: PreviewResetRequest) async throws -> PreviewResetResponse {
        throw NuxieSyncApiError.notFound(message: "Preview reset endpoint not implemented")
    }

    func simulatePreviewPurchase(_ request: PreviewSimulatePurchaseRequest, baseURL: URL?) async throws -> PreviewSimulatePurchaseResponse {
        throw NuxieSyncApiError.notFound(message: "Preview simulate-purchase endpoint not implemented")
    }

    func simulatePreviewPurchase(_ request: PreviewSimulatePurchaseRequest) async throws -> PreviewSimulatePurchaseResponse {
        try await simulatePreviewPurchase(request, baseURL: nil)
    }
}

// MARK: - Wire Helpers

private struct SyncWireErrorBody: Decodable {
    let error: String?
    let message: String?
    let reason: String?
    let taken: Int64?
    let region: Int?
    let home: String?

    var bestMessage: String {
        message ?? error ?? "Unknown error"
    }
}

private struct SyncCallWireResponse: Decodable {
    let now: Date
    let asked: String
}

// MARK: - NuxieSyncApi Actor

/// Low-level HTTP transport for `apps/nuxie-device` and `apps/nuxie-device-edge`.
///
/// - Sends `Authorization: Bearer <apiKey>` on every request, `"key"` in POST bodies,
///   and `key=<apiKey>` query param on `GET /v1/wait` so direct `apps/nuxie-device` works without Edge.
/// - Gzips ONLY `POST /v1/events` (`Content-Encoding: gzip`), where Edge decompresses.
package actor NuxieSyncApi: NuxieSyncApiProtocol {
    package static let identityProofHeaderName = "X-Nuxie-Identity-Proof"

    package nonisolated let apiKey: String
    package nonisolated let baseURL: URL

    private let session: URLSession
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let requestTimeout: TimeInterval
    private let waitTimeout: TimeInterval
    private let compressSyncRequests: Bool
    private let previewTransport: PreviewTransportController?
    private let identityProofProvider: (@Sendable () -> String?)?
    private let detectedURLSchemesHeader: String?

    package init(
        apiKey: String,
        baseURL: URL = SyncEndpoints.production,
        urlSession: URLSession? = nil,
        requestTimeout: TimeInterval = 15,
        waitTimeout: TimeInterval = 35,
        compressSyncRequests: Bool = false,
        previewTransport: PreviewTransportController? = nil,
        identityProofProvider: (@Sendable () -> String?)? = nil,
        detectedURLSchemesHeader: String? = PreviewURLSchemeCollector.collectHeaderValue(from: Bundle.main.infoDictionary)
    ) {
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.requestTimeout = requestTimeout
        self.waitTimeout = waitTimeout
        self.compressSyncRequests = compressSyncRequests
        self.previewTransport = previewTransport
        self.identityProofProvider = identityProofProvider
        self.detectedURLSchemesHeader = detectedURLSchemesHeader

        if let urlSession {
            self.session = urlSession
        } else {
            let configuration = URLSessionConfiguration.default
            configuration.timeoutIntervalForRequest = max(requestTimeout, waitTimeout) + 5
            configuration.timeoutIntervalForResource = max(requestTimeout, waitTimeout) + 30
            self.session = URLSession(configuration: configuration)
        }

        self.encoder = SyncJSONCodec.makeEncoder()
        self.decoder = SyncJSONCodec.makeDecoder()
    }

    // MARK: - Stateful Routes

    package func sync(_ request: SyncRequest, baseURL override: URL? = nil) async throws -> SyncResponse {
        try await sync(request, baseURL: override, identityProof: .automatic)
    }

    package func sync(
        _ request: SyncRequest,
        baseURL override: URL? = nil,
        identityProof: IdentityProofHeader
    ) async throws -> SyncResponse {
        let (data, response) = try await performPOST(
            path: "/v1/sync",
            body: request,
            baseURL: override ?? baseURL,
            compressGzip: compressSyncRequests,
            timeout: requestTimeout,
            includeDetectedURLSchemes: true,
            identityProof: identityProof
        )
        try validateStatus(response, data: data, route: .sync)
        switch StrictJSONDuplicateKeyChecker.scanCatalog(in: data, insidePublishedObject: true) {
        case .envelopeDuplicate:
            throw NuxieSyncApiError.decodingError("Duplicate JSON object key in /v1/sync response")
        case .valid(let sanitizedData):
            let decoded = try decode(SyncResponse.self, from: sanitizedData)
            return decoded.mergingPreviewHeaders(Self.extractPreviewHeaderMetadata(from: response))
        }
    }

    package func purchase(_ request: SyncPurchaseRequest, baseURL override: URL? = nil) async throws -> SyncPurchaseResponse {
        let (data, response) = try await performPOST(
            path: "/v1/purchase",
            body: request,
            baseURL: override ?? baseURL,
            compressGzip: false,
            timeout: requestTimeout
        )
        try validateStatus(response, data: data, route: .purchase)
        return try decode(SyncPurchaseResponse.self, from: data)
    }

    package func testStorePurchase(
        _ request: SyncTestStorePurchaseRequest,
        baseURL override: URL? = nil
    ) async throws -> SyncPurchaseResponse {
        let (data, response) = try await performPOST(
            path: "/v1/purchase",
            body: request,
            baseURL: override ?? baseURL,
            compressGzip: false,
            timeout: requestTimeout
        )
        try validateStatus(response, data: data, route: .purchase)
        return try decode(SyncPurchaseResponse.self, from: data)
    }

    package func spend(_ request: SyncSpendRequest, baseURL override: URL? = nil) async throws -> SyncSpendResponse {
        try await spend(request, baseURL: override, identityProof: .automatic)
    }

    package func spend(
        _ request: SyncSpendRequest,
        baseURL override: URL? = nil,
        identityProof: IdentityProofHeader
    ) async throws -> SyncSpendResponse {
        let (data, response) = try await performPOST(
            path: "/v1/spend",
            body: request,
            baseURL: override ?? baseURL,
            compressGzip: false,
            timeout: requestTimeout,
            identityProof: identityProof
        )
        try validateStatus(response, data: data, route: .spend)
        return try decode(SyncSpendResponse.self, from: data)
    }

    package func call(_ request: SyncCallRequest, baseURL override: URL? = nil) async throws -> SyncCallResponse {
        try await call(request, baseURL: override, identityProof: .automatic)
    }

    package func call(
        _ request: SyncCallRequest,
        baseURL override: URL? = nil,
        identityProof: IdentityProofHeader
    ) async throws -> SyncCallResponse {
        let (data, response) = try await performPOST(
            path: "/v1/call",
            body: request,
            baseURL: override ?? baseURL,
            compressGzip: false,
            timeout: requestTimeout,
            identityProof: identityProof
        )
        guard response.statusCode == 200 || response.statusCode == 202 else {
            throw mapHTTPError(response: response, data: data, route: .call)
        }
        let wire = try decode(SyncCallWireResponse.self, from: data)
        let retryAfter = Self.parseRetryAfter(response.value(forHTTPHeaderField: "Retry-After"))
        return SyncCallResponse(
            now: wire.now,
            asked: wire.asked,
            statusCode: response.statusCode,
            retryAfter: retryAfter
        )
    }

    package func wait(install: UUID, revision: Int64, baseURL override: URL? = nil) async throws -> SyncWaitResponse {
        try await wait(install: install, revision: revision, baseURL: override, identityProof: .automatic)
    }

    package func wait(
        install: UUID,
        revision: Int64,
        baseURL override: URL? = nil,
        identityProof: IdentityProofHeader
    ) async throws -> SyncWaitResponse {
        let directive = try resolvePreviewDirective()
        var queryItems = [
            URLQueryItem(name: "key", value: apiKey),
            URLQueryItem(name: "install", value: install.uuidString.lowercased()),
            URLQueryItem(name: "revision", value: String(revision)),
        ]
        if case .active(_, let lastHandledPushSeq) = directive {
            queryItems.append(URLQueryItem(name: "push_seq", value: String(lastHandledPushSeq)))
        }
        guard let url = buildURL(
            base: override ?? baseURL,
            path: "/v1/wait",
            queryItems: queryItems
        ) else {
            throw NuxieSyncApiError.invalidURL
        }
        var request = makeBaseRequest(
            url: url,
            method: "GET",
            timeout: waitTimeout,
            previewDirective: directive,
            identityProof: identityProof
        )
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await send(request)
        try validateStatus(response, data: data, route: .wait)
        let decoded = try decode(SyncWaitResponse.self, from: data)
        return decoded.mergingPreviewHeaders(Self.extractPreviewHeaderMetadata(from: response))
    }

    package func fetchCustomData(
        install: UUID,
        filter: SdkCustomDataFilter? = nil,
        identityProof: IdentityProofHeader = .automatic,
        baseURL override: URL? = nil
    ) async throws -> SdkCustomerCustomData {
        if let filter {
            do {
                try filter.validateForServerRequest()
            } catch let error as SdkCustomDataError {
                if case .badRequest(let message) = error {
                    throw NuxieSyncApiError.badRequest(message: message)
                }
                throw error
            }
        }
        let directive = try resolvePreviewDirective()
        var queryItems = [
            URLQueryItem(name: "install", value: install.uuidString.lowercased()),
        ]
        if let definitionId = filter?.definitionId {
            queryItems.append(URLQueryItem(name: "definition_id", value: definitionId))
        }
        if let namespace = filter?.namespace {
            queryItems.append(URLQueryItem(name: "namespace", value: namespace))
        }
        if let handle = filter?.handle {
            queryItems.append(URLQueryItem(name: "handle", value: handle))
        }
        guard let url = buildURL(
            base: override ?? baseURL,
            path: "/v1/custom-data",
            queryItems: queryItems
        ) else {
            throw NuxieSyncApiError.invalidURL
        }
        var request = makeBaseRequest(
            url: url,
            method: "GET",
            timeout: requestTimeout,
            previewDirective: directive,
            identityProof: identityProof
        )
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await send(request)
        try validateStatus(response, data: data, route: .customData)
        return try decode(SdkCustomerCustomData.self, from: data)
    }

    // MARK: - Edge Routes

    package func sendEvents(_ request: SyncEventsBatchRequest) async throws -> SyncEventsBatchResponse {
        let (data, response) = try await performPOST(
            path: "/v1/events",
            body: request,
            baseURL: baseURL,
            compressGzip: true,
            timeout: requestTimeout
        )
        try validateStatus(response, data: data, route: .events)
        return try decode(SyncEventsBatchResponse.self, from: data)
    }

    package func fetchPublished(ifNoneMatch: String? = nil) async throws -> SyncPublishedFetchResult {
        let directive = try resolvePreviewDirective()
        guard let url = buildURL(base: baseURL, path: "/v1/published", queryItems: nil) else {
            throw NuxieSyncApiError.invalidURL
        }
        var request = makeBaseRequest(url: url, method: "GET", timeout: requestTimeout, previewDirective: directive)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let ifNoneMatch, !ifNoneMatch.isEmpty {
            let trimmed = ifNoneMatch.trimmingCharacters(in: .whitespacesAndNewlines)
            let formatted = trimmed.hasPrefix("\"") || trimmed.hasPrefix("W/") ? trimmed : "\"\(trimmed)\""
            request.setValue(formatted, forHTTPHeaderField: "If-None-Match")
        }
        let (data, response) = try await send(request)
        let etag = response.value(forHTTPHeaderField: "ETag")
        if response.statusCode == 304 {
            return .notModified(etag: etag)
        }
        try validateStatus(response, data: data, route: .published)
        switch StrictJSONDuplicateKeyChecker.scanCatalog(in: data, insidePublishedObject: false) {
        case .envelopeDuplicate:
            throw NuxieSyncApiError.decodingError("Duplicate JSON object key in /v1/published response")
        case .valid(let sanitizedData):
            let published = try decode(SyncPublished.self, from: sanitizedData)
            return .modified(published, etag: etag)
        }
    }

    // MARK: - Preview Session Routes (`/v1/preview/*`)

    package func redeemPreviewSession(_ request: PreviewRedeemRequest) async throws -> PreviewRedeemResponse {
        let (data, response) = try await performPOST(
            path: "/v1/preview/redeem",
            body: request,
            baseURL: baseURL,
            compressGzip: false,
            timeout: requestTimeout,
            bypassPreviewSession: true
        )
        try validateStatus(response, data: data, route: .previewRedeem)
        return try decode(PreviewRedeemResponse.self, from: data)
    }

    package func previewHeartbeat() async throws -> PreviewHeartbeatResponse {
        let directive = try resolvePreviewDirective()
        guard let url = buildURL(base: baseURL, path: "/v1/preview/heartbeat", queryItems: nil) else {
            throw NuxieSyncApiError.invalidURL
        }
        var request = makeBaseRequest(url: url, method: "GET", timeout: requestTimeout, previewDirective: directive)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await send(request)
        try validateStatus(response, data: data, route: .previewHeartbeat)
        return try decode(PreviewHeartbeatResponse.self, from: data)
    }

    package func resetPreviewSession(_ request: PreviewResetRequest) async throws -> PreviewResetResponse {
        let (data, response) = try await performPOST(
            path: "/v1/preview/reset",
            body: request,
            baseURL: baseURL,
            compressGzip: false,
            timeout: requestTimeout
        )
        try validateStatus(response, data: data, route: .previewReset)
        return try decode(PreviewResetResponse.self, from: data)
    }

    package func simulatePreviewPurchase(
        _ request: PreviewSimulatePurchaseRequest,
        baseURL override: URL? = nil
    ) async throws -> PreviewSimulatePurchaseResponse {
        let (data, response) = try await performPOST(
            path: "/v1/preview/simulate-purchase",
            body: request,
            baseURL: override ?? baseURL,
            compressGzip: false,
            timeout: requestTimeout
        )
        try validateStatus(response, data: data, route: .previewSimulatePurchase)
        return try decode(PreviewSimulatePurchaseResponse.self, from: data)
    }

    // MARK: - Request Mechanics

    private enum RouteKind {
        case sync, purchase, spend, call, wait, customData, events, published
        case previewRedeem, previewHeartbeat, previewReset, previewSimulatePurchase
    }

    private func resolvePreviewDirective(bypassPreviewSession: Bool = false) throws -> PreviewTransportDirective {
        if bypassPreviewSession {
            return .none
        }
        let directive = previewTransport?.currentDirective() ?? .none
        if case .blockedEnded(let reason) = directive {
            throw NuxieSyncApiError.previewSessionEnded(
                reason: reason,
                message: reason.displayMessage
            )
        }
        return directive
    }

    private func resolveIdentityProof(_ directive: IdentityProofHeader) -> String? {
        switch directive {
        case .none:
            return nil
        case .proof(let proof):
            return IdentityService.normalizeIdentityProof(proof)
        case .automatic:
            return IdentityService.normalizeIdentityProof(identityProofProvider?())
        }
    }

    private func performPOST<Body: Encodable>(
        path: String,
        body: Body,
        baseURL: URL,
        compressGzip: Bool,
        timeout: TimeInterval,
        bypassPreviewSession: Bool = false,
        includeDetectedURLSchemes: Bool = false,
        identityProof: IdentityProofHeader = .none
    ) async throws -> (Data, HTTPURLResponse) {
        let directive = try resolvePreviewDirective(bypassPreviewSession: bypassPreviewSession)
        guard let url = buildURL(base: baseURL, path: path, queryItems: nil) else {
            throw NuxieSyncApiError.invalidURL
        }
        var request = makeBaseRequest(
            url: url,
            method: "POST",
            timeout: timeout,
            previewDirective: directive,
            identityProof: identityProof
        )
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if includeDetectedURLSchemes,
           case .none = directive,
           let schemesHeader = detectedURLSchemesHeader,
           !schemesHeader.isEmpty {
            request.setValue(schemesHeader, forHTTPHeaderField: PreviewWireHeaders.urlSchemes)
        }

        let jsonData: Data
        do {
            jsonData = try encoder.encode(body)
        } catch {
            throw NuxieSyncApiError.transportError("Failed to encode request body: \(error.localizedDescription)")
        }

        if compressGzip {
            do {
                request.httpBody = try jsonData.gzipped()
                request.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
            } catch {
                throw NuxieSyncApiError.transportError("Failed to gzip request body: \(error.localizedDescription)")
            }
        } else {
            request.httpBody = jsonData
        }
        return try await send(request)
    }

    private func makeBaseRequest(
        url: URL,
        method: String,
        timeout: TimeInterval,
        previewDirective: PreviewTransportDirective,
        identityProof: IdentityProofHeader = .none
    ) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        if #available(iOS 15.0, macOS 12.0, *), url.scheme?.lowercased() == "https" {
            request.assumesHTTP3Capable = true
        }
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if case .active(let sessionToken, _) = previewDirective {
            request.setValue(sessionToken, forHTTPHeaderField: PreviewWireHeaders.previewSession)
        }
        if let proof = resolveIdentityProof(identityProof) {
            request.setValue(proof, forHTTPHeaderField: Self.identityProofHeaderName)
        }
        request.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("Nuxie-iOS-SDK/\(SDKVersion.current)", forHTTPHeaderField: "User-Agent")
        return request
    }

    private static func extractPreviewHeaderMetadata(from response: HTTPURLResponse) -> PreviewCommandMetadata? {
        let pushSeqRaw = response.value(forHTTPHeaderField: PreviewWireHeaders.originPushSeq)
        let lastExp = response.value(forHTTPHeaderField: PreviewWireHeaders.originLastExperience)
        let initExp = response.value(forHTTPHeaderField: PreviewWireHeaders.originInitialExperience)
        guard pushSeqRaw != nil || lastExp != nil || initExp != nil else {
            return nil
        }
        let parsedPushSeq = pushSeqRaw.flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
        return PreviewCommandMetadata(
            pushSeq: parsedPushSeq,
            lastPushedExperienceId: lastExp,
            initialExperienceId: initExp
        )
    }

    private func buildURL(base: URL, path: String, queryItems: [URLQueryItem]?) -> URL? {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: true) else {
            return nil
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        components.path = basePath + normalizedPath
        components.queryItems = queryItems
        return components.url
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        let metricsDelegate = SyncTaskMetricsDelegate()
        do {
            (data, response) = try await session.data(for: request, delegate: metricsDelegate)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError where error.code == .timedOut {
            throw NuxieSyncApiError.timeout
        } catch {
            throw NuxieSyncApiError.transportError(error.localizedDescription)
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw NuxieSyncApiError.invalidResponse
        }
        SyncRoundTripProbe.current?.recordHTTPResponse(
            networkTransactionCount: metricsDelegate.networkResponseCount
        )
        return (data, httpResponse)
    }

    private func validateStatus(_ response: HTTPURLResponse, data: Data, route: RouteKind) throws {
        guard (200...299).contains(response.statusCode) else {
            throw mapHTTPError(response: response, data: data, route: route)
        }
    }

    private func mapHTTPError(response: HTTPURLResponse, data: Data, route: RouteKind) -> NuxieSyncApiError {
        let status = response.statusCode
        let wire = try? decoder.decode(SyncWireErrorBody.self, from: data)
        let message = wire?.bestMessage ?? HTTPURLResponse.localizedString(forStatusCode: status)
        let retryAfter = Self.parseRetryAfter(response.value(forHTTPHeaderField: "Retry-After"))

        if status >= 500 || status == 410 || status == 421 {
            LogWarning("Sync API HTTP \(status, privacy: .publicValue) error: \(message)")
        } else {
            LogDebug("Sync API HTTP \(status, privacy: .publicValue) response: \(message)")
        }

        switch status {
        case 400:
            return .badRequest(message: message)
        case 401:
            if wire?.error == "signed_in_customer_required" {
                return .signedInCustomerRequired(message: message)
            }
            if wire?.error == "identity_proof_required" {
                return .identityProofRequired(message: message)
            }
            if wire?.error == "invalid_identity_proof" {
                return .invalidIdentityProof(message: message)
            }
            return .unauthorized(message: message)
        case 403:
            if wire?.error == "preview_override_disabled" {
                return .previewOverrideDisabled(message: message)
            }
            if wire?.error == "preview_session_required" {
                return .previewSessionRequired(message: message)
            }
            if route == .customData || wire?.error == "sdk_custom_record_access_denied" {
                return .customDataAccessDenied(message: message)
            }
            return .httpError(statusCode: status, message: message, retryAfter: retryAfter)
        case 404:
            return .notFound(message: message)
        case 409:
            if wire?.error == "draft_build_required" {
                return .draftBuildRequired(message: message)
            }
            if route == .sync, let taken = wire?.taken {
                return .syncGap(taken: taken, message: message)
            }
            if message.localizedCaseInsensitiveContains("sync first") {
                return .syncFirstRequired(message: message)
            }
            let homeURL = wire?.home.flatMap(SyncEndpoints.validatedOrigin)
            return .conflict(message: message, region: wire?.region, home: homeURL)
        case 410:
            if wire?.error == "preview_session_ended" {
                let reason = PreviewSessionEndedReason(rawValue: wire?.reason ?? "revoked")
                return .previewSessionEnded(reason: reason, message: message)
            }
            return .gone(message: message)
        case 413:
            return .payloadTooLarge(message: message)
        case 421:
            if let rawHome = wire?.home, let homeURL = SyncEndpoints.validatedOrigin(rawHome) {
                return .moved(region: wire?.region ?? 0, home: homeURL, message: message)
            }
            return .httpError(statusCode: status, message: message, retryAfter: retryAfter)
        case 429:
            return .rateLimited(retryAfter: retryAfter, message: message)
        case 503:
            if wire?.error == "draft_snapshot_sdk_custom_data_unavailable" {
                return .draftSnapshotUnavailable(retryAfter: retryAfter, message: message)
            }
            return .serviceUnavailable(retryAfter: retryAfter, message: message)
        default:
            return .httpError(statusCode: status, message: message, retryAfter: retryAfter)
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw NuxieSyncApiError.decodingError(error.localizedDescription)
        }
    }

    private static func parseRetryAfter(_ header: String?) -> TimeInterval? {
        guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if let seconds = TimeInterval(raw), seconds.isFinite, seconds >= 0 {
            return seconds
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy",
        ] {
            formatter.dateFormat = format
            if let date = formatter.date(from: raw) {
                return max(0, date.timeIntervalSinceNow)
            }
        }
        return nil
    }
}
