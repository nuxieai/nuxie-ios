import Foundation
import XCTest
@testable import Nuxie
#if SWIFT_PACKAGE
@testable import NuxieTestSupport
#endif

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

/// Wire-contract and coordinator tests for the Nuxie device-plane transport
/// (`apps/nuxie-device-edge` + `apps/nuxie-device`).
final class DevicePlaneTransportTests: XCTestCase {
    private let baseURL = URL(string: "https://edge.nuxie.test")!
    private let installId = UUID(uuidString: "6F0D1D3C-7A55-4C55-9A11-3E2F6C1B9A21")!
    private var storageDir: URL!

    override func setUpWithError() throws {
        storageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("device-plane-tests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        StubURLProtocol.reset()
        if let storageDir {
            try? FileManager.default.removeItem(at: storageDir)
        }
        super.tearDown()
    }

    private func makeClient(baseURL: URL? = nil) -> DevicePlaneClient {
        DevicePlaneClient(
            apiKey: "pk_test_device_key",
            baseURL: baseURL ?? self.baseURL,
            installId: installId,
            urlSession: TestURLSessionProvider.createNuxieTestSession()
        )
    }

    private static func jsonReply(
        _ request: URLRequest,
        status: Int,
        body: String,
        headers: [String: String] = [:]
    ) -> (HTTPURLResponse, Data) {
        var allHeaders = ["Content-Type": "application/json"]
        for (k, v) in headers { allHeaders[k] = v }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: nil,
            headerFields: allHeaders
        )!
        return (response, Data(body.utf8))
    }

    private static func samplePublishedJSON(tag: String, counted: [String]) -> String {
        let hash = String(repeating: "a", count: 64)
        let countedJSON = counted.map { "\"\($0)\"" }.joined(separator: ",")
        return """
        {
          "tag": "\(tag)",
          "experiences": [
            {
              "experience": "exp_stillwater",
              "version": "ver_1",
              "manifest": {
                "schema": "nuxie.nux-publication.v1",
                "experienceId": "exp_stillwater",
                "experienceVersionId": "ver_1",
                "versionNumber": 1,
                "environment": "test",
                "appPlatformId": "ap_ios_1",
                "buildId": "build_1",
                "plan": { "key": "nux/plan.bin", "sha256": "\(hash)", "sizeBytes": 128 },
                "views": { "key": "nux/views.bin", "sha256": "\(hash)", "sizeBytes": 256 },
                "assets": []
              }
            }
          ],
          "counted_events": [\(countedJSON)]
        }
        """
    }

