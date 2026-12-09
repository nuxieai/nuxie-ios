import Foundation

// MARK: - Device API Errors

package enum DeviceApiError: LocalizedError, Equatable, Sendable {
    case invalidURL
    case invalidResponse
    case timeout
    case badRequest(message: String)
    case unauthorized(message: String)
    case notFound(message: String)
    /// `POST /v1/sync` returned `409 Conflict` with `{ "taken": <last_taken> }`.
    case syncGap(taken: Int64, message: String)
    /// `POST /v1/purchase`, `/v1/spend`, `/v1/call`, or `GET /v1/wait` returned `409` requiring an initial sync first.
    case syncFirstRequired(message: String)
    /// Non-gap, non-sync-first `409 Conflict` (e.g. purchase owned by another person on `sync`, duplicate spend operation mismatch).
    case conflict(message: String, region: Int? = nil, home: URL? = nil)
    /// `410 Gone` — the person this install spoke for was deleted; install is permanently tombstoned.
    case gone(message: String)
    /// `413 Payload Too Large`.
    case payloadTooLarge(message: String)
    /// `421 Misdirected Request` — person moved to another region; retry against `home`.
    case moved(region: Int, home: URL, message: String)
    /// `429 Too Many Requests`.
    case rateLimited(retryAfter: TimeInterval?, message: String)
    /// `503 Service Unavailable`.
    case serviceUnavailable(retryAfter: TimeInterval?, message: String)
    /// Any other non-2xx HTTP status.
    case httpError(statusCode: Int, message: String, retryAfter: TimeInterval?)
    case decodingError(String)
    case transportError(String)

    package var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid device API URL"
        case .invalidResponse:
            return "Invalid HTTP response from device API"
        case .timeout:
            return "Device API request timed out"
        case .badRequest(let message):
            return "Bad request (400): \(message)"
        case .unauthorized(let message):
            return "Unauthorized (401): \(message)"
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
        case .payloadTooLarge(let message):
            return "Payload too large (413): \(message)"
        case .moved(let region, let home, let message):
            return "Moved to region \(region) at \(home.absoluteString) (421): \(message)"
        case .rateLimited(_, let message):
            return "Rate limited (429): \(message)"
        case .serviceUnavailable(_, let message):
            return "Service unavailable (503): \(message)"
        case .httpError(let statusCode, let message, _):
            return "HTTP \(statusCode): \(message)"
        case .decodingError(let description):
            return "Failed to decode device API response: \(description)"
        case .transportError(let description):
            return "Transport error: \(description)"
        }
    }

    package var retryAfter: TimeInterval? {
        switch self {
        case .rateLimited(let retryAfter, _),
             .serviceUnavailable(let retryAfter, _),
             .httpError(_, _, let retryAfter):
            return retryAfter
        default:
            return nil
        }
    }
}

// MARK: - Protocol

package protocol DeviceApiProtocol: Sendable {
    var apiKey: String { get }
    var baseURL: URL { get }

    func sync(_ request: DeviceSyncRequest, baseURL: URL?) async throws -> DeviceSyncResponse
    func purchase(_ request: DevicePurchaseRequest, baseURL: URL?) async throws -> DevicePurchaseResponse
    func spend(_ request: DeviceSpendRequest, baseURL: URL?) async throws -> DeviceSpendResponse
    func call(_ request: DeviceCallRequest, baseURL: URL?) async throws -> DeviceCallResponse
    func wait(install: UUID, revision: Int64, baseURL: URL?) async throws -> DeviceWaitResponse
    func sendEvents(_ request: DeviceEventsBatchRequest) async throws -> DeviceEventsBatchResponse
    func fetchPublished(ifNoneMatch: String?) async throws -> DevicePublishedFetchResult
}

package extension DeviceApiProtocol {
    func sync(_ request: DeviceSyncRequest) async throws -> DeviceSyncResponse {
        try await sync(request, baseURL: nil)
    }

    func purchase(_ request: DevicePurchaseRequest) async throws -> DevicePurchaseResponse {
        try await purchase(request, baseURL: nil)
    }

    func spend(_ request: DeviceSpendRequest) async throws -> DeviceSpendResponse {
        try await spend(request, baseURL: nil)
    }

    func call(_ request: DeviceCallRequest) async throws -> DeviceCallResponse {
        try await call(request, baseURL: nil)
    }

    func wait(install: UUID, revision: Int64) async throws -> DeviceWaitResponse {
        try await wait(install: install, revision: revision, baseURL: nil)
    }
}

// MARK: - Wire Error Payload

private struct DeviceWireErrorBody: Decodable {
    let error: String?
    let message: String?
    let taken: Int64?
    let region: Int?
    let home: String?

    var bestMessage: String {
        error ?? message ?? "Unknown error"
    }
}

private struct DeviceCallWireResponse: Decodable {
    let now: Date
    let asked: String
}

