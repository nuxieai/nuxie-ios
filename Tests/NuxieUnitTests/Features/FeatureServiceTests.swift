import Foundation
import XCTest
@_spi(Testing) @testable import Nuxie
@testable import NuxieTestSupport

private actor FeatureMockSyncApi: NuxieSyncApiProtocol {
    nonisolated let apiKey = "pk_test_features"
    nonisolated let baseURL = SyncEndpoints.staging

    var syncCount = 0
    var spendCount = 0
    var syncHandler: (@Sendable (SyncRequest, Int) async throws -> SyncResponse)?
    var spendHandler: (@Sendable (SyncSpendRequest, Int) async throws -> SyncSpendResponse)?

    func setSyncHandler(_ h: @escaping @Sendable (SyncRequest, Int) async throws -> SyncResponse) { syncHandler = h }
    func setSpendHandler(_ h: @escaping @Sendable (SyncSpendRequest, Int) async throws -> SyncSpendResponse) { spendHandler = h }

    func sync(_ request: SyncRequest, baseURL: URL?) async throws -> SyncResponse {
        let idx = syncCount
        syncCount += 1
        if let syncHandler { return try await syncHandler(request, idx) }
        return SyncResponse(taken: request.items.last?.n ?? 0, now: Date(), id: request.person.id, heard: nil, revision: Int64(idx + 1))
    }

    func purchase(_ request: SyncPurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
        SyncPurchaseResponse(now: Date(), facts: SyncFacts(revision: 1))
    }

    func spend(_ request: SyncSpendRequest, baseURL: URL?) async throws -> SyncSpendResponse {
        let idx = spendCount
        spendCount += 1
        if let spendHandler { return try await spendHandler(request, idx) }
        return SyncSpendResponse(now: Date(), operation: request.operation, feature: request.feature, amount: request.amount, spent: true, balance: 0, unlimited: false)
    }

    func call(_ request: SyncCallRequest, baseURL: URL?) async throws -> SyncCallResponse {
        SyncCallResponse(now: Date(), asked: "aa", statusCode: 200)
    }

    func wait(install: UUID, revision: Int64, baseURL: URL?) async throws -> SyncWaitResponse {
        SyncWaitResponse(changed: false)
    }

    func sendEvents(_ request: SyncEventsBatchRequest) async throws -> SyncEventsBatchResponse {
        SyncEventsBatchResponse(accepted: request.events.count, now: Date())
    }

    func fetchPublished(ifNoneMatch: String?) async throws -> SyncPublishedFetchResult {
        .notModified(etag: ifNoneMatch)
    }
}

