import Foundation
import XCTest
@_spi(Testing) @testable import Nuxie

// MARK: - Test URLProtocol Harness

private final class DeviceMockURLProtocol: URLProtocol, @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let url: URL
        let headers: [String: String]
        let body: Data?
    }

    typealias Handler = @Sendable (RecordedRequest) throws -> (status: Int, headers: [String: String], body: Data)

    private static let lock = NSLock()
    private nonisolated(unsafe) static var handler: Handler?
    private nonisolated(unsafe) static var recorded: [RecordedRequest] = []

    static func reset(handler: @escaping Handler) {
        lock.withLock {
            self.handler = handler
            self.recorded = []
        }
    }

    static func clear() {
        lock.withLock {
            self.handler = nil
            self.recorded = []
        }
    }

    static func requests() -> [RecordedRequest] {
        lock.withLock { recorded }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let body = Self.readBody(from: request)
        let req = RecordedRequest(
            method: request.httpMethod ?? "GET",
            url: url,
            headers: request.allHTTPHeaderFields ?? [:],
            body: body
        )
        let handler: Handler? = Self.lock.withLock {
            Self.recorded.append(req)
            return Self.handler
        }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let (status, headers, data) = try handler(req)
            let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count > 0 {
                data.append(buffer, count: count)
            } else {
                break
            }
        }
        return data
    }
}

final class DeviceApiTests: XCTestCase {
    private var session: URLSession!
    private var api: DeviceApi!

