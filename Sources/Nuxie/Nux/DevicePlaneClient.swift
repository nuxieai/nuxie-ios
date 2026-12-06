import Foundation

/// HTTP client speaking the Nuxie device-plane protocol (`apps/nuxie-device-edge`
/// and `apps/nuxie-device`):
/// - `POST /v1/events` (optional gzipped batch to Cloudflare Edge -> Tinybird)
/// - `GET /v1/published` (R2 + Cache API ETag conditional fetch)
/// - `POST /v1/sync` (stateful device sync)
/// - `GET /v1/wait` (25s long-poll for revision changes)
/// - `POST /v1/purchase` (App Store JWS transaction verification)
/// - `POST /v1/spend` (idempotent metered Feature spend)
/// - `POST /v1/call` (server-side Nux Experience call)
///
/// Tracks `421` region redirects (`home`) automatically so subsequent requests
/// route directly to the person's active region.
package actor DevicePlaneClient {
    package let apiKey: String
    package let installId: UUID
    private var activeBaseURL: URL
    private let session: URLSession
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    package init(
        apiKey: String,
        baseURL: URL,
        installId: UUID,
        urlSession: URLSession? = nil
    ) {
        self.apiKey = apiKey
        self.activeBaseURL = baseURL
        self.installId = installId
        if let urlSession {
            self.session = urlSession
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 35
            config.timeoutIntervalForResource = 60
            self.session = URLSession(configuration: config)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder
        self.decoder = JSONDecoder()
    }

    package func currentBaseURL() -> URL {
        activeBaseURL
    }

    // MARK: - Edge POST /v1/events

    package func sendEvents(
        _ events: [DevicePlaneEventPayload],
        compress: Bool = true
    ) async throws -> DevicePlaneEventsResponse {
        guard !events.isEmpty else {
            return DevicePlaneEventsResponse(status: "ok", accepted: 0)
        }
        let payload = DevicePlaneEventBatchBody(apiKey: apiKey, batch: events)
        let rawBody = try encoder.encode(payload)
        var request = makeRequest(path: "/v1/events", method: "POST")
        if compress {
            let gzipped = try rawBody.gzipped()
            request.httpBody = gzipped
            request.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
        } else {
            request.httpBody = rawBody
        }
        let (data, http) = try await execute(request)
        try throwIfError(status: http.statusCode, data: data, headers: http.allHeaderFields)
        return try decode(DevicePlaneEventsResponse.self, from: data)
    }

    // MARK: - Edge GET /v1/published

    package func fetchPublished(ifNoneMatch: String? = nil) async throws -> DevicePublishedFetchResult {
        var request = makeRequest(path: "/v1/published", method: "GET")
        if let tag = ifNoneMatch, !tag.isEmpty {
            let formatted = tag.hasPrefix("\"") ? tag : "\"\(tag)\""
            request.setValue(formatted, forHTTPHeaderField: "If-None-Match")
        }
        let (data, http) = try await execute(request)
        if http.statusCode == 304 {
            return .notModified
        }
        try throwIfError(status: http.statusCode, data: data, headers: http.allHeaderFields)
        return .updated(try decode(DevicePublishedList.self, from: data))
    }

    // MARK: - Device POST /v1/sync

    package func sync(_ body: DeviceSyncRequest) async throws -> DeviceSyncResponse {
        var request = makeRequest(path: "/v1/sync", method: "POST")
        request.httpBody = try encoder.encode(body)
        let (data, http) = try await execute(request)
        try throwIfError(status: http.statusCode, data: data, headers: http.allHeaderFields)
        let response = try decode(DeviceSyncResponse.self, from: data)
        if let home = response.home, let homeURL = URL(string: home) {
            activeBaseURL = homeURL
        }
        return response
    }

    // MARK: - Device GET /v1/wait

    package func wait(revision: Int64) async throws -> DeviceWaitResponse {
        var components = URLComponents(
            url: activeBaseURL.appendingPathComponent("v1/wait"),
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = [
            URLQueryItem(name: "key", value: apiKey),
            URLQueryItem(name: "install", value: installId.uuidString.lowercased()),
            URLQueryItem(name: "revision", value: String(revision)),
        ]
        guard let url = components?.url else {
            throw DevicePlaneError.badRequest("Could not build /v1/wait URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        applyCommonHeaders(&request)
        let (data, http) = try await execute(request)
        try throwIfError(status: http.statusCode, data: data, headers: http.allHeaderFields)
        return try decode(DeviceWaitResponse.self, from: data)
    }

    // MARK: - Device POST /v1/purchase

    package func purchase(_ body: DeviceApplePurchaseRequest) async throws -> DevicePurchaseResponse {
        var request = makeRequest(path: "/v1/purchase", method: "POST")
        request.httpBody = try encoder.encode(body)
        let (data, http) = try await execute(request)
        try throwIfError(status: http.statusCode, data: data, headers: http.allHeaderFields)
        return try decode(DevicePurchaseResponse.self, from: data)
    }

    // MARK: - Device POST /v1/spend

    package func spend(_ body: DeviceSpendRequest) async throws -> DeviceSpendResponse {
        var request = makeRequest(path: "/v1/spend", method: "POST")
        request.httpBody = try encoder.encode(body)
        let (data, http) = try await execute(request)
        try throwIfError(status: http.statusCode, data: data, headers: http.allHeaderFields)
        return try decode(DeviceSpendResponse.self, from: data)
    }

    // MARK: - Device POST /v1/call

    package func call(_ body: DeviceCallRequest) async throws -> DeviceCallResponse {
        var request = makeRequest(path: "/v1/call", method: "POST")
        request.httpBody = try encoder.encode(body)
        let (data, http) = try await execute(request)
        guard http.statusCode == 200 || http.statusCode == 202 else {
            try throwIfError(status: http.statusCode, data: data, headers: http.allHeaderFields)
            throw DevicePlaneError.invalidResponse("Unexpected status \(http.statusCode)")
        }
        struct RawCallResponse: Decodable {
            let now: String
            let asked: String
        }
        let decoded = try decode(RawCallResponse.self, from: data)
        return DeviceCallResponse(
            now: decoded.now,
            askedHex: decoded.asked,
            pending: http.statusCode == 202
        )
    }

    // MARK: - Helpers

    private func makeRequest(path: String, method: String) -> URLRequest {
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let url = activeBaseURL.appendingPathComponent(trimmed)
        var request = URLRequest(url: url)
        request.httpMethod = method
        applyCommonHeaders(&request)
        return request
    }

    private func applyCommonHeaders(_ request: inout URLRequest) {
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
        request.setValue(apiKey, forHTTPHeaderField: "X-Nuxie-Key")
        request.setValue("Nuxie-iOS-SDK/\(SDKVersion.current)", forHTTPHeaderField: "User-Agent")
    }

    private func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw DevicePlaneError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw DevicePlaneError.invalidResponse("Non-HTTP response")
        }
        return (data, http)
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw DevicePlaneError.invalidResponse("Failed to decode \(T.self): \(error)")
        }
    }

    private func throwIfError(status: Int, data: Data, headers: [AnyHashable: Any]) throws {
        guard !(200...299).contains(status) else { return }

        struct ErrorEnvelope: Decodable {
            let error: String?
            let message: String?
            let taken: Int64?
            let region: String?
            let home: String?
        }

        let envelope = try? decoder.decode(ErrorEnvelope.self, from: data)
        let message = envelope?.error ?? envelope?.message ?? "HTTP \(status)"

        switch status {
        case 400, 413:
            throw DevicePlaneError.badRequest(message)
        case 401, 403:
            throw DevicePlaneError.unauthorized(message)
        case 409:
            throw DevicePlaneError.conflict(message, taken: envelope?.taken)
        case 410:
            throw DevicePlaneError.gone(message)
        case 421:
            if let region = envelope?.region, let homeText = envelope?.home, let homeURL = URL(string: homeText) {
                activeBaseURL = homeURL
                throw DevicePlaneError.moved(region: region, home: homeURL)
            }
            throw DevicePlaneError.unavailable(status: status, message: message)
        case 429:
            let retryAfter = Self.parseRetryAfter(headers)
            throw DevicePlaneError.rateLimited(retryAfter: retryAfter)
        default:
            throw DevicePlaneError.unavailable(status: status, message: message)
        }
    }

    private static func parseRetryAfter(_ headers: [AnyHashable: Any]) -> TimeInterval? {
        for (key, value) in headers {
            if let name = key as? String, name.caseInsensitiveCompare("Retry-After") == .orderedSame {
                if let text = value as? String, let seconds = TimeInterval(text.trimmingCharacters(in: .whitespaces)) {
                    return seconds
                }
            }
        }
        return nil
    }
}
