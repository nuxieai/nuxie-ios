import Foundation
import SQLite3
import XCTest
@_spi(Testing) @testable import Nuxie

// MARK: - Mock DeviceApiProtocol

private actor MockDeviceApi: DeviceApiProtocol {
    nonisolated let apiKey: String
    nonisolated let baseURL: URL

    var syncRequests: [(DeviceSyncRequest, URL?)] = []
    var purchaseRequests: [(DevicePurchaseRequest, URL?)] = []
    var spendRequests: [(DeviceSpendRequest, URL?)] = []
    var callRequests: [(DeviceCallRequest, URL?)] = []
    var waitRequests: [(UUID, Int64, URL?)] = []
    var eventsRequests: [DeviceEventsBatchRequest] = []
    var publishedRequests: [String?] = []

    var syncHandler: (@Sendable (DeviceSyncRequest, URL?, Int) async throws -> DeviceSyncResponse)?
    var purchaseHandler: (@Sendable (DevicePurchaseRequest, URL?, Int) async throws -> DevicePurchaseResponse)?
    var spendHandler: (@Sendable (DeviceSpendRequest, URL?, Int) async throws -> DeviceSpendResponse)?
    var callHandler: (@Sendable (DeviceCallRequest, URL?, Int) async throws -> DeviceCallResponse)?
    var waitHandler: (@Sendable (UUID, Int64, URL?, Int) async throws -> DeviceWaitResponse)?
    var eventsHandler: (@Sendable (DeviceEventsBatchRequest, Int) async throws -> DeviceEventsBatchResponse)?
    var publishedHandler: (@Sendable (String?, Int) async throws -> DevicePublishedFetchResult)?

    init(apiKey: String = "pk_test", baseURL: URL = DeviceEndpoints.staging) {
        self.apiKey = apiKey
        self.baseURL = baseURL
    }

    func setSyncHandler(_ handler: @escaping @Sendable (DeviceSyncRequest, URL?, Int) async throws -> DeviceSyncResponse) {
        self.syncHandler = handler
    }

    func setPurchaseHandler(_ handler: @escaping @Sendable (DevicePurchaseRequest, URL?, Int) async throws -> DevicePurchaseResponse) {
        self.purchaseHandler = handler
    }

    func setSpendHandler(_ handler: @escaping @Sendable (DeviceSpendRequest, URL?, Int) async throws -> DeviceSpendResponse) {
        self.spendHandler = handler
    }

    func setCallHandler(_ handler: @escaping @Sendable (DeviceCallRequest, URL?, Int) async throws -> DeviceCallResponse) {
        self.callHandler = handler
    }

    func setWaitHandler(_ handler: @escaping @Sendable (UUID, Int64, URL?, Int) async throws -> DeviceWaitResponse) {
        self.waitHandler = handler
    }

    func setEventsHandler(_ handler: @escaping @Sendable (DeviceEventsBatchRequest, Int) async throws -> DeviceEventsBatchResponse) {
        self.eventsHandler = handler
    }

    func setPublishedHandler(_ handler: @escaping @Sendable (String?, Int) async throws -> DevicePublishedFetchResult) {
        self.publishedHandler = handler
    }

    func sync(_ request: DeviceSyncRequest, baseURL: URL?) async throws -> DeviceSyncResponse {
        let index = syncRequests.count
        syncRequests.append((request, baseURL))
        guard let syncHandler else {
            return DeviceSyncResponse(
                taken: request.items.last?.n ?? 0,
                now: Date(),
                id: request.person.id,
                heard: nil,
                revision: Int64(index + 1),
                records: [],
                answers: [:]
            )
        }
        return try await syncHandler(request, baseURL, index)
    }

    func purchase(_ request: DevicePurchaseRequest, baseURL: URL?) async throws -> DevicePurchaseResponse {
        let index = purchaseRequests.count
        purchaseRequests.append((request, baseURL))
        guard let purchaseHandler else {
            return DevicePurchaseResponse(now: Date(), facts: nil)
        }
        return try await purchaseHandler(request, baseURL, index)
    }

    func spend(_ request: DeviceSpendRequest, baseURL: URL?) async throws -> DeviceSpendResponse {
        let index = spendRequests.count
        spendRequests.append((request, baseURL))
        guard let spendHandler else {
            return DeviceSpendResponse(
                now: Date(),
                operation: request.operation,
                feature: request.feature,
                amount: request.amount,
                spent: true,
                balance: 10,
                unlimited: false
            )
        }
        return try await spendHandler(request, baseURL, index)
    }

    func call(_ request: DeviceCallRequest, baseURL: URL?) async throws -> DeviceCallResponse {
        let index = callRequests.count
        callRequests.append((request, baseURL))
        guard let callHandler else {
            return DeviceCallResponse(now: Date(), asked: "01", statusCode: 200)
        }
        return try await callHandler(request, baseURL, index)
    }

    func wait(install: UUID, revision: Int64, baseURL: URL?) async throws -> DeviceWaitResponse {
        let index = waitRequests.count
        waitRequests.append((install, revision, baseURL))
        guard let waitHandler else {
            return DeviceWaitResponse(changed: false)
        }
        return try await waitHandler(install, revision, baseURL, index)
    }

    func sendEvents(_ request: DeviceEventsBatchRequest) async throws -> DeviceEventsBatchResponse {
        let index = eventsRequests.count
        eventsRequests.append(request)
        guard let eventsHandler else {
            return DeviceEventsBatchResponse(accepted: request.events.count, now: Date())
        }
        return try await eventsHandler(request, index)
    }

    func fetchPublished(ifNoneMatch: String?) async throws -> DevicePublishedFetchResult {
        let index = publishedRequests.count
        publishedRequests.append(ifNoneMatch)
        guard let publishedHandler else {
            return .notModified(etag: ifNoneMatch)
        }
        return try await publishedHandler(ifNoneMatch, index)
    }
}

// MARK: - Coordinator Tests

final class DeviceSyncCoordinatorTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DeviceSyncCoordinatorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    private func makeStack(
        initialDistinctId: String = "anon_1",
        config: DeviceSyncCoordinatorConfiguration = DeviceSyncCoordinatorConfiguration()
    ) throws -> (MockDeviceApi, DeviceOutboxStore, DeviceStateStore, DeviceSyncCoordinator) {
        let api = MockDeviceApi()
        let outbox = try DeviceOutboxStore(
            databaseURL: tempDir.appendingPathComponent("outbox-\(UUID().uuidString).db"),
            initialDistinctId: initialDistinctId
        )
        let state = try DeviceStateStore(
            databaseURL: tempDir.appendingPathComponent("state-\(UUID().uuidString).db")
        )
        let coordinator = DeviceSyncCoordinator(
            api: api,
            outbox: outbox,
            stateStore: state,
            configuration: config
        )
        return (api, outbox, state, coordinator)
    }

    // MARK: - 409 Gap Resend

    func testSync409GapDropsAcknowledgedItemsAndResendsFromTakenPlusOne() async throws {
        let (api, outbox, state, coordinator) = try makeStack()
        defer { Task { await outbox.close(); await state.close() } }

        _ = try await coordinator.identify(distinctId: "user_1")      // n = 1
        _ = try await coordinator.setProperties(set: ["a": AnyCodable(1)]) // n = 2
        _ = try await coordinator.setProperties(set: ["b": AnyCodable(2)]) // n = 3

        await api.setSyncHandler { req, _, attempt in
            if attempt == 0 {
                // Simulate server already having taken n = 1 (gap response)
                throw DeviceApiError.syncGap(taken: 1, message: "next is 2")
            }
            return DeviceSyncResponse(
                taken: req.items.last?.n ?? 1,
                now: Date(),
                id: "user_1",
                heard: nil,
                revision: 5,
                records: [],
                answers: [:]
            )
        }

        let snapshot = try await coordinator.sync(open: true)
        XCTAssertEqual(snapshot.revision, 5)

        let calls = await api.syncRequests
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[0].0.items.map(\.n), [1, 2, 3])
        XCTAssertEqual(calls[1].0.items.map(\.n), [2, 3])

        let remaining = try await outbox.pendingSyncItemCount()
        XCTAssertEqual(remaining, 0)
        let install = try await outbox.installState()
        XCTAssertEqual(install.lastTaken, 3)
        XCTAssertEqual(install.nextSequenceNumber, 4)
    }

    // MARK: - 409 "sync first" Auto-Sync & Retry

    func testPurchaseSpendAndCallRetryOnceAfter409SyncFirst() async throws {
        let (api, outbox, state, coordinator) = try makeStack()
        defer { Task { await outbox.close(); await state.close() } }

        let now = Date()
        let updatedFacts = DeviceFacts(
            revision: 12,
            access: ["pro": DeviceFactAccess(ends: nil, changed: now)]
        )

        await api.setPurchaseHandler { _, _, attempt in
            if attempt == 0 {
                throw DeviceApiError.syncFirstRequired(message: "sync first")
            }
            return DevicePurchaseResponse(now: now, facts: updatedFacts)
        }

        let purchaseResp = try await coordinator.submitPurchase(transactionJwt: "jwt_1", reason: .purchase)
        XCTAssertEqual(purchaseResp.facts?.revision, 12)
        let purchaseCalls = await api.purchaseRequests.count
        let syncCallsAfterPurchase = await api.syncRequests.count
        XCTAssertEqual(purchaseCalls, 2)
        XCTAssertEqual(syncCallsAfterPurchase, 1)
        let snapAfterPurchase = await coordinator.currentState()
        XCTAssertEqual(snapAfterPurchase.facts?.revision, 12)

        // Spend with 409 sync first
        await api.setSpendHandler { req, _, attempt in
            if attempt == 0 {
                throw DeviceApiError.syncFirstRequired(message: "sync first")
            }
            return DeviceSpendResponse(
                now: now,
                operation: req.operation,
                feature: req.feature,
                amount: req.amount,
                spent: true,
                balance: 37,
                unlimited: false
            )
        }
        let spendResp = try await coordinator.spend(feature: "credits", amount: 3, operation: "op_1")
        XCTAssertTrue(spendResp.spent)
        XCTAssertEqual(spendResp.balance, 37)
        let spendCalls = await api.spendRequests.count
        XCTAssertEqual(spendCalls, 2)

        // Call with 409 sync first
        await api.setCallHandler { _, _, attempt in
            if attempt == 0 {
                throw DeviceApiError.syncFirstRequired(message: "sync first")
            }
            return DeviceCallResponse(now: now, asked: "aabb", statusCode: 200)
        }
        let callResp = try await coordinator.call(
            experience: "exp_1",
            callId: DeviceCallId(record: 1, generation: 0, counter: 1),
            send: "verify"
        )
        XCTAssertEqual(callResp.asked, "aabb")
        let callCalls = await api.callRequests.count
        XCTAssertEqual(callCalls, 2)

        // Non-sync-first 409 conflict must NOT trigger auto-sync retry
        let syncBeforeConflict = await api.syncRequests.count
        await api.setPurchaseHandler { _, _, _ in
            throw DeviceApiError.conflict(message: "this purchase is another person's")
        }
        do {
            _ = try await coordinator.submitPurchase(transactionJwt: "jwt_2", reason: .sync)
            XCTFail("Expected conflict error")
        } catch let error as DeviceApiError {
            guard case .conflict = error else {
                return XCTFail("Expected conflict, got \(error)")
            }
        }
        let syncAfterConflict = await api.syncRequests.count
        XCTAssertEqual(syncAfterConflict, syncBeforeConflict)
    }

    // MARK: - 421 Region Redirect & Sticky Home

    func test421RedirectPersistsStickyHomeAndRetriesAgainstNewHost() async throws {
        let (api, outbox, state, coordinator) = try makeStack()
        defer { Task { await outbox.close(); await state.close() } }

        let euHome = URL(string: "https://eu.sdk.nuxie.ai")!
        await api.setSyncHandler { req, hostOverride, attempt in
            if attempt == 0 {
                XCTAssertNil(hostOverride)
                throw DeviceApiError.moved(region: 2, home: euHome, message: "moved")
            }
            XCTAssertEqual(hostOverride, euHome)
            return DeviceSyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: "anon_1",
                heard: nil,
                revision: 2,
                records: [],
                answers: [:],
                home: euHome.absoluteString
            )
        }

        let snap = try await coordinator.sync(open: true)
        XCTAssertEqual(snap.home, euHome)

        // Subsequent spend uses sticky home automatically
        _ = try await coordinator.spend(feature: "credits", amount: 1, operation: "op_eu")
        let spendRequests = await api.spendRequests
        XCTAssertEqual(spendRequests.count, 1)
        XCTAssertEqual(spendRequests[0].1, euHome)
    }

    // MARK: - 410 Gone Wipe + Pause + resetInstall() Recovery

    func test410GoneWipesStatePausesTrafficAndResetInstallRecoversCleanly() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "user_old")
        defer { Task { await outbox.close(); await state.close() } }

        let initialInstallId = try await coordinator.installState().installId

        // Seed state via initial sync
        await api.setSyncHandler { req, _, attempt in
            if attempt == 0 {
                return DeviceSyncResponse(
                    taken: req.items.last?.n ?? 0,
                    now: Date(),
                    id: "user_old",
                    heard: Date(),
                    revision: 10,
                    records: [DeviceSyncRecord(experience: "exp_1", id: 1, generation: 0, alive: true)],
                    answers: ["exp_1": DevicePlanAnswer(plan: "plan_sha_1", answer: "deadbeef")],
                    facts: DeviceFacts(revision: 3),
                    home: "https://us.sdk.nuxie.ai",
                    assetBaseUrl: "https://cdn.nuxie.ai"
                )
            }
            if attempt == 1 {
                throw DeviceApiError.gone(message: "deleted")
            }
            return DeviceSyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: req.person.id,
                heard: nil,
                revision: 1,
                records: [],
                answers: [:]
            )
        }

        _ = try await coordinator.sync(open: true)
        _ = try await coordinator.setProperties(set: ["k": AnyCodable("v")])

        // Second sync receives 410 Gone
        do {
            _ = try await coordinator.sync(open: true)
            XCTFail("Expected 410 Gone")
        } catch let error as DeviceApiError {
            guard case .gone = error else {
                return XCTFail("Expected gone, got \(error)")
            }
        }

        // Verify local state wiped and tombstoned
        let tombstonedSnap = await coordinator.currentState()
        XCTAssertTrue(tombstonedSnap.isTombstoned)
        XCTAssertNil(tombstonedSnap.revision)
        XCTAssertNil(tombstonedSnap.facts)
        XCTAssertNil(tombstonedSnap.home)
        XCTAssertTrue(tombstonedSnap.records.isEmpty)
        XCTAssertTrue(tombstonedSnap.answers.isEmpty)

        // Outbound traffic must be paused with zero extra HTTP calls
        let syncCountAtGone = await api.syncRequests.count
        do {
            _ = try await coordinator.sync(open: true)
            XCTFail("Expected tombstoned error")
        } catch let error as DeviceSyncError {
            XCTAssertEqual(error, .tombstoned)
        }
        let syncCountAfterBlocked = await api.syncRequests.count
        XCTAssertEqual(syncCountAfterBlocked, syncCountAtGone)

        // Recover with resetInstall(newDistinctId:)
        let freshInstall = try await coordinator.resetInstall(newDistinctId: "anon_new_user")
        XCTAssertNotEqual(freshInstall.installId, initialInstallId)
        XCTAssertEqual(freshInstall.nextSequenceNumber, 1)
        XCTAssertFalse(freshInstall.isTombstoned)

        let item = try await coordinator.setProperties(set: ["welcome": AnyCodable(true)])
        XCTAssertEqual(item.n, 1)

        let recoveredSnap = try await coordinator.sync(open: true)
        XCTAssertFalse(recoveredSnap.isTombstoned)
        XCTAssertEqual(recoveredSnap.distinctId, "anon_new_user")

        let rawLastSyncReq = await api.syncRequests.last?.0
        let lastSyncReq = try XCTUnwrap(rawLastSyncReq)
        XCTAssertEqual(lastSyncReq.install, freshInstall.installId.uuidString.lowercased())
        XCTAssertEqual(lastSyncReq.person.id, "anon_new_user")
        XCTAssertEqual(lastSyncReq.items.map(\.n), [1])
    }

    // MARK: - Dual-Lane Analytics + 404 Fallback

    func testDualLaneBatchingAndAutomatic404FallbackWithZeroEventLoss() async throws {
        let (api, outbox, state, coordinator) = try makeStack()
        defer { Task { await outbox.close(); await state.close() } }

        // Seed published.counted_events = ["counted_ev"]
        await api.setSyncHandler { req, _, attempt in
            let published: DevicePublished? = attempt == 0
                ? DevicePublished(tag: "t1", experiences: [], countedEvents: ["counted_ev"])
                : nil
            return DeviceSyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: "anon_1",
                heard: nil,
                revision: Int64(attempt + 1),
                records: [],
                answers: [:],
                published: published
            )
        }
        _ = try await coordinator.sync(open: true)

        // Track 3 events: plain, with $set, and counted
        _ = try await coordinator.trackEvent(id: "e1", name: "plain_ev", properties: ["p": AnyCodable(1)])
        _ = try await coordinator.trackEvent(
            id: "e2",
            name: "props_ev",
            properties: ["extra": AnyCodable("x"), "$set": AnyCodable(["plan": "pro"])]
        )
        _ = try await coordinator.trackEvent(id: "e3", name: "counted_ev", properties: ["c": AnyCodable(true)])

        // Verify outbox before flush: 3 edge events, 2 sync items (set + counted with edge_sent: true)
        let pendingEdgeBefore = try await outbox.pendingEdgeEventCount()
        let pendingSyncBefore = try await outbox.pendingSyncItems()
        XCTAssertEqual(pendingEdgeBefore, 3)
        XCTAssertEqual(pendingSyncBefore.count, 2)
        if case .set = pendingSyncBefore[0].payload {} else { XCTFail("Expected set item at n=1") }
        if case .event(let name, _, _, let edgeSent) = pendingSyncBefore[1].payload {
            XCTAssertEqual(name, "counted_ev")
            XCTAssertTrue(edgeSent)
        } else {
            XCTFail("Expected counted event with edge_sent=true at n=2")
        }

        // Simulate direct apps/nuxie-device returning 404 on POST /v1/events
        await api.setEventsHandler { _, _ in
            throw DeviceApiError.notFound(message: "not found")
        }

        let flushed = try await coordinator.flushEvents()
        XCTAssertEqual(flushed, 3)
        let unsupported = await coordinator.eventsEndpointUnsupported
        XCTAssertTrue(unsupported)

        // Verify fallback sync carried all 3 events in capture order with edge_sent: false and zero loss!
        let rawFallbackSyncReq = await api.syncRequests.last?.0
        let fallbackSyncReq = try XCTUnwrap(rawFallbackSyncReq)
        let syncedEventNames = fallbackSyncReq.items.compactMap { item -> (String, Bool)? in
            if case .event(let name, _, _, let edgeSent) = item.payload {
                return (name, edgeSent)
            }
            return nil
        }
        XCTAssertEqual(syncedEventNames.map(\.0), ["plain_ev", "props_ev", "counted_ev"])
        XCTAssertTrue(syncedEventNames.allSatisfy { !$0.1 })

        // Subsequent events go straight to sync (no more /v1/events calls) AND flushEvents() actually flushes them!
        let eventsCallCountBefore = await api.eventsRequests.count
        let syncCallCountBefore = await api.syncRequests.count
        let afterFallback = try await coordinator.trackEvent(id: "e4", name: "after_fallback")
        XCTAssertNotNil(afterFallback.syncItem)
        XCTAssertNil(afterFallback.edgeEvent)
        let flushedAfterFallback = try await coordinator.flushEvents()
        XCTAssertEqual(flushedAfterFallback, 1)
        let eventsCallCountAfter = await api.eventsRequests.count
        let syncCallCountAfter = await api.syncRequests.count
        XCTAssertEqual(eventsCallCountAfter, eventsCallCountBefore)
        XCTAssertEqual(syncCallCountAfter, syncCallCountBefore + 1)
        let pendingAfterSecondFlush = try await outbox.pendingSyncItemCount()
        XCTAssertEqual(pendingAfterSecondFlush, 0)
    }

    func testSyncBeforeFlushDrainsEdgeFirstSoCountedEventsSurvive404WithoutLossOrDoubleCount() async throws {
        let (api, outbox, state, coordinator) = try makeStack()
        defer { Task { await outbox.close(); await state.close() } }

        await api.setSyncHandler { req, _, attempt in
            let published: DevicePublished? = attempt == 0
                ? DevicePublished(tag: "t1", experiences: [], countedEvents: ["counted_ev"])
                : nil
            return DeviceSyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: "anon_1",
                heard: nil,
                revision: Int64(attempt + 1),
                records: [],
                answers: [:],
                published: published
            )
        }
        _ = try await coordinator.sync(open: true)

        await api.setEventsHandler { _, _ in
            throw DeviceApiError.notFound(message: "not found")
        }

        // Track counted event and call sync() directly BEFORE flushEvents()!
        _ = try await coordinator.trackEvent(id: "c1", name: "counted_ev")
        _ = try await coordinator.sync(open: true)

        let unsupported = await coordinator.eventsEndpointUnsupported
        XCTAssertTrue(unsupported)
        let rawLastSync = await api.syncRequests.last?.0
        let lastSync = try XCTUnwrap(rawLastSync)
        XCTAssertEqual(lastSync.items.count, 1)
        if case .event(let name, _, _, let edgeSent) = lastSync.items[0].payload {
            XCTAssertEqual(name, "counted_ev")
            XCTAssertFalse(edgeSent)
        } else {
            XCTFail("Expected counted_ev flipped to edge_sent=false before sync transmitted it")
        }
        let edgeRemaining = try await outbox.pendingEdgeEventCount()
        XCTAssertEqual(edgeRemaining, 0)
    }

    func test410GoneInvalidatesConcurrentInFlightSpendSoDeletedFactsCannotRepopulateState() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "user_del")
        defer { Task { await outbox.close(); await state.close() } }

        // Seed state
        _ = try await coordinator.sync(open: true)

        let spendStarted = expectation(description: "spend request in flight")
        let releaseSpend = AsyncGate()

        await api.setSpendHandler { req, _, _ in
            spendStarted.fulfill()
            await releaseSpend.wait()
            return DeviceSpendResponse(
                now: Date(),
                operation: req.operation,
                feature: req.feature,
                amount: req.amount,
                spent: true,
                balance: 99,
                unlimited: false,
                facts: DeviceFacts(revision: 50)
            )
        }

        await api.setSyncHandler { _, _, _ in
            throw DeviceApiError.gone(message: "deleted")
        }

        let spendTask = Task {
            try await coordinator.spend(feature: "credits", amount: 1, operation: "op_race")
        }
        await fulfillment(of: [spendStarted], timeout: 2.0)

        // Concurrent sync hits 410 Gone while spend is still in flight
        do {
            _ = try await coordinator.sync(open: true)
            XCTFail("Expected 410 Gone")
        } catch let error as DeviceApiError {
            guard case .gone = error else { return XCTFail("Expected gone") }
        }

        // Release the stale spend response
        await releaseSpend.open()
        do {
            _ = try await spendTask.value
            XCTFail("Expected installResetInFlight for stale concurrent spend after 410")
        } catch let error as DeviceSyncError {
            XCTAssertEqual(error, .installResetInFlight)
        }

        // State must remain wiped and tombstoned
        let snap = await coordinator.currentState()
        XCTAssertTrue(snap.isTombstoned)
        XCTAssertNil(snap.facts)
    }

    func testConcurrentOutOfOrderSpendsRejectOlderFactsRevision() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "user_1")
        defer { Task { await outbox.close(); await state.close() } }

        _ = try await coordinator.sync(open: true)

        let firstStarted = expectation(description: "first spend started")
        let releaseFirst = AsyncGate()

        await api.setSpendHandler { req, _, _ in
            if req.operation == "op_old" {
                firstStarted.fulfill()
                await releaseFirst.wait()
                return DeviceSpendResponse(
                    now: Date(),
                    operation: req.operation,
                    feature: req.feature,
                    amount: req.amount,
                    spent: true,
                    balance: 90,
                    unlimited: false,
                    facts: DeviceFacts(
                        revision: 1,
                        access: ["credits": DeviceFactAccess(ends: nil, changed: Date(), balance: 90, unlimited: false)]
                    )
                )
            }
            return DeviceSpendResponse(
                now: Date(),
                operation: req.operation,
                feature: req.feature,
                amount: req.amount,
                spent: true,
                balance: 80,
                unlimited: false,
                facts: DeviceFacts(
                    revision: 2,
                    access: ["credits": DeviceFactAccess(ends: nil, changed: Date(), balance: 80, unlimited: false)]
                )
            )
        }

        let oldTask = Task { try await coordinator.spend(feature: "credits", amount: 10, operation: "op_old") }
        await fulfillment(of: [firstStarted], timeout: 2.0)

        // Newer spend finishes first (rev 2, balance 80)
        _ = try await coordinator.spend(feature: "credits", amount: 10, operation: "op_new")
        let afterNew = await coordinator.currentState()
        XCTAssertEqual(afterNew.facts?.revision, 2)
        XCTAssertEqual(afterNew.facts?.access["credits"]?.balance, 80)

        // Now older spend completes late (rev 1, balance 90) — must NOT overwrite rev 2!
        await releaseFirst.open()
        _ = try await oldTask.value
        let finalSnap = await coordinator.currentState()
        XCTAssertEqual(finalSnap.facts?.revision, 2)
        XCTAssertEqual(finalSnap.facts?.access["credits"]?.balance, 80)
    }

    func testSyncBoundsBatchSizeAndSplitsOn413PayloadTooLarge() async throws {
        let config = DeviceSyncCoordinatorConfiguration(maxSyncBatchSize: 4)
        let (api, outbox, state, coordinator) = try makeStack(config: config)
        defer { Task { await outbox.close(); await state.close() } }

        for i in 1...6 {
            _ = try await coordinator.setProperties(set: ["k\(i)": AnyCodable(i)])
        }

        await api.setSyncHandler { req, _, _ in
            // Reject any batch with > 2 items with 413 Payload Too Large
            if req.items.count > 2 {
                throw DeviceApiError.payloadTooLarge(message: "too large")
            }
            return DeviceSyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: "anon_1",
                heard: nil,
                revision: req.items.last?.n ?? 1,
                records: [],
                answers: [:]
            )
        }

        let snap = try await coordinator.sync(open: true)
        XCTAssertEqual(snap.revision, 6)

        let remaining = try await outbox.pendingSyncItemCount()
        XCTAssertEqual(remaining, 0)

        let batchSizes = await api.syncRequests.map { $0.0.items.count }
        // First attempt sends 4 (413) -> splits to 2 -> drains [1,2], [3,4], [5,6]
        XCTAssertEqual(batchSizes, [4, 2, 2, 2])
    }

    func testAsyncHaveProviderRaceWithConcurrent404PromotionDoesNotLosePromotedEvents() async throws {
        let (api, outbox, state, coordinator) = try makeStack()
        defer { Task { await outbox.close(); await state.close() } }

        // Seed an initial publication so flushEvents hits `/v1/events` directly while sync is suspended in haveProvider.
        _ = try await state.applyPublished(DevicePublished(tag: "t0", experiences: [], countedEvents: []))

        // Enqueue plain edge event BEFORE a sync .set item
        _ = try await coordinator.trackEvent(id: "ev_race", name: "must_not_be_lost")
        _ = try await coordinator.setProperties(set: ["p": AnyCodable(1)])

        await api.setEventsHandler { _, _ in
            throw DeviceApiError.notFound(message: "not found")
        }

        let haveEntered = expectation(description: "haveProvider suspended")
        let haveFulfilled = SendableBox<Bool>(false)
        let releaseHave = AsyncGate()

        let syncTask = Task {
            try await coordinator.sync(open: true) {
                if !haveFulfilled.get() {
                    haveFulfilled.set(true)
                    haveEntered.fulfill()
                }
                await releaseHave.wait()
                return []
            }
        }

        await fulfillment(of: [haveEntered], timeout: 2.0)

        // While sync is suspended inside haveProvider, flushEvents hits 404 and splices ev_race -> n=1, set -> n=2
        let flushTask = Task {
            try await coordinator.flushEvents()
        }
        // Give flushEvents a moment to receive 404 and promote edge_events before releasing haveProvider
        try await Task.sleep(nanoseconds: 50_000_000)
        await releaseHave.open()

        _ = try await syncTask.value
        _ = try await flushTask.value

        let allSentItems = await api.syncRequests.flatMap { $0.0.items }
        let sentEventNames = allSentItems.compactMap { item -> String? in
            if case .event(let name, _, _, _) = item.payload { return name }
            return nil
        }
        XCTAssertTrue(sentEventNames.contains("must_not_be_lost"))
        let remainingSync = try await outbox.pendingSyncItemCount()
        let remainingEdge = try await outbox.pendingEdgeEventCount()
        XCTAssertEqual(remainingSync, 0)
        XCTAssertEqual(remainingEdge, 0)
    }

    func test421RedirectPersistsFactsResetAllowanceAcrossTimeoutRetries() async throws {
        let (api, outbox, state, coordinator) = try makeStack()
        defer { Task { await outbox.close(); await state.close() } }

        let oldHome = URL(string: "https://us.sdk.nuxie.ai")!
        let newHome = URL(string: "https://eu.sdk.nuxie.ai")!

        await api.setSyncHandler { req, hostOverride, attempt in
            switch attempt {
            case 0:
                return DeviceSyncResponse(
                    taken: 0,
                    now: Date(),
                    id: "user_1",
                    heard: nil,
                    revision: 100,
                    records: [],
                    answers: [:],
                    facts: DeviceFacts(revision: 100),
                    home: oldHome.absoluteString
                )
            case 1:
                throw DeviceApiError.moved(region: 2, home: newHome, message: "moved")
            case 2:
                // Immediate retry against newHome times out
                XCTAssertEqual(hostOverride, newHome)
                XCTAssertNil(req.facts)
                throw DeviceApiError.timeout
            default:
                // Next sync invocation must STILL accept destination region's lower facts revision (3 < 100)
                XCTAssertEqual(hostOverride, newHome)
                XCTAssertNil(req.facts)
                return DeviceSyncResponse(
                    taken: 0,
                    now: Date(),
                    id: "user_1",
                    heard: nil,
                    revision: 3,
                    records: [],
                    answers: [:],
                    facts: DeviceFacts(revision: 3),
                    home: newHome.absoluteString
                )
            }
        }

        let initial = try await coordinator.sync(open: true)
        XCTAssertEqual(initial.facts?.revision, 100)

        do {
            _ = try await coordinator.sync(open: true)
            XCTFail("Expected timeout on immediate retry after 421")
        } catch let error as DeviceApiError {
            XCTAssertEqual(error, .timeout)
        }

        let afterMove = try await coordinator.sync(open: true)
        XCTAssertEqual(afterMove.home, newHome)
        XCTAssertEqual(afterMove.facts?.revision, 3)
        XCTAssertFalse(afterMove.pendingRegionFactsReset)
    }

    func testEdgeEventsFlushSplitsBatchOn413PayloadTooLarge() async throws {
        let config = DeviceSyncCoordinatorConfiguration(maxEventsBatchSize: 4)
        let (api, outbox, state, coordinator) = try makeStack(config: config)
        defer { Task { await outbox.close(); await state.close() } }

        for i in 1...6 {
            _ = try await coordinator.trackEvent(id: "e_\(i)", name: "ev_\(i)")
        }

        await api.setEventsHandler { req, _ in
            if req.events.count > 2 {
                throw DeviceApiError.payloadTooLarge(message: "too large")
            }
            return DeviceEventsBatchResponse(accepted: req.events.count, now: Date())
        }

        let accepted = try await coordinator.flushEvents()
        XCTAssertEqual(accepted, 6)
        let remaining = try await outbox.pendingEdgeEventCount()
        XCTAssertEqual(remaining, 0)
        let batchSizes = await api.eventsRequests.map { $0.events.count }
        XCTAssertEqual(batchSizes, [4, 2, 2, 2])
    }

    func testTombstoneStaysBlockedAndStateWipedInMemoryEvenIfPersistenceFails() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "user_fail_disk")

        await api.setSyncHandler { req, _, attempt in
            if attempt == 0 {
                return DeviceSyncResponse(
                    taken: 0,
                    now: Date(),
                    id: "user_fail_disk",
                    heard: nil,
                    revision: 5,
                    records: [],
                    answers: [:],
                    facts: DeviceFacts(revision: 9)
                )
            }
            throw DeviceApiError.gone(message: "deleted")
        }

        _ = try await coordinator.sync(open: true)

        // Close SQLite handles right before 410 arrives to simulate SQLite write failure during tombstoning
        await api.setSyncHandler { _, _, _ in
            await outbox.close()
            await state.close()
            throw DeviceApiError.gone(message: "deleted")
        }

        do {
            _ = try await coordinator.sync(open: true)
            XCTFail("Expected 410 Gone")
        } catch let error as DeviceApiError {
            guard case .gone = error else { return XCTFail("Expected gone") }
        }

        // In-memory state must be wiped & tombstoned, and subsequent calls blocked with zero network calls!
        let snap = await coordinator.currentState()
        XCTAssertTrue(snap.isTombstoned)
        XCTAssertNil(snap.facts)

        let callsBefore = await api.syncRequests.count
        do {
            _ = try await coordinator.sync(open: true)
            XCTFail("Expected tombstoned error")
        } catch let error as DeviceSyncError {
            XCTAssertEqual(error, .tombstoned)
        }
        let callsAfter = await api.syncRequests.count
        XCTAssertEqual(callsAfter, callsBefore)
    }

    func testStalePreviousRegionSpendDoesNotOverwriteDestinationRegionFacts() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "user_1")
        defer { Task { await outbox.close(); await state.close() } }

        let oldHome = URL(string: "https://us.sdk.nuxie.ai")!
        let newHome = URL(string: "https://eu.sdk.nuxie.ai")!

        // Seed Region A state (facts rev 100)
        await api.setSyncHandler { _, _, attempt in
            switch attempt {
            case 0:
                return DeviceSyncResponse(
                    taken: 0,
                    now: Date(),
                    id: "user_1",
                    heard: nil,
                    revision: 100,
                    records: [],
                    answers: [:],
                    facts: DeviceFacts(revision: 100),
                    home: oldHome.absoluteString
                )
            case 1:
                throw DeviceApiError.moved(region: 2, home: newHome, message: "moved")
            default:
                return DeviceSyncResponse(
                    taken: 0,
                    now: Date(),
                    id: "user_1",
                    heard: nil,
                    revision: 2,
                    records: [],
                    answers: [:],
                    facts: DeviceFacts(
                        revision: 2,
                        access: ["credits": DeviceFactAccess(ends: nil, changed: Date(), balance: 50, unlimited: false)]
                    ),
                    home: newHome.absoluteString
                )
            }
        }
        _ = try await coordinator.sync(open: true)

        let spendStarted = expectation(description: "old region spend in flight")
        let releaseSpend = AsyncGate()

        await api.setSpendHandler { req, _, _ in
            spendStarted.fulfill()
            await releaseSpend.wait()
            // Late Region A response carries higher revision 101!
            return DeviceSpendResponse(
                now: Date(),
                operation: req.operation,
                feature: req.feature,
                amount: req.amount,
                spent: true,
                balance: 999,
                unlimited: false,
                facts: DeviceFacts(
                    revision: 101,
                    access: ["credits": DeviceFactAccess(ends: nil, changed: Date(), balance: 999, unlimited: false)]
                )
            )
        }

        let staleSpendTask = Task {
            try await coordinator.spend(feature: "credits", amount: 1, operation: "op_region_a")
        }
        await fulfillment(of: [spendStarted], timeout: 2.0)

        // Concurrent sync hits 421 -> moves to Region B -> accepts Region B facts (rev 2, balance 50)
        let movedSnap = try await coordinator.sync(open: true)
        XCTAssertEqual(movedSnap.home, newHome)
        XCTAssertEqual(movedSnap.facts?.revision, 2)

        // Release stale Region A spend (rev 101) — must NOT overwrite Region B rev 2!
        await releaseSpend.open()
        _ = try await staleSpendTask.value

        let finalSnap = await coordinator.currentState()
        XCTAssertEqual(finalSnap.facts?.revision, 2)
        XCTAssertEqual(finalSnap.facts?.access["credits"]?.balance, 50)
    }

    func testStateStoreTombstoneAloneBlocksTrafficAndReconcilesOutbox() async throws {
        let outboxURL = tempDir.appendingPathComponent("reconcile_outbox.db")
        let stateURL = tempDir.appendingPathComponent("reconcile_state.db")

        // Simulate partial persistence on a prior run: stateStore tombstoned, outbox NOT tombstoned.
        do {
            let outbox = try DeviceOutboxStore(databaseURL: outboxURL, initialDistinctId: "user_deleted")
            let state = try DeviceStateStore(databaseURL: stateURL)
            _ = try await state.wipeForGone()
            await outbox.close()
            await state.close()
        }

        let api = MockDeviceApi()
        let outbox = try DeviceOutboxStore(databaseURL: outboxURL)
        let state = try DeviceStateStore(databaseURL: stateURL)
        defer { Task { await outbox.close(); await state.close() } }
        let coordinator = DeviceSyncCoordinator(api: api, outbox: outbox, stateStore: state)

        do {
            _ = try await coordinator.trackEvent(id: "e_blocked", name: "should_block")
            XCTFail("Expected DeviceSyncError.tombstoned")
        } catch let error as DeviceSyncError {
            XCTAssertEqual(error, .tombstoned)
        }

        do {
            _ = try await coordinator.flushEvents()
            XCTFail("Expected DeviceSyncError.tombstoned")
        } catch let error as DeviceSyncError {
            XCTAssertEqual(error, .tombstoned)
        }

        // Outbox must now be reconciled as tombstoned too, with zero network calls made.
        let outboxTombstoned = try await outbox.isTombstoned()
        XCTAssertTrue(outboxTombstoned)
        let eventsSent = await api.eventsRequests.count
        let syncsSent = await api.syncRequests.count
        XCTAssertEqual(eventsSent, 0)
        XCTAssertEqual(syncsSent, 0)
    }

    func testForegroundLoopsDoNotRetainCoordinatorWhenCallerReleasesReference() async throws {
        let config = DeviceSyncCoordinatorConfiguration(
            heartbeatInterval: 60,
            waitReconnectBaseDelay: 0.05,
            waitReconnectMaxDelay: 1
        )
        let api = MockDeviceApi()
        let outbox = try DeviceOutboxStore(
            databaseURL: tempDir.appendingPathComponent("deinit_outbox.db"),
            initialDistinctId: "anon_deinit"
        )
        let state = try DeviceStateStore(
            databaseURL: tempDir.appendingPathComponent("deinit_state.db")
        )
        defer { Task { await outbox.close(); await state.close() } }

        let waitStarted = expectation(description: "wait long-poll active")
        await api.setWaitHandler { _, _, _, _ in
            waitStarted.fulfill()
            try await Task.sleep(nanoseconds: 10_000_000_000)
            return DeviceWaitResponse(changed: false)
        }

        weak var weakCoordinator: DeviceSyncCoordinator?
        do {
            let coordinator = DeviceSyncCoordinator(
                api: api,
                outbox: outbox,
                stateStore: state,
                configuration: config
            )
            weakCoordinator = coordinator
            _ = try await coordinator.sync(open: true)
            await coordinator.startForeground()
            await fulfillment(of: [waitStarted], timeout: 2.0)
            // Intentionally drop `coordinator` WITHOUT calling `stopForeground()`
        }

        // Give the runtime a brief slice to release any transient task captures and deinit.
        for _ in 0..<20 {
            if weakCoordinator == nil { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertNil(weakCoordinator, "Foreground loops must not retain DeviceSyncCoordinator across sleeps/long-polls")
    }

    // MARK: - Foreground Presence (`GET /v1/wait` & `still_open` Heartbeat)

    func testForegroundWaitWakeTriggersImmediateSyncAndStopsCleanlyOnBackground() async throws {
        let config = DeviceSyncCoordinatorConfiguration(
            heartbeatInterval: 60, // keep heartbeat out of the way in this test
            waitReconnectBaseDelay: 0.02,
            waitReconnectMaxDelay: 0.1
        )
        let (api, outbox, state, coordinator) = try makeStack(config: config)
        defer { Task { await outbox.close(); await state.close() } }

        let wakeSyncedExpectation = expectation(description: "wait wake triggers sync")
        let revBox = SendableBox<Int64>(0)

        await api.setSyncHandler { req, _, attempt in
            let nextRev = Int64(attempt + 1)
            revBox.set(nextRev)
            if nextRev >= 2 {
                wakeSyncedExpectation.fulfill()
            }
            return DeviceSyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: "anon_1",
                heard: nil,
                revision: nextRev,
                records: [],
                answers: [:]
            )
        }

        await api.setWaitHandler { _, revision, _, attempt in
            if attempt == 0 {
                // First wait immediately wakes with changed: true
                XCTAssertEqual(revision, 1)
                return DeviceWaitResponse(changed: true)
            }
            // Subsequent waits hang until cancelled by stopForeground()
            try await Task.sleep(nanoseconds: 10_000_000_000)
            return DeviceWaitResponse(changed: false)
        }

        await coordinator.startForeground()
        await fulfillment(of: [wakeSyncedExpectation], timeout: 3.0)

        await coordinator.stopForeground()
        let waitCountAtStop = await api.waitRequests.count
        XCTAssertGreaterThanOrEqual(waitCountAtStop, 1)

        // Allow brief settle time and verify no further wait requests fire after stopForeground()
        try await Task.sleep(nanoseconds: 100_000_000)
        let waitCountAfterStop = await api.waitRequests.count
        XCTAssertEqual(waitCountAfterStop, waitCountAtStop)
    }

    func testStillOpenPreservesCachedStateAndPublishesUpdatesToSubscribers() async throws {
        let config = DeviceSyncCoordinatorConfiguration(
            heartbeatInterval: 0.05,
            waitReconnectBaseDelay: 5,
            waitReconnectMaxDelay: 10
        )
        let (api, outbox, state, coordinator) = try makeStack(config: config)
        defer { Task { await outbox.close(); await state.close() } }

        let heartbeatExpectation = expectation(description: "heartbeat still_open sync runs")
        let fulfilled = SendableBox<Bool>(false)

        let t0 = Date()
        let cachedRecord = DeviceSyncRecord(experience: "exp_1", id: 1, generation: 0, alive: true, copy: "aabb")
        let cachedAnswer = DevicePlanAnswer(plan: "plan_sha_1", answer: "ccdd")
        let cachedPublished = DevicePublished(tag: "t_1", experiences: [], countedEvents: ["c1"])
        let cachedFacts = DeviceFacts(revision: 9)

        await api.setSyncHandler { _, _, attempt in
            if attempt == 0 {
                return DeviceSyncResponse(
                    taken: 0,
                    now: t0,
                    id: "user_1",
                    heard: t0,
                    revision: 4,
                    records: [cachedRecord],
                    answers: ["exp_1": cachedAnswer],
                    published: cachedPublished,
                    facts: cachedFacts,
                    assetBaseUrl: "https://cdn.nuxie.ai"
                )
            }
            if !fulfilled.get() {
                fulfilled.set(true)
                heartbeatExpectation.fulfill()
            }
            // Still-open shortcut omits records, answers, published, facts; updates top-level asset_base_url
            return DeviceSyncResponse(
                taken: 0,
                now: Date(),
                id: "user_1",
                heard: t0,
                revision: 4,
                records: nil,
                answers: nil,
                published: nil,
                facts: nil,
                assetBaseUrl: "https://cdn-rotated.nuxie.ai"
            )
        }

        await api.setWaitHandler { _, _, _, _ in
            try await Task.sleep(nanoseconds: 10_000_000_000)
            return DeviceWaitResponse(changed: false)
        }

        let updates = await coordinator.stateUpdates(replayCurrent: false)
        let received = SendableBox<[DeviceStateSnapshot]>([])
        let collector = Task {
            for await snap in updates {
                received.mutate { $0.append(snap) }
                if received.get().count >= 2 { break }
            }
        }

        _ = try await coordinator.sync(open: true)
        await coordinator.startForeground()
        await fulfillment(of: [heartbeatExpectation], timeout: 3.0)
        await coordinator.stopForeground()
        _ = await collector.value

        let finalSnap = await coordinator.currentState()
        XCTAssertEqual(finalSnap.records, [cachedRecord])
        XCTAssertEqual(finalSnap.answers, ["exp_1": cachedAnswer])
        XCTAssertEqual(finalSnap.published, cachedPublished)
        XCTAssertEqual(finalSnap.facts, cachedFacts)
        XCTAssertEqual(finalSnap.assetBaseUrl, URL(string: "https://cdn-rotated.nuxie.ai"))
        XCTAssertGreaterThanOrEqual(received.get().count, 2)
    }

    func testSingleFlightSyncDeduplicatesConcurrentCalls() async throws {
        let (api, outbox, state, coordinator) = try makeStack()
        defer { Task { await outbox.close(); await state.close() } }

        await api.setSyncHandler { _, _, _ in
            try await Task.sleep(nanoseconds: 100_000_000)
            return DeviceSyncResponse(
                taken: 0,
                now: Date(),
                id: "anon_1",
                heard: nil,
                revision: 7,
                records: [],
                answers: [:]
            )
        }

        async let s1 = coordinator.sync(open: true)
        async let s2 = coordinator.sync(open: true)
        async let s3 = coordinator.sync(open: true)

        let (r1, r2, r3) = try await (s1, s2, s3)
        XCTAssertEqual(r1.revision, 7)
        XCTAssertEqual(r2.revision, 7)
        XCTAssertEqual(r3.revision, 7)

        let count = await api.syncRequests.count
        XCTAssertEqual(count, 1)
    }

    // MARK: - Round 4 Regression Tests

    func testPendingIdentifyOrResetSyncsBeforePurchaseSpendAndCall() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "anon_1")
        defer { Task { await outbox.close(); await state.close() } }

        // Seed initial state with facts rev 10 so we also verify facts is omitted on identity-change syncs.
        let order = SendableBox<[String]>([])
        await api.setSyncHandler { req, _, _ in
            order.mutate { $0.append("sync:\(req.items.map(\.payload.kindName).joined(separator: ","))") }
            var currentId = "anon_1"
            for item in req.items {
                if case .identify(let id) = item.payload { currentId = id }
                if case .reset(let id) = item.payload { currentId = id }
            }
            return DeviceSyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: currentId,
                heard: nil,
                revision: 1,
                records: [],
                answers: [:],
                facts: DeviceFacts(revision: 10)
            )
        }
        _ = try await coordinator.sync(open: true)
        order.set([])

        await api.setPurchaseHandler { _, _, _ in
            order.mutate { $0.append("purchase") }
            return DevicePurchaseResponse(now: Date(), facts: DeviceFacts(revision: 11))
        }
        await api.setSpendHandler { req, _, _ in
            order.mutate { $0.append("spend") }
            return DeviceSpendResponse(
                now: Date(),
                operation: req.operation,
                feature: req.feature,
                amount: req.amount,
                spent: true,
                balance: 5,
                unlimited: false,
                facts: DeviceFacts(revision: 2)
            )
        }
        await api.setCallHandler { _, _, _ in
            order.mutate { $0.append("call") }
            return DeviceCallResponse(now: Date(), asked: "aa", statusCode: 200)
        }

        _ = try await coordinator.identify(distinctId: "user_B")
        _ = try await coordinator.submitPurchase(transactionJwt: "jwt_b", reason: .purchase)

        _ = try await coordinator.resetIdentity(newAnonymousId: "anon_2")
        _ = try await coordinator.spend(feature: "credits", amount: 1, operation: "op_anon2")

        _ = try await coordinator.identify(distinctId: "user_C")
        _ = try await coordinator.call(
            experience: "exp_1",
            callId: DeviceCallId(record: 1, generation: 0, counter: 1),
            send: "go"
        )

        XCTAssertEqual(
            order.get(),
            [
                "sync:identify", "purchase",
                "sync:reset", "spend",
                "sync:identify", "call",
            ]
        )

        // Verify identity-change syncs omitted the previous person's facts revision
        let syncCalls = await api.syncRequests
        XCTAssertEqual(syncCalls.count, 4)
        XCTAssertNil(syncCalls[1].0.facts)
        XCTAssertNil(syncCalls[2].0.facts)
        XCTAssertNil(syncCalls[3].0.facts)
    }

    func testInitialSyncCrossIdentitySpendCannotOverwriteNewUserFacts() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "anon_1")
        defer { Task { await outbox.close(); await state.close() } }

        let spendStarted = expectation(description: "initial spend in flight")
        let releaseSpend = AsyncGate()

        await api.setSpendHandler { req, _, _ in
            spendStarted.fulfill()
            await releaseSpend.wait()
            return DeviceSpendResponse(
                now: Date(),
                operation: req.operation,
                feature: req.feature,
                amount: req.amount,
                spent: true,
                balance: 999,
                unlimited: false,
                facts: DeviceFacts(
                    revision: 50,
                    access: ["credits": DeviceFactAccess(ends: nil, changed: Date(), balance: 999, unlimited: false)]
                )
            )
        }

        // Start spend BEFORE any sync has run (state.distinctId == nil)
        let spendTask = Task {
            try await coordinator.spend(feature: "credits", amount: 1, operation: "op_init")
        }
        await fulfillment(of: [spendStarted], timeout: 2.0)

        // Concurrently a sync resolves server-side identity to user_B (lower facts revision 1)
        await api.setSyncHandler { req, _, _ in
            DeviceSyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: "user_B",
                heard: nil,
                revision: 1,
                records: [],
                answers: [:],
                facts: DeviceFacts(
                    revision: 1,
                    access: ["credits": DeviceFactAccess(ends: nil, changed: Date(), balance: 10, unlimited: false)]
                )
            )
        }
        let syncedB = try await coordinator.sync(open: true)
        XCTAssertEqual(syncedB.distinctId, "user_B")
        XCTAssertEqual(syncedB.facts?.revision, 1)

        // Now release anon_1's stale spend (rev 50) — must NOT overwrite user_B's rev 1!
        await releaseSpend.open()
        _ = try await spendTask.value

        let finalSnap = await coordinator.currentState()
        XCTAssertEqual(finalSnap.distinctId, "user_B")
        XCTAssertEqual(finalSnap.facts?.revision, 1)
        XCTAssertEqual(finalSnap.facts?.access["credits"]?.balance, 10)
    }

    func testInitialSpendBeforeFirstSyncDoesNotBlockLowerRevisionUserBFacts() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "anon_1")
        defer { Task { await outbox.close(); await state.close() } }

        await api.setSpendHandler { req, _, _ in
            DeviceSpendResponse(
                now: Date(),
                operation: req.operation,
                feature: req.feature,
                amount: req.amount,
                spent: true,
                balance: 999,
                unlimited: false,
                facts: DeviceFacts(
                    revision: 50,
                    access: ["credits": DeviceFactAccess(ends: nil, changed: Date(), balance: 999, unlimited: false)]
                )
            )
        }

        // Spend completes BEFORE any sync has run (state.distinctId is still nil, factsDistinctId == "anon_1")
        _ = try await coordinator.spend(feature: "credits", amount: 1, operation: "op_before_sync")
        let afterSpend = await coordinator.currentState()
        XCTAssertNil(afterSpend.distinctId)
        XCTAssertEqual(afterSpend.facts?.revision, 50)
        XCTAssertEqual(afterSpend.factsDistinctId, "anon_1")

        // First sync identifies as user_B whose facts revision is 1 (< 50)
        await api.setSyncHandler { req, _, _ in
            DeviceSyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: "user_B",
                heard: nil,
                revision: 1,
                records: [],
                answers: [:],
                facts: DeviceFacts(
                    revision: 1,
                    access: ["credits": DeviceFactAccess(ends: nil, changed: Date(), balance: 10, unlimited: false)]
                )
            )
        }
        _ = try await coordinator.identify(distinctId: "user_B")
        let syncedB = try await coordinator.sync(open: true)
        XCTAssertEqual(syncedB.distinctId, "user_B")
        XCTAssertEqual(syncedB.facts?.revision, 1)
        XCTAssertEqual(syncedB.facts?.access["credits"]?.balance, 10)
        XCTAssertEqual(syncedB.factsDistinctId, "user_B")
    }

    func testEventsTrackedBeforePublishedAreReconciledAndCountedPreservingIdentityOrder() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "anon_1")
        defer { Task { await outbox.close(); await state.close() } }

        let published = DevicePublished(
            tag: "pub_v1",
            experiences: [],
            countedEvents: ["paywall_hit"]
        )

        // Track events BEFORE first sync/published arrives, followed by identify("user_B")
        _ = try await coordinator.trackEvent(id: "ev_1", name: "paywall_hit")
        _ = try await coordinator.trackEvent(id: "ev_2", name: "plain_click")
        _ = try await coordinator.identify(distinctId: "user_B")

        let wireLog = SendableBox<[String]>([])
        await api.setSyncHandler { req, _, _ in
            wireLog.mutate { $0.append("sync:\(req.items.map(\.payload.kindName).joined(separator: ","))") }
            return DeviceSyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: req.items.isEmpty ? "anon_1" : "user_B",
                heard: nil,
                revision: req.items.isEmpty ? 1 : 2,
                records: [],
                answers: [:],
                published: req.published == nil ? published : nil
            )
        }
        await api.setEventsHandler { req, _ in
            wireLog.mutate { $0.append("events:\(req.events.map(\.event).joined(separator: ","))") }
            return DeviceEventsBatchResponse(accepted: req.events.count, now: Date())
        }

        let flushed = try await coordinator.flushEvents()
        XCTAssertEqual(flushed, 2)

        // 1. Bootstrap empty sync fetches `published` without sending `identify` or losing `edge_events`
        // 2. Edge events drain to `/v1/events`
        // 3. Reconciled counted `paywall_hit` (`edge_sent: true`) is spliced BEFORE `identify("user_B")`!
        XCTAssertEqual(wireLog.get(), ["sync:", "events:paywall_hit,plain_click", "sync:event,identify"])

        let syncCalls = await api.syncRequests
        XCTAssertEqual(syncCalls.count, 2)
        XCTAssertTrue(syncCalls[0].0.items.isEmpty)
        XCTAssertEqual(syncCalls[1].0.items.count, 2)
        if case .event(let name, _, _, let edgeSent) = syncCalls[1].0.items[0].payload {
            XCTAssertEqual(name, "paywall_hit")
            XCTAssertTrue(edgeSent)
        } else {
            XCTFail("Expected spliced counted event at index 0")
        }
        if case .identify(let id) = syncCalls[1].0.items[1].payload {
            XCTAssertEqual(id, "user_B")
        } else {
            XCTFail("Expected identify at index 1")
        }
    }

    func testWaitHonorsRetryAfterExceedingWaitReconnectMaxDelay() async throws {
        let config = DeviceSyncCoordinatorConfiguration(
            heartbeatInterval: 60,
            waitReconnectBaseDelay: 0.02,
            waitReconnectMaxDelay: 0.05
        )
        let (api, outbox, state, coordinator) = try makeStack(config: config)
        defer { Task { await outbox.close(); await state.close() } }

        _ = try await coordinator.sync(open: true)

        let secondAttemptExpectation = expectation(description: "second wait attempt after Retry-After")
        let firstAttemptTime = SendableBox<Date?>(nil)
        let secondAttemptTime = SendableBox<Date?>(nil)

        await api.setWaitHandler { _, _, _, attempt in
            if attempt == 0 {
                firstAttemptTime.set(Date())
                throw DeviceApiError.rateLimited(retryAfter: 0.25, message: "slow down")
            }
            if attempt == 1 {
                secondAttemptTime.set(Date())
                secondAttemptExpectation.fulfill()
            }
            try await Task.sleep(nanoseconds: 10_000_000_000)
            return DeviceWaitResponse(changed: false)
        }

        await coordinator.startForeground()
        await fulfillment(of: [secondAttemptExpectation], timeout: 3.0)
        await coordinator.stopForeground()

        let t0 = try XCTUnwrap(firstAttemptTime.get())
        let t1 = try XCTUnwrap(secondAttemptTime.get())
        let elapsed = t1.timeIntervalSince(t0)
        // Must honor Retry-After (0.25s) instead of clamping to waitReconnectMaxDelay (0.05s)
        XCTAssertGreaterThanOrEqual(elapsed, 0.20)
    }

    // MARK: - Round 5 Regression Tests

    func testReconcilesUnclassifiedEdgeEventsAgainstAlreadyCachedPublishedOnReopen() async throws {
        let outboxURL = tempDir.appendingPathComponent("crash_reconcile_outbox.db")
        let stateURL = tempDir.appendingPathComponent("crash_reconcile_state.db")

        let published = DevicePublished(
            tag: "pub_cached",
            experiences: [],
            countedEvents: ["paywall_hit"]
        )

        // Simulate a crash after `published` was persisted to DeviceStateStore but before
        // unclassified edge_events in DeviceOutboxStore were reconciled.
        do {
            let outbox = try DeviceOutboxStore(databaseURL: outboxURL, initialDistinctId: "anon_1")
            let state = try DeviceStateStore(databaseURL: stateURL)
            _ = try await outbox.enqueueDualLaneEvent(
                id: "ev_unclassified",
                name: "paywall_hit",
                at: Date(),
                isCounted: false,
                classifiedWithPublished: false,
                routeDirectlyToSync: false
            )
            _ = try await state.applyPublished(published)
            await outbox.close()
            await state.close()
        }

        let api = MockDeviceApi()
        let outbox = try DeviceOutboxStore(databaseURL: outboxURL)
        let state = try DeviceStateStore(databaseURL: stateURL)
        defer { Task { await outbox.close(); await state.close() } }
        let coordinator = DeviceSyncCoordinator(api: api, outbox: outbox, stateStore: state)

        let flushed = try await coordinator.flushEvents()
        XCTAssertEqual(flushed, 1)

        // Event must have been sent to `/v1/events` AND reconciled & counted on `/v1/sync`!
        let eventsCalls = await api.eventsRequests
        XCTAssertEqual(eventsCalls.count, 1)
        XCTAssertEqual(eventsCalls[0].events.map(\.event), ["paywall_hit"])

        let syncCalls = await api.syncRequests
        XCTAssertEqual(syncCalls.count, 1)
        XCTAssertEqual(syncCalls[0].0.items.count, 1)
        if case .event(let name, _, _, let edgeSent) = syncCalls[0].0.items[0].payload {
            XCTAssertEqual(name, "paywall_hit")
            XCTAssertTrue(edgeSent)
        } else {
            XCTFail("Expected reconciled counted event on /v1/sync")
        }
    }

    func testFailedFallbackPromotionLeavesEdgeDrainBarrierIntact() async throws {
        let outboxURL = tempDir.appendingPathComponent("failed_promo_outbox.db")
        let stateURL = tempDir.appendingPathComponent("failed_promo_state.db")

        let api = MockDeviceApi()
        let outbox = try DeviceOutboxStore(databaseURL: outboxURL, initialDistinctId: "anon_1")
        let state = try DeviceStateStore(databaseURL: stateURL)
        let coordinator = DeviceSyncCoordinator(api: api, outbox: outbox, stateStore: state)

        _ = try await coordinator.trackEvent(id: "ev_pre_id", name: "before_identify")
        _ = try await coordinator.identify(distinctId: "user_B")

        // Simulate `/v1/events` returning 404 right as outbox persistence fails (closed handle).
        await api.setEventsHandler { _, _ in
            await outbox.close()
            throw DeviceApiError.notFound(message: "not found")
        }

        do {
            _ = try await coordinator.flushEvents()
            XCTFail("Expected outbox error when promotion fails")
        } catch {
            // Expected failure during promoteAllEdgeEventsToSync()
        }

        // Session must NOT have switched to single-lane mode because promotion failed.
        let unsupported = await coordinator.eventsEndpointUnsupported
        XCTAssertFalse(unsupported)

        // Also verify on reopen that the barrier still promotes `before_identify` BEFORE `identify("user_B")`.
        let reopenedOutbox = try DeviceOutboxStore(databaseURL: outboxURL)
        defer { Task { await reopenedOutbox.close(); await state.close() } }
        let recoveredCoordinator = DeviceSyncCoordinator(api: api, outbox: reopenedOutbox, stateStore: state)
        await api.setEventsHandler { _, _ in
            throw DeviceApiError.notFound(message: "not found")
        }
        _ = try await recoveredCoordinator.sync(open: true)

        let syncCalls = await api.syncRequests
        let itemSync = try XCTUnwrap(syncCalls.last?.0.items)
        XCTAssertEqual(itemSync.count, 2)
        if case .event(let name, _, _, let edgeSent) = itemSync[0].payload {
            XCTAssertEqual(name, "before_identify")
            XCTAssertFalse(edgeSent)
        } else {
            XCTFail("Expected before_identify promoted BEFORE identify")
        }
        if case .identify(let id) = itemSync[1].payload {
            XCTAssertEqual(id, "user_B")
        } else {
            XCTFail("Expected identify second")
        }
    }

    func testReconcilePreservesCaptureOrderAcrossCountedAndPlainEventsOn404Fallback() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "anon_1")
        defer { Task { await outbox.close(); await state.close() } }

        let published = DevicePublished(
            tag: "pub_order",
            experiences: [],
            countedEvents: ["counted_middle"]
        )
        await api.setPublishedHandler { _, _ in
            .modified(published, etag: "pub_order")
        }

        // Capture plain_before -> counted_middle -> plain_after -> identify BEFORE published arrives.
        _ = try await coordinator.trackEvent(id: "e1", name: "plain_before")
        _ = try await coordinator.trackEvent(id: "e2", name: "counted_middle")
        _ = try await coordinator.trackEvent(id: "e3", name: "plain_after")
        _ = try await coordinator.identify(distinctId: "user_B")

        // Fetching published reconciles `counted_middle` into sync_items without draining edge_events.
        _ = try await coordinator.fetchPublished()

        // Subsequent `/v1/events` 404 promotes remaining edge_events to `/v1/sync`.
        await api.setEventsHandler { _, _ in
            throw DeviceApiError.notFound(message: "not found")
        }
        let flushed = try await coordinator.flushEvents()
        XCTAssertEqual(flushed, 3)

        let syncCalls = await api.syncRequests
        XCTAssertEqual(syncCalls.count, 1)
        let items = syncCalls[0].0.items
        XCTAssertEqual(items.count, 4)
        XCTAssertEqual(items.map(\.n), [1, 2, 3, 4])

        let summary: [String] = items.map { item in
            switch item.payload {
            case .event(let name, _, _, let edgeSent):
                return "event:\(name):\(edgeSent)"
            case .identify(let id):
                return "identify:\(id)"
            default:
                return item.payload.kindName
            }
        }
        XCTAssertEqual(
            summary,
            [
                "event:plain_before:false",
                "event:counted_middle:false",
                "event:plain_after:false",
                "identify:user_B",
            ]
        )
    }

    func testWaitWakeSyncFailureHonorsRetryAfterAndGrowsBackoff() async throws {
        let config = DeviceSyncCoordinatorConfiguration(
            heartbeatInterval: 60,
            waitReconnectBaseDelay: 0.03,
            waitReconnectMaxDelay: 0.5
        )
        let (api, outbox, state, coordinator) = try makeStack(config: config)
        defer { Task { await outbox.close(); await state.close() } }

        let thirdSyncExpectation = expectation(description: "third sync attempt after Retry-After")
        let syncTimestamps = SendableBox<[Date]>([])

        await api.setSyncHandler { req, _, attempt in
            if attempt == 0 {
                return DeviceSyncResponse(
                    taken: 0,
                    now: Date(),
                    id: "anon_1",
                    heard: nil,
                    revision: 1,
                    records: [],
                    answers: [:]
                )
            }
            syncTimestamps.mutate { $0.append(Date()) }
            if attempt == 1 {
                throw DeviceApiError.rateLimited(retryAfter: 0.25, message: "slow down")
            }
            if attempt == 2 {
                thirdSyncExpectation.fulfill()
            }
            return DeviceSyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: "anon_1",
                heard: nil,
                revision: 2,
                records: [],
                answers: [:]
            )
        }

        await api.setWaitHandler { _, revision, _, _ in
            if revision == 1 {
                return DeviceWaitResponse(changed: true)
            }
            try await Task.sleep(nanoseconds: 10_000_000_000)
            return DeviceWaitResponse(changed: false)
        }

        // Seed revision 1, then start foreground loop
        _ = try await coordinator.sync(open: true)
        await coordinator.startForeground()
        await fulfillment(of: [thirdSyncExpectation], timeout: 3.0)
        await coordinator.stopForeground()

        let times = syncTimestamps.get()
        XCTAssertGreaterThanOrEqual(times.count, 2)
        let retryGap = times[1].timeIntervalSince(times[0])
        // Wake-triggered sync failed with Retry-After: 0.25s; must NOT retry immediately at baseBackoff (0.03s).
        XCTAssertGreaterThanOrEqual(retryGap, 0.20)
    }

    // MARK: - Round 6 Regression Tests

    func testInterruptedInstallResetReconcilesMismatchedStateStoreOfflineAndFencesFailures() async throws {
        let outboxURL = tempDir.appendingPathComponent("reset_crash_outbox.db")
        let stateURL = tempDir.appendingPathComponent("reset_crash_state.db")

        let installA = UUID.v7()
        let installB = UUID.v7()

        // 1. Sync healthy state for install A ("user_A") into both stores
        do {
            let api = MockDeviceApi()
            let outbox = try DeviceOutboxStore(
                databaseURL: outboxURL,
                initialDistinctId: "user_A",
                installId: installA
            )
            let state = try DeviceStateStore(databaseURL: stateURL)
            let coordinator = DeviceSyncCoordinator(api: api, outbox: outbox, stateStore: state)

            await api.setSyncHandler { _, _, _ in
                DeviceSyncResponse(
                    taken: 0,
                    now: Date(),
                    id: "user_A",
                    heard: Date(),
                    revision: 7,
                    records: [DeviceSyncRecord(experience: "exp_a", id: 1, generation: 0, alive: true, copy: "aa")],
                    answers: ["exp_a": DevicePlanAnswer(plan: "p1", answer: "bb")],
                    facts: DeviceFacts(revision: 10)
                )
            }
            let snapA = try await coordinator.sync(open: true)
            XCTAssertEqual(snapA.installId, installA)
            XCTAssertEqual(snapA.distinctId, "user_A")

            // Simulate process crash right after `outbox.resetInstall` commits install B,
            // BEFORE `stateStore.resetForNewInstall` executes!
            _ = try await outbox.resetInstall(newDistinctId: "user_B", newInstallId: installB)
            await outbox.close()
            await state.close()
        }

        // 2. Reopen both DBs into a fresh coordinator and verify offline `currentState()` wipes old account A!
        do {
            let api = MockDeviceApi()
            let outbox = try DeviceOutboxStore(databaseURL: outboxURL)
            let state = try DeviceStateStore(databaseURL: stateURL)
            let coordinator = DeviceSyncCoordinator(api: api, outbox: outbox, stateStore: state)

            let offlineSnap = await coordinator.currentState()
            XCTAssertEqual(offlineSnap.installId, installB)
            XCTAssertNil(offlineSnap.distinctId)
            XCTAssertNil(offlineSnap.facts)
            XCTAssertTrue(offlineSnap.records.isEmpty)
            XCTAssertTrue(offlineSnap.answers.isEmpty)
            let syncsCalled = await api.syncRequests.count
            XCTAssertEqual(syncsCalled, 0)

            // 3. Now simulate a SQLite persistence failure during `resetInstall`:
            // Seed install B state, close `state` handle before `resetInstall(installC)`.
            await api.setSyncHandler { _, _, _ in
                DeviceSyncResponse(
                    taken: 0,
                    now: Date(),
                    id: "user_B",
                    heard: nil,
                    revision: 1,
                    records: [],
                    answers: [:],
                    facts: DeviceFacts(revision: 3)
                )
            }
            _ = try await coordinator.sync(open: true)
            await state.close()

            let installC = UUID.v7()
            do {
                _ = try await coordinator.resetInstall(newDistinctId: "user_C", newInstallId: installC)
                XCTFail("Expected stateStore persistence error when state DB is closed")
            } catch {
                // Expected SQLite failure on stateStore.resetForNewInstall
            }

            // Old user_B state must NOT be exposed in memory, and outbound sync must be fenced!
            let fencedSnap = await coordinator.currentState()
            XCTAssertNil(fencedSnap.distinctId)
            XCTAssertNil(fencedSnap.facts)

            let syncCallsBefore = await api.syncRequests.count
            do {
                _ = try await coordinator.sync(open: true)
                XCTFail("Expected sync to be fenced until stateStore reset persists")
            } catch {
                // Expected fence error
            }
            let syncCallsAfter = await api.syncRequests.count
            XCTAssertEqual(syncCallsAfter, syncCallsBefore)
            await outbox.close()
        }
    }

    func testStaleFetchPublishedDoesNotOverwriteNewerSyncPublished() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "anon_1")
        defer { Task { await outbox.close(); await state.close() } }

        let p1 = DevicePublished(tag: "tag_1", experiences: [], countedEvents: ["ev_old"])
        let p2 = DevicePublished(tag: "tag_2", experiences: [], countedEvents: ["ev_old", "ev_new"])
        let p1Stale = DevicePublished(tag: "tag_1_stale", experiences: [], countedEvents: ["ev_old"])

        await api.setSyncHandler { _, _, attempt in
            DeviceSyncResponse(
                taken: 0,
                now: Date(),
                id: "anon_1",
                heard: nil,
                revision: Int64(attempt + 1),
                records: [],
                answers: [:],
                published: attempt == 0 ? p1 : p2
            )
        }

        // Seed P1
        _ = try await coordinator.sync(open: true)

        let fetchStarted = expectation(description: "fetchPublished in flight")
        let releaseFetch = AsyncGate()
        await api.setPublishedHandler { _, _ in
            fetchStarted.fulfill()
            await releaseFetch.wait()
            return .modified(p1Stale, etag: "tag_1_stale")
        }

        let fetchTask = Task {
            try await coordinator.fetchPublished()
        }
        await fulfillment(of: [fetchStarted], timeout: 2.0)

        // Intervening sync installs newer P2 while fetchPublished is still in flight
        let syncedP2 = try await coordinator.sync(open: true)
        XCTAssertEqual(syncedP2.published, p2)

        // Release stale fetchPublished response — must NOT roll back P2!
        await releaseFetch.open()
        let returnedPublished = try await fetchTask.value
        XCTAssertEqual(returnedPublished, p2)

        let finalSnap = await coordinator.currentState()
        XCTAssertEqual(finalSnap.published, p2)

        // Tracking "ev_new" (only in P2) must still be classified as counted!
        let tracked = try await coordinator.trackEvent(id: "ev_after", name: "ev_new")
        XCTAssertNotNil(tracked.syncItem)
    }

    func testHeartbeatSyncHonorsRetryAfterLongerThanHeartbeatInterval() async throws {
        let config = DeviceSyncCoordinatorConfiguration(
            heartbeatInterval: 0.04,
            waitReconnectBaseDelay: 5,
            waitReconnectMaxDelay: 10
        )
        let (api, outbox, state, coordinator) = try makeStack(config: config)
        defer { Task { await outbox.close(); await state.close() } }

        let secondHeartbeatExpectation = expectation(description: "heartbeat retries after Retry-After")
        let heartbeatTimes = SendableBox<[Date]>([])

        await api.setSyncHandler { _, _, attempt in
            if attempt == 0 {
                return DeviceSyncResponse(
                    taken: 0,
                    now: Date(),
                    id: "anon_1",
                    heard: nil,
                    revision: 1,
                    records: [],
                    answers: [:]
                )
            }
            heartbeatTimes.mutate { $0.append(Date()) }
            if attempt == 1 {
                throw DeviceApiError.rateLimited(retryAfter: 0.25, message: "slow down")
            }
            if attempt == 2 {
                secondHeartbeatExpectation.fulfill()
            }
            return DeviceSyncResponse(
                taken: 0,
                now: Date(),
                id: "anon_1",
                heard: nil,
                revision: 1,
                records: nil,
                answers: nil
            )
        }

        await api.setWaitHandler { _, _, _, _ in
            try await Task.sleep(nanoseconds: 10_000_000_000)
            return DeviceWaitResponse(changed: false)
        }

        _ = try await coordinator.sync(open: true)
        await coordinator.startForeground()
        await fulfillment(of: [secondHeartbeatExpectation], timeout: 3.0)
        await coordinator.stopForeground()

        let times = heartbeatTimes.get()
        XCTAssertGreaterThanOrEqual(times.count, 2)
        let retryGap = times[1].timeIntervalSince(times[0])
        // Must honor Retry-After (0.25s) instead of retrying at heartbeatInterval (0.04s)
        XCTAssertGreaterThanOrEqual(retryGap, 0.20)
    }

    // MARK: - Round 7 Regression Tests

    func testCurrentStateAndReplayReconcileOutboxOnlyTombstoneWithoutExposingDeletedState() async throws {
        let outboxURL = tempDir.appendingPathComponent("outbox_tombstone_crash_outbox.db")
        let stateURL = tempDir.appendingPathComponent("outbox_tombstone_crash_state.db")

        let installA = UUID.v7()

        // 1. Persist user A state into both stores, then simulate crash after `outbox.markTombstoned()`
        //    committed but BEFORE `stateStore.wipeForGone()` persisted.
        do {
            let api = MockDeviceApi()
            let outbox = try DeviceOutboxStore(
                databaseURL: outboxURL,
                initialDistinctId: "user_deleted",
                installId: installA
            )
            let state = try DeviceStateStore(databaseURL: stateURL)
            let coordinator = DeviceSyncCoordinator(api: api, outbox: outbox, stateStore: state)

            await api.setSyncHandler { _, _, _ in
                DeviceSyncResponse(
                    taken: 0,
                    now: Date(),
                    id: "user_deleted",
                    heard: Date(),
                    revision: 9,
                    records: [DeviceSyncRecord(experience: "exp_del", id: 1, generation: 0, alive: true, copy: "aa")],
                    answers: ["exp_del": DevicePlanAnswer(plan: "p1", answer: "bb")],
                    facts: DeviceFacts(revision: 42)
                )
            }
            _ = try await coordinator.sync(open: true)

            _ = try await outbox.markTombstoned(ifInstallId: installA)
            await outbox.close()
            await state.close()
        }

        // 2. Reopen into a fresh coordinator: neither `currentState()` nor `stateUpdates(replayCurrent: true)`
        //    may expose user_deleted's facts/records/answers.
        let api = MockDeviceApi()
        let outbox = try DeviceOutboxStore(databaseURL: outboxURL)
        let state = try DeviceStateStore(databaseURL: stateURL)
        defer { Task { await outbox.close(); await state.close() } }
        let coordinator = DeviceSyncCoordinator(api: api, outbox: outbox, stateStore: state)

        let stream = await coordinator.stateUpdates(replayCurrent: true)
        var iterator = stream.makeAsyncIterator()
        let firstReplayed = await iterator.next()
        let replayed = try XCTUnwrap(firstReplayed)
        XCTAssertTrue(replayed.isTombstoned)
        XCTAssertNil(replayed.distinctId)
        XCTAssertNil(replayed.facts)
        XCTAssertTrue(replayed.records.isEmpty)
        XCTAssertTrue(replayed.answers.isEmpty)

        let current = await coordinator.currentState()
        XCTAssertTrue(current.isTombstoned)
        XCTAssertNil(current.facts)
        XCTAssertTrue(current.records.isEmpty)

        // State store must now be durably wiped and tombstoned too
        let persisted = await state.snapshot()
        XCTAssertTrue(persisted.isTombstoned)
        XCTAssertNil(persisted.facts)
    }

    func testConcurrent410GoneAndResetInstallNeverTombstonesFreshInstall() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "user_initial")
        defer { Task { await outbox.close(); await state.close() } }

        for iteration in 0..<60 {
            let freshInstall = UUID.v7()
            let freshUser = "user_fresh_\(iteration)"
            let oldInstall = try await outbox.installState().installId

            let oldInstallString = oldInstall.uuidString.lowercased()
            await api.setSyncHandler { req, _, _ in
                if req.install == oldInstallString {
                    throw DeviceApiError.gone(message: "deleted")
                }
                return DeviceSyncResponse(
                    taken: req.items.last?.n ?? 0,
                    now: Date(),
                    id: freshUser,
                    heard: nil,
                    revision: 1,
                    records: [],
                    answers: [:]
                )
            }

            let goneTask = Task {
                try? await coordinator.sync(open: true)
            }
            if iteration % 3 == 1 {
                try await Task.sleep(nanoseconds: UInt64((iteration % 5) * 10_000))
            }
            let resetInstallState = try await coordinator.resetInstall(
                newDistinctId: freshUser,
                newInstallId: freshInstall
            )
            XCTAssertEqual(resetInstallState.installId, freshInstall)
            _ = await goneTask.value

            let persistedInstall = try await outbox.installState()
            XCTAssertEqual(persistedInstall.installId, freshInstall, "Iteration \(iteration) installId mismatch")
            XCTAssertFalse(persistedInstall.isTombstoned, "Iteration \(iteration) outbox tombstoned fresh install!")

            let snap = await coordinator.currentState()
            XCTAssertFalse(snap.isTombstoned, "Iteration \(iteration) stateStore tombstoned fresh install!")

            let recovered = try await coordinator.sync(open: true)
            XCTAssertEqual(recovered.idOrDistinct, freshUser)
        }
    }

    // MARK: - Round 8 Regression Tests

    func testStatefulRetriesAbortIfIdentityChangesDuring421Redirect() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "user_A")
        defer { Task { await outbox.close(); await state.close() } }

        let newHome = URL(string: "https://eu.sdk.nuxie.ai")!
        await api.setSyncHandler { req, _, _ in
            var id = "user_A"
            for item in req.items {
                if case .identify(let nextId) = item.payload { id = nextId }
            }
            return DeviceSyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: id,
                heard: nil,
                revision: 1,
                records: [],
                answers: [:]
            )
        }
        _ = try await coordinator.sync(open: true)

        let spendStarted = expectation(description: "spend in flight")
        let releaseSpend421 = AsyncGate()
        await api.setSpendHandler { _, _, _ in
            spendStarted.fulfill()
            await releaseSpend421.wait()
            throw DeviceApiError.moved(region: 2, home: newHome, message: "moved")
        }

        let spendTask = Task {
            try await coordinator.spend(feature: "credits", amount: 5, operation: "op_user_a")
        }
        await fulfillment(of: [spendStarted], timeout: 2.0)

        // Identify switches the install to user_B while user_A's spend is awaiting 421;
        // sync waits for the in-flight spend to finish before sending identify on the wire.
        _ = try await coordinator.identify(distinctId: "user_B")
        let syncBTask = Task { try await coordinator.sync(open: true) }

        await releaseSpend421.open()
        do {
            _ = try await spendTask.value
            XCTFail("Expected DeviceSyncError.identityChangedInFlight")
        } catch let error as DeviceSyncError {
            XCTAssertEqual(error, .identityChangedInFlight)
        }
        _ = try await syncBTask.value

        // Spend must NEVER be retried under user_B!
        let spendCalls = await api.spendRequests.count
        XCTAssertEqual(spendCalls, 1)
    }

    func testResetInstallDuringSyncDiscardsStaleSnapshot() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "user_A")
        defer { Task { await outbox.close(); await state.close() } }

        let syncInFlight = expectation(description: "sync in flight")
        let releaseSync = AsyncGate()
        await api.setSyncHandler { _, _, _ in
            syncInFlight.fulfill()
            await releaseSync.wait()
            return DeviceSyncResponse(
                taken: 0,
                now: Date(),
                id: "user_A",
                heard: Date(),
                revision: 5,
                records: [],
                answers: [:],
                facts: DeviceFacts(revision: 99)
            )
        }

        let staleSyncTask = Task {
            try await coordinator.sync(open: true)
        }
        await fulfillment(of: [syncInFlight], timeout: 2.0)

        let installB = UUID.v7()
        _ = try await coordinator.resetInstall(newDistinctId: "user_B", newInstallId: installB)
        await releaseSync.open()

        do {
            _ = try await staleSyncTask.value
            XCTFail("Expected DeviceSyncError.installResetInFlight")
        } catch let error as DeviceSyncError {
            XCTAssertEqual(error, .installResetInFlight)
        }

        let snap = await coordinator.currentState()
        XCTAssertEqual(snap.installId, installB)
        XCTAssertNil(snap.distinctId)
        XCTAssertNil(snap.facts)
    }

    func testBootstrapPublishedReconcilesCountedEventBeforeFreezingLaterSetProperties() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "anon_1")
        defer { Task { await outbox.close(); await state.close() } }

        let published = DevicePublished(
            tag: "pub_v1",
            experiences: [],
            countedEvents: ["trigger"]
        )

        // Capture `trigger` BEFORE `published` arrives, followed by `setProperties`
        _ = try await coordinator.trackEvent(id: "ev_trigger", name: "trigger")
        _ = try await coordinator.setProperties(set: ["tier": AnyCodable("pro")])

        await api.setSyncHandler { req, _, _ in
            DeviceSyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: "anon_1",
                heard: nil,
                revision: req.items.isEmpty ? 1 : 2,
                records: [],
                answers: [:],
                published: req.published == nil ? published : nil
            )
        }

        _ = try await coordinator.sync(open: true)

        let syncCalls = await api.syncRequests
        XCTAssertEqual(syncCalls.count, 2)
        // First sync is an empty bootstrap sync so `.set` is NOT frozen before `trigger` is classified
        XCTAssertTrue(syncCalls[0].0.items.isEmpty)
        // Second sync carries `trigger` (n=1) BEFORE `set` (n=2) in exact capture order!
        XCTAssertEqual(syncCalls[1].0.items.count, 2)
        XCTAssertEqual(syncCalls[1].0.items.map(\.n), [1, 2])
        if case .event(let name, _, _, let edgeSent) = syncCalls[1].0.items[0].payload {
            XCTAssertEqual(name, "trigger")
            XCTAssertTrue(edgeSent)
        } else {
            XCTFail("Expected counted event trigger at n=1")
        }
        if case .set(let setProps, _) = syncCalls[1].0.items[1].payload {
            XCTAssertEqual(setProps["tier"]?.value as? String, "pro")
        } else {
            XCTFail("Expected setProperties at n=2")
        }
    }

    func testFallbackSyncPreservesValueAndEntityIdMetadata() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "anon_1")
        defer { Task { await outbox.close(); await state.close() } }

        await api.setEventsHandler { _, _ in
            throw DeviceApiError.notFound(message: "no edge")
        }

        // Event 1: captured before 404 fallback (promoted from edge_events)
        _ = try await coordinator.trackEvent(
            id: "ev_1",
            name: "purchase_completed",
            properties: ["currency": AnyCodable("USD")],
            value: 99.5,
            entityId: "order-42"
        )
        let flushed1 = try await coordinator.flushEvents()
        XCTAssertEqual(flushed1, 1)

        // Event 2: captured after switching to direct-to-sync mode
        _ = try await coordinator.trackEvent(
            id: "ev_2",
            name: "purchase_completed",
            properties: ["currency": AnyCodable("USD")],
            value: 12.25,
            entityId: "order-43"
        )
        let flushed2 = try await coordinator.flushEvents()
        XCTAssertEqual(flushed2, 1)

        let syncCalls = await api.syncRequests
        let allEventItems = syncCalls.flatMap { $0.0.items }.compactMap { item -> [String: AnyCodable]? in
            if case .event(_, _, let props, let edgeSent) = item.payload {
                XCTAssertFalse(edgeSent)
                return props
            }
            return nil
        }
        XCTAssertEqual(allEventItems.count, 2)
        XCTAssertEqual(allEventItems[0]["value"]?.value as? Double, 99.5)
        XCTAssertEqual(allEventItems[0]["entity_id"]?.value as? String, "order-42")
        XCTAssertEqual(allEventItems[0]["currency"]?.value as? String, "USD")

        XCTAssertEqual(allEventItems[1]["value"]?.value as? Double, 12.25)
        XCTAssertEqual(allEventItems[1]["entity_id"]?.value as? String, "order-43")
    }

    func testFetchPublishedReusesReturnedHttpETagSeparatelyFromPublishedTag() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "anon_1")
        defer { Task { await outbox.close(); await state.close() } }

        let published = DevicePublished(tag: "pub_tag_1", experiences: [], countedEvents: [])
        let httpETag = "\"pub_tag_1:cdn_hash_abc\""

        await api.setPublishedHandler { ifNoneMatch, attempt in
            if attempt == 0 {
                XCTAssertNil(ifNoneMatch)
                return .modified(published, etag: httpETag)
            }
            // Second fetch MUST reuse the HTTP ETag validator, not just `published.tag`!
            XCTAssertEqual(ifNoneMatch, httpETag)
            return .notModified(etag: httpETag)
        }

        let first = try await coordinator.fetchPublished()
        XCTAssertEqual(first, published)
        let second = try await coordinator.fetchPublished()
        XCTAssertEqual(second, published)

        // Meanwhile `POST /v1/sync` must still send `published.tag` (not the raw HTTP ETag).
        _ = try await coordinator.sync(open: true)
        let syncCalls = await api.syncRequests
        XCTAssertEqual(syncCalls.count, 1)
        XCTAssertEqual(syncCalls[0].0.published, "pub_tag_1")
    }

    // MARK: - Round 9 Regression Tests

    func testStateStoreWriteFailureDuringIdentitySyncPreservesPendingIdentifyItem() async throws {
        let outboxURL = tempDir.appendingPathComponent("id_fail_outbox.db")
        let stateURL = tempDir.appendingPathComponent("id_fail_state.db")

        func execSQL(at url: URL, sql: String) throws {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }

        let api = MockDeviceApi()
        let outbox = try DeviceOutboxStore(databaseURL: outboxURL, initialDistinctId: "user_A")
        let state = try DeviceStateStore(databaseURL: stateURL)
        defer { Task { await outbox.close(); await state.close() } }
        let coordinator = DeviceSyncCoordinator(api: api, outbox: outbox, stateStore: state)

        await api.setSyncHandler { req, _, attempt in
            if attempt == 0 {
                return DeviceSyncResponse(
                    taken: 0,
                    now: Date(),
                    id: "user_A",
                    heard: nil,
                    revision: 1,
                    records: [],
                    answers: [:],
                    facts: DeviceFacts(revision: 1)
                )
            }
            return DeviceSyncResponse(
                taken: req.items.last?.n ?? 1,
                now: Date(),
                id: "user_B",
                heard: nil,
                revision: 2,
                records: [],
                answers: [:],
                facts: DeviceFacts(revision: 2)
            )
        }

        _ = try await coordinator.sync(open: true)
        _ = try await coordinator.identify(distinctId: "user_B")

        // Simulate transient disk-full on stateStore during the identity sync
        try execSQL(at: stateURL, sql: """
            CREATE TRIGGER fail_state_update BEFORE UPDATE ON device_state
            BEGIN SELECT RAISE(ABORT, 'disk full'); END;
            """)

        do {
            _ = try await coordinator.sync(open: true)
            XCTFail("Expected stateStore persistence error")
        } catch {
            // Expected failure
        }

        // Identify item must NOT have been prematurely acknowledged/deleted when stateStore failed!
        let stillPending = try await outbox.hasPendingIdentityMutation()
        XCTAssertTrue(stillPending)
        let installAfterFailure = try await outbox.installState()
        XCTAssertEqual(installAfterFailure.lastTaken, 0)
        let stateAfterFailure = await state.snapshot()
        XCTAssertEqual(stateAfterFailure.distinctId, "user_A")

        // Remove transient disk-full error; subsequent spend MUST run repair sync first so
        // stateStore transitions to user_B before spend runs!
        try execSQL(at: stateURL, sql: "DROP TRIGGER fail_state_update;")
        let syncCountBeforeSpend = await api.syncRequests.count
        _ = try await coordinator.spend(feature: "credits", amount: 1, operation: "op_b")
        let syncCountAfterSpend = await api.syncRequests.count
        XCTAssertEqual(syncCountAfterSpend, syncCountBeforeSpend + 1)

        let finalState = await coordinator.currentState()
        XCTAssertEqual(finalState.distinctId, "user_B")
        let pendingAfterRepair = try await outbox.hasPendingIdentityMutation()
        XCTAssertFalse(pendingAfterRepair)
    }

    func testStaleSyncResponseDoesNotOverwriteNewerFetchPublished() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "anon_1")
        defer { Task { await outbox.close(); await state.close() } }

        let oldPub = DevicePublished(tag: "old_tag", experiences: [], countedEvents: [])
        let newPub = DevicePublished(tag: "new_tag", experiences: [], countedEvents: ["new_counted"])

        let syncInFlight = expectation(description: "old sync in flight")
        let releaseSync = AsyncGate()

        await api.setSyncHandler { _, _, _ in
            syncInFlight.fulfill()
            await releaseSync.wait()
            return DeviceSyncResponse(
                taken: 0,
                now: Date(),
                id: "anon_1",
                heard: nil,
                revision: 1,
                records: [],
                answers: [:],
                published: oldPub
            )
        }
        await api.setPublishedHandler { _, _ in
            .modified(newPub, etag: "\"new_etag\"")
        }

        let oldSyncTask = Task {
            try await coordinator.sync(open: true)
        }
        await fulfillment(of: [syncInFlight], timeout: 2.0)

        // Newer publication arrives via fetchPublished while old sync is still in flight
        let fetched = try await coordinator.fetchPublished()
        XCTAssertEqual(fetched, newPub)

        // Release old sync returning oldPub — must NOT roll back newPub!
        await releaseSync.open()
        let afterOldSync = try await oldSyncTask.value
        XCTAssertEqual(afterOldSync.published, newPub)

        // Tracking "new_counted" must still be classified as counted!
        let tracked = try await coordinator.trackEvent(id: "ev_new", name: "new_counted")
        XCTAssertNotNil(tracked.syncItem)
    }

    func testStaleIdentity421DoesNotOverwriteNewUsersHome() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "user_A")
        defer { Task { await outbox.close(); await state.close() } }

        let validHome = URL(string: "https://us.sdk.nuxie.ai")!
        let staleHome = URL(string: "https://old-person.sdk.nuxie.ai")!

        await api.setSyncHandler { req, _, _ in
            var id = "user_A"
            for item in req.items {
                if case .identify(let nextId) = item.payload { id = nextId }
            }
            return DeviceSyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: id,
                heard: nil,
                revision: 1,
                records: [],
                answers: [:],
                home: validHome.absoluteString
            )
        }
        _ = try await coordinator.sync(open: true)

        let spendStarted = expectation(description: "user_A spend in flight")
        let releaseSpend421 = AsyncGate()
        await api.setSpendHandler { _, _, _ in
            spendStarted.fulfill()
            await releaseSpend421.wait()
            throw DeviceApiError.moved(region: 2, home: staleHome, message: "A moved")
        }

        let staleSpendTask = Task {
            try await coordinator.spend(feature: "credits", amount: 1, operation: "op_a")
        }
        await fulfillment(of: [spendStarted], timeout: 2.0)

        // Identify switches to user_B before A's 421 returns
        _ = try await coordinator.identify(distinctId: "user_B")
        let syncBTask = Task { try await coordinator.sync(open: true) }

        await releaseSpend421.open()
        do {
            _ = try await staleSpendTask.value
            XCTFail("Expected identityChangedInFlight")
        } catch let error as DeviceSyncError {
            XCTAssertEqual(error, .identityChangedInFlight)
        }
        _ = try await syncBTask.value

        // user_B's valid home must NOT have been overwritten by user_A's stale 421 redirect!
        let finalSnap = await coordinator.currentState()
        XCTAssertEqual(finalSnap.home, validHome)
    }

    func testTransientTombstonePersistenceFailureRetriesAndPersistsAfterRecovery() async throws {
        let outboxURL = tempDir.appendingPathComponent("retry_tombstone_outbox.db")
        let stateURL = tempDir.appendingPathComponent("retry_tombstone_state.db")

        func execSQL(at url: URL, sql: String) throws {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }

        let api = MockDeviceApi()
        let outbox = try DeviceOutboxStore(databaseURL: outboxURL, initialDistinctId: "user_gone")
        let state = try DeviceStateStore(databaseURL: stateURL)
        let coordinator = DeviceSyncCoordinator(api: api, outbox: outbox, stateStore: state)

        await api.setSyncHandler { _, _, attempt in
            if attempt == 0 {
                return DeviceSyncResponse(
                    taken: 0,
                    now: Date(),
                    id: "user_gone",
                    heard: nil,
                    revision: 1,
                    records: [],
                    answers: [:],
                    facts: DeviceFacts(revision: 5)
                )
            }
            throw DeviceApiError.gone(message: "deleted")
        }
        _ = try await coordinator.sync(open: true)

        // Inject transient SQLite write failures on BOTH databases during 410 handling
        try execSQL(at: outboxURL, sql: """
            CREATE TRIGGER fail_outbox_tombstone BEFORE UPDATE OF tombstoned ON install_meta
            BEGIN SELECT RAISE(ABORT, 'disk full'); END;
            """)
        try execSQL(at: stateURL, sql: """
            CREATE TRIGGER fail_state_tombstone BEFORE UPDATE ON device_state
            BEGIN SELECT RAISE(ABORT, 'disk full'); END;
            """)

        do {
            _ = try await coordinator.sync(open: true)
            XCTFail("Expected 410 Gone")
        } catch let error as DeviceApiError {
            guard case .gone = error else { return XCTFail("Expected gone, got \(error)") }
        }

        // Remove the simulated disk-full condition
        try execSQL(at: outboxURL, sql: "DROP TRIGGER fail_outbox_tombstone;")
        try execSQL(at: stateURL, sql: "DROP TRIGGER fail_state_tombstone;")

        // Next sync attempt remains blocked AND retries durable tombstone persistence to both stores!
        do {
            _ = try await coordinator.sync(open: true)
            XCTFail("Expected DeviceSyncError.tombstoned")
        } catch let error as DeviceSyncError {
            XCTAssertEqual(error, .tombstoned)
        }

        await outbox.close()
        await state.close()

        // Reopen both stores and verify the tombstone was durably persisted after recovery!
        let reopenedOutbox = try DeviceOutboxStore(databaseURL: outboxURL)
        let reopenedState = try DeviceStateStore(databaseURL: stateURL)
        defer { Task { await reopenedOutbox.close(); await reopenedState.close() } }

        let outboxTombstoned = try await reopenedOutbox.isTombstoned()
        let stateTombstoned = await reopenedState.snapshot().isTombstoned
        XCTAssertTrue(outboxTombstoned)
        XCTAssertTrue(stateTombstoned)
    }

    // MARK: - Round 10 Regression Tests

    func testIdentityChangingSyncWaitsForInFlightSpendBeforeSwitchingServerIdentity() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "user_A")
        defer { Task { await outbox.close(); await state.close() } }

        let timeline = SendableBox<[String]>([])
        await api.setSyncHandler { req, _, _ in
            let hasIdentify = req.items.contains {
                if case .identify = $0.payload { return true }
                return false
            }
            if hasIdentify {
                timeline.mutate { $0.append("sync_identify_B") }
            }
            return DeviceSyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: hasIdentify ? "user_B" : "user_A",
                heard: nil,
                revision: 1,
                records: [],
                answers: [:]
            )
        }
        _ = try await coordinator.sync(open: true)

        let spendStarted = expectation(description: "user_A spend active")
        let releaseSpend = AsyncGate()
        await api.setSpendHandler { req, _, _ in
            timeline.mutate { $0.append("spend_A_start") }
            spendStarted.fulfill()
            await releaseSpend.wait()
            timeline.mutate { $0.append("spend_A_end") }
            return DeviceSpendResponse(
                now: Date(),
                operation: req.operation,
                feature: req.feature,
                amount: req.amount,
                spent: true,
                balance: 9,
                unlimited: false
            )
        }

        let spendTask = Task {
            try await coordinator.spend(feature: "credits", amount: 1, operation: "op_a")
        }
        await fulfillment(of: [spendStarted], timeout: 2.0)

        // Queue identify("user_B") and start sync while user_A's spend is still in flight
        _ = try await coordinator.identify(distinctId: "user_B")
        let syncBTask = Task {
            try await coordinator.sync(open: true)
        }

        // Give syncBTask time to hit the barrier — it must NOT send identify_B yet!
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(timeline.get(), ["spend_A_start"])

        // Once user_A's spend completes, syncBTask proceeds and sends identify_B
        await releaseSpend.open()
        _ = try await spendTask.value
        let snapB = try await syncBTask.value
        XCTAssertEqual(snapB.distinctId, "user_B")
        XCTAssertEqual(timeline.get(), ["spend_A_start", "spend_A_end", "sync_identify_B"])
    }

    func testStaleWait421FromPreviousIdentityDoesNotOverwriteNewUsersHome() async throws {
        let config = DeviceSyncCoordinatorConfiguration(
            heartbeatInterval: 60,
            waitReconnectBaseDelay: 0.02,
            waitReconnectMaxDelay: 0.1
        )
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "user_A", config: config)
        defer { Task { await outbox.close(); await state.close() } }

        let validHome = URL(string: "https://us.sdk.nuxie.ai")!
        let staleHome = URL(string: "https://old-user-a.sdk.nuxie.ai")!

        await api.setSyncHandler { req, _, _ in
            var id = "user_A"
            for item in req.items {
                if case .identify(let nextId) = item.payload { id = nextId }
            }
            return DeviceSyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: id,
                heard: nil,
                revision: 1,
                records: [],
                answers: [:],
                home: validHome.absoluteString
            )
        }
        _ = try await coordinator.sync(open: true)

        let firstWaitStarted = expectation(description: "wait for user_A started")
        let secondWaitStarted = expectation(description: "second wait after discarding stale 421")
        let releaseFirstWait = AsyncGate()

        await api.setWaitHandler { _, _, hostOverride, attempt in
            if attempt == 0 {
                firstWaitStarted.fulfill()
                await releaseFirstWait.wait()
                throw DeviceApiError.moved(region: 2, home: staleHome, message: "A moved")
            }
            if attempt == 1 {
                XCTAssertEqual(hostOverride, validHome)
                secondWaitStarted.fulfill()
            }
            try await Task.sleep(nanoseconds: 10_000_000_000)
            return DeviceWaitResponse(changed: false)
        }

        await coordinator.startForeground()
        await fulfillment(of: [firstWaitStarted], timeout: 2.0)

        // Switch install to user_B while user_A's wait is still open
        _ = try await coordinator.identify(distinctId: "user_B")
        _ = try await coordinator.sync(open: true)

        // Release user_A's stale 421 redirect — must be ignored so user_B stays on validHome!
        await releaseFirstWait.open()
        await fulfillment(of: [secondWaitStarted], timeout: 2.0)
        await coordinator.stopForeground()

        let snap = await coordinator.currentState()
        XCTAssertEqual(snap.home, validHome)
    }

    func testStaleSyncAssetBaseUrlDoesNotOverwriteNewerFetchPublishedAssetBaseUrl() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "anon_1")
        defer { Task { await outbox.close(); await state.close() } }

        let oldPub = DevicePublished(tag: "old_tag", experiences: [], countedEvents: [])
        let newPub = DevicePublished(
            tag: "new_tag",
            experiences: [],
            countedEvents: [],
            assetBaseUrl: "https://new-cdn.nuxie.ai"
        )

        let syncInFlight = expectation(description: "old sync in flight")
        let releaseSync = AsyncGate()

        await api.setSyncHandler { _, _, _ in
            syncInFlight.fulfill()
            await releaseSync.wait()
            return DeviceSyncResponse(
                taken: 0,
                now: Date(),
                id: "anon_1",
                heard: nil,
                revision: 1,
                records: [],
                answers: [:],
                published: oldPub,
                assetBaseUrl: "https://old-cdn.nuxie.ai"
            )
        }
        await api.setPublishedHandler { _, _ in
            .modified(newPub, etag: "\"new_etag\"")
        }

        let oldSyncTask = Task {
            try await coordinator.sync(open: true)
        }
        await fulfillment(of: [syncInFlight], timeout: 2.0)

        // Newer fetchPublished installs newPub AND new-cdn while old sync is in flight
        _ = try await coordinator.fetchPublished()
        let midSnap = await coordinator.currentState()
        XCTAssertEqual(midSnap.assetBaseUrl, URL(string: "https://new-cdn.nuxie.ai"))

        // Old sync finishes with old-cdn — must NOT roll back new-cdn!
        await releaseSync.open()
        let finalSnap = try await oldSyncTask.value
        XCTAssertEqual(finalSnap.published, newPub)
        XCTAssertEqual(finalSnap.assetBaseUrl, URL(string: "https://new-cdn.nuxie.ai"))
    }

    // MARK: - Round 11 Regression Tests

    func testIdentitySyncRechecksStatefulBarrierAfterHaveProviderAwait() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "user_A")
        defer { Task { await outbox.close(); await state.close() } }

        let timeline = SendableBox<[String]>([])
        await api.setSyncHandler { req, _, _ in
            let hasIdentify = req.items.contains {
                if case .identify = $0.payload { return true }
                return false
            }
            if hasIdentify {
                timeline.mutate { $0.append("sync_identify_B") }
            }
            return DeviceSyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: hasIdentify ? "user_B" : "user_A",
                heard: nil,
                revision: 1,
                records: [],
                answers: [:]
            )
        }
        _ = try await coordinator.sync(open: true)

        let haveEntered = expectation(description: "haveProvider suspended")
        let haveFulfilled = SendableBox<Bool>(false)
        let releaseHave = AsyncGate()

        let syncTask = Task {
            try await coordinator.sync(open: true) {
                if !haveFulfilled.get() {
                    haveFulfilled.set(true)
                    haveEntered.fulfill()
                }
                await releaseHave.wait()
                return []
            }
        }
        await fulfillment(of: [haveEntered], timeout: 2.0)

        // While sync is suspended inside haveProvider (AFTER the early barrier check):
        // 1) Start user_A's spend, 2) Queue identify("user_B"), 3) Release haveProvider!
        let spendStarted = expectation(description: "spend active")
        let releaseSpend = AsyncGate()
        await api.setSpendHandler { req, _, _ in
            timeline.mutate { $0.append("spend_A_start") }
            spendStarted.fulfill()
            await releaseSpend.wait()
            timeline.mutate { $0.append("spend_A_end") }
            return DeviceSpendResponse(
                now: Date(),
                operation: req.operation,
                feature: req.feature,
                amount: req.amount,
                spent: true,
                balance: 5,
                unlimited: false
            )
        }

        let spendTask = Task {
            try await coordinator.spend(feature: "credits", amount: 1, operation: "op_a_mid_have")
        }
        await fulfillment(of: [spendStarted], timeout: 2.0)

        _ = try await coordinator.identify(distinctId: "user_B")
        await releaseHave.open()

        // Even after haveProvider releases and batch selection sees identify("user_B"),
        // the final barrier right before api.sync must hold until spend_A finishes!
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(timeline.get(), ["spend_A_start"])

        await releaseSpend.open()
        _ = try await spendTask.value
        let snapB = try await syncTask.value
        XCTAssertEqual(snapB.distinctId, "user_B")
        XCTAssertEqual(timeline.get(), ["spend_A_start", "spend_A_end", "sync_identify_B"])
    }

    func testFlushEventsSyncsAlreadyClassifiedCountedAndSetItems() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "anon_1")
        defer { Task { await outbox.close(); await state.close() } }

        // Publication is ALREADY cached before tracking
        let published = DevicePublished(
            tag: "pub_cached",
            experiences: [],
            countedEvents: ["counted_ev"]
        )
        _ = try await state.applyPublished(published)

        _ = try await coordinator.trackEvent(id: "e1", name: "counted_ev")
        _ = try await coordinator.trackEvent(
            id: "e2",
            name: "plain_with_set",
            properties: ["$set": AnyCodable(["tier": "pro"])]
        )

        let flushed = try await coordinator.flushEvents()
        XCTAssertEqual(flushed, 2)

        // Both Edge `/v1/events` AND sync-lane event/set items must have been drained!
        let eventsCalls = await api.eventsRequests
        XCTAssertEqual(eventsCalls.count, 1)
        XCTAssertEqual(eventsCalls[0].events.map(\.event), ["counted_ev", "plain_with_set"])

        let syncCalls = await api.syncRequests
        XCTAssertEqual(syncCalls.count, 1)
        XCTAssertEqual(syncCalls[0].0.items.count, 2)
        let pendingSync = try await outbox.pendingSyncItemCount()
        let pendingEdge = try await outbox.pendingEdgeEventCount()
        XCTAssertEqual(pendingSync, 0)
        XCTAssertEqual(pendingEdge, 0)
    }

    func testSupersededRegionalRedirectDoesNotOverwriteNewerHomeAndRetriesAgainstCurrentHome() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "user_1")
        defer { Task { await outbox.close(); await state.close() } }

        let homeA = URL(string: "https://a.sdk.nuxie.ai")!
        let homeB = URL(string: "https://b.sdk.nuxie.ai")!
        let homeC = URL(string: "https://c.sdk.nuxie.ai")!

        await api.setSyncHandler { _, _, attempt in
            switch attempt {
            case 0:
                return DeviceSyncResponse(
                    taken: 0,
                    now: Date(),
                    id: "user_1",
                    heard: nil,
                    revision: 1,
                    records: [],
                    answers: [:],
                    home: homeA.absoluteString
                )
            case 1:
                throw DeviceApiError.moved(region: 2, home: homeC, message: "moved to C")
            default:
                return DeviceSyncResponse(
                    taken: 0,
                    now: Date(),
                    id: "user_1",
                    heard: nil,
                    revision: 2,
                    records: [],
                    answers: [:],
                    facts: DeviceFacts(revision: 3),
                    home: homeC.absoluteString
                )
            }
        }
        _ = try await coordinator.sync(open: true)

        let slowStarted = expectation(description: "slow spend on A in flight")
        let releaseSlow = AsyncGate()
        let slowHosts = SendableBox<[URL?]>([])

        await api.setSpendHandler { req, baseURL, _ in
            slowHosts.mutate { $0.append(baseURL) }
            if baseURL == homeA {
                slowStarted.fulfill()
                await releaseSlow.wait()
                // Stale redirect to B arrives AFTER sync has already moved home to C!
                throw DeviceApiError.moved(region: 2, home: homeB, message: "stale moved to B")
            }
            if baseURL == homeB {
                XCTFail("Stale redirect must not roll back homeC to homeB")
                throw DeviceApiError.moved(region: 3, home: homeC, message: "moved again")
            }
            return DeviceSpendResponse(
                now: Date(),
                operation: req.operation,
                feature: req.feature,
                amount: req.amount,
                spent: true,
                balance: 42,
                unlimited: false,
                facts: DeviceFacts(revision: 4)
            )
        }

        let slowTask = Task {
            try await coordinator.spend(feature: "credits", amount: 1, operation: "op_slow")
        }
        await fulfillment(of: [slowStarted], timeout: 2.0)

        // Concurrent sync moves home directly to C
        let movedSnap = try await coordinator.sync(open: true)
        XCTAssertEqual(movedSnap.home, homeC)

        // Release slow spend's stale A -> B redirect; it must ignore B and retry directly against C!
        await releaseSlow.open()
        let response = try await slowTask.value
        XCTAssertEqual(response.balance, 42)
        XCTAssertEqual(slowHosts.get(), [homeA, homeC])

        let finalSnap = await coordinator.currentState()
        XCTAssertEqual(finalSnap.home, homeC)
        XCTAssertEqual(finalSnap.facts?.revision, 4)
    }

    // MARK: - Round 12 Regression Tests

    func testAnalyticsOutageDoesNotBlockIdentitySyncOrDependentPurchase() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "anon_1")
        defer { Task { await outbox.close(); await state.close() } }

        // Seed published so bootstrap sync is out of the way
        _ = try await state.applyPublished(DevicePublished(tag: "t1", experiences: [], countedEvents: []))

        _ = try await coordinator.trackEvent(id: "ev_1", name: "app_open")
        _ = try await coordinator.identify(distinctId: "user_B")

        // Analytics-only outage: `/v1/events` fails with 503 while `/v1/sync` and `/v1/purchase` are healthy!
        await api.setEventsHandler { _, _ in
            throw DeviceApiError.serviceUnavailable(retryAfter: nil, message: "analytics down")
        }
        await api.setSyncHandler { req, _, _ in
            DeviceSyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: "user_B",
                heard: nil,
                revision: 2,
                records: [],
                answers: [:]
            )
        }
        await api.setPurchaseHandler { _, _, _ in
            DevicePurchaseResponse(now: Date(), facts: DeviceFacts(revision: 5))
        }

        let purchaseResponse = try await coordinator.submitPurchase(
            transactionJwt: "jwt_ok",
            reason: .purchase
        )
        XCTAssertEqual(purchaseResponse.facts?.revision, 5)
        let purchaseCalls = await api.purchaseRequests.count
        XCTAssertEqual(purchaseCalls, 1)

        // Queued analytics event must remain safely durable with its original distinct_id ("anon_1")
        let pendingEdges = try await outbox.pendingEdgeEvents()
        XCTAssertEqual(pendingEdges.count, 1)
        XCTAssertEqual(pendingEdges[0].event.event, "app_open")
        XCTAssertEqual(pendingEdges[0].event.distinctId, "anon_1")

        // Once `/v1/events` recovers, flush delivers the queued event with zero loss!
        await api.setEventsHandler { req, _ in
            DeviceEventsBatchResponse(accepted: req.events.count, now: Date())
        }
        let flushed = try await coordinator.flushEvents()
        XCTAssertEqual(flushed, 1)
        let remainingEdges = try await outbox.pendingEdgeEventCount()
        XCTAssertEqual(remainingEdges, 0)
    }

    func testExpandingPublishedCountedEventsReclassifiesPendingEdgeEvents() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "anon_1")
        defer { Task { await outbox.close(); await state.close() } }

        let p1 = DevicePublished(tag: "t1", experiences: [], countedEvents: ["old_trigger"])
        let p2 = DevicePublished(tag: "t2", experiences: [], countedEvents: ["old_trigger", "new_trigger"])

        // Capture "new_trigger" while only P1 is cached (so it initially has sync_item_n == nil)
        _ = try await state.applyPublished(p1)
        let tracked = try await coordinator.trackEvent(id: "ev_new", name: "new_trigger")
        XCTAssertNil(tracked.syncItem)
        XCTAssertNotNil(tracked.edgeEvent)

        // Newer publication P2 expands counted_events to include "new_trigger"
        await api.setPublishedHandler { _, _ in
            .modified(p2, etag: "\"t2\"")
        }
        _ = try await coordinator.fetchPublished()

        // Flushing must send to Edge AND deliver the newly promoted counted sync_item to `/v1/sync`!
        let flushed = try await coordinator.flushEvents()
        XCTAssertEqual(flushed, 1)

        let eventsCalls = await api.eventsRequests
        XCTAssertEqual(eventsCalls.count, 1)
        XCTAssertEqual(eventsCalls[0].events.map(\.event), ["new_trigger"])

        let syncCalls = await api.syncRequests
        XCTAssertEqual(syncCalls.count, 1)
        XCTAssertEqual(syncCalls[0].0.items.count, 1)
        if case .event(let name, _, _, let edgeSent) = syncCalls[0].0.items[0].payload {
            XCTAssertEqual(name, "new_trigger")
            XCTAssertTrue(edgeSent)
        } else {
            XCTFail("Expected promoted counted event on /v1/sync")
        }
    }

    func testFreshInstallFlushEventsBootstrapsViaEdgePublishedDuringOriginOutage() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "anon_1")
        defer { Task { await outbox.close(); await state.close() } }

        // Origin `/v1/sync` is down (503), while Edge `/v1/published` and `/v1/events` are healthy!
        await api.setSyncHandler { _, _, _ in
            throw DeviceApiError.serviceUnavailable(retryAfter: nil, message: "origin down")
        }
        await api.setPublishedHandler { _, _ in
            .modified(DevicePublished(tag: "edge_t1", experiences: [], countedEvents: []), etag: "\"edge_t1\"")
        }

        _ = try await coordinator.trackEvent(id: "ev_1", name: "app_open")
        let flushed = try await coordinator.flushEvents()
        XCTAssertEqual(flushed, 1)

        let publishedCalls = await api.publishedRequests.count
        let eventsCalls = await api.eventsRequests.count
        let syncCalls = await api.syncRequests.count
        XCTAssertEqual(publishedCalls, 1)
        XCTAssertEqual(eventsCalls, 1)
        XCTAssertEqual(syncCalls, 0)
    }

    // MARK: - Round 13 Regression Tests

    func testCountedEventOutageThen404DoesNotLivelockSubsequentSyncs() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "anon_1")
        defer { Task { await outbox.close(); await state.close() } }

        _ = try await state.applyPublished(
            DevicePublished(tag: "t1", experiences: [], countedEvents: ["counted_ev"])
        )
        _ = try await coordinator.trackEvent(id: "ev_counted", name: "counted_ev")

        // 1. `/v1/events` times out during sync -> sync proceeds and delivers n=1 (`edge_sent: true`)
        await api.setEventsHandler { _, _ in
            throw DeviceApiError.timeout
        }
        _ = try await coordinator.sync(open: true)
        let pendingSyncAfterOutage = try await outbox.pendingSyncItemCount()
        let pendingEdgeAfterOutage = try await outbox.pendingEdgeEventCount()
        XCTAssertEqual(pendingSyncAfterOutage, 0)
        XCTAssertEqual(pendingEdgeAfterOutage, 1)

        // 2. `/v1/events` later returns 404 -> switches to single-lane and retires the already-synced Edge row
        await api.setEventsHandler { _, _ in
            throw DeviceApiError.notFound(message: "not found")
        }
        _ = try await coordinator.flushEvents()
        let unsupported = await coordinator.eventsEndpointUnsupported
        XCTAssertTrue(unsupported)
        let pendingEdgeAfter404 = try await outbox.pendingEdgeEventCount()
        XCTAssertEqual(pendingEdgeAfter404, 0)

        // 3. Subsequent syncs must proceed cleanly without livelocking on retained Edge rows!
        let syncsBefore = await api.syncRequests.count
        _ = try await coordinator.setProperties(set: ["plan": AnyCodable("pro")])
        _ = try await coordinator.sync(open: true)
        let syncsAfter = await api.syncRequests.count
        XCTAssertEqual(syncsAfter, syncsBefore + 1)
        let remainingSync = try await outbox.pendingSyncItemCount()
        XCTAssertEqual(remainingSync, 0)
    }

    func testPreResetEventDuringOutageIsNotMisattributedToNewUserOnLater404() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "user_A")
        defer { Task { await outbox.close(); await state.close() } }

        _ = try await state.applyPublished(
            DevicePublished(tag: "t1", experiences: [], countedEvents: [])
        )
        _ = try await coordinator.trackEvent(id: "ev_a", name: "user_a_private_event")
        _ = try await coordinator.resetIdentity(newAnonymousId: "anon_B")

        // 1. `/v1/events` times out during sync -> `reset("anon_B")` syncs and is acknowledged
        await api.setEventsHandler { _, _ in
            throw DeviceApiError.timeout
        }
        await api.setSyncHandler { req, _, _ in
            DeviceSyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: "anon_B",
                heard: nil,
                revision: 2,
                records: [],
                answers: [:]
            )
        }
        _ = try await coordinator.sync(open: true)

        // 2. Capture a new event under anon_B, then `/v1/events` returns 404
        _ = try await coordinator.trackEvent(id: "ev_b", name: "user_b_event")
        await api.setEventsHandler { _, _ in
            throw DeviceApiError.notFound(message: "not found")
        }
        _ = try await coordinator.flushEvents()

        // 3. `user_a_private_event` must NOT have been promoted under anon_B; `user_b_event` MUST be delivered!
        let allSyncedEventNames = await api.syncRequests.flatMap { $0.0.items }.compactMap { item -> String? in
            if case .event(let name, _, _, _) = item.payload { return name }
            return nil
        }
        XCTAssertFalse(allSyncedEventNames.contains("user_a_private_event"))
        XCTAssertEqual(allSyncedEventNames, ["user_b_event"])
        let remainingEdges = try await outbox.pendingEdgeEventCount()
        XCTAssertEqual(remainingEdges, 0)
    }

    // MARK: - Round 14 Regression Tests

    func testQueuedSyncCallerAbortsOnInstallResetInsteadOfSyncingReplacementInstall() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "user_A")
        defer { Task { await outbox.close(); await state.close() } }

        let firstSyncInFlight = expectation(description: "first open:false sync in flight")
        let releaseFirstSync = AsyncGate()

        await api.setSyncHandler { req, _, attempt in
            if attempt == 0 {
                firstSyncInFlight.fulfill()
                await releaseFirstSync.wait()
            }
            return DeviceSyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: req.person.id,
                heard: nil,
                revision: 1,
                records: [],
                answers: [:]
            )
        }

        let firstSync = Task {
            try await coordinator.sync(open: false)
        }
        await fulfillment(of: [firstSyncInFlight], timeout: 2.0)

        let oldProviderInvoked = SendableBox<Bool>(false)
        let queuedSecondSync = Task {
            try await coordinator.sync(open: true) {
                oldProviderInvoked.set(true)
                return [DeviceHeldCopy(experience: "exp_old", id: 1, generation: 0, entry: nil)]
            }
        }
        try await Task.sleep(nanoseconds: 25_000_000)

        // Reset install while second sync is waiting behind the first sync
        let installB = UUID.v7()
        _ = try await coordinator.resetInstall(newDistinctId: "user_B", newInstallId: installB)
        await releaseFirstSync.open()

        do {
            _ = try await firstSync.value
            XCTFail("Expected first sync to throw installResetInFlight")
        } catch let error as DeviceSyncError {
            XCTAssertEqual(error, .installResetInFlight)
        }

        do {
            _ = try await queuedSecondSync.value
            XCTFail("Expected queued second sync to throw installResetInFlight")
        } catch let error as DeviceSyncError {
            XCTAssertEqual(error, .installResetInFlight)
        }

        // Old install's haveProvider must never have run against replacement installB
        XCTAssertFalse(oldProviderInvoked.get())
        let syncCount = await api.syncRequests.count
        XCTAssertEqual(syncCount, 1)
    }

    func testConcurrentCurrentStateAndResetInstallNeverWipesFreshNewInstallSnapshot() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "user_A")
        defer { Task { await outbox.close(); await state.close() } }

        for iteration in 0..<30 {
            let userB = "user_B_\(iteration)"
            let installB = UUID.v7()

            await api.setSyncHandler { req, _, _ in
                DeviceSyncResponse(
                    taken: req.items.last?.n ?? 0,
                    now: Date(),
                    id: req.person.id,
                    heard: Date(),
                    revision: 5,
                    records: [],
                    answers: [:],
                    facts: DeviceFacts(revision: 5)
                )
            }
            _ = try await coordinator.sync(open: true)

            // Spawn concurrent currentState readers while resetting and immediately syncing userB
            let readers = (0..<4).map { _ in
                Task { await coordinator.currentState() }
            }
            _ = try await coordinator.resetInstall(newDistinctId: userB, newInstallId: installB)
            let syncedB = try await coordinator.sync(open: true)
            XCTAssertEqual(syncedB.distinctId, userB)

            for reader in readers {
                _ = await reader.value
            }

            let finalSnap = await coordinator.currentState()
            XCTAssertEqual(finalSnap.installId, installB, "Iteration \(iteration) installId mismatch")
            XCTAssertEqual(finalSnap.distinctId, userB, "Iteration \(iteration) stale reader wiped fresh distinctId!")
            XCTAssertEqual(finalSnap.facts?.revision, 5)
        }
    }

    func testConcurrentTrackEventAndFetchPublishedReconcilesNewlyCountedEvent() async throws {
        for iteration in 0..<20 {
            let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "anon_\(iteration)")
            defer { Task { await outbox.close(); await state.close() } }

            let oldPub = DevicePublished(tag: "old_\(iteration)", experiences: [], countedEvents: [])
            let newPub = DevicePublished(tag: "new_\(iteration)", experiences: [], countedEvents: ["dynamic_counted"])
            _ = try await state.applyPublished(oldPub)

            await api.setPublishedHandler { _, _ in
                .modified(newPub, etag: "\"new_\(iteration)\"")
            }

            let fetchTask = Task {
                try await coordinator.fetchPublished()
            }
            let trackTask = Task {
                try await coordinator.trackEvent(id: "ev_\(iteration)", name: "dynamic_counted")
            }

            _ = try await fetchTask.value
            _ = try await trackTask.value
            _ = try await coordinator.flushEvents()

            let syncedEvents = await api.syncRequests.flatMap { $0.0.items }.compactMap { item -> String? in
                if case .event(let name, _, _, let edgeSent) = item.payload, edgeSent {
                    return name
                }
                return nil
            }
            XCTAssertEqual(
                syncedEvents,
                ["dynamic_counted"],
                "Iteration \(iteration) lost counted sync item during concurrent fetchPublished + trackEvent"
            )
        }
    }

    // MARK: - Round 15 Regression Test

    func testBatchSplittingAfter413PreservesIdentityAtFrozenBoundary() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "user_A")
        defer { Task { await outbox.close(); await state.close() } }

        // Seed initial publication without "trigger"
        _ = try await state.applyPublished(DevicePublished(tag: "t1", experiences: [], countedEvents: []))

        // Queue identify(B) at n=1, identify(C) at n=2, and a pending C event "trigger" (after_sync_n = 2)
        _ = try await coordinator.identify(distinctId: "user_B")
        _ = try await coordinator.identify(distinctId: "user_C")
        _ = try await coordinator.trackEvent(id: "ev_c", name: "trigger")

        // Pre-sync Edge drain times out so sync attempts to send [n=1: B, n=2: C] together,
        // hits 413, then retries prefix [n=1: B] -> returns expanded published listing "trigger"!
        await api.setEventsHandler { _, attempt in
            if attempt == 0 {
                throw DeviceApiError.timeout
            }
            return DeviceEventsBatchResponse(accepted: 1, now: Date())
        }

        let expandedPub = DevicePublished(tag: "t2", experiences: [], countedEvents: ["trigger"])
        await api.setSyncHandler { req, _, attempt in
            if attempt == 0 {
                XCTAssertEqual(req.items.map(\.n), [1, 2])
                throw DeviceApiError.payloadTooLarge(message: "split batch")
            }
            let lastN = req.items.last?.n ?? 0
            let currentId: String
            if req.items.contains(where: { if case .identify("user_C") = $0.payload { return true }; return false }) {
                currentId = "user_C"
            } else if req.items.contains(where: { if case .identify("user_B") = $0.payload { return true }; return false }) {
                currentId = "user_B"
            } else {
                currentId = "user_C"
            }
            return DeviceSyncResponse(
                taken: lastN,
                now: Date(),
                id: currentId,
                heard: nil,
                revision: Int64(attempt),
                records: [],
                answers: [:],
                published: attempt == 1 ? expandedPub : nil
            )
        }

        _ = try await coordinator.sync(open: true)
        _ = try await coordinator.flushEvents()

        // "trigger" (captured for user_C at after_sync_n=2) MUST NOT be rejected as cross-identity
        // after 413 split retried n=1 (user_B); it MUST be reconciled and synced as a counted event!
        let syncedEventNames = await api.syncRequests.flatMap { $0.0.items }.compactMap { item -> String? in
            if case .event(let name, _, _, let edgeSent) = item.payload, edgeSent {
                return name
            }
            return nil
        }
        XCTAssertEqual(syncedEventNames, ["trigger"])
    }

    // MARK: - Round 16 Regression Tests

    func testConcurrentTrackEventWithSetAndFetchPublishedReconcilesNewlyCountedEvent() async throws {
        for iteration in 0..<20 {
            let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "anon_\(iteration)")
            defer { Task { await outbox.close(); await state.close() } }

            let oldPub = DevicePublished(tag: "old_\(iteration)", experiences: [], countedEvents: [])
            let newPub = DevicePublished(tag: "new_\(iteration)", experiences: [], countedEvents: ["counted_with_set"])
            _ = try await state.applyPublished(oldPub)

            await api.setPublishedHandler { _, _ in
                .modified(newPub, etag: "\"new_\(iteration)\"")
            }

            let fetchTask = Task {
                try await coordinator.fetchPublished()
            }
            let trackTask = Task {
                try await coordinator.trackEvent(
                    id: "ev_set_\(iteration)",
                    name: "counted_with_set",
                    properties: ["$set": AnyCodable(["tier": "pro"])]
                )
            }

            _ = try await fetchTask.value
            _ = try await trackTask.value
            _ = try await coordinator.flushEvents()

            let syncedEvents = await api.syncRequests.flatMap { $0.0.items }.compactMap { item -> String? in
                if case .event(let name, _, _, let edgeSent) = item.payload, edgeSent {
                    return name
                }
                return nil
            }
            XCTAssertEqual(
                syncedEvents,
                ["counted_with_set"],
                "Iteration \(iteration) lost counted sync event when $set was present during concurrent fetchPublished"
            )
        }
    }

    func testStopForegroundDuringStartForegroundSuspensionPreventsLoopsFromStarting() async throws {
        let config = DeviceSyncCoordinatorConfiguration(
            heartbeatInterval: 0.02,
            waitReconnectBaseDelay: 0.02,
            waitReconnectMaxDelay: 0.1
        )
        let (api, outbox, state, coordinator) = try makeStack(config: config)
        defer { Task { await outbox.close(); await state.close() } }

        _ = try await coordinator.sync(open: true)
        let syncsBefore = await api.syncRequests.count

        // Start foreground and immediately stop while startForeground is suspended/starting
        for _ in 0..<20 {
            let startScheduled = expectation(description: "startForeground scheduled")
            let startTask = Task {
                startScheduled.fulfill()
                await coordinator.startForeground()
            }
            await fulfillment(of: [startScheduled], timeout: 1.0)
            try await Task.sleep(nanoseconds: 500_000)
            await coordinator.stopForeground()
            await startTask.value
        }

        // Wait longer than heartbeatInterval and verify NO new wait or heartbeat sync requests fire
        // AFTER stopForeground() completed!
        let waitsAtStop = await api.waitRequests.count
        let syncsAtStop = await api.syncRequests.count
        try await Task.sleep(nanoseconds: 80_000_000)
        let waitsAfter = await api.waitRequests.count
        let syncsAfter = await api.syncRequests.count
        XCTAssertEqual(waitsAfter, waitsAtStop)
        XCTAssertEqual(syncsAfter, syncsAtStop)
        _ = syncsBefore
    }

    // MARK: - Round 17 Regression Tests

    func testStateUpdatesNeverRegressWhenSpendOvertakesSyncNotification() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "user_1")
        defer { Task { await outbox.close(); await state.close() } }

        let updates = await coordinator.stateUpdates(replayCurrent: false)
        let revisions = SendableBox<[Int64]>([])
        let collector = Task {
            for await snap in updates {
                if let rev = snap.facts?.revision {
                    revisions.mutate { $0.append(rev) }
                }
            }
        }

        for round in 1...15 {
            let baseRev = Int64(round * 10)
            let syncRev = baseRev
            let spendRev = baseRev + 1

            await api.setSyncHandler { req, _, _ in
                DeviceSyncResponse(
                    taken: req.items.last?.n ?? 0,
                    now: Date(),
                    id: "user_1",
                    heard: Date(),
                    revision: Int64(round),
                    records: [],
                    answers: [:],
                    facts: DeviceFacts(revision: syncRev)
                )
            }
            await api.setSpendHandler { req, _, _ in
                DeviceSpendResponse(
                    now: Date(),
                    operation: req.operation,
                    feature: req.feature,
                    amount: req.amount,
                    spent: true,
                    balance: 50,
                    unlimited: false,
                    facts: DeviceFacts(revision: spendRev)
                )
            }

            async let s = coordinator.sync(open: true)
            async let p = coordinator.spend(feature: "credits", amount: 1, operation: "op_\(round)")
            _ = try await (s, p)
        }

        try await Task.sleep(nanoseconds: 50_000_000)
        collector.cancel()

        let observed = revisions.get()
        XCTAssertFalse(observed.isEmpty)
        for i in 1..<observed.count {
            XCTAssertGreaterThanOrEqual(
                observed[i],
                observed[i - 1],
                "State update stream regressed facts revision: \(observed)"
            )
        }
    }

    func testStartForegroundSendsInitialOpenSyncEvenWhenRevisionIsCached() async throws {
        let config = DeviceSyncCoordinatorConfiguration(
            heartbeatInterval: 60,
            waitReconnectBaseDelay: 0.05,
            waitReconnectMaxDelay: 1
        )
        let (api, outbox, state, coordinator) = try makeStack(config: config)
        defer { Task { await outbox.close(); await state.close() } }

        let openSyncExpectation = expectation(description: "initial foreground open:true sync fires")
        let waitStartedExpectation = expectation(description: "wait starts after initial open sync")
        let wireOrder = SendableBox<[String]>([])

        await api.setSyncHandler { req, _, _ in
            wireOrder.mutate { $0.append("sync:open=\(req.open)") }
            if req.open {
                openSyncExpectation.fulfill()
            }
            return DeviceSyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: "anon_1",
                heard: Date(),
                revision: 5,
                records: [],
                answers: [:]
            )
        }
        await api.setWaitHandler { _, _, _, attempt in
            if attempt == 0 {
                wireOrder.mutate { $0.append("wait") }
                waitStartedExpectation.fulfill()
            }
            try await Task.sleep(nanoseconds: 10_000_000_000)
            return DeviceWaitResponse(changed: false)
        }

        // Seed cached revision 5 with a background (open: false) sync
        let cached = try await coordinator.sync(open: false)
        XCTAssertEqual(cached.revision, 5)

        // Starting foreground MUST still send an initial open:true sync before polling /v1/wait!
        await coordinator.startForeground()
        await fulfillment(of: [openSyncExpectation, waitStartedExpectation], timeout: 3.0)
        await coordinator.stopForeground()

        XCTAssertEqual(wireOrder.get(), ["sync:open=false", "sync:open=true", "wait"])
    }

    func testStopForegroundAbortsForegroundSyncSuspendedInHaveProvider() async throws {
        let config = DeviceSyncCoordinatorConfiguration(
            heartbeatInterval: 60,
            waitReconnectBaseDelay: 0.05,
            waitReconnectMaxDelay: 1
        )
        let (api, outbox, state, coordinator) = try makeStack(config: config)
        defer { Task { await outbox.close(); await state.close() } }

        let haveEntered = expectation(description: "foreground sync suspended in haveProvider")
        let haveFulfilled = SendableBox<Bool>(false)
        let releaseHave = AsyncGate()

        await coordinator.setDefaultHaveProvider {
            if !haveFulfilled.get() {
                haveFulfilled.set(true)
                haveEntered.fulfill()
            }
            await releaseHave.wait()
            return []
        }

        await coordinator.startForeground()
        await fulfillment(of: [haveEntered], timeout: 2.0)

        // Background the app BEFORE haveProvider completes
        await coordinator.stopForeground()
        await releaseHave.open()

        try await Task.sleep(nanoseconds: 80_000_000)
        let syncCount = await api.syncRequests.count
        XCTAssertEqual(syncCount, 0, "Foreground-owned sync must not issue POST /v1/sync after stopForeground()")
    }

    // MARK: - Round 18 Regression Test

    func testForegroundRestartDoesNotJoinCancelledSyncFromPreviousForegroundSession() async throws {
        let config = DeviceSyncCoordinatorConfiguration(
            heartbeatInterval: 60,
            waitReconnectBaseDelay: 0.05,
            waitReconnectMaxDelay: 1
        )
        let (api, outbox, state, coordinator) = try makeStack(config: config)
        defer { Task { await outbox.close(); await state.close() } }

        let firstHaveEntered = expectation(description: "first foreground session suspended in haveProvider")
        let waitStartedForSecondSession = expectation(description: "second foreground session reaches /v1/wait")
        let haveCalls = SendableBox<Int>(0)
        let releaseFirstHave = AsyncGate()

        await coordinator.setDefaultHaveProvider {
            var callNumber = 0
            haveCalls.mutate {
                $0 += 1
                callNumber = $0
            }
            if callNumber == 1 {
                firstHaveEntered.fulfill()
                await releaseFirstHave.wait()
            }
            return []
        }

        await api.setWaitHandler { _, _, _, attempt in
            if attempt == 0 {
                waitStartedForSecondSession.fulfill()
            }
            try await Task.sleep(nanoseconds: 10_000_000_000)
            return DeviceWaitResponse(changed: false)
        }

        // Start session 1 -> suspends in haveProvider
        await coordinator.startForeground()
        await fulfillment(of: [firstHaveEntered], timeout: 2.0)

        // Stop session 1 and immediately start session 2 while session 1's haveProvider is still suspended
        await coordinator.stopForeground()
        await coordinator.startForeground()
        try await Task.sleep(nanoseconds: 25_000_000)

        // Release session 1's haveProvider: session 1 cancels, session 2 MUST start its own sync and reach /v1/wait!
        await releaseFirstHave.open()
        await fulfillment(of: [waitStartedForSecondSession], timeout: 3.0)
        await coordinator.stopForeground()

        let syncCount = await api.syncRequests.count
        let waitCount = await api.waitRequests.count
        XCTAssertEqual(syncCount, 1)
        XCTAssertEqual(waitCount, 1)
    }

    func testConcurrentResetInstallFencesAllEnqueueOperationsAcrossLogoutBoundary() async throws {
        let outboxURL = tempDir.appendingPathComponent("outbox-reset-fence-\(UUID().uuidString).db")
        let stateURL = tempDir.appendingPathComponent("state-reset-fence-\(UUID().uuidString).db")
        let api = MockDeviceApi()
        let outbox = try DeviceOutboxStore(databaseURL: outboxURL, initialDistinctId: "user_A")
        let state = try DeviceStateStore(databaseURL: stateURL)
        let coordinator = DeviceSyncCoordinator(api: api, outbox: outbox, stateStore: state)
        defer { Task { await outbox.close(); await state.close() } }

        // Force `checkAndReconcileTombstone()` to perform a write transaction on `state.db`
        // (`reconcileInstallIfNeeded`) so holding `BEGIN IMMEDIATE` on `state.db` deterministically
        // suspends pre-reset enqueue operations inside `requireActiveInstall`.
        _ = try await state.resetForNewInstall(installId: UUID())
        let oldInstallId = try await coordinator.installState().installId

        var lockDB: OpaquePointer?
        XCTAssertEqual(
            sqlite3_open_v2(stateURL.path, &lockDB, SQLITE_OPEN_READWRITE, nil),
            SQLITE_OK
        )
        XCTAssertEqual(sqlite3_exec(lockDB, "BEGIN IMMEDIATE;", nil, nil, nil), SQLITE_OK)
        var lockReleased = false
        let releaseLock = {
            guard !lockReleased, let db = lockDB else { return }
            lockReleased = true
            _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            sqlite3_close(db)
            lockDB = nil
        }
        defer { releaseLock() }

        // Launch all 5 enqueue operations BEFORE `resetInstall`. The first blocks `stateStore`
        // inside `reconcileInstallIfNeeded`, suspending all 5 inside `requireActiveInstall`.
        let identifyTask = Task { () -> Error? in
            do {
                _ = try await coordinator.identify(distinctId: "user_A_reidentify")
                return nil
            } catch {
                return error
            }
        }
        let trackTask = Task { () -> Error? in
            do {
                _ = try await coordinator.trackEvent(
                    id: "ev_stale_A",
                    name: "old_user_event",
                    properties: ["owner": AnyCodable("user_A")]
                )
                return nil
            } catch {
                return error
            }
        }
        let setPropsTask = Task { () -> Error? in
            do {
                _ = try await coordinator.setProperties(set: ["stale": AnyCodable("user_A")])
                return nil
            } catch {
                return error
            }
        }
        let resetIdTask = Task { () -> Error? in
            do {
                _ = try await coordinator.resetIdentity(newAnonymousId: "anon_A")
                return nil
            } catch {
                return error
            }
        }
        let nuxTask = Task { () -> Error? in
            do {
                _ = try await coordinator.enqueueNuxItem(
                    kind: .word,
                    experience: "exp_A",
                    said: Data([0x01])
                )
                return nil
            } catch {
                return error
            }
        }

        // Give the enqueue tasks a moment to enter `requireActiveInstall` and suspend on `stateStore`.
        try await Task.sleep(nanoseconds: 30_000_000)

        // Start `resetInstall` for user B while the enqueue tasks are suspended in `requireActiveInstall`.
        // `outbox.resetInstall` commits immediately (separate DB), while `stateStore.resetForNewInstall`
        // waits behind our SQLite lock on `state.db`.
        let resetTask = Task {
            try await coordinator.resetInstall(newDistinctId: "user_B")
        }

        // Wait until `resetInstall` has bumped `installGeneration` and committed user B to `outbox`.
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if (try? await outbox.installState().currentDistinctId) == "user_B" {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let midResetInstall = try await outbox.installState()
        XCTAssertEqual(midResetInstall.currentDistinctId, "user_B")
        XCTAssertNotEqual(midResetInstall.installId, oldInstallId)

        // A brand-new enqueue arriving mid-reset must also fail with `installResetInFlight`.
        do {
            _ = try await coordinator.identify(distinctId: "user_A_mid_reset")
            XCTFail("Expected installResetInFlight during active resetInstall")
        } catch let error as DeviceSyncError {
            XCTAssertEqual(error, .installResetInFlight)
        }

        // Release `state.db` so the suspended enqueue tasks resume and `resetInstall` completes.
        releaseLock()

        let newInstall = try await resetTask.value
        let errors: [Error?] = [
            await identifyTask.value,
            await trackTask.value,
            await setPropsTask.value,
            await resetIdTask.value,
            await nuxTask.value,
        ]
        for (index, error) in errors.enumerated() {
            XCTAssertEqual(
                error as? DeviceSyncError,
                .installResetInFlight,
                "Suspended enqueue #\(index) must fail with installResetInFlight instead of crossing logout boundary"
            )
        }

        let finalInstall = try await outbox.installState()
        XCTAssertEqual(finalInstall.installId, newInstall.installId)
        XCTAssertEqual(finalInstall.currentDistinctId, "user_B")
        let pendingSync = try await outbox.pendingSyncItems()
        let pendingEdges = try await outbox.pendingEdgeEvents()
        XCTAssertTrue(pendingSync.isEmpty, "Old-install sync items leaked into replacement install: \(pendingSync)")
        XCTAssertTrue(pendingEdges.isEmpty, "Old-install edge events leaked into replacement install: \(pendingEdges)")
    }

    func testStatefulActionsRejectIdentitySwitchDuringPrerequisiteSync() async throws {
        // Test spend, submitPurchase, and call when `resetIdentity(user_B)` is enqueued while
        // the action's prerequisite sync for `identify(user_A)` is suspended in flight.
        for actionKind in ["spend", "purchase", "call"] {
            let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "anon_\(actionKind)")
            defer { Task { await outbox.close(); await state.close() } }

            let firstSyncEntered = AsyncGate()
            let releaseFirstSync = AsyncGate()
            let serverDistinctId = SendableBox<String>("anon_\(actionKind)")

            await api.setSyncHandler { req, _, attempt in
                if attempt == 0 {
                    await firstSyncEntered.open()
                    await releaseFirstSync.wait()
                }
                for item in req.items {
                    switch item.payload {
                    case .identify(let id), .reset(let id):
                        serverDistinctId.set(id)
                    default:
                        break
                    }
                }
                return DeviceSyncResponse(
                    taken: req.items.last?.n ?? 0,
                    now: Date(),
                    id: serverDistinctId.get(),
                    heard: Date(),
                    revision: Int64(attempt + 1),
                    records: [],
                    answers: [:],
                    facts: DeviceFacts(revision: Int64(attempt + 1))
                )
            }

            // Enqueue identify(A), then initiate a stateful action intended for A.
            _ = try await coordinator.identify(distinctId: "user_A")

            let actionTask = Task { () -> Error? in
                do {
                    switch actionKind {
                    case "spend":
                        _ = try await coordinator.spend(feature: "credits", amount: 5, operation: "op_A")
                    case "purchase":
                        _ = try await coordinator.submitPurchase(transactionJwt: "jwt_A", reason: .purchase)
                    default:
                        _ = try await coordinator.call(
                            experience: "exp_1",
                            callId: DeviceCallId(record: 1, generation: 0, counter: 1),
                            send: "go"
                        )
                    }
                    return nil
                } catch {
                    return error
                }
            }

            // Wait until the prerequisite sync is in flight, then switch local identity to B.
            await firstSyncEntered.wait()
            _ = try await coordinator.resetIdentity(newAnonymousId: "user_B")

            // Release the prerequisite sync: it drains both identify(A) and follow-up reset(B).
            await releaseFirstSync.open()

            let actionError = await actionTask.value
            XCTAssertEqual(
                actionError as? DeviceSyncError,
                .identityChangedInFlight,
                "\(actionKind) initiated for user_A must reject after identity switched to user_B during prerequisite sync"
            )

            // Verify zero stateful HTTP requests executed under user_B.
            let spendCount = await api.spendRequests.count
            let purchaseCount = await api.purchaseRequests.count
            let callCount = await api.callRequests.count
            XCTAssertEqual(spendCount, 0)
            XCTAssertEqual(purchaseCount, 0)
            XCTAssertEqual(callCount, 0)
            XCTAssertEqual(serverDistinctId.get(), "user_B")
        }
    }

    func testCoordinatorDeallocatesImmediatelyWhileForegroundSyncSuspendedInHaveProviderAndNetwork() async throws {
        // Case 1: Suspended in `haveProvider` during foreground sync
        do {
            let api = MockDeviceApi()
            let outbox = try DeviceOutboxStore(
                databaseURL: tempDir.appendingPathComponent("outbox-dealloc-have-\(UUID().uuidString).db"),
                initialDistinctId: "anon_dealloc_1"
            )
            let state = try DeviceStateStore(
                databaseURL: tempDir.appendingPathComponent("state-dealloc-have-\(UUID().uuidString).db")
            )
            defer { Task { await outbox.close(); await state.close() } }

            let haveEntered = AsyncGate()
            let releaseHave = AsyncGate()
            defer { Task { await releaseHave.open() } }

            weak var weakCoordinator: DeviceSyncCoordinator?
            do {
                let coordinator = DeviceSyncCoordinator(
                    api: api,
                    outbox: outbox,
                    stateStore: state,
                    haveProvider: {
                        await haveEntered.open()
                        await releaseHave.wait()
                        return []
                    }
                )
                weakCoordinator = coordinator
                await coordinator.startForeground()
                await haveEntered.wait()
            }

            // Wait briefly for the detached task to release any transient reference across the await.
            let deadline = Date().addingTimeInterval(2.0)
            while weakCoordinator != nil && Date() < deadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertNil(
                weakCoordinator,
                "Coordinator must deallocate immediately even while foreground sync is suspended in haveProvider"
            )
        }

        // Case 2: Suspended in `api.sync` during foreground sync
        do {
            let api = MockDeviceApi()
            let outbox = try DeviceOutboxStore(
                databaseURL: tempDir.appendingPathComponent("outbox-dealloc-net-\(UUID().uuidString).db"),
                initialDistinctId: "anon_dealloc_2"
            )
            let state = try DeviceStateStore(
                databaseURL: tempDir.appendingPathComponent("state-dealloc-net-\(UUID().uuidString).db")
            )
            defer { Task { await outbox.close(); await state.close() } }

            let syncEntered = AsyncGate()
            let releaseSync = AsyncGate()
            defer { Task { await releaseSync.open() } }

            await api.setSyncHandler { _, _, _ in
                await syncEntered.open()
                await releaseSync.wait()
                return DeviceSyncResponse(taken: 0, now: Date(), id: "anon_dealloc_2", heard: Date(), revision: 1)
            }

            weak var weakCoordinator: DeviceSyncCoordinator?
            do {
                let coordinator = DeviceSyncCoordinator(
                    api: api,
                    outbox: outbox,
                    stateStore: state
                )
                weakCoordinator = coordinator
                await coordinator.startForeground()
                await syncEntered.wait()
            }

            let deadline = Date().addingTimeInterval(2.0)
            while weakCoordinator != nil && Date() < deadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertNil(
                weakCoordinator,
                "Coordinator must deallocate immediately even while foreground sync is suspended in api.sync"
            )
        }
    }

    func testFirstSyncIdentityResolutionFencesStaleStateful421Redirect() async throws {
        let (api, outbox, state, coordinator) = try makeStack(initialDistinctId: "user_A")
        defer { Task { await outbox.close(); await state.close() } }

        let spendEntered = AsyncGate()
        let releaseSpend = AsyncGate()

        await api.setSpendHandler { _, _, _ in
            await spendEntered.open()
            await releaseSpend.wait()
            throw DeviceApiError.moved(
                region: 1,
                home: URL(string: "https://us.sdk.nuxie.ai")!,
                message: "moved"
            )
        }
        await api.setSyncHandler { _, _, _ in
            // First sync resolves the install from pre-sync `user_A` to `user_B` with no home change.
            DeviceSyncResponse(
                taken: 0,
                now: Date(),
                id: "user_B",
                heard: Date(),
                revision: 1,
                records: [],
                answers: [:],
                facts: DeviceFacts(revision: 1),
                home: nil
            )
        }

        // Start spend for `user_A` BEFORE the first sync has ever populated `state.distinctId`.
        let spendTask = Task { () -> Error? in
            do {
                _ = try await coordinator.spend(feature: "credits", amount: 1, operation: "op_stale_421")
                return nil
            } catch {
                return error
            }
        }

        await spendEntered.wait()

        // First sync runs while spend is in flight and resolves the install to `user_B`.
        let synced = try await coordinator.sync(open: true)
        XCTAssertEqual(synced.distinctId, "user_B")
        XCTAssertNil(synced.home)

        // Release `user_A`'s spend with a 421 redirect: it MUST reject with `identityChangedInFlight`
        // BEFORE mutating `user_B`'s persisted `home`.
        await releaseSpend.open()
        let spendError = await spendTask.value
        XCTAssertEqual(spendError as? DeviceSyncError, .identityChangedInFlight)

        let finalState = await coordinator.currentState()
        XCTAssertEqual(finalState.distinctId, "user_B")
        XCTAssertNil(finalState.home, "Stale user_A 421 redirect must not overwrite user_B home")
    }

    func testOversizedEnqueueRejectedBeforePoisoningQueueAndSingleton413Recovery() async throws {
        let config = DeviceSyncCoordinatorConfiguration(
            maxEventsBatchBytes: 512,
            maxSyncBatchBytes: 512
        )
        let (api, outbox, state, coordinator) = try makeStack(config: config)
        defer { Task { await outbox.close(); await state.close() } }

        // 1. Oversized property update is rejected at enqueue time without consuming n = 1
        do {
            _ = try await coordinator.setProperties(
                set: ["huge": AnyCodable(String(repeating: "a", count: 1_000))]
            )
            XCTFail("Expected payloadTooLarge")
        } catch let error as DeviceOutboxError {
            guard case .payloadTooLarge(_, let limit) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(limit, 512)
        }

        // Subsequent identify gets n = 1 and syncs cleanly without being stalled
        let identifyItem = try await coordinator.identify(distinctId: "user_clean")
        XCTAssertEqual(identifyItem.n, 1)

        // 2. If `have` entries cause a singleton sync batch to get 413, coordinator sheds `have` once
        await api.setSyncHandler { req, _, _ in
            if !(req.have ?? []).isEmpty {
                throw DeviceApiError.payloadTooLarge(message: "have too large")
            }
            return DeviceSyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: "user_clean",
                heard: Date(),
                revision: 1,
                records: [],
                answers: [:],
                facts: DeviceFacts(revision: 1)
            )
        }

        let snap = try await coordinator.sync(open: true) {
            [DeviceHeldCopy(experience: "exp_1", id: 1, generation: 0)]
        }
        XCTAssertEqual(snap.distinctId, "user_clean")
        let syncRequests = await api.syncRequests
        XCTAssertEqual(syncRequests.count, 2)
        XCTAssertEqual((syncRequests[0].0.have ?? []).count, 1)
        XCTAssertTrue((syncRequests[1].0.have ?? []).isEmpty)

        // 3. Singleton 413 on /v1/events drops only the poisoned edge event and drains subsequent ones
        _ = try await coordinator.trackEvent(id: "ev_poison", name: "poison_ev")
        _ = try await coordinator.trackEvent(id: "ev_good", name: "good_ev")

        let deliveredEvents = SendableBox<[String]>([])
        await api.setEventsHandler { req, _ in
            if req.events.contains(where: { $0.id == "ev_poison" }) {
                throw DeviceApiError.payloadTooLarge(message: "too large")
            }
            deliveredEvents.mutate { $0.append(contentsOf: req.events.map(\.id)) }
            return DeviceEventsBatchResponse(accepted: req.events.count, now: Date())
        }

        let accepted = try await coordinator.flushEvents()
        XCTAssertEqual(accepted, 1)
        XCTAssertEqual(deliveredEvents.get(), ["ev_good"])
        let remainingEdges = try await outbox.pendingEdgeEventCount()
        XCTAssertEqual(remainingEdges, 0)
    }
}

private extension DeviceStateSnapshot {
    var idOrDistinct: String? { distinctId }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private final class SendableBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) {
        self.value = value
    }

    func get() -> T {
        lock.withLock { value }
    }

    func set(_ newValue: T) {
        lock.withLock { value = newValue }
    }

    func mutate(_ block: (inout T) -> Void) {
        lock.withLock { block(&value) }
    }
}