    func testSendEventsUsesGzipAndXKeyHeader() async throws {
        let received = expectation(description: "POST /v1/events")
        StubURLProtocol.register(matcher: RequestMatchers.post("/v1/events"), handler: { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Nuxie-Key"), "pk_test_device_key")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Encoding"), "gzip")
            let rawBody = try XCTUnwrap(request.httpBody)
            XCTAssertTrue(rawBody.isGzipped)
            let unzipped = try rawBody.gunzipped()
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: unzipped) as? [String: Any])
            XCTAssertEqual(json["apiKey"] as? String, "pk_test_device_key")
            let batch = try XCTUnwrap(json["batch"] as? [[String: Any]])
            XCTAssertEqual(batch.count, 1)
            XCTAssertEqual(batch[0]["event"] as? String, "app_opened")
            XCTAssertEqual(batch[0]["distinct_id"] as? String, "anon_1")
            received.fulfill()
            return Self.jsonReply(request, status: 200, body: #"{"status":"ok","accepted":1}"#)
        })

        let coordinator = DevicePlaneSyncCoordinator(
            client: makeClient(),
            initialDistinctId: "anon_1",
            storageDirectory: storageDir
        )

        let route = await coordinator.recordTrackedEvent(
            name: "app_opened",
            at: Date(timeIntervalSince1970: 1_788_000_000),
            properties: ["screen": .string("home")]
        )
        XCTAssertEqual(route, .edgeOnly)
        let queuedBefore = await coordinator.queuedEdgeEvents()
        XCTAssertEqual(queuedBefore.count, 1)

        let res = try await coordinator.flushEdgeEvents(compress: true)
        await fulfillment(of: [received], timeout: 2)
        XCTAssertEqual(res, DevicePlaneEventsResponse(status: "ok", accepted: 1))
        let queuedAfter = await coordinator.queuedEdgeEvents()
        XCTAssertTrue(queuedAfter.isEmpty)
    }

    func testPublishedFetchAndConditional304AndCountedEventRouting() async throws {
        let tag = String(repeating: "f", count: 64)
        let callCount = LockedBox(0)
        StubURLProtocol.register(matcher: RequestMatchers.get("/v1/published"), handler: { request in
            let current = callCount.withLock { value -> Int in
                value += 1
                return value
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Nuxie-Key"), "pk_test_device_key")
            if current == 1 {
                XCTAssertNil(request.value(forHTTPHeaderField: "If-None-Match"))
                return Self.jsonReply(
                    request,
                    status: 200,
                    body: Self.samplePublishedJSON(tag: tag, counted: ["workout_started"]),
                    headers: ["ETag": "\"\(tag)\""]
                )
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), "\"\(tag)\"")
            return Self.jsonReply(request, status: 304, body: "")
        })

        let coordinator = DevicePlaneSyncCoordinator(
            client: makeClient(),
            initialDistinctId: "anon_1",
            storageDirectory: storageDir
        )

        let first = try await coordinator.refreshPublished()
        guard case .updated(let list) = first else {
            return XCTFail("Expected updated published list")
        }
        XCTAssertEqual(list.tag, tag)
        XCTAssertEqual(list.countedEvents, ["workout_started"])
        XCTAssertEqual(list.experiences.map(\.experience), ["exp_stillwater"])

        let second = try await coordinator.refreshPublished()
        XCTAssertEqual(second, .notModified)

        // 1) Uncounted without $set -> Edge ONLY
        let r1 = await coordinator.recordTrackedEvent(name: "screen_viewed", at: Date())
        XCTAssertEqual(r1, .edgeOnly)

        // 2) Uncounted with $set -> Edge + kind: "set"
        let r2 = await coordinator.recordTrackedEvent(
            name: "profile_updated",
            at: Date(),
            properties: ["$set": .object(["tier": .string("pro")])]
        )
        XCTAssertEqual(r2, .edgeAndPropertySync(itemNumber: 1))

        // 3) Counted event -> Edge + kind: "event" with edge_sent: true
        let r3 = await coordinator.recordTrackedEvent(
            name: "workout_started",
            at: Date(),
            properties: ["minutes": .int(20)]
        )
        XCTAssertEqual(r3, .edgeAndCountedSync(itemNumber: 2))

        let snap = await coordinator.snapshot()
        XCTAssertEqual(snap.pendingItems.count, 2)
        if case .set(let n, let set, _) = snap.pendingItems[0] {
            XCTAssertEqual(n, 1)
            XCTAssertEqual(set["tier"], .string("pro"))
        } else {
            XCTFail("Expected .set item")
        }
        if case .event(let n, let name, _, _, let edgeSent) = snap.pendingItems[1] {
            XCTAssertEqual(n, 2)
            XCTAssertEqual(name, "workout_started")
            XCTAssertTrue(edgeSent)
        } else {
            XCTFail("Expected .event item with edgeSent=true")
        }
    }

    func testSyncRoundTripPersistsStateAndPrunesAckedItems() async throws {
        let syncCalled = expectation(description: "POST /v1/sync")
        let planHash = String(repeating: "b", count: 64)
        let expectedInstall = installId.uuidString.lowercased()
        StubURLProtocol.register(matcher: RequestMatchers.post("/v1/sync"), handler: { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Nuxie-Key"), "pk_test_device_key")
            let body = try XCTUnwrap(request.httpBody)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(json["key"] as? String, "pk_test_device_key")
            XCTAssertEqual(json["install"] as? String, expectedInstall)
            XCTAssertEqual(json["open"] as? Bool, true)

            let items = try XCTUnwrap(json["items"] as? [[String: Any]])
            XCTAssertEqual(items.count, 2)
            XCTAssertEqual(items[0]["n"] as? Int, 1)
            XCTAssertEqual(items[0]["kind"] as? String, "identify")
            XCTAssertEqual(items[0]["id"] as? String, "user_42")
            XCTAssertEqual(items[1]["n"] as? Int, 2)
            XCTAssertEqual(items[1]["kind"] as? String, "start")
            XCTAssertEqual(items[1]["experience"] as? String, "exp_stillwater")
            XCTAssertEqual(items[1]["plan"] as? String, planHash)
            XCTAssertEqual(items[1]["said"] as? String, "deadbeef")

            let have = try XCTUnwrap(json["have"] as? [[String: Any]])
            XCTAssertEqual(have.count, 1)
            XCTAssertEqual(have[0]["experience"] as? String, "exp_stillwater")
            XCTAssertEqual(have[0]["id"] as? Int, 1)
            XCTAssertEqual(have[0]["generation"] as? Int, 0)

            syncCalled.fulfill()
            return Self.jsonReply(
                request,
                status: 200,
                body: """
                {
                  "taken": 2,
                  "now": "2026-12-06T12:00:00Z",
                  "id": "user_42",
                  "heard": "2026-12-06T12:00:00Z",
                  "revision": 7,
                  "records": [
                    { "experience": "exp_stillwater", "id": 1, "generation": 0, "alive": true, "copy": "cafebabe" }
                  ],
                  "facts": {
                    "revision": 4,
                    "properties": { "plan": { "value": "pro", "changed": "2026-12-06T12:00:00Z" } },
                    "access": { "premium": { "ends": null, "changed": "2026-12-06T12:00:00Z" } },
                    "assignments": { "exp_ab": { "variant": "calm", "changed": "2026-12-06T12:00:00Z" } }
                  }
                }
                """
            )
        })

        let coordinator = DevicePlaneSyncCoordinator(
            client: makeClient(),
            initialDistinctId: "anon_1",
            storageDirectory: storageDir
        )
        await coordinator.enqueueIdentify("user_42")
        await coordinator.enqueueNuxItem(
            kind: .start,
            experience: "exp_stillwater",
            plan: planHash,
            said: Data([0xde, 0xad, 0xbe, 0xef])
        )

        let res = try await coordinator.syncNow(
            open: true,
            have: [DeviceHeldCopy(experience: "exp_stillwater", id: 1, generation: 0)]
        )
        await fulfillment(of: [syncCalled], timeout: 2)
        XCTAssertEqual(res.taken, 2)
        XCTAssertEqual(res.id, "user_42")
        XCTAssertEqual(res.revision, 7)
        XCTAssertEqual(res.records?.first?.copy, "cafebabe")
        XCTAssertEqual(res.facts?.revision, 4)

        // Restart coordinator from disk and verify sequence + revisions survive.
        let reloaded = DevicePlaneSyncCoordinator(
            client: makeClient(),
            initialDistinctId: "unused_fallback",
            storageDirectory: storageDir
        )
        let snap = await reloaded.snapshot()
        XCTAssertEqual(snap.distinctId, "user_42")
        XCTAssertEqual(snap.nextNumber, 3)
        XCTAssertTrue(snap.pendingItems.isEmpty)
        XCTAssertEqual(snap.factsRevision, 4)
        XCTAssertEqual(snap.personRevision, 7)
    }

    func testMoved421UpdatesHomeAndRetriesAutomatically() async throws {
        let newHost = "https://eu-west1.nuxie.test"
        let hostsHit = LockedBox<[String]>([])
        StubURLProtocol.register(matcher: { $0.url?.path == "/v1/sync" }, handler: { request in
            let host = request.url?.host ?? ""
            hostsHit.withLock { $0.append(host) }
            if host == "edge.nuxie.test" {
                return Self.jsonReply(
                    request,
                    status: 421,
                    body: #"{"region":"eu-west1","home":"\#(newHost)"}"#
                )
            }
            return Self.jsonReply(
                request,
                status: 200,
                body: #"{"taken":0,"now":"2026-12-06T12:00:00Z","id":"anon_1","heard":null,"revision":1}"#
            )
        })

        let client = makeClient()
        let coordinator = DevicePlaneSyncCoordinator(
            client: client,
            initialDistinctId: "anon_1",
            storageDirectory: storageDir
        )

        let res = try await coordinator.syncNow(open: true)
        XCTAssertEqual(res.revision, 1)
        XCTAssertEqual(hostsHit.withLock { $0 }, ["edge.nuxie.test", "eu-west1.nuxie.test"])
        let activeBase = await client.currentBaseURL()
        XCTAssertEqual(activeBase.absoluteString, newHost)
    }

    func testWaitPurchaseSpendAndCallRoutes() async throws {
        let expectedInstall = installId.uuidString.lowercased()
        StubURLProtocol.register(matcher: { $0.url?.path == "/v1/sync" }, handler: { request in
            Self.jsonReply(
                request,
                status: 200,
                body: #"{"taken":0,"now":"2026-12-06T12:00:00Z","id":"anon_1","heard":null,"revision":9}"#
            )
        })
        StubURLProtocol.register(matcher: { $0.url?.path == "/v1/wait" }, handler: { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            let items = Dictionary(uniqueKeysWithValues: (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            XCTAssertEqual(items["key"], "pk_test_device_key")
            XCTAssertEqual(items["install"], expectedInstall)
            XCTAssertEqual(items["revision"], "9")
            return Self.jsonReply(request, status: 200, body: #"{"changed":true}"#)
        })
        StubURLProtocol.register(matcher: RequestMatchers.post("/v1/purchase"), handler: { request in
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
            XCTAssertEqual(json["type"] as? String, "appstore")
            XCTAssertEqual(json["transaction_jwt"] as? String, "jws.payload.sig")
            XCTAssertEqual(json["reason"] as? String, "purchase")
            return Self.jsonReply(request, status: 200, body: #"{"now":"2026-12-06T12:01:00Z"}"#)
        })
        StubURLProtocol.register(matcher: RequestMatchers.post("/v1/spend"), handler: { request in
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
            XCTAssertEqual(json["feature"] as? String, "credits")
            XCTAssertEqual(json["amount"] as? Int, 3)
            XCTAssertEqual(json["operation"] as? String, "op_1")
            return Self.jsonReply(
                request,
                status: 200,
                body: #"{"now":"2026-12-06T12:02:00Z","operation":"op_1","feature":"credits","amount":3,"spent":false,"reason":"not_enough","balance":2,"unlimited":false}"#
            )
        })
        StubURLProtocol.register(matcher: RequestMatchers.post("/v1/call"), handler: { request in
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
            XCTAssertEqual(json["experience"] as? String, "exp_stillwater")
            XCTAssertEqual(json["send"] as? String, "create_contact")
            return Self.jsonReply(request, status: 202, body: #"{"now":"2026-12-06T12:03:00Z","asked":"010203"}"#)
        })

        let coordinator = DevicePlaneSyncCoordinator(
            client: makeClient(),
            initialDistinctId: "anon_1",
            storageDirectory: storageDir
        )
        _ = try await coordinator.syncNow(open: true)

        let changed = try await coordinator.waitForChange()
        XCTAssertTrue(changed)

        let purchase = try await coordinator.submitApplePurchase(
            transactionJwt: "jws.payload.sig",
            reason: .purchase
        )
        XCTAssertEqual(purchase.now, "2026-12-06T12:01:00Z")

        let spend = try await coordinator.spendFeature(feature: "credits", amount: 3, operation: "op_1")
        XCTAssertFalse(spend.spent)
        XCTAssertEqual(spend.reason, "not_enough")
        XCTAssertEqual(spend.balance, 2)

        let call = try await coordinator.sendServerCall(
            experience: "exp_stillwater",
            call: DeviceCallId(record: 1, generation: 0, counter: 3),
            send: "create_contact",
            arguments: ["email": .string("ana@example.com")]
        )
        XCTAssertTrue(call.pending)
        XCTAssertEqual(call.askedHex, "010203")
    }
}