    override func setUp() {
        super.setUp()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DeviceMockURLProtocol.self]
        session = URLSession(configuration: config)
        api = DeviceApi(
            apiKey: "pk_test_secret",
            baseURL: URL(string: "https://sdk.nuxie.dev")!,
            urlSession: session
        )
    }

    override func tearDown() {
        DeviceMockURLProtocol.clear()
        session.invalidateAndCancel()
        super.tearDown()
    }

    func testSyncSendsPlainJsonWithBearerAndBodyKeyAndSupportsBaseUrlOverride() async throws {
        let install = UUID(uuidString: "0190a1b2-0000-7000-8000-000000000001")!
        DeviceMockURLProtocol.reset { _ in
            let body = """
            {"taken":1,"now":"2026-12-01T12:00:00Z","id":"anon_1","heard":null,"revision":3,"records":[],"answers":{}}
            """
            return (200, ["Content-Type": "application/json"], Data(body.utf8))
        }

        let homeOverride = URL(string: "https://eu.sdk.nuxie.dev")!
        let req = DeviceSyncRequest(
            key: "pk_test_secret",
            install: install,
            personId: "anon_1",
            items: [DeviceSyncItem(n: 1, payload: .identify(id: "user_1"))],
            open: true
        )
        let resp = try await api.sync(req, baseURL: homeOverride)
        XCTAssertEqual(resp.taken, 1)
        XCTAssertEqual(resp.revision, 3)

        let recorded = DeviceMockURLProtocol.requests()
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded[0].method, "POST")
        XCTAssertEqual(recorded[0].url.absoluteString, "https://eu.sdk.nuxie.dev/v1/sync")
        XCTAssertEqual(recorded[0].headers["Authorization"], "Bearer pk_test_secret")
        XCTAssertNil(recorded[0].headers["Content-Encoding"])
        let bodyData = try XCTUnwrap(recorded[0].body)
        XCTAssertFalse(bodyData.isGzipped)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        XCTAssertEqual(json["key"] as? String, "pk_test_secret")
    }

    func testEventsSendsGzippedJsonWithBearerHeader() async throws {
        let install = UUID(uuidString: "0190a1b2-0000-7000-8000-000000000002")!
        DeviceMockURLProtocol.reset { _ in
            let body = #"{"accepted":1,"now":"2026-12-01T12:00:00.000000Z"}"#
            return (202, ["Content-Type": "application/json"], Data(body.utf8))
        }

        let batch = DeviceEventsBatchRequest(
            key: "pk_test_secret",
            install: install,
            events: [
                DeviceEdgeEvent(
                    id: "evt_1",
                    event: "button_tapped",
                    distinctId: "user_1",
                    at: try XCTUnwrap(DeviceTimestamp.parse("2026-12-01T12:00:00Z")),
                    properties: ["button": AnyCodable("cta")]
                )
            ]
        )
        let resp = try await api.sendEvents(batch)
        XCTAssertEqual(resp.accepted, 1)

        let recorded = DeviceMockURLProtocol.requests()
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded[0].url.absoluteString, "https://sdk.nuxie.dev/v1/events")
        XCTAssertEqual(recorded[0].headers["Authorization"], "Bearer pk_test_secret")
        XCTAssertEqual(recorded[0].headers["Content-Encoding"], "gzip")

        let compressed = try XCTUnwrap(recorded[0].body)
        XCTAssertTrue(compressed.isGzipped)
        let plain = try compressed.gunzipped()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: plain) as? [String: Any])
        XCTAssertEqual(json["install"] as? String, "0190a1b2-0000-7000-8000-000000000002")
        let events = try XCTUnwrap(json["events"] as? [[String: Any]])
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0]["event"] as? String, "button_tapped")
    }

    func testWaitIncludesQueryParamsAndBearerAuth() async throws {
        let install = UUID(uuidString: "0190a1b2-0000-7000-8000-000000000003")!
        DeviceMockURLProtocol.reset { _ in
            return (200, ["Content-Type": "application/json"], Data(#"{"changed":true}"#.utf8))
        }

        let resp = try await api.wait(install: install, revision: 42)
        XCTAssertTrue(resp.changed)

        let recorded = DeviceMockURLProtocol.requests()
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded[0].method, "GET")
        XCTAssertEqual(recorded[0].headers["Authorization"], "Bearer pk_test_secret")
        let components = try XCTUnwrap(URLComponents(url: recorded[0].url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.path, "/v1/wait")
        let params = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(params["key"], "pk_test_secret")
        XCTAssertEqual(params["install"], "0190a1b2-0000-7000-8000-000000000003")
        XCTAssertEqual(params["revision"], "42")
    }

    func testPublishedSupportsEtag304And200() async throws {
        DeviceMockURLProtocol.reset { req in
            if req.headers["If-None-Match"] == "\"tag_abc\"" {
                return (304, ["ETag": "\"tag_abc\""], Data())
            }
            let body = #"{"tag":"tag_abc","experiences":[],"counted_events":["ev1"],"asset_base_url":"https://cdn.nuxie.dev"}"#
            return (200, ["Content-Type": "application/json", "ETag": "\"tag_abc\""], Data(body.utf8))
        }

        let first = try await api.fetchPublished(ifNoneMatch: nil)
        guard case .modified(let published, let etag) = first else {
            return XCTFail("Expected modified published payload")
        }
        XCTAssertEqual(published.tag, "tag_abc")
        XCTAssertEqual(published.countedEvents, ["ev1"])
        XCTAssertEqual(published.assetBaseUrl, "https://cdn.nuxie.dev")
        XCTAssertEqual(etag, "\"tag_abc\"")

        let second = try await api.fetchPublished(ifNoneMatch: "tag_abc")
        guard case .notModified(let etag2) = second else {
            return XCTFail("Expected 304 notModified")
        }
        XCTAssertEqual(etag2, "\"tag_abc\"")
    }

    func testCallHandles202AcceptedWithRetryAfter() async throws {
        let install = UUID(uuidString: "0190a1b2-0000-7000-8000-000000000004")!
        DeviceMockURLProtocol.reset { _ in
            let body = #"{"now":"2026-12-01T12:00:00Z","asked":"010203"}"#
            return (202, ["Content-Type": "application/json", "Retry-After": "3"], Data(body.utf8))
        }

        let resp = try await api.call(
            DeviceCallRequest(
                key: "pk_test_secret",
                install: install,
                experience: "exp_1",
                call: DeviceCallId(record: 1, generation: 0, counter: 1),
                send: "lookup"
            )
        )
        XCTAssertTrue(resp.isRunning)
        XCTAssertEqual(resp.statusCode, 202)
        XCTAssertEqual(resp.retryAfter, 3)
        XCTAssertEqual(resp.askedData, Data([0x01, 0x02, 0x03]))
    }

    func testErrorMappingFor409Gap409SyncFirst410Gone421MovedAnd404() async throws {
        let install = UUID(uuidString: "0190a1b2-0000-7000-8000-000000000005")!

        // 409 sync gap
        DeviceMockURLProtocol.reset { _ in
            let body = #"{"error":"items are taken in order","taken":4}"#
            return (409, ["Content-Type": "application/json"], Data(body.utf8))
        }
        do {
            _ = try await api.sync(DeviceSyncRequest(key: "pk_test_secret", install: install, personId: "a", items: [], open: true))
            XCTFail("Expected syncGap")
        } catch let error as DeviceApiError {
            XCTAssertEqual(error, .syncGap(taken: 4, message: "items are taken in order"))
        }

        // 409 sync first on purchase
        DeviceMockURLProtocol.reset { _ in
            let body = #"{"error":"this install has not synced under this key; sync first, then send the purchase again"}"#
            return (409, ["Content-Type": "application/json"], Data(body.utf8))
        }
        do {
            _ = try await api.purchase(
                DevicePurchaseRequest(key: "pk_test_secret", install: install, transactionJwt: "jwt", reason: .purchase)
            )
            XCTFail("Expected syncFirstRequired")
        } catch let error as DeviceApiError {
            guard case .syncFirstRequired = error else {
                return XCTFail("Expected syncFirstRequired, got \(error)")
            }
        }

        // 409 non-sync-first purchase conflict (another person's purchase on sync)
        DeviceMockURLProtocol.reset { _ in
            let body = #"{"error":"this purchase is another person's; only a purchase or a restore moves it"}"#
            return (409, ["Content-Type": "application/json"], Data(body.utf8))
        }
        do {
            _ = try await api.purchase(
                DevicePurchaseRequest(key: "pk_test_secret", install: install, transactionJwt: "jwt", reason: .sync)
            )
            XCTFail("Expected conflict")
        } catch let error as DeviceApiError {
            guard case .conflict = error else {
                return XCTFail("Expected conflict, got \(error)")
            }
        }

        // 410 Gone
        DeviceMockURLProtocol.reset { _ in
            let body = #"{"error":"the person this install spoke for was deleted; this install is not served again"}"#
            return (410, ["Content-Type": "application/json"], Data(body.utf8))
        }
        do {
            _ = try await api.wait(install: install, revision: 1)
            XCTFail("Expected gone")
        } catch let error as DeviceApiError {
            guard case .gone = error else {
                return XCTFail("Expected gone, got \(error)")
            }
        }

        // 421 Misdirected Request
        DeviceMockURLProtocol.reset { _ in
            let body = #"{"error":"moved","region":2,"home":"https://eu.sdk.nuxie.ai"}"#
            return (421, ["Content-Type": "application/json"], Data(body.utf8))
        }
        do {
            _ = try await api.spend(
                DeviceSpendRequest(key: "pk_test_secret", install: install, feature: "credits", amount: 1, operation: "op1")
            )
            XCTFail("Expected moved")
        } catch let error as DeviceApiError {
            XCTAssertEqual(error, .moved(region: 2, home: URL(string: "https://eu.sdk.nuxie.ai")!, message: "moved"))
        }

        // 404 on /v1/events
        DeviceMockURLProtocol.reset { _ in
            return (404, ["Content-Type": "application/json"], Data(#"{"error":"not found"}"#.utf8))
        }
        do {
            _ = try await api.sendEvents(
                DeviceEventsBatchRequest(
                    key: "pk_test_secret",
                    install: install,
                    events: [DeviceEdgeEvent(id: "e1", event: "a", distinctId: "u1", at: Date())]
                )
            )
            XCTFail("Expected notFound")
        } catch let error as DeviceApiError {
            guard case .notFound = error else {
                return XCTFail("Expected notFound, got \(error)")
            }
        }
    }
}
