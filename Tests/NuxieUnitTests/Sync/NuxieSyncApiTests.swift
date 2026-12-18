import Foundation
import XCTest
@_spi(Testing) @testable import Nuxie

final class NuxieSyncApiTests: XCTestCase {
    private var api: NuxieSyncApi!
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SyncApiMockURLProtocol.self]
        session = URLSession(configuration: config)
        api = NuxieSyncApi(
            apiKey: "pk_test_123",
            baseURL: SyncEndpoints.staging,
            urlSession: session
        )
    }

    override func tearDown() {
        SyncApiMockURLProtocol.setHandler(nil)
        session.invalidateAndCancel()
        super.tearDown()
    }

    func testSyncSendsPlainJSONWithBearerAndBodyKeyAndMapsErrors() async throws {
        let installId = UUID()
        let req = SyncRequest(key: "pk_test_123", install: installId, personId: "anon_1", open: true)

        // 200 OK
        SyncApiMockURLProtocol.setHandler { request in
            XCTAssertEqual(request.url?.path, "/v1/sync")
            if #available(iOS 15.0, macOS 12.0, *) {
                XCTAssertTrue(request.assumesHTTP3Capable, "HTTPS sync requests must opt into HTTP/3")
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer pk_test_123")
            XCTAssertNil(request.value(forHTTPHeaderField: "Content-Encoding"), "POST /v1/sync must send plain JSON")
            let body = Self.readBody(request)
            let decoded = try JSONSerialization.jsonObject(with: body) as? [String: Any]
            XCTAssertEqual(decoded?["key"] as? String, "pk_test_123")
            XCTAssertEqual(decoded?["install"] as? String, installId.uuidString.lowercased())

            let payload = """
            {"taken":0,"now":"2025-01-01T00:00:00Z","id":"anon_1","heard":null,"revision":1,"records":[],"answers":{}}
            """
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(payload.utf8))
        }
        let ok = try await api.sync(req)
        XCTAssertEqual(ok.revision, 1)

        // Gated outbound gzip compression for POST /v1/sync (`compressSyncRequests: true`)
        let gzipApi = NuxieSyncApi(
            apiKey: "pk_test_123",
            baseURL: SyncEndpoints.staging,
            urlSession: session,
            compressSyncRequests: true
        )
        SyncApiMockURLProtocol.setHandler { request in
            XCTAssertEqual(request.url?.path, "/v1/sync")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Encoding"), "gzip")
            let rawBody = Self.readBody(request)
            XCTAssertTrue(rawBody.isGzipped, "Expected gzip-compressed POST /v1/sync body when enabled")
            let inflated = try rawBody.gunzipped()
            let decoded = try JSONSerialization.jsonObject(with: inflated) as? [String: Any]
            XCTAssertEqual(decoded?["key"] as? String, "pk_test_123")
            XCTAssertEqual(decoded?["install"] as? String, installId.uuidString.lowercased())
            let payload = """
            {"taken":0,"now":"2025-01-01T00:00:00Z","id":"anon_1","heard":null,"revision":2,"records":[],"answers":{}}
            """
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(payload.utf8))
        }
        let okGzip = try await gzipApi.sync(req)
        XCTAssertEqual(okGzip.revision, 2)

        // 409 syncGap
        SyncApiMockURLProtocol.setHandler { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"error":"gap","taken":4}"#.utf8))
        }
        do {
            _ = try await api.sync(req)
            XCTFail("Expected syncGap")
        } catch let error as NuxieSyncApiError {
            XCTAssertEqual(error, .syncGap(taken: 4, message: "gap"))
        }

        // 421 moved
        SyncApiMockURLProtocol.setHandler { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 421, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"error":"moved","region":2,"home":"https://eu.sdk.nuxie.dev"}"#.utf8))
        }
        do {
            _ = try await api.sync(req)
            XCTFail("Expected moved")
        } catch let error as NuxieSyncApiError {
            XCTAssertEqual(error, .moved(region: 2, home: URL(string: "https://eu.sdk.nuxie.dev")!, message: "moved"))
        }

        // 410 gone
        SyncApiMockURLProtocol.setHandler { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 410, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"error":"deleted"}"#.utf8))
        }
        do {
            _ = try await api.sync(req)
            XCTFail("Expected gone")
        } catch let error as NuxieSyncApiError {
            XCTAssertEqual(error, .gone(message: "deleted"))
        }
    }

    func testEventsUsesGzipAndMaps404AndPublishedHandlesETag() async throws {
        let installId = UUID()
        let event = SyncEdgeEvent(id: "ev_1", event: "clicked", distinctId: "u1", at: Date())
        let batch = SyncEventsBatchRequest(key: "pk_test_123", install: installId, events: [event])

        SyncApiMockURLProtocol.setHandler { request in
            XCTAssertEqual(request.url?.path, "/v1/events")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Encoding"), "gzip")
            let body = Self.readBody(request)
            XCTAssertGreaterThanOrEqual(body.count, 2)
            XCTAssertEqual(body[0], 0x1f)
            XCTAssertEqual(body[1], 0x8b)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"accepted":1,"now":"2025-01-01T00:00:00Z"}"#.utf8))
        }
        let accepted = try await api.sendEvents(batch)
        XCTAssertEqual(accepted.accepted, 1)

        // GET /v1/published 304 Not Modified with If-None-Match
        SyncApiMockURLProtocol.setHandler { request in
            XCTAssertEqual(request.url?.path, "/v1/published")
            XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), "\"tag_1\"")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 304,
                httpVersion: nil,
                headerFields: ["ETag": "\"tag_1\""]
            )!
            return (response, Data())
        }
        let pubResult = try await api.fetchPublished(ifNoneMatch: "tag_1")
        XCTAssertEqual(pubResult, .notModified(etag: "\"tag_1\""))

        // GET /v1/wait query parameters
        SyncApiMockURLProtocol.setHandler { request in
            let components = try XCTUnwrap(URLComponents(url: request.url!, resolvingAgainstBaseURL: false))
            XCTAssertEqual(components.path, "/v1/wait")
            let params = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            XCTAssertEqual(params["key"], "pk_test_123")
            XCTAssertEqual(params["install"], installId.uuidString.lowercased())
            XCTAssertEqual(params["revision"], "5")
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"changed":true}"#.utf8))
        }
        let waitRes = try await api.wait(install: installId, revision: 5)
        XCTAssertTrue(waitRes.changed)
    }

    func testCall202AndRetryAfterAndSyncFirstRequired() async throws {
        let req = SyncCallRequest(
            key: "pk_test_123",
            install: UUID(),
            experience: "exp_1",
            call: SyncCallId(record: 1, generation: 1, counter: 1),
            send: "submit"
        )
        SyncApiMockURLProtocol.setHandler { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 202,
                httpVersion: nil,
                headerFields: ["Retry-After": "3"]
            )!
            return (response, Data(#"{"now":"2025-01-01T00:00:00Z","asked":"aabb"}"#.utf8))
        }
        let callRes = try await api.call(req)
        XCTAssertTrue(callRes.isRunning)
        XCTAssertEqual(callRes.statusCode, 202)
        XCTAssertEqual(callRes.retryAfter, 3)
        XCTAssertEqual(callRes.askedData, Data([0xaa, 0xbb]))

        SyncApiMockURLProtocol.setHandler { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"error":"please sync first"}"#.utf8))
        }
        do {
            _ = try await api.call(req)
            XCTFail("Expected syncFirstRequired")
        } catch let error as NuxieSyncApiError {
            XCTAssertEqual(error, .syncFirstRequired(message: "please sync first"))
        }
    }

    func testAssumesHTTP3CapableDisabledForPlainHTTP() async throws {
        let httpApi = NuxieSyncApi(
            apiKey: "pk_test_123",
            baseURL: URL(string: "http://127.0.0.1:8080")!,
            urlSession: session
        )
        let req = SyncRequest(key: "pk_test_123", install: UUID(), personId: "anon_1", open: true)
        SyncApiMockURLProtocol.setHandler { request in
            if #available(iOS 15.0, macOS 12.0, *) {
                XCTAssertFalse(request.assumesHTTP3Capable, "Plain HTTP requests must not set assumesHTTP3Capable")
            }
            let payload = """
            {"taken":0,"now":"2025-01-01T00:00:00Z","id":"anon_1","heard":null,"revision":1,"records":[],"answers":{}}
            """
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(payload.utf8))
        }
        let ok = try await httpApi.sync(req)
        XCTAssertEqual(ok.revision, 1)
    }

    private static func readBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count > 0 { data.append(buffer, count: count) } else { break }
        }
        return data
    }
}

private final class SyncApiMockURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handler: Handler?

    static func setHandler(_ newHandler: Handler?) {
        lock.withLock { handler = newHandler }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let current = Self.lock.withLock { Self.handler }
        guard let current else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try current(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
