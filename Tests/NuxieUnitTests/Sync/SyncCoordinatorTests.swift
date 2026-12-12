import Foundation
import XCTest
@_spi(Testing) @testable import Nuxie

// MARK: - Mock NuxieSyncApiProtocol

private actor MockSyncApi: NuxieSyncApiProtocol {
    nonisolated let apiKey: String
    nonisolated let baseURL: URL

    var syncRequests: [(SyncRequest, URL?)] = []
    var purchaseRequests: [(SyncPurchaseRequest, URL?)] = []
    var spendRequests: [(SyncSpendRequest, URL?)] = []
    var callRequests: [(SyncCallRequest, URL?)] = []
    var waitRequests: [(UUID, Int64, URL?)] = []
    var eventsRequests: [SyncEventsBatchRequest] = []
    var publishedRequests: [String?] = []

    var syncHandler: (@Sendable (SyncRequest, URL?, Int) async throws -> SyncResponse)?
    var purchaseHandler: (@Sendable (SyncPurchaseRequest, URL?, Int) async throws -> SyncPurchaseResponse)?
    var spendHandler: (@Sendable (SyncSpendRequest, URL?, Int) async throws -> SyncSpendResponse)?
    var callHandler: (@Sendable (SyncCallRequest, URL?, Int) async throws -> SyncCallResponse)?
    var waitHandler: (@Sendable (UUID, Int64, URL?, Int) async throws -> SyncWaitResponse)?
    var eventsHandler: (@Sendable (SyncEventsBatchRequest, Int) async throws -> SyncEventsBatchResponse)?
    var publishedHandler: (@Sendable (String?, Int) async throws -> SyncPublishedFetchResult)?

    init(apiKey: String = "pk_test_123", baseURL: URL = SyncEndpoints.staging) {
        self.apiKey = apiKey
        self.baseURL = baseURL
    }

    func setSyncHandler(_ h: @escaping @Sendable (SyncRequest, URL?, Int) async throws -> SyncResponse) { syncHandler = h }
    func setPurchaseHandler(_ h: @escaping @Sendable (SyncPurchaseRequest, URL?, Int) async throws -> SyncPurchaseResponse) { purchaseHandler = h }
    func setSpendHandler(_ h: @escaping @Sendable (SyncSpendRequest, URL?, Int) async throws -> SyncSpendResponse) { spendHandler = h }
    func setCallHandler(_ h: @escaping @Sendable (SyncCallRequest, URL?, Int) async throws -> SyncCallResponse) { callHandler = h }
    func setWaitHandler(_ h: @escaping @Sendable (UUID, Int64, URL?, Int) async throws -> SyncWaitResponse) { waitHandler = h }
    func setEventsHandler(_ h: @escaping @Sendable (SyncEventsBatchRequest, Int) async throws -> SyncEventsBatchResponse) { eventsHandler = h }
    func setPublishedHandler(_ h: @escaping @Sendable (String?, Int) async throws -> SyncPublishedFetchResult) { publishedHandler = h }

    func sync(_ request: SyncRequest, baseURL: URL?) async throws -> SyncResponse {
        let idx = syncRequests.count
        syncRequests.append((request, baseURL))
        if let syncHandler { return try await syncHandler(request, baseURL, idx) }
        return SyncResponse(
            taken: request.items.last?.n ?? 0,
            now: Date(),
            id: request.items.first?.payload.identityTarget ?? request.person.id,
            heard: request.open ? Date() : nil,
            revision: Int64(idx + 1),
            records: [],
            answers: [:]
        )
    }

    func purchase(_ request: SyncPurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
        let idx = purchaseRequests.count
        purchaseRequests.append((request, baseURL))
        if let purchaseHandler { return try await purchaseHandler(request, baseURL, idx) }
        return SyncPurchaseResponse(now: Date(), facts: SyncFacts(revision: 1))
    }

    func spend(_ request: SyncSpendRequest, baseURL: URL?) async throws -> SyncSpendResponse {
        let idx = spendRequests.count
        spendRequests.append((request, baseURL))
        if let spendHandler { return try await spendHandler(request, baseURL, idx) }
        return SyncSpendResponse(now: Date(), operation: request.operation, feature: request.feature, amount: request.amount, spent: true, balance: 10, unlimited: false)
    }

    func call(_ request: SyncCallRequest, baseURL: URL?) async throws -> SyncCallResponse {
        let idx = callRequests.count
        callRequests.append((request, baseURL))
        if let callHandler { return try await callHandler(request, baseURL, idx) }
        return SyncCallResponse(now: Date(), asked: "aa", statusCode: 200)
    }

    func wait(install: UUID, revision: Int64, baseURL: URL?) async throws -> SyncWaitResponse {
        let idx = waitRequests.count
        waitRequests.append((install, revision, baseURL))
        if let waitHandler { return try await waitHandler(install, revision, baseURL, idx) }
        return SyncWaitResponse(changed: false)
    }

    func sendEvents(_ request: SyncEventsBatchRequest) async throws -> SyncEventsBatchResponse {
        let idx = eventsRequests.count
        eventsRequests.append(request)
        if let eventsHandler { return try await eventsHandler(request, idx) }
        return SyncEventsBatchResponse(accepted: request.events.count, now: Date())
    }

    func fetchPublished(ifNoneMatch: String?) async throws -> SyncPublishedFetchResult {
        let idx = publishedRequests.count
        publishedRequests.append(ifNoneMatch)
        if let publishedHandler { return try await publishedHandler(ifNoneMatch, idx) }
        return .notModified(etag: ifNoneMatch)
    }
}

