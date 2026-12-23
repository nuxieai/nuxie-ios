import Foundation

// MARK: - Endpoints

package enum WebFunnelEndpoints {
    package static let production = URL(string: "https://api.nuxie.ai")!
    package static let staging = URL(string: "https://nuxie-api-staging.basisdev.workers.dev")!
}

// MARK: - Protocol

package protocol WebFunnelApiProtocol: Sendable {
    var apiKey: String { get }
    var baseURL: URL { get }

    func redeemClaim(
        token: String,
        installId: UUID,
        distinctId: String
    ) async throws -> WebClaimRedemptionResult

    func prepareWebSession(
        request: WebSessionRequest,
        installId: UUID,
        distinctId: String
    ) async throws -> WebSession

    func getWebSessionStatus(
        sessionId: String,
        distinctId: String?
    ) async throws -> WebSessionStatus
}

// MARK: - Wire Models

private struct RedeemClaimWireRequest: Encodable {
    let token: String
    let install_id: String
    let distinct_id: String
}

private struct PrepareWebSessionWireRequest: Encodable {
    let authored_experience_id: String?
    let experience_id: String?
    let experience_version_id: String?
    let distinct_id: String
    let install_id: String
    let target_route: String?
    let target_params: [String: String]?
    let target_query: String?
    let persisted_state: [String: WebJSONValue]?
    let product_id: String?
    let locale: String?
    let customer_email: String?

    enum CodingKeys: String, CodingKey {
        case authored_experience_id
        case experience_id
        case experience_version_id
        case distinct_id
        case install_id
        case target_route
        case target_params
        case target_query
        case persisted_state
        case product_id
        case locale
        case customer_email
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(authored_experience_id, forKey: .authored_experience_id)
        try container.encodeIfPresent(experience_id, forKey: .experience_id)
        try container.encodeIfPresent(experience_version_id, forKey: .experience_version_id)
        try container.encode(distinct_id, forKey: .distinct_id)
        try container.encode(install_id, forKey: .install_id)
        try container.encodeIfPresent(target_route, forKey: .target_route)
        if let target_params, !target_params.isEmpty {
            try container.encode(target_params, forKey: .target_params)
        }
        if let target_query, !target_query.isEmpty {
            try container.encode(target_query, forKey: .target_query)
        }
        if let persisted_state, !persisted_state.isEmpty {
            try container.encode(persisted_state, forKey: .persisted_state)
        }
        try container.encodeIfPresent(product_id, forKey: .product_id)
        try container.encodeIfPresent(locale, forKey: .locale)
        try container.encodeIfPresent(customer_email, forKey: .customer_email)
    }
}

private struct WebClaimFeatureWire: Decodable {
    let active: Bool
    let unlimited: Bool?
    let balance: Int?
    let ends_at: String?
}

private struct RedeemClaimWireResponse: Decodable {
    let status: String
    let outcome: String
    let kind: String
    let person_id: String?
    let verified_email: String?
    let stripe_customer_id: String?
    let entitlements: [String: Bool]?
    let features: [String: WebClaimFeatureWire]?
    let customer_properties: [String: WebJSONValue]?
    let web_context: [String: AnyCodable]?
    let authored_experience_id: String?
    let return_route: String?
    let return_params: [String: String]?
    let return_mode: WebReturnMode?
    let persisted_state: [String: WebJSONValue]?
    let session_id: String?
    let cancelled: Bool?
}

private struct PrepareWebSessionWireResponse: Decodable {
    let session_id: String
    let session_url: String
    let expires_at: String
    let precreated_stripe_session_id: String?
}

private struct WebSessionStatusWireResponse: Decodable {
    let session_id: String
    let status: WebSessionLifecycleStatus
    let authored_experience_id: String?
    let target_route: String?
    let return_route: String?
    let return_params: [String: String]?
    let return_mode: WebReturnMode?
    let persisted_state: [String: WebJSONValue]?
    let claim_token: String?
    let completed_at: String?
    let expires_at: String
}

private struct WebFunnelErrorEnvelope: Decodable {
    struct Body: Decodable {
        let code: String?
        let message: String?
        let type: String?
        let manage_url: String?
    }

    let error: Body?
}

private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

// MARK: - HTTP Client