// MARK: - DeviceApi Actor

/// Low-level HTTP transport for `apps/nuxie-device` and `apps/nuxie-device-edge`.
///
/// Auth strategy:
/// - Sends `Authorization: Bearer <apiKey>` header on every request.
/// - Sends `"key": "<apiKey>"` in JSON POST bodies (`/v1/sync`, `/v1/purchase`, `/v1/spend`, `/v1/call`, `/v1/events`)
///   and `key=<apiKey>` query parameter on `GET /v1/wait` so direct `apps/nuxie-device` works without Edge.
///
/// Compression strategy:
/// - Gzips ONLY `POST /v1/events` (`Content-Encoding: gzip`), where Edge explicitly decompresses.
/// - Sends plain JSON on `/v1/sync`, `/v1/purchase`, `/v1/spend`, and `/v1/call` because direct
///   `apps/nuxie-device` expects raw JSON bytes.
package actor DeviceApi: DeviceApiProtocol {
    package nonisolated let apiKey: String
    package nonisolated let baseURL: URL

    private let session: URLSession
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let requestTimeout: TimeInterval
    private let waitTimeout: TimeInterval

    package init(
        apiKey: String,
        baseURL: URL = DeviceEndpoints.production,
        urlSession: URLSession? = nil,
        requestTimeout: TimeInterval = 15,
        waitTimeout: TimeInterval = 35
    ) {
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.requestTimeout = requestTimeout
        self.waitTimeout = waitTimeout

        if let urlSession {
            self.session = urlSession
        } else {
            let configuration = URLSessionConfiguration.default
            configuration.timeoutIntervalForRequest = max(requestTimeout, waitTimeout) + 5
            configuration.timeoutIntervalForResource = max(requestTimeout, waitTimeout) + 30
            self.session = URLSession(configuration: configuration)
        }

        self.encoder = DeviceJSONCodec.makeEncoder()
        self.decoder = DeviceJSONCodec.makeDecoder()
    }

    // MARK: - Stateful Device Routes

    package func sync(_ request: DeviceSyncRequest, baseURL override: URL? = nil) async throws -> DeviceSyncResponse {
        let (data, response) = try await performPOST(
            path: "/v1/sync",
            body: request,
            baseURL: override ?? baseURL,
            compressGzip: false,
            timeout: requestTimeout
        )
        try validateStatus(response, data: data, route: .sync)
        return try decode(DeviceSyncResponse.self, from: data)
    }

    package func purchase(_ request: DevicePurchaseRequest, baseURL override: URL? = nil) async throws -> DevicePurchaseResponse {
        let (data, response) = try await performPOST(
            path: "/v1/purchase",
            body: request,
            baseURL: override ?? baseURL,
            compressGzip: false,
            timeout: requestTimeout
        )
        try validateStatus(response, data: data, route: .purchase)
        return try decode(DevicePurchaseResponse.self, from: data)
    }

    package func spend(_ request: DeviceSpendRequest, baseURL override: URL? = nil) async throws -> DeviceSpendResponse {
        let (data, response) = try await performPOST(
            path: "/v1/spend",
            body: request,
            baseURL: override ?? baseURL,
            compressGzip: false,
            timeout: requestTimeout
        )
        try validateStatus(response, data: data, route: .spend)
        return try decode(DeviceSpendResponse.self, from: data)
    }

    package func call(_ request: DeviceCallRequest, baseURL override: URL? = nil) async throws -> DeviceCallResponse {
        let (data, response) = try await performPOST(
            path: "/v1/call",
            body: request,
            baseURL: override ?? baseURL,
            compressGzip: false,
            timeout: requestTimeout
        )
        guard response.statusCode == 200 || response.statusCode == 202 else {
            throw mapHTTPError(response: response, data: data, route: .call)
        }
        let wire = try decode(DeviceCallWireResponse.self, from: data)
        let retryAfter = EventDeliveryPolicy.parseRetryAfter(response.value(forHTTPHeaderField: "Retry-After"))
        return DeviceCallResponse(
            now: wire.now,
            asked: wire.asked,
            statusCode: response.statusCode,
            retryAfter: retryAfter
        )
    }

    package func wait(install: UUID, revision: Int64, baseURL override: URL? = nil) async throws -> DeviceWaitResponse {
        let targetBase = override ?? baseURL
        guard let url = buildURL(
            base: targetBase,
            path: "/v1/wait",
            queryItems: [
                URLQueryItem(name: "key", value: apiKey),
                URLQueryItem(name: "install", value: install.uuidString.lowercased()),
                URLQueryItem(name: "revision", value: String(revision)),
            ]
        ) else {
            throw DeviceApiError.invalidURL
        }

        var request = makeBaseRequest(url: url, method: "GET", timeout: waitTimeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await send(request)
        try validateStatus(response, data: data, route: .wait)
        return try decode(DeviceWaitResponse.self, from: data)
    }

    // MARK: - Edge Routes

    package func sendEvents(_ request: DeviceEventsBatchRequest) async throws -> DeviceEventsBatchResponse {
        let (data, response) = try await performPOST(
            path: "/v1/events",
            body: request,
            baseURL: baseURL,
            compressGzip: true,
            timeout: requestTimeout
        )
        try validateStatus(response, data: data, route: .events)
        return try decode(DeviceEventsBatchResponse.self, from: data)
    }

    package func fetchPublished(ifNoneMatch: String? = nil) async throws -> DevicePublishedFetchResult {
        guard let url = buildURL(base: baseURL, path: "/v1/published", queryItems: nil) else {
            throw DeviceApiError.invalidURL
        }
        var request = makeBaseRequest(url: url, method: "GET", timeout: requestTimeout)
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
        let published = try decode(DevicePublished.self, from: data)
        return .modified(published, etag: etag)
    }

    // MARK: - Request Mechanics

    private enum RouteKind {
        case sync
        case purchase
        case spend
        case call
        case wait
        case events
        case published
    }

    private func performPOST<Body: Encodable>(
        path: String,
        body: Body,
        baseURL: URL,
        compressGzip: Bool,
        timeout: TimeInterval
    ) async throws -> (Data, HTTPURLResponse) {
        guard let url = buildURL(base: baseURL, path: path, queryItems: nil) else {
            throw DeviceApiError.invalidURL
        }
        var request = makeBaseRequest(url: url, method: "POST", timeout: timeout)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let jsonData: Data
        do {
            jsonData = try encoder.encode(body)
        } catch {
            throw DeviceApiError.transportError("Failed to encode request body: \(error.localizedDescription)")
        }

        if compressGzip {
            do {
                request.httpBody = try jsonData.gzipped()
                request.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
            } catch {
                throw DeviceApiError.transportError("Failed to gzip request body: \(error.localizedDescription)")
            }
        } else {
            request.httpBody = jsonData
        }

        return try await send(request)
    }

    private func makeBaseRequest(url: URL, method: String, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("Nuxie-iOS-SDK/\(SDKVersion.current)", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func buildURL(base: URL, path: String, queryItems: [URLQueryItem]?) -> URL? {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: true) else {
            return nil
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        components.path = basePath + normalizedPath
        if let queryItems {
            components.queryItems = queryItems
        }
        return components.url
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError where error.code == .timedOut {
            throw DeviceApiError.timeout
        } catch {
            throw DeviceApiError.transportError(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw DeviceApiError.invalidResponse
        }
        return (data, httpResponse)
    }

    private func validateStatus(_ response: HTTPURLResponse, data: Data, route: RouteKind) throws {
        guard (200...299).contains(response.statusCode) else {
            throw mapHTTPError(response: response, data: data, route: route)
        }
    }

    private func mapHTTPError(response: HTTPURLResponse, data: Data, route: RouteKind) -> DeviceApiError {
        let status = response.statusCode
        let wire = try? decoder.decode(DeviceWireErrorBody.self, from: data)
        let message = wire?.bestMessage ?? HTTPURLResponse.localizedString(forStatusCode: status)
        let retryAfter = EventDeliveryPolicy.parseRetryAfter(response.value(forHTTPHeaderField: "Retry-After"))

        if status >= 500 || status == 410 || status == 421 {
            LogWarning("Device API HTTP \(status, privacy: .publicValue) error: \(message)")
        } else {
            LogDebug("Device API HTTP \(status, privacy: .publicValue) response: \(message)")
        }

        switch status {
        case 400:
            return .badRequest(message: message)
        case 401:
            return .unauthorized(message: message)
        case 404:
            return .notFound(message: message)
        case 409:
            if route == .sync, let taken = wire?.taken {
                return .syncGap(taken: taken, message: message)
            }
            if message.localizedCaseInsensitiveContains("sync first") {
                return .syncFirstRequired(message: message)
            }
            let homeURL = wire?.home.flatMap(DeviceEndpoints.validatedOrigin)
            return .conflict(message: message, region: wire?.region, home: homeURL)
        case 410:
            return .gone(message: message)
        case 413:
            return .payloadTooLarge(message: message)
        case 421:
            if let rawHome = wire?.home, let homeURL = DeviceEndpoints.validatedOrigin(rawHome) {
                return .moved(region: wire?.region ?? 0, home: homeURL, message: message)
            }
            return .httpError(statusCode: status, message: message, retryAfter: retryAfter)
        case 429:
            return .rateLimited(retryAfter: retryAfter, message: message)
        case 503:
            return .serviceUnavailable(retryAfter: retryAfter, message: message)
        default:
            return .httpError(statusCode: status, message: message, retryAfter: retryAfter)
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw DeviceApiError.decodingError(error.localizedDescription)
        }
    }
}