final class FeatureServiceTests: XCTestCase {
    private var tempDir: URL!
    private var stores: [SyncStore] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        stores = []
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FeatureServiceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for store in stores { await store.close() }
        stores = []
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        try await super.tearDown()
    }

    private func makeStack(
        distinctId: String = "user_1",
        dateProvider: DateProviderProtocol = SystemDateProvider(),
        flushPendingPurchases: @escaping @Sendable () async -> Void = {}
    ) throws -> (FeatureMockSyncApi, SyncStore, SyncCoordinator, FeatureInfo, FeatureService) {
        let api = FeatureMockSyncApi()
        let store = try SyncStore(
            databaseURL: tempDir.appendingPathComponent("sync-\(UUID().uuidString).db"),
            initialDistinctId: distinctId,
            nowProvider: { dateProvider.now() }
        )
        stores.append(store)
        let coordinator = SyncCoordinator(api: api, store: store)
        let info = FeatureInfo()
        let service = FeatureService(
            syncCoordinator: coordinator,
            featureInfo: info,
            initialDistinctId: distinctId,
            dateProvider: dateProvider,
            flushPendingPurchases: flushPendingPurchases
        )
        return (api, store, coordinator, info, service)
    }

    func testZeroRTTLocalReadsAndServerClockOffsetExpiry() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_750_000_000)
        let clock = MockDateProvider(initialDate: baseNow)
        let (api, store, _, info, service) = try makeStack(dateProvider: clock)
        let installId = await store.installState().installId

        // Seed cached facts directly in SyncStore (simulating cold-start hydration on launch 2).
        let facts = SyncFacts(
            revision: 1,
            access: [
                "pro": SyncFactAccess(ends: baseNow.addingTimeInterval(300), changed: baseNow),
                "expired": SyncFactAccess(ends: baseNow.addingTimeInterval(-10), changed: baseNow),
                "credits": SyncFactAccess(
                    ends: nil,
                    changed: baseNow,
                    balance: 10,
                    unlimited: false,
                    stale: baseNow.addingTimeInterval(600)
                ),
            ]
        )
        _ = try await store.applyFacts(facts, serverNow: baseNow, installId: installId)
        await service.start()

        // 0ms synchronous reads on FeatureInfo & 0-RTT async hasFeature.
        let (isPro, isExpired, canAfford5, canAfford20, balance, state) = await MainActor.run {
            (
                info.isAllowed("pro"),
                info.isAllowed("expired"),
                info.isAllowed("credits", requiredBalance: 5),
                info.isAllowed("credits", requiredBalance: 20),
                info.balance("credits"),
                info.state
            )
        }
        XCTAssertTrue(isPro)
        XCTAssertFalse(isExpired)
        XCTAssertTrue(canAfford5)
        XCTAssertFalse(canAfford20)
        XCTAssertEqual(balance, 10)
        XCTAssertEqual(state, FeatureInfo.State.ready)

        let proAccess = try await service.hasFeature("pro")
        XCTAssertTrue(proAccess.allowed)
        let creditAccess = try await service.hasFeature("credits", requiredBalance: 5)
        XCTAssertTrue(creditAccess.allowed)
        XCTAssertEqual(creditAccess.balance, 10)

        let syncs = await api.syncCount
        XCTAssertEqual(syncs, 0, "Cached fresh facts must serve hasFeature with 0 network calls")

        // Advance clock past `credits.stale` -> must automatically refresh via /v1/sync!
        await api.setSyncHandler { req, _ in
            SyncResponse(
                taken: 0,
                now: baseNow.addingTimeInterval(700),
                id: req.person.id,
                heard: nil,
                revision: 2,
                facts: SyncFacts(
                    revision: 2,
                    access: [
                        "credits": SyncFactAccess(
                            ends: nil,
                            changed: baseNow.addingTimeInterval(700),
                            balance: 50,
                            unlimited: false,
                            stale: baseNow.addingTimeInterval(3_600)
                        )
                    ]
                )
            )
        }
        clock.advance(by: 700)
        let refilled = try await service.hasFeature("credits", requiredBalance: 25)
        XCTAssertTrue(refilled.allowed)
        XCTAssertEqual(refilled.balance, 50)
        let syncsAfterStale = await api.syncCount
        XCTAssertEqual(syncsAfterStale, 1, "Stale metered feature must refresh automatically")
        await service.stop()
    }

    func testSpendFeatureFlushesPendingPurchaseAndUpdatesFeatureInfoInOneRTT() async throws {
        let flushedFlag = LockedBox(false)
        let (api, store, _, info, service) = try makeStack(flushPendingPurchases: {
            flushedFlag.set(true)
        })
        let installId = await store.installState().installId
        _ = try await store.applyFacts(
            SyncFacts(
                revision: 1,
                access: ["credits": SyncFactAccess(ends: nil, changed: Date(), balance: 10, unlimited: false)]
            ),
            serverNow: Date(),
            installId: installId
        )
        await service.start()
        await service.setReconcilingPurchases(true)

        let reconcilingState = await MainActor.run { info.state }
        XCTAssertEqual(reconcilingState, .reconciling)

        await api.setSpendHandler { req, _ in
            SyncSpendResponse(
                now: Date(),
                operation: req.operation,
                feature: req.feature,
                amount: req.amount,
                spent: true,
                balance: 7,
                unlimited: false,
                facts: SyncFacts(
                    revision: 2,
                    access: ["credits": SyncFactAccess(ends: nil, changed: Date(), balance: 7, unlimited: false)]
                )
            )
        }

        let result = try await service.spendFeature("credits", amount: 3, operation: "op_123")
        XCTAssertTrue(flushedFlag.get(), "spendFeature must flush pending purchases while reconciling")
        XCTAssertTrue(result.spent)
        XCTAssertEqual(result.balance, 7)
        XCTAssertEqual(result.operation, "op_123")

        let updatedBalance = await MainActor.run { info.balance("credits") }
        XCTAssertEqual(updatedBalance, 7)
        await service.stop()
    }

    func testFeatureInfoPreviewAndDelegateNotifications() async throws {
        let preview = await MainActor.run {
            FeatureInfo.preview([
                "pro": FeatureAccess(featureId: "pro", allowed: true),
                "credits": FeatureAccess(featureId: "credits", allowed: true, isMetered: true, balance: 12),
            ])
        }

        let (allowedPro, canAfford10, canAfford15, state) = await MainActor.run {
            (
                preview.isAllowed("pro"),
                preview.isAllowed("credits", requiredBalance: 10),
                preview.isAllowed("credits", requiredBalance: 15),
                preview.state
            )
        }
        XCTAssertTrue(allowedPro)
        XCTAssertTrue(canAfford10)
        XCTAssertFalse(canAfford15)
        XCTAssertEqual(state, FeatureInfo.State.ready)

        let changes = LockedBox<[(String, Bool?, Bool)]>([])
        await MainActor.run {
            preview.onFeatureChange = { id, old, new in
                var current = changes.get()
                current.append((id, old?.allowed, new.allowed))
                changes.set(current)
            }
            preview.publish(
                features: ["pro": FeatureAccess(featureId: "pro", allowed: false)],
                state: .ready,
                identityGeneration: 1
            )
        }
        XCTAssertEqual(changes.get().count, 2) // pro changed true->false, credits removed true->false
    }

    func testSupersededHasFeatureRejectsPreviousCustomerAccess() async throws {
        let (api, _, _, _, service) = try makeStack(distinctId: "user_A")
        await service.start()

        let started = expectation(description: "sync started")
        let releaseGate = AsyncGate()
        await api.setSyncHandler { req, _ in
            started.fulfill()
            await releaseGate.wait()
            return SyncResponse(
                taken: 0,
                now: Date(),
                id: "user_A",
                heard: nil,
                revision: 1,
                facts: SyncFacts(revision: 1, access: ["pro": SyncFactAccess(ends: nil, changed: Date())])
            )
        }

        let inFlight = Task {
            try await service.hasFeature("pro", refresh: true)
        }
        await fulfillment(of: [started], timeout: 2.0)

        // Identify user_B while user_A's sync is still in flight!
        await service.handleIdentityChanged(distinctId: "user_B", identityGeneration: 2)
        await releaseGate.open()

        do {
            _ = try await inFlight.value
            XCTFail("Expected superseded hasFeature to throw CancellationError instead of returning user_A's access")
        } catch is CancellationError {
            // Expected
        }
        await service.stop()
    }

    func testDelayedStartAndBufferedStreamSnapshotsNeverRollBackNewerFeatures() async throws {
        // 1. Delayed `start(initialSnapshot:)` after `refreshFeatures` must not regress to empty facts.
        do {
            let (api, store, coordinator, info, service) = try makeStack(distinctId: "user_1")
            let staleInitial = store.initialSynchronousState
            await api.setSyncHandler { req, idx in
                let access: [String: SyncFactAccess] = idx >= 1
                    ? ["pro": SyncFactAccess(ends: nil, changed: Date())]
                    : [:]
                return SyncResponse(
                    taken: 0,
                    now: Date(),
                    id: req.person.id,
                    heard: nil,
                    revision: Int64(idx + 1),
                    facts: SyncFacts(revision: Int64(idx + 1), access: access)
                )
            }

            _ = try await coordinator.sync()
            let refreshed = try await service.refreshFeatures(forceFullSync: true)
            XCTAssertEqual(refreshed["pro"]?.allowed, true)

            // Delayed startup task running after refreshFeatures must keep the newer snapshot.
            await service.start(initialSnapshot: staleInitial)
            let proAfterStart = try await service.hasFeature("pro")
            XCTAssertTrue(proAfterStart.allowed)
            let syncs = await api.syncCount
            XCTAssertEqual(syncs, 2, "Delayed start must not clear cached facts or trigger an extra sync")
            let infoAllowed = await MainActor.run { info.isAllowed("pro") }
            XCTAssertTrue(infoAllowed)
            await service.stop()
        }

        // 2. Concurrent sync + observation stream updates must never roll back newer refreshed access.
        for _ in 0..<25 {
            let (api, _, coordinator, info, service) = try makeStack(distinctId: "user_1")
            await api.setSyncHandler { req, idx in
                let access: [String: SyncFactAccess] = idx >= 1
                    ? ["pro": SyncFactAccess(ends: nil, changed: Date())]
                    : [:]
                return SyncResponse(
                    taken: 0,
                    now: Date(),
                    id: req.person.id,
                    heard: nil,
                    revision: Int64(idx + 1),
                    facts: SyncFacts(revision: Int64(idx + 1), access: access)
                )
            }

            let startTask = Task { await service.start() }
            _ = try await coordinator.sync()
            _ = try await service.refreshFeatures(forceFullSync: true)
            let pro = try await service.hasFeature("pro")
            XCTAssertTrue(pro.allowed)
            let syncs = await api.syncCount
            XCTAssertEqual(syncs, 2)
            _ = await startTask.value
            await Task.yield()
            let proAfterYield = try await service.hasFeature("pro")
            XCTAssertTrue(proAfterYield.allowed)
            let syncsAfterYield = await api.syncCount
            XCTAssertEqual(syncsAfterYield, 2)
            let infoAllowed = await MainActor.run { info.isAllowed("pro") }
            XCTAssertTrue(infoAllowed)
            await service.stop()
        }

        // 3. `hasFeature` must wait until `FeatureInfo` on MainActor reflects the synced snapshot even
        //    when `observationTask` enters `applySnapshot` first.
        for _ in 0..<25 {
            let (api, _, _, info, service) = try makeStack(distinctId: "user_1")
            await api.setSyncHandler { req, idx in
                SyncResponse(
                    taken: 0,
                    now: Date(),
                    id: req.person.id,
                    heard: nil,
                    revision: Int64(idx + 1),
                    facts: SyncFacts(
                        revision: Int64(idx + 1),
                        access: ["pro": SyncFactAccess(ends: nil, changed: Date())]
                    )
                )
            }
            await service.start()
            let pro = try await service.hasFeature("pro")
            XCTAssertTrue(pro.allowed)
            let infoAllowed = await MainActor.run { info.isAllowed("pro") }
            XCTAssertTrue(infoAllowed)
            await service.stop()
        }
    }
}

private actor AsyncGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        let list = waiters
        waiters.removeAll()
        list.forEach { $0.resume() }
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ newValue: T) { lock.withLock { value = newValue } }
}