/// Low-level HTTP transport for mobile-authenticated `/v1/web/claims/redeem` and
/// `/v1/web/sessions/*` routes hosted on `apps/nuxie-api`.
package actor WebFunnelApi: WebFunnelApiProtocol {
    package nonisolated let apiKey: String
    package nonisolated let baseURL: URL

    private let session: URLSession
    private let ownsSession: Bool
    private let requestTimeout: TimeInterval
    private let previewTransport: PreviewTransportController?

    package init(
        apiKey: String,
        baseURL: URL = WebFunnelEndpoints.production,
        urlSession: URLSession? = nil,
        requestTimeout: TimeInterval = 15,
        previewTransport: PreviewTransportController? = nil
    ) {
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.requestTimeout = requestTimeout
        self.previewTransport = previewTransport

        if let urlSession {
            self.session = urlSession
            self.ownsSession = false
        } else {
            let configuration = URLSessionConfiguration.default
            configuration.timeoutIntervalForRequest = requestTimeout
            configuration.timeoutIntervalForResource = requestTimeout + 10
            self.session = URLSession(
                configuration: configuration,
                delegate: NoRedirectSessionDelegate(),
                delegateQueue: nil
            )
            self.ownsSession = true
        }
    }

    deinit {
        if ownsSession {
            session.finishTasksAndInvalidate()
        }
    }

    package func redeemClaim(
        token: String,
        installId: UUID,
        distinctId: String
    ) async throws -> WebClaimRedemptionResult {
        let wireBody = RedeemClaimWireRequest(
            token: token,
            install_id: installId.uuidString.lowercased(),
            distinct_id: distinctId
        )
        let (data, response) = try await performPOST(path: "/v1/web/claims/redeem", body: wireBody)
        try validateStatus(response, data: data)

        let decoded: RedeemClaimWireResponse
        do {
            decoded = try JSONDecoder().decode(RedeemClaimWireResponse.self, from: data)
        } catch {
            throw WebFunnelError(
                code: "decoding_error",
                message: "Failed to decode claim redemption response: \(error.localizedDescription)",
                statusCode: response.statusCode,
                isRetryable: false
            )
        }

        var features: [String: WebClaimFeatureAccess] = [:]
        if let wireFeatures = decoded.features {
            features.reserveCapacity(wireFeatures.count)
            for (key, value) in wireFeatures {
                features[key] = WebClaimFeatureAccess(
                    active: value.active,
                    unlimited: value.unlimited ?? false,
                    balance: value.balance,
                    endsAt: value.ends_at.flatMap(SyncTimestamp.parse)
                )
            }
        }

        let context = decoded.web_context.map(Self.parseWebContext)
        return WebClaimRedemptionResult(
            status: decoded.status,
            outcome: decoded.outcome,
            kind: decoded.kind,
            personId: decoded.person_id,
            verifiedEmail: decoded.verified_email,
            stripeCustomerId: decoded.stripe_customer_id,
            entitlements: decoded.entitlements ?? [:],
            features: features,
            customerProperties: decoded.customer_properties ?? [:],
            webContext: context,
            authoredExperienceId: decoded.authored_experience_id,
            returnRoute: decoded.return_route,
            returnParams: decoded.return_params,
            returnMode: decoded.return_mode,
            persistedState: decoded.persisted_state,
            sessionId: decoded.session_id,
            cancelled: decoded.cancelled ?? false
        )
    }

    package func prepareWebSession(
        request: WebSessionRequest,
        installId: UUID,
        distinctId: String
    ) async throws -> WebSession {
        let wireBody = PrepareWebSessionWireRequest(
            authored_experience_id: request.authoredExperienceId,
            experience_id: request.experienceId,
            experience_version_id: request.experienceVersionId,
            distinct_id: distinctId,
            install_id: installId.uuidString.lowercased(),
            target_route: request.targetRoute,
            target_params: request.targetParams,
            target_query: request.targetQuery,
            persisted_state: request.persistedState,
            product_id: request.productId,
            locale: request.locale,
            customer_email: request.customerEmail
        )
        let (data, response) = try await performPOST(path: "/v1/web/sessions/prepare", body: wireBody)
        try validateStatus(response, data: data)

        let decoded: PrepareWebSessionWireResponse
        do {
            decoded = try JSONDecoder().decode(PrepareWebSessionWireResponse.self, from: data)
        } catch {
            throw WebFunnelError(
                code: "decoding_error",
                message: "Failed to decode web session preparation response: \(error.localizedDescription)",
                statusCode: response.statusCode,
                isRetryable: false
            )
        }

        guard let sessionUrl = URL(string: decoded.session_url),
              WebClaimURLParser.isSafeWebDestination(sessionUrl),
              let expiresAt = SyncTimestamp.parse(decoded.expires_at),
              !decoded.session_id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw WebFunnelError(
                code: "decoding_error",
                message: "Web session preparation response contained an invalid URL or timestamp.",
                statusCode: response.statusCode,
                isRetryable: false
            )
        }

        return WebSession(
            sessionId: decoded.session_id,
            sessionUrl: sessionUrl,
            expiresAt: expiresAt,
            precreatedStripeSessionId: decoded.precreated_stripe_session_id
        )
    }

    package func getWebSessionStatus(
        sessionId: String,
        distinctId: String?
    ) async throws -> WebSessionStatus {
        guard WebClaimURLParser.isSafeSegment(sessionId) else {
            throw WebFunnelError(
                code: "invalid_request",
                message: "sessionId must be 1 to 128 ASCII letters, digits, hyphens, or underscores.",
                isRetryable: false
            )
        }

        var queryItems: [URLQueryItem] = []
        if let distinctId, !distinctId.isEmpty {
            queryItems.append(URLQueryItem(name: "distinct_id", value: distinctId))
        }

        let (data, response) = try await performGET(
            path: "/v1/web/sessions/\(sessionId)/status",
            queryItems: queryItems.isEmpty ? nil : queryItems
        )
        try validateStatus(response, data: data)

        let decoded: WebSessionStatusWireResponse
        do {
            decoded = try JSONDecoder().decode(WebSessionStatusWireResponse.self, from: data)
        } catch {
            throw WebFunnelError(
                code: "decoding_error",
                message: "Failed to decode web session status response: \(error.localizedDescription)",
                statusCode: response.statusCode,
                isRetryable: false
            )
        }

        guard let expiresAt = SyncTimestamp.parse(decoded.expires_at),
              !decoded.session_id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw WebFunnelError(
                code: "decoding_error",
                message: "Web session status response contained an invalid identifier or timestamp.",
                statusCode: response.statusCode,
                isRetryable: false
            )
        }

        return WebSessionStatus(
            sessionId: decoded.session_id,
            status: decoded.status,
            authoredExperienceId: decoded.authored_experience_id,
            targetRoute: decoded.target_route,
            returnRoute: decoded.return_route,
            returnParams: decoded.return_params,
            returnMode: decoded.return_mode,
            persistedState: decoded.persisted_state,
            claimToken: decoded.claim_token,
            completedAt: decoded.completed_at.flatMap(SyncTimestamp.parse),
            expiresAt: expiresAt
        )
    }

    // MARK: - HTTP Mechanics

    private func performGET(
        path: String,
        queryItems: [URLQueryItem]?
    ) async throws -> (Data, HTTPURLResponse) {
        guard let url = buildURL(path: path, queryItems: queryItems) else {
            throw WebFunnelError(
                code: "invalid_url",
                message: "Invalid web funnel API endpoint URL.",
                isRetryable: false
            )
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = requestTimeout
        try applyCommonHeaders(to: &request)
        return try await execute(request)
    }

    private func performPOST<Body: Encodable>(
        path: String,
        body: Body
    ) async throws -> (Data, HTTPURLResponse) {
        guard let url = buildURL(path: path, queryItems: nil) else {
            throw WebFunnelError(
                code: "invalid_url",
                message: "Invalid web funnel API endpoint URL.",
                isRetryable: false
            )
        }

        let bodyData: Data
        do {
            bodyData = try JSONEncoder().encode(body)
        } catch {
            throw WebFunnelError(
                code: "invalid_request",
                message: "Failed to encode web funnel request body.",
                isRetryable: false
            )
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = requestTimeout
        request.httpBody = bodyData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        try applyCommonHeaders(to: &request)
        return try await execute(request)
    }

    private func applyCommonHeaders(to request: inout URLRequest) throws {
        let directive = previewTransport?.currentDirective() ?? .none
        switch directive {
        case .none:
            break
        case .active(let sessionToken, _):
            request.setValue(sessionToken, forHTTPHeaderField: PreviewWireHeaders.previewSession)
        case .blockedEnded(let reason):
            throw WebFunnelError(
                code: "preview_session_ended",
                message: reason.displayMessage,
                statusCode: 410,
                isRetryable: false
            )
        }
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("Nuxie-iOS-SDK/\(SDKVersion.current)", forHTTPHeaderField: "User-Agent")
    }

    private func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError where error.code == .timedOut {
            throw WebFunnelError(
                code: "timeout",
                message: "Web funnel API request timed out.",
                isRetryable: true
            )
        } catch {
            throw WebFunnelError(
                code: "network_error",
                message: error.localizedDescription,
                isRetryable: true
            )
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw WebFunnelError(
                code: "invalid_response",
                message: "Invalid HTTP response from web funnel API.",
                isRetryable: true
            )
        }
        return (data, httpResponse)
    }

    private static let strictQueryValueAllowed: CharacterSet = {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return allowed
    }()

    private func buildURL(path: String, queryItems: [URLQueryItem]?) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true) else {
            return nil
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        components.path = basePath + normalizedPath
        if let queryItems, !queryItems.isEmpty {
            // Encode query keys and values strictly (including `+` as `%2B`) so servers using
            // form-urlencoded query decoding never turn literal plus signs into spaces.
            components.percentEncodedQuery = queryItems.map { item in
                let name = item.name.addingPercentEncoding(withAllowedCharacters: Self.strictQueryValueAllowed) ?? item.name
                if let value = item.value {
                    let encodedValue = value.addingPercentEncoding(withAllowedCharacters: Self.strictQueryValueAllowed) ?? value
                    return "\(name)=\(encodedValue)"
                }
                return name
            }.joined(separator: "&")
        } else {
            components.percentEncodedQuery = nil
        }
        return components.url
    }

    private func validateStatus(_ response: HTTPURLResponse, data: Data) throws {
        guard (200...299).contains(response.statusCode) else {
            throw mapHTTPError(response: response, data: data)
        }
    }

    private func mapHTTPError(response: HTTPURLResponse, data: Data) -> WebFunnelError {
        let status = response.statusCode
        let decoded = try? JSONDecoder().decode(WebFunnelErrorEnvelope.self, from: data)
        let code = decoded?.error?.code?.trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty ?? "http_\(status)"
        let message = decoded?.error?.message?.trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty ?? HTTPURLResponse.localizedString(forStatusCode: status)
        let retryAfter = Self.parseRetryAfter(response.value(forHTTPHeaderField: "Retry-After"))
        let manageURL: URL? = decoded?.error?.manage_url
            .flatMap { URL(string: $0) }
            .flatMap { WebClaimURLParser.isSafeWebDestination($0) ? $0 : nil }

        let isRetryable = status == 429
            || status >= 500
            || (status == 409 && code == "claim_redemption_in_progress")
            || (status == 403 && code == "claim_recipient_unverified")

        if status >= 500 {
            LogWarning("Web funnel API HTTP \(status, privacy: .publicValue) error (\(code, privacy: .publicValue))")
        } else {
            LogDebug("Web funnel API HTTP \(status, privacy: .publicValue) response (\(code, privacy: .publicValue))")
        }

        return WebFunnelError(
            code: code,
            message: message,
            statusCode: status,
            manageURL: manageURL,
            retryAfter: retryAfter,
            isRetryable: isRetryable
        )
    }

    private static func parseWebContext(_ raw: [String: AnyCodable]) -> WebClaimContext {
        let plain = raw.mapValues(\.value)
        let experienceId = (plain["experience_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let productId = (plain["product_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let returnScreen = (plain["return_screen"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

        let quizAnswers: [String: AppActionValue]
        if let rawAnswers = plain["quiz_answers"] as? [String: Any] {
            quizAnswers = AppActionValue.resolvedRecord(rawAnswers)
        } else {
            quizAnswers = [:]
        }

        var attribution: [String: String] = [:]
        if let rawAttribution = plain["attribution"] as? [String: Any] {
            for (key, value) in rawAttribution {
                if let str = value as? String {
                    attribution[key] = str
                } else if let resolved = AppActionValue.resolved(value) {
                    switch resolved {
                    case .string(let s): attribution[key] = s
                    case .int(let i): attribution[key] = String(i)
                    case .double(let d): attribution[key] = String(d)
                    case .bool(let b): attribution[key] = String(b)
                    }
                }
            }
        }

        let values = AppActionValue.resolvedRecord(plain)
        return WebClaimContext(
            experienceId: experienceId,
            productId: productId,
            returnScreen: returnScreen,
            quizAnswers: quizAnswers,
            attribution: attribution,
            values: values
        )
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

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