// MARK: - SyncCoordinator Tests

final class SyncCoordinatorTests: XCTestCase {
    private var tempDir: URL!
    private var trackedStores: [SyncStore] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        trackedStores = []
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncCoordinatorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for store in trackedStores {
            await store.close()
        }
        trackedStores = []
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try await super.tearDown()
    }

    private func makeStack(
        initialDistinctId: String = "anon_1",
        config: SyncCoordinatorConfiguration = SyncCoordinatorConfiguration()
    ) throws -> (MockSyncApi, SyncStore, SyncCoordinator) {
        let api = MockSyncApi()
        let store = try SyncStore(
            databaseURL: tempDir.appendingPathComponent("sync-\(UUID().uuidString).db"),
            initialDistinctId: initialDistinctId
        )
        trackedStores.append(store)
        let coordinator = SyncCoordinator(api: api, store: store, configuration: config)
        return (api, store, coordinator)
    }

    func testSync409GapResendsFromTakenPlusOne() async throws {
        let (api, _, coordinator) = try makeStack()
        _ = try await coordinator.setProperties(set: ["a": AnyCodable(1)])
        _ = try await coordinator.setProperties(set: ["b": AnyCodable(2)])
        _ = try await coordinator.setProperties(set: ["c": AnyCodable(3)])

        await api.setSyncHandler { req, _, attempt in
            if attempt == 0 {
                XCTAssertEqual(req.items.map(\.n), [1, 2, 3])
                throw NuxieSyncApiError.syncGap(taken: 1, message: "gap")
            }
            XCTAssertEqual(req.items.map(\.n), [2, 3])
            return SyncResponse(taken: 3, now: Date(), id: "anon_1", heard: nil, revision: 2)
        }

        let snap = try await coordinator.sync(open: false)
        XCTAssertEqual(snap.revision, 2)
        let calls = await api.syncRequests
        XCTAssertEqual(calls.count, 2)
    }

    func testSync421MovesStickyHomeAndRetries() async throws {
        let (api, _, coordinator) = try makeStack()
        let euHome = URL(string: "https://eu.sdk.nuxie.dev")!

        await api.setSyncHandler { _, host, attempt in
            if attempt == 0 {
                XCTAssertNil(host)
                throw NuxieSyncApiError.moved(region: 2, home: euHome, message: "moved")
            }
            XCTAssertEqual(host, euHome)
            return SyncResponse(taken: 0, now: Date(), id: "anon_1", heard: Date(), revision: 1, records: [], answers: [:])
        }

        let snap = try await coordinator.sync(open: true)
        XCTAssertEqual(snap.home, euHome)
        let calls = await api.syncRequests
        XCTAssertEqual(calls.count, 2)
    }

    func testSync410GoneWipesStatePausesTrafficAndResetInstallResumes() async throws {
        let (api, store, coordinator) = try makeStack()
        let oldInstall = await coordinator.installState().installId
        _ = try await coordinator.setProperties(set: ["k": AnyCodable("v")])

        await api.setSyncHandler { _, _, _ in
            throw NuxieSyncApiError.gone(message: "deleted")
        }

        do {
            _ = try await coordinator.sync(open: true)
            XCTFail("Expected 410 gone")
        } catch let error as NuxieSyncApiError {
            XCTAssertEqual(error, .gone(message: "deleted"))
        }

        let state = await coordinator.currentState()
        XCTAssertTrue(state.isTombstoned)
        let pending = try await store.pendingSyncItemCount()
        XCTAssertEqual(pending, 0)

        do {
            _ = try await coordinator.trackEvent(name: "blocked")
            XCTFail("Expected tombstoned")
        } catch let error as SyncCoordinatorError {
            XCTAssertEqual(error, .tombstoned)
        }

        // Reset mints a new install UUID and allows traffic to resume.
        let fresh = try await coordinator.resetInstall(newDistinctId: "anon_fresh")
        XCTAssertNotEqual(fresh.installId, oldInstall)
        XCTAssertEqual(fresh.nextSequenceNumber, 1)

        await api.setSyncHandler { req, _, _ in
            XCTAssertEqual(req.install, fresh.installId.uuidString.lowercased())
            return SyncResponse(taken: 0, now: Date(), id: "anon_fresh", heard: Date(), revision: 1)
        }
        let resumed = try await coordinator.sync(open: true)
        XCTAssertEqual(resumed.distinctId, "anon_fresh")
        XCTAssertFalse(resumed.isTombstoned)
    }

    func testSync413SplitsBatchAndShedsHaveOnNonNuxSingletonWithOpenFollowUp() async throws {
        let (api, _, coordinator) = try makeStack()
        _ = try await coordinator.setProperties(set: ["a": AnyCodable(1)])
        _ = try await coordinator.setProperties(set: ["b": AnyCodable(2)])

        let copy = HeldCopy(experience: "exp_1", id: 1, generation: 1)
        await api.setSyncHandler { req, _, _ in
            if req.items.count > 1 {
                throw NuxieSyncApiError.payloadTooLarge(message: "too large")
            }
            if req.items.first?.n == 1 && !(req.have ?? []).isEmpty {
                throw NuxieSyncApiError.payloadTooLarge(message: "singleton + have too large")
            }
            return SyncResponse(
                taken: req.items.last?.n ?? 2,
                now: Date(),
                id: "anon_1",
                heard: req.open ? Date() : nil,
                revision: Int64(req.items.last?.n ?? 3),
                records: [],
                answers: [:]
            )
        }

        let snap = try await coordinator.sync(open: true, haveProvider: { [copy] })
        XCTAssertEqual(snap.answersHave["exp_1"], copy)
        XCTAssertTrue(snap.answersWereOpen)
        let reqs = await api.syncRequests.map(\.0)
        // Attempt 0: [1, 2] -> 413
        // Attempt 1: [1] with have -> 413
        // Attempt 2: [1] without have (open: false) -> 200
        // Attempt 3: [2] with have (open: true) -> 200
        XCTAssertEqual(reqs.count, 4)
        XCTAssertEqual(reqs[0].items.map(\.n), [1, 2])
        XCTAssertEqual(reqs[1].items.map(\.n), [1])
        XCTAssertEqual(reqs[2].items.map(\.n), [1])
        XCTAssertEqual(reqs[2].have, [])
        XCTAssertFalse(reqs[2].open)
        XCTAssertEqual(reqs[3].items.map(\.n), [2])
        XCTAssertEqual(reqs[3].have, [copy])
        XCTAssertTrue(reqs[3].open)
    }

    func testDualLaneEdge404FallbackAndBootstrapCountedEvents() async throws {
        let (api, _, coordinator) = try makeStack()
        _ = try await coordinator.trackEvent(id: "ev_1", name: "plain_ev")
        _ = try await coordinator.trackEvent(id: "ev_2", name: "counted_ev")

        await api.setSyncHandler { req, _, attempt in
            if attempt == 0 {
                // Bootstrap empty sync delivers published with counted_events.
                XCTAssertTrue(req.items.isEmpty)
                return SyncResponse(
                    taken: 0,
                    now: Date(),
                    id: "anon_1",
                    heard: Date(),
                    revision: 1,
                    published: SyncPublished(tag: "t1", countedEvents: ["counted_ev"])
                )
            }
            return SyncResponse(taken: req.items.last?.n ?? 0, now: Date(), id: "anon_1", heard: Date(), revision: 2)
        }
        await api.setEventsHandler { _, _ in
            throw NuxieSyncApiError.notFound(message: "no edge")
        }

        _ = try await coordinator.sync(open: true)
        let unsupported = await coordinator.eventsEndpointUnsupported
        XCTAssertTrue(unsupported)

        let syncReqs = await api.syncRequests.map(\.0)
        XCTAssertEqual(syncReqs.count, 2)
        // After 404 fallback, both events were promoted in capture order with edge_sent=false.
        XCTAssertEqual(syncReqs[1].items.count, 2)
        if case .event(let name0, _, _, let edgeSent0) = syncReqs[1].items[0].payload,
           case .event(let name1, _, _, let edgeSent1) = syncReqs[1].items[1].payload {
            XCTAssertEqual(name0, "plain_ev")
            XCTAssertFalse(edgeSent0)
            XCTAssertEqual(name1, "counted_ev")
            XCTAssertFalse(edgeSent1)
        } else {
            XCTFail("Expected both promoted events in capture order")
        }
    }

    func testPurchaseSpendAndCallSyncPendingIdentityAndRetry409SyncFirst() async throws {
        let (api, _, coordinator) = try makeStack(initialDistinctId: "anon_1")
        _ = try await coordinator.identify(distinctId: "user_paid")

        let syncedBeforePurchase = SendableBox<Bool>(false)
        await api.setSyncHandler { req, _, _ in
            syncedBeforePurchase.set(true)
            return SyncResponse(
                taken: req.items.last?.n ?? 0,
                now: Date(),
                id: "user_paid",
                heard: nil,
                revision: 1,
                facts: SyncFacts(revision: 1)
            )
        }
        await api.setPurchaseHandler { _, _, _ in
            XCTAssertTrue(syncedBeforePurchase.get(), "Pending identify must sync before purchase")
            return SyncPurchaseResponse(
                now: Date(),
                facts: SyncFacts(
                    revision: 2,
                    access: ["pro": SyncFactAccess(ends: nil, changed: Date(), balance: 100, unlimited: false)]
                )
            )
        }

        let purchaseRes = try await coordinator.submitPurchase(transactionJwt: "jwt_1", reason: .purchase)
        XCTAssertEqual(purchaseRes.facts?.revision, 2)
        let stateAfterPurchase = await coordinator.currentState()
        XCTAssertEqual(stateAfterPurchase.facts?.access["pro"]?.balance, 100)

        // Spend hitting 409 syncFirstRequired retries once after syncing.
        await api.setSpendHandler { req, _, attempt in
            if attempt == 0 {
                throw NuxieSyncApiError.syncFirstRequired(message: "sync first")
            }
            return SyncSpendResponse(
                now: Date(),
                operation: req.operation,
                feature: req.feature,
                amount: req.amount,
                spent: true,
                balance: 95,
                unlimited: false,
                facts: SyncFacts(revision: 3)
            )
        }
        let spendRes = try await coordinator.spend(feature: "pro", amount: 5, operation: "op_1")
        XCTAssertTrue(spendRes.spent)
        XCTAssertEqual(spendRes.balance, 95)
        let spendCalls = await api.spendRequests
        XCTAssertEqual(spendCalls.count, 2)
    }

    func testOutOfScopeForegroundNuxReportDefersWithoutAssigningWireN() async throws {
        let (api, store, coordinator) = try makeStack(initialDistinctId: "user_A")
        let installId = await coordinator.installState().installId
        let noteBytes = Data([0x50, 0x52, 0x4d, 0x43, 1, 5, 0, 6])

        _ = try await coordinator.enqueueNuxReport(
            sessionId: "s1",
            experience: "exp_1",
            plan: "plan_1",
            reportNumber: 1,
            kind: .note,
            saidExperience: "exp_1",
            saidPlan: nil,
            said: noteBytes,
            ifInstallId: installId,
            ifDistinctIds: ["user_A"]
        )

        // Provider is scoped to a different person -> foreground open sync must defer without hitting wire or assigning wire_n.
        await coordinator.setScopedHaveProvider({
            HeldCopies(installId: installId, distinctIds: ["user_OTHER"], copies: [])
        }, owner: UUID())

        _ = try await coordinator.sync(open: true)
        let syncs1 = await api.syncRequests
        XCTAssertEqual(syncs1.count, 0)
        let installAfterDefer = await store.installState()
        XCTAssertEqual(installAfterDefer.nextSequenceNumber, 1, "Deferred batch must not assign wire_n")

        // Once provider matches user_A, open sync delivers the report with `have`.
        let copy = HeldCopy(experience: "exp_1", id: 1, generation: 1)
        await coordinator.setScopedHaveProvider({
            HeldCopies(installId: installId, distinctIds: ["user_A"], copies: [copy])
        }, owner: UUID())
        let snap = try await coordinator.sync(open: true)
        let syncs2 = await api.syncRequests
        XCTAssertEqual(syncs2.count, 1)
        XCTAssertTrue(syncs2[0].0.open)
        XCTAssertEqual(syncs2[0].0.have, [copy])
        XCTAssertEqual(snap.answersHave["exp_1"], copy)
    }

    func testForegroundWaitWakeAndHeartbeatAndDeinitCancellation() async throws {
        let config = SyncCoordinatorConfiguration(heartbeatInterval: 0.08, initialRetryBackoff: 0.02)
        let (api, store, _) = try makeStack(config: config)
        var coordinator: SyncCoordinator? = SyncCoordinator(api: api, store: store, configuration: config)

        let wakeSynced = expectation(description: "wait wake triggers second open sync")
        let syncCount = SendableBox<Int>(0)
        await api.setSyncHandler { req, _, _ in
            var c = 0
            syncCount.mutate { $0 += 1; c = $0 }
            if c == 2 { wakeSynced.fulfill() }
            return SyncResponse(taken: 0, now: Date(), id: "anon_1", heard: Date(), revision: Int64(c), records: [], answers: [:])
        }
        let waitReturnedChanged = SendableBox<Bool>(false)
        await api.setWaitHandler { _, _, _, _ in
            var shouldReturn = false
            waitReturnedChanged.mutate { done in
                if !done { done = true; shouldReturn = true }
            }
            if shouldReturn {
                return SyncWaitResponse(changed: true)
            }
            try await Task.sleep(nanoseconds: 10_000_000_000)
            return SyncWaitResponse(changed: false)
        }

        await coordinator?.startForeground()
        await fulfillment(of: [wakeSynced], timeout: 2.0)

        weak var weakCoord = coordinator
        coordinator = nil
        // Give detached loops a brief beat to notice cancellation & release.
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNil(weakCoord, "Foreground loops must not retain SyncCoordinator")
    }

    func testNuxSyncChannelCallServerParsesJSONObject() async throws {
        let (api, _, coordinator) = try makeStack(initialDistinctId: "user_1")
        let channel = DefaultPrimerSyncChannel(coordinator: coordinator)
        let installId = await channel.installState().installId

        let response = try await channel.callServer(
            experience: "exp_1",
            callId: SyncCallId(record: 1, generation: 1, counter: 1),
            send: "submit",
            argumentsJSON: #"{"score": 42}"#,
            ifInstallId: installId,
            ifDistinctIds: ["user_1"]
        )
        XCTAssertEqual(response.statusCode, 200)
        let firstCall = await api.callRequests.first?.0
        let callReq = try XCTUnwrap(firstCall)
        XCTAssertEqual(callReq.arguments["score"]?.value as? Int, 42)
    }

    func testFlushEventsClassifiesBeforeEdgeAckOnFreshInstall() async throws {
        let (api, _, coordinator) = try makeStack(initialDistinctId: "anon_fresh")
        _ = try await coordinator.trackEvent(id: "ev_1", name: "counted_ev")

        await api.setPublishedHandler { _, _ in
            .modified(
                SyncPublished(tag: "t1", countedEvents: ["counted_ev"]),
                etag: "\"t1\""
            )
        }

        let delivered = try await coordinator.flushEvents()
        // 1 accepted by Edge + 1 counted copy acknowledged by /v1/sync
        XCTAssertEqual(delivered, 2)
        let pubReqs = await api.publishedRequests
        XCTAssertEqual(pubReqs.count, 1, "Fresh install must classify counted_events before acking Edge")
        let edgeReqs = await api.eventsRequests
        XCTAssertEqual(edgeReqs.count, 1)
        let syncReqs = await api.syncRequests.map(\.0)
        XCTAssertEqual(syncReqs.count, 1)
        XCTAssertEqual(syncReqs[0].items.count, 1)
        if case .event(let name, _, _, let edgeSent) = syncReqs[0].items[0].payload {
            XCTAssertEqual(name, "counted_ev")
            XCTAssertTrue(edgeSent)
        } else {
            XCTFail("Expected counted event copy on /v1/sync")
        }
    }

    func testFlushEventsAfter404FallbackReturnsSyncAcknowledgedCount() async throws {
        let (api, _, coordinator) = try makeStack(initialDistinctId: "anon_1")
        _ = try await coordinator.trackEvent(id: "ev_1", name: "ev_a")
        _ = try await coordinator.trackEvent(id: "ev_2", name: "ev_b")

        await api.setPublishedHandler { _, _ in
            throw NuxieSyncApiError.notFound(message: "no edge")
        }
        await api.setEventsHandler { _, _ in
            throw NuxieSyncApiError.notFound(message: "no edge")
        }

        let delivered = try await coordinator.flushEvents()
        XCTAssertEqual(delivered, 2)
        let unsupported = await coordinator.eventsEndpointUnsupported
        XCTAssertTrue(unsupported)
    }

    func testSpendRejectsWhenIdentityChangesDuringPrerequisiteSync() async throws {
        let (api, _, coordinator) = try makeStack(initialDistinctId: "anon_1")
        _ = try await coordinator.identify(distinctId: "user_A")

        let syncEntered = expectation(description: "prerequisite sync started")
        let allowSyncFinish = AsyncGate()

        await api.setSyncHandler { req, _, attempt in
            if attempt == 0 {
                syncEntered.fulfill()
                await allowSyncFinish.wait()
            }
            let targetId = req.items.first?.payload.identityTarget ?? "user_A"
            return SyncResponse(taken: req.items.last?.n ?? 0, now: Date(), id: targetId, heard: nil, revision: Int64(attempt + 1))
        }

        let spendTask = Task {
            try await coordinator.spend(feature: "credits", amount: 1, operation: "op_pinned")
        }

        await fulfillment(of: [syncEntered], timeout: 2.0)
        // Mutate identity while prerequisite sync is in flight!
        _ = try await coordinator.resetIdentity(newAnonymousId: "anon_B")
        await allowSyncFinish.open()

        do {
            _ = try await spendTask.value
            XCTFail("Expected identityChangedInFlight error")
        } catch let error as SyncCoordinatorError {
            XCTAssertEqual(error, .identityChangedInFlight)
        }
        let spendCalls = await api.spendRequests
        XCTAssertEqual(spendCalls.count, 0, "Spend must never hit wire after identity changed in flight")
    }

    func testPurchaseRejectsWhenIdentityChangesWhileWaitingForLane() async throws {
        let (api, _, coordinator) = try makeStack(initialDistinctId: "user_A")
        let syncStarted = expectation(description: "blocking sync started")
        let allowSyncFinish = AsyncGate()

        await api.setSyncHandler { req, _, attempt in
            if attempt == 0 {
                syncStarted.fulfill()
                await allowSyncFinish.wait()
            }
            let target = req.items.first?.payload.identityTarget ?? "user_A"
            return SyncResponse(taken: req.items.last?.n ?? 0, now: Date(), id: target, heard: nil, revision: Int64(attempt + 1))
        }

        // Hold the serial lane with an in-flight sync.
        let blockingSync = Task { try await coordinator.sync(open: false) }
        await fulfillment(of: [syncStarted], timeout: 2.0)

        // Start a purchase while user_A is active; it blocks waiting for the lane.
        let purchaseTask = Task {
            try await coordinator.submitPurchase(transactionJwt: "jwt_A", reason: .purchase)
        }
        try await Task.sleep(nanoseconds: 20_000_000)

        // Switch identity to user_B before the blocking sync finishes.
        _ = try await coordinator.resetIdentity(newAnonymousId: "anon_B")
        await allowSyncFinish.open()
        _ = try await blockingSync.value

        do {
            _ = try await purchaseTask.value
            XCTFail("Expected identityChangedInFlight error")
        } catch let error as SyncCoordinatorError {
            XCTAssertEqual(error, .identityChangedInFlight)
        }
        let purchaseCalls = await api.purchaseRequests
        XCTAssertEqual(purchaseCalls.count, 0, "Purchase initiated for user_A must never submit under anon_B")
    }

    func testResetInstallProceedsPastHungHaveProvider() async throws {
        let (_, _, coordinator) = try makeStack(initialDistinctId: "user_A")
        let providerEntered = expectation(description: "have provider entered")
        let neverGate = AsyncGate()

        await coordinator.setScopedHaveProvider({
            providerEntered.fulfill()
            await neverGate.wait()
            return HeldCopies.unscoped([])
        }, owner: UUID())

        let syncTask = Task { try await coordinator.sync(open: true) }
        await fulfillment(of: [providerEntered], timeout: 2.0)

        let fresh = try await coordinator.resetInstall(newDistinctId: "anon_fresh")
        XCTAssertEqual(fresh.currentDistinctId, "anon_fresh")

        do {
            _ = try await syncTask.value
            XCTFail("Expected cancelled/reset sync")
        } catch {
            // Expected cancellation or installResetInFlight
        }
        await neverGate.open()
    }

    func testFlushEventsPreservesAcceptedEdgeCountWhenFollowUpSyncFails() async throws {
        let (api, store, coordinator) = try makeStack(initialDistinctId: "anon_1")
        let installId = await coordinator.installState().installId
        _ = try await store.applyPublished(
            SyncPublished(tag: "t1", countedEvents: ["counted_ev"]),
            etag: "t1",
            installId: installId
        )
        _ = try await coordinator.trackEvent(id: "ev_1", name: "counted_ev")

        await api.setSyncHandler { _, _, _ in
            throw NuxieSyncApiError.transportError("temporary origin outage")
        }

        let delivered = try await coordinator.flushEvents()
        XCTAssertEqual(delivered, 1, "Accepted Edge delivery must be preserved when follow-up /v1/sync fails transiently")
        let stillPendingSync = try await store.pendingSyncItemCount()
        XCTAssertEqual(stillPendingSync, 1, "Counted event copy must remain queued for /v1/sync")
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            if isOpen {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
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

    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ newValue: T) { lock.withLock { value = newValue } }
    func mutate(_ block: (inout T) -> Void) { lock.withLock { block(&value) } }
}
