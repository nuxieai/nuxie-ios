import Foundation
import Quick
import Nimble
import XCTest
@testable import Nuxie
#if SWIFT_PACKAGE
@testable import NuxieTestSupport
#endif

private final class TransactionEvidenceEventSink: SystemEventSink, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func emit(_ name: String, properties _: [String: Any]?) {
        lock.withLock { storage.append(name) }
    }

    var names: [String] { lock.withLock { storage } }
}

private final class SuccessfulPurchaseSyncAPI: PurchaseSynchronizing, @unchecked Sendable {
    func syncTransaction(_ request: PurchaseRequest) async throws -> PurchaseResponse {
        let distinctId = request.distinctId
        return PurchaseResponse(
            success: true,
            customerId: distinctId,
            features: nil,
            error: nil
        )
    }
}

private final class UnavailablePurchaseSyncAPI: PurchaseSynchronizing, @unchecked Sendable {
    func syncTransaction(_ request: PurchaseRequest) async throws -> PurchaseResponse {
        throw URLError(.notConnectedToInternet)
    }
}

private final class RevokedPurchaseSyncAPI: PurchaseSynchronizing, @unchecked Sendable {
    func syncTransaction(_ request: PurchaseRequest) async throws -> PurchaseResponse {
        let distinctId = request.distinctId
        return PurchaseResponse(
            success: true,
            customerId: distinctId,
            features: [
                PurchaseFeature(
                    id: "feature-revoked",
                    extId: nil,
                    type: .boolean,
                    allowed: false,
                    balance: nil,
                    unlimited: false
                ),
            ],
            error: nil
        )
    }
}

private actor OptimisticProjectionRecorder {
    private var snapshots: [[OptimisticPurchaseEvidence]?] = []

    func record(_ evidence: [OptimisticPurchaseEvidence]?) {
        snapshots.append(evidence)
    }

    func latest() -> [OptimisticPurchaseEvidence]? {
        snapshots.last ?? nil
    }
}

private actor ActiveAuthoritySwitch {
    private var value: ActiveProductEvidenceAuthorityResolution = .readyNoMatch

    func set(_ value: ActiveProductEvidenceAuthorityResolution) {
        self.value = value
    }

    func get() -> ActiveProductEvidenceAuthorityResolution { value }
}

private actor SuspendedTransactionFinalization {
    private var started = false
    private var released = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func perform() async {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        guard !released else { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private actor SuspendedRevocationProjection {
    private var started = false
    private var released = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func observe(_ evidence: [OptimisticPurchaseEvidence]?) async {
        guard evidence?.contains(where: \.revoked) == true,
              !started else { return }
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        guard !released else { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private actor RecordingTransactionSyncAPI {
    private var transactionJWSs: [String] = []

    func syncTransaction(_ request: PurchaseRequest) async throws -> PurchaseResponse {
        let transactionJwt = request.transactionJwt
        let distinctId = request.distinctId
        transactionJWSs.append(transactionJwt)
        return PurchaseResponse(
            success: true,
            customerId: distinctId,
            features: nil,
            error: nil
        )
    }

    var recordedTransactionJWSs: [String] { transactionJWSs }
}

extension RecordingTransactionSyncAPI: PurchaseSynchronizing {}

final class TransactionEvidenceStoreTests: QuickSpec {
    override class func spec() {
        describe("TransactionEvidenceStore") {
            it("round trips minimum evidence and removes it when drained") {
                let root = FileManager.default.temporaryDirectory
                    .appendingPathComponent("evidence-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: root) }
                let store = TransactionEvidenceStore(customStoragePath: root)
                let evidence = StoredTransactionEvidence(
                    transactionJws: "signed-jws",
                    transactionId: "transaction-1",
                    originalTransactionId: "original-1",
                    productId: "product-1",
                    distinctId: "customer-1",
                    recordedAt: Date(timeIntervalSince1970: 10),
                    productFeatureIds: ["feature-1", "feature"],
                    isRevoked: false
                )

                store.save([evidence.transactionId: evidence])
                expect(store.load().valueTreatingAbsentAsEmpty([:])![evidence.transactionId]) == evidence
                store.save([:])
                expect(store.load().valueTreatingAbsentAsEmpty([:])!).to(beEmpty())
            }

            it("re-derives optimistic access after relaunch without persisting allowances") {
                let root = FileManager.default.temporaryDirectory
                    .appendingPathComponent("evidence-relaunch-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: root) }
                let evidence = StoredTransactionEvidence(
                    transactionJws: "signed-jws",
                    transactionId: "transaction-relaunch",
                    originalTransactionId: "original-relaunch",
                    productId: "product-relaunch",
                    distinctId: "customer-1",
                    recordedAt: Date(timeIntervalSince1970: 10),
                    isRevoked: false
                )
                TransactionEvidenceStore(customStoragePath: root).save([
                    evidence.transactionId: evidence,
                ])

                let relaunchedEvidence = TransactionEvidenceStore(customStoragePath: root)
                    .load()
                    .valueTreatingAbsentAsEmpty([:])!
                    .values
                    .map {
                        OptimisticPurchaseEvidence(
                            transactionId: $0.transactionId,
                            distinctId: $0.distinctId,
                            backendSynced: $0.answeredAt != nil,
                            revoked: $0.isRevoked
                        )
                    }
                let projection = OptimisticEntitlementProjection.derive(
                    evidence: relaunchedEvidence,
                    descriptorAllowances: [
                        evidence.transactionId: [OptimisticEntitlementAllowance(
                            featureId: "premium",
                            kind: .boolean,
                            unlimited: false,
                            allowance: nil
                        )],
                    ],
                    distinctId: "customer-1"
                )

                expect(projection?["premium"]?.kind) == .boolean
            }

        }
    }
}

final class TransactionObserverEvidenceRaceTests: XCTestCase {
    /// A send that fails schedules its retry even while another entry is
    /// still waiting for its first send.
    func testFailedSendSchedulesItsRetryWhileAnotherEntryIsUnsent() async {
        let mocks = MockFactory.shared
        let identity = MockIdentityService()
        identity.setDistinctId("customer")
        let store = InMemoryTransactionEvidenceStore()
        let waiting = StoredTransactionEvidence(
            transactionJws: "waiting-jws",
            transactionId: "waiting-transaction",
            originalTransactionId: "waiting-original",
            productId: "product",
            distinctId: "customer",
            recordedAt: mocks.dateProvider.now(),
            isRevoked: false
        )
        XCTAssertTrue(store.save([waiting.transactionId: waiting]))
        let observer = TransactionObserver(
            api: UnavailablePurchaseSyncAPI(),
            features: FeatureService(
                api: mocks.nuxieApi,
                identity: identity,
                profile: mocks.profileService,
                dateProvider: mocks.dateProvider,
                featureInfo: FeatureInfo(),
                cacheTTL: 300
            ),
            identity: identity,
            settings: NuxieRuntimeSettings(configuration: NuxieConfiguration(apiKey: "retry-schedule")),
            eventSink: TransactionEvidenceEventSink(),
            transactionServiceProvider: { fatalError("unused") },
            evidenceStore: store,
            dateProvider: mocks.dateProvider
        )
        addTeardownBlock { await observer.stopListening() }

        let failing = await observer.commit(.verified(
            VerifiedPurchaseEvidence(
                transactionJws: "failing-jws",
                transactionId: "failing-transaction",
                originalTransactionId: "failing-original",
                productId: "product",
                requester: .named("customer"),
                resolvesPendingPurchase: false,
                allowsDurableCheckoutAuthority: false,
                requiresAuthorityResolution: false
            ),
            source: .transactionStream
        ))
        let synced = await failing.syncTask?.value
        XCTAssertEqual(synced, false)

        let stored = store.load().valueTreatingAbsentAsEmpty([:])
        XCTAssertEqual(stored?["failing-transaction"]?.sendAttempts, 1)
        XCTAssertEqual(stored?["waiting-transaction"]?.sendAttempts, 0)
        let scheduled = await observer.hasScheduledOutboxRetry
        XCTAssertTrue(scheduled, "the failed send's retry is scheduled")
    }

    /// A purchase that fails for the first time is retried after the first
    /// backoff step, even while another entry is waiting out the one-hour cap.
    func testFirstFailureIsRetriedSoonWhileAnotherEntryWaitsAnHour() async {
        let clock = MockDateProvider()
        let mocks = MockFactory.shared
        let identity = MockIdentityService()
        identity.setDistinctId("customer")
        let store = InMemoryTransactionEvidenceStore()
        let capped = StoredTransactionEvidence(
            transactionJws: "capped-jws",
            transactionId: "capped-transaction",
            originalTransactionId: "capped-original",
            productId: "product",
            distinctId: "customer",
            recordedAt: clock.now(),
            isRevoked: false,
            sendAttempts: 7
        )
        XCTAssertTrue(store.save([capped.transactionId: capped]))
        let observer = TransactionObserver(
            api: UnavailablePurchaseSyncAPI(),
            features: FeatureService(
                api: mocks.nuxieApi,
                identity: identity,
                profile: mocks.profileService,
                dateProvider: clock,
                featureInfo: FeatureInfo(),
                cacheTTL: 300
            ),
            identity: identity,
            settings: NuxieRuntimeSettings(configuration: NuxieConfiguration(apiKey: "retry-due")),
            eventSink: TransactionEvidenceEventSink(),
            transactionServiceProvider: { fatalError("unused") },
            evidenceStore: store,
            dateProvider: clock
        )
        addTeardownBlock { await observer.stopListening() }

        // Its eighth failure puts the capped entry an hour out.
        await observer.retryStoredEvidence()
        XCTAssertEqual(store.load().valueTreatingAbsentAsEmpty([:])?["capped-transaction"]?.sendAttempts, 8)
        var dueAt = await observer.outboxRetryDueAt
        XCTAssertEqual(dueAt, clock.now().addingTimeInterval(3600))

        clock.advance(by: 60)
        let fresh = await observer.commit(.verified(
            VerifiedPurchaseEvidence(
                transactionJws: "fresh-jws",
                transactionId: "fresh-transaction",
                originalTransactionId: "fresh-original",
                productId: "product",
                requester: .named("customer"),
                resolvesPendingPurchase: false,
                allowsDurableCheckoutAuthority: false,
                requiresAuthorityResolution: false
            ),
            source: .transactionStream
        ))
        let synced = await fresh.syncTask?.value
        XCTAssertEqual(synced, false)
        XCTAssertEqual(store.load().valueTreatingAbsentAsEmpty([:])?["fresh-transaction"]?.sendAttempts, 1)

        dueAt = await observer.outboxRetryDueAt
        XCTAssertEqual(dueAt, clock.now().addingTimeInterval(30), "the new failure is not held behind the hour")
        let stored = store.load().valueTreatingAbsentAsEmpty([:])
        XCTAssertEqual(stored?["fresh-transaction"]?.retryDueAt, clock.now().addingTimeInterval(30))
        XCTAssertEqual(
            stored?["capped-transaction"]?.retryDueAt,
            clock.now().addingTimeInterval(3600 - 60),
            "the capped entry keeps its own time"
        )
    }

    /// An entry whose time passed while no timer ran (the app was suspended)
    /// is due at once: when another send is answered, the timer is set for
    /// now and its pass sends the overdue entry.
    func testEntryThatBecameDueWhileSuspendedIsSentAfterAnotherAnswer() async throws {
        let clock = MockDateProvider()
        let mocks = MockFactory.shared
        let identity = MockIdentityService()
        identity.setDistinctId("customer")
        let store = InMemoryTransactionEvidenceStore()
        let overdue = StoredTransactionEvidence(
            transactionJws: "overdue-jws",
            transactionId: "overdue-transaction",
            originalTransactionId: "overdue-original",
            productId: "product",
            distinctId: "customer",
            recordedAt: clock.now(),
            isRevoked: false,
            sendAttempts: 1,
            retryDueAt: clock.now().addingTimeInterval(30)
        )
        XCTAssertTrue(store.save([overdue.transactionId: overdue]))
        let api = RecoverySyncAPI(succeeds: true)
        let observer = TransactionObserver(
            api: api,
            features: FeatureService(
                api: mocks.nuxieApi,
                identity: identity,
                profile: mocks.profileService,
                dateProvider: clock,
                featureInfo: FeatureInfo(),
                cacheTTL: 300
            ),
            identity: identity,
            settings: NuxieRuntimeSettings(configuration: NuxieConfiguration(apiKey: "retry-overdue")),
            eventSink: TransactionEvidenceEventSink(),
            transactionServiceProvider: { fatalError("unused") },
            evidenceStore: store,
            dateProvider: clock
        )
        addTeardownBlock { await observer.stopListening() }
        // The app was suspended past the entry's time, so no timer ran.
        clock.advance(by: 31)

        let other = await observer.commit(.verified(
            VerifiedPurchaseEvidence(
                transactionJws: "other-jws",
                transactionId: "other-transaction",
                originalTransactionId: "other-original",
                productId: "product",
                requester: .named("customer"),
                resolvesPendingPurchase: false,
                allowsDurableCheckoutAuthority: false,
                requiresAuthorityResolution: false
            ),
            source: .transactionStream
        ))
        let synced = await other.syncTask?.value
        XCTAssertEqual(synced, true)

        for _ in 0..<300 {
            if store.load().valueTreatingAbsentAsEmpty([:])?["overdue-transaction"]?.isUnsent != true { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotNil(
            store.load().valueTreatingAbsentAsEmpty([:])?["overdue-transaction"]?.answeredAt,
            "the overdue entry is sent and answered"
        )
        XCTAssertEqual(api.recordedCustomers.count, 2)
    }

    /// A timer pass sends only entries that are due. The scan of StoreKit's
    /// unfinished transactions runs at launch, identify, reset, catalog
    /// change and Restore, never from the timer, so an unfinished purchase
    /// waiting out its backoff is not sent when another entry's time comes.
    func testTimedRetryLeavesUnfinishedTransactionsToTheScans() async throws {
        let clock = MockDateProvider()
        let mocks = MockFactory.shared
        let identity = MockIdentityService()
        identity.setDistinctId("customer")
        let store = InMemoryTransactionEvidenceStore()
        func failedEntry(_ name: String, owner: String, dueIn: TimeInterval) -> StoredTransactionEvidence {
            StoredTransactionEvidence(
                transactionJws: "\(name)-jws",
                transactionId: "\(name)-transaction",
                originalTransactionId: "\(name)-original",
                productId: "product",
                distinctId: owner,
                recordedAt: clock.now(),
                isRevoked: false,
                sendAttempts: 3,
                retryDueAt: clock.now().addingTimeInterval(dueIn)
            )
        }
        let due = failedEntry("due", owner: "due-owner", dueIn: -1)
        let unfinished = failedEntry("unfinished", owner: "unfinished-owner", dueIn: 600)
        XCTAssertTrue(store.save([due.transactionId: due, unfinished.transactionId: unfinished]))
        let item = StoreTransactionRecoveryItem(
            update: VerifiedStoreTransactionUpdate(
                transactionId: "unfinished-transaction",
                originalTransactionId: "unfinished-original",
                productId: "product",
                appAccountToken: nil,
                isRevoked: false,
                isUpgraded: false,
                finish: {}
            ),
            jwsRepresentation: "unfinished-jws"
        )
        let api = RecoverySyncAPI(succeeds: false)
        let settings = NuxieRuntimeSettings(configuration: NuxieConfiguration(apiKey: "retry-unfinished"))
        let box = LateBound<TransactionService>()
        let observer = TransactionObserver(
            api: api,
            features: FeatureService(
                api: mocks.nuxieApi,
                identity: identity,
                profile: mocks.profileService,
                dateProvider: clock,
                featureInfo: FeatureInfo(),
                cacheTTL: 300
            ),
            identity: identity,
            settings: settings,
            eventSink: TransactionEvidenceEventSink(),
            transactionServiceProvider: { box.get() },
            evidenceStore: store,
            dateProvider: clock,
            activeStoreOriginalTransactionIDs: { [] },
            unfinishedRecoveryTransactions: { [item] },
            currentEntitlementRecoveryTransactions: { [] }
        )
        box.set(TransactionService(
            productService: mocks.productService,
            transactionObserver: observer,
            pendingPurchaseStore: InMemoryPendingPurchaseStore(),
            dateProvider: clock,
            settings: settings,
            eventSink: TransactionEvidenceEventSink(),
            identityService: identity
        ))
        addTeardownBlock { await observer.stopListening() }

        await observer.retryDueOutboxEntries()
        XCTAssertEqual(api.recordedCustomers, ["due-owner"], "the timer sends only the due entry")

        // Restore scans the unfinished transactions, as launch, identify and
        // reset do.
        _ = await observer.syncCurrentEntitlements(distinctId: "customer", purpose: .restore)
        var waited = 0
        while !api.recordedCustomers.contains("unfinished-owner"), waited < 200 {
            try await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        XCTAssertTrue(api.recordedCustomers.contains("unfinished-owner"), "Restore scans unfinished transactions")
    }

    /// The outbox timer sends the failed entries that are due and leaves the
    /// rest to their own time, which an entry keeps across a restart. Once no
    /// failed entry is waiting, the timer is cancelled.
    func testTimedRetrySendsOnlyTheEntriesThatAreDue() async throws {
        let clock = MockDateProvider()
        let mocks = MockFactory.shared
        let identity = MockIdentityService()
        identity.setDistinctId("customer")
        let store = InMemoryTransactionEvidenceStore()
        func failedEntry(_ name: String, attempts: Int, dueIn: TimeInterval) -> StoredTransactionEvidence {
            StoredTransactionEvidence(
                transactionJws: "\(name)-jws",
                transactionId: "\(name)-transaction",
                originalTransactionId: "\(name)-original",
                productId: "product",
                distinctId: "customer",
                recordedAt: clock.now(),
                isRevoked: false,
                sendAttempts: attempts,
                retryDueAt: clock.now().addingTimeInterval(dueIn)
            )
        }
        let due = failedEntry("due", attempts: 2, dueIn: -1)
        let waiting = failedEntry("waiting", attempts: 6, dueIn: 600)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let reread = try decoder.decode(StoredTransactionEvidence.self, from: encoder.encode(waiting))
        XCTAssertEqual(reread.retryDueAt, waiting.retryDueAt, "the due time is stored with the entry")
        XCTAssertTrue(store.save([due.transactionId: due, waiting.transactionId: waiting]))
        let api = RecoverySyncAPI(succeeds: true)
        let observer = TransactionObserver(
            api: api,
            features: FeatureService(
                api: mocks.nuxieApi,
                identity: identity,
                profile: mocks.profileService,
                dateProvider: clock,
                featureInfo: FeatureInfo(),
                cacheTTL: 300
            ),
            identity: identity,
            settings: NuxieRuntimeSettings(configuration: NuxieConfiguration(apiKey: "retry-timed")),
            eventSink: TransactionEvidenceEventSink(),
            transactionServiceProvider: { fatalError("unused") },
            evidenceStore: store,
            dateProvider: clock
        )
        addTeardownBlock { await observer.stopListening() }

        await observer.retryDueOutboxEntries()
        XCTAssertEqual(api.recordedCustomers.count, 1, "only the due entry is sent")
        var stored = store.load().valueTreatingAbsentAsEmpty([:])
        XCTAssertNotNil(stored?["due-transaction"]?.answeredAt, "the accepted entry is answered")
        XCTAssertEqual(stored?["waiting-transaction"]?.sendAttempts, 6)
        var dueAt = await observer.outboxRetryDueAt
        XCTAssertEqual(dueAt, clock.now().addingTimeInterval(600))

        clock.advance(by: 600)
        await observer.retryDueOutboxEntries()
        XCTAssertEqual(api.recordedCustomers.count, 2)
        stored = store.load().valueTreatingAbsentAsEmpty([:])
        XCTAssertNotNil(stored?["waiting-transaction"]?.answeredAt)
        dueAt = await observer.outboxRetryDueAt
        XCTAssertNil(dueAt)
        let scheduled = await observer.hasScheduledOutboxRetry
        XCTAssertFalse(scheduled, "with no failed entry waiting the timer is cancelled")
    }

    func testExternalDelegatePurchaseDoesNotCreateOverlayThroughProjectionRefresh() async throws {
        let mocks = MockFactory.shared
        let identity = MockIdentityService()
        identity.setDistinctId("external-customer")
        let projectionEpoch = UUID()
        let featureInfo = await MainActor.run {
            let info = FeatureInfo()
            info.beginOptimisticProjectionPublication(
                epoch: projectionEpoch,
                distinctId: "external-customer"
            )
            info.admitProfileSnapshot([
                "premium": FeatureAccess(
                    allowed: false,
                    unlimited: false,
                    balance: nil,
                    type: .boolean
                ),
            ], admittedAt: Date())
            return info
        }
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: identity,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: featureInfo,
            cacheTTL: NuxieInternalConfiguration().featureCacheTTL
        )
        let evidenceStore = InMemoryTransactionEvidenceStore()
        let eventSink = TransactionEvidenceEventSink()
        let delegate = MockPurchaseDelegate()
        delegate.simulatedDelay = 0
        delegate.purchaseResult = .purchased
        let configuration = NuxieConfiguration(apiKey: "external-projection")
        configuration.purchaseDelegate = delegate
        let settings = NuxieRuntimeSettings(configuration: configuration)
        let observer = TransactionObserver(
            api: UnavailablePurchaseSyncAPI(),
            features: features,
            identity: identity,
            settings: settings,
            eventSink: eventSink,
            transactionServiceProvider: { fatalError("unused in this test") },
            evidenceStore: evidenceStore,
            descriptorAllowanceProvider: { _ in
                [OptimisticEntitlementAllowance(
                    featureId: "premium",
                    kind: .boolean,
                    unlimited: false,
                    allowance: nil
                )]
            },
            projectionPublisher: { evidence, allowances, distinctId, generation in
                await MainActor.run {
                    featureInfo.replaceOptimisticProjection(
                        evidence: evidence,
                        descriptorAllowances: allowances,
                        distinctId: distinctId,
                        publicationEpoch: projectionEpoch,
                        publicationGeneration: generation
                    )
                }
            },
            unfinishedRecoveryTransactions: { [] },
            currentEntitlementRecoveryTransactions: { [] }
        )
        let service = TransactionService(
            productService: mocks.productService,
            transactionObserver: observer,
            pendingPurchaseStore: InMemoryPendingPurchaseStore(),
            dateProvider: mocks.dateProvider,
            settings: settings,
            eventSink: eventSink,
            identityService: identity,
            featureService: features
        )
        let product = Self.projectionProduct(
            productId: "external-product",
            storeProductId: "external-store-product"
        )

        _ = try await service.purchase(product)
        await observer.retryStoredEvidence()

        let visible = await MainActor.run {
            (featureInfo.feature("premium"), featureInfo.state)
        }
        XCTAssertEqual(delegate.purchaseCallCount, 1)
        XCTAssertEqual(visible.0?.allowed, false)
        XCTAssertEqual(visible.1, .ready)
        XCTAssertTrue(
            evidenceStore.load().valueTreatingAbsentAsEmpty([:])!.isEmpty,
            "an external delegate outcome must not manufacture StoreKit evidence"
        )
    }

    func testConcurrentRevocationPreventsStaleActiveCompletionAndSync() async throws {
        let mocks = MockFactory.shared
        let identity = MockIdentityService()
        identity.setDistinctId("revocation-race-customer")
        let settings = NuxieRuntimeSettings(configuration: NuxieConfiguration(
            apiKey: "revocation-race"
        ))
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: identity,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: NuxieInternalConfiguration().featureCacheTTL
        )
        let evidenceStore = InMemoryTransactionEvidenceStore()
        let eventSink = TransactionEvidenceEventSink()
        let syncAPI = RecordingTransactionSyncAPI()
        let finalization = SuspendedTransactionFinalization()
        let revocationProjection = SuspendedRevocationProjection()
        let product = Self.projectionProduct(
            productId: "revocation-race-product",
            storeProductId: "revocation-race-store-product"
        )
        let context = try XCTUnwrap(product.purchaseContext)
        let observer = TransactionObserver(
            api: syncAPI,
            features: features,
            identity: identity,
            settings: settings,
            eventSink: eventSink,
            transactionServiceProvider: { fatalError("unused in this test") },
            evidenceStore: evidenceStore,
            projectionPublisher: { evidence, _, _, _ in
                await revocationProjection.observe(evidence)
            },
            unfinishedRecoveryTransactions: { [] },
            currentEntitlementRecoveryTransactions: { [] }
        )
        let transactionId = "revocation-race-transaction"
        let originalTransactionId = "revocation-race-original"

        let activeCommit = Task {
            await observer.commit(.verified(
                VerifiedPurchaseEvidence(
                    transactionJws: "active-jws",
                    transactionId: transactionId,
                    originalTransactionId: originalTransactionId,
                    productId: product.storeProductId,
                    requester: .named(identity.getDistinctId()),
                    commercialContext: context,
                    finishRequired: true,
                    resolvesPendingPurchase: false,
                    allowsDurableCheckoutAuthority: false,
                    requiresAuthorityResolution: false,
                    finish: { await finalization.perform() }
                ),
                source: .checkout
            ))
        }
        await finalization.waitUntilStarted()

        let revokedCommit = Task {
            await observer.commit(.verified(
                VerifiedPurchaseEvidence(
                    transactionJws: "revoked-jws",
                    transactionId: transactionId,
                    originalTransactionId: originalTransactionId,
                    productId: product.storeProductId,
                    requester: .named("different-customer"),
                    commercialContext: context,
                    finishRequired: true,
                    resolvesPendingPurchase: false,
                    allowsDurableCheckoutAuthority: false,
                    requiresAuthorityResolution: false,
                    isRevoked: true,
                    finish: {}
                ),
                source: .transactionStream
            ))
        }
        await revocationProjection.waitUntilStarted()
        await finalization.release()
        let activeResult = await activeCommit.value
        let coercedBeforeRevocationPersist = evidenceStore.load()
            .valueTreatingAbsentAsEmpty([:])?[transactionId]
        let requestsBeforeRevocationPersist = await syncAPI.recordedTransactionJWSs

        XCTAssertTrue(activeResult.committed)
        XCTAssertNil(activeResult.syncTask)
        XCTAssertEqual(coercedBeforeRevocationPersist?.isRevoked, true)
        // The refund is recorded at once: its signed revocation replaces the
        // entry's send before the active commit can submit anything.
        XCTAssertEqual(coercedBeforeRevocationPersist?.transactionJws, "revoked-jws")
        XCTAssertTrue(requestsBeforeRevocationPersist.isEmpty)
        XCTAssertFalse(eventSink.names.contains(SystemEventNames.purchaseCompleted))

        await revocationProjection.release()
        let revokedResult = await revokedCommit.value
        let retainedAfterRejectedRevocation = evidenceStore.load()
            .valueTreatingAbsentAsEmpty([:])?[transactionId]

        XCTAssertFalse(revokedResult.committed)
        XCTAssertNil(revokedResult.syncTask)
        XCTAssertEqual(retainedAfterRejectedRevocation?.isRevoked, true)
        XCTAssertEqual(retainedAfterRejectedRevocation?.transactionJws, "revoked-jws")

        await observer.retryStoredEvidence()

        let retained = evidenceStore.load()
            .valueTreatingAbsentAsEmpty([:])?[transactionId]
        let recordedJWSs = await syncAPI.recordedTransactionJWSs

        XCTAssertEqual(recordedJWSs, ["revoked-jws"])
        XCTAssertEqual(retained?.isRevoked, true)
        XCTAssertEqual(retained?.transactionJws, "")
        XCTAssertNotNil(retained?.answeredAt)
        await observer.stopListening()
    }

    func testFreshObserverRelaunchRederivesOverlayFromEvidenceAndCachedDescriptor() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("observer-projection-relaunch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let mocks = MockFactory.shared
        let identity = MockIdentityService()
        identity.setDistinctId("relaunch-customer")
        // A native checkout installs the buyer's account token before StoreKit
        // opens, which is what lets the purchase unlock before sync.
        let product = Self.projectionProduct(
            productId: "relaunch-product",
            storeProductId: "relaunch-store-product"
        ).preparedForNativeCheckout(
            appAccountToken: PurchaseStorageScope.testFixture.appAccountToken(
                distinctId: "relaunch-customer"
            )
        )
        let descriptorSHA256 = try XCTUnwrap(
            product.purchaseContext?.release?.descriptorSHA256
        )
        let descriptorProductId = product.productId
        let cachedDescriptorProvider: @Sendable (StoredTransactionEvidence) async ->
            [OptimisticEntitlementAllowance]? = { stored in
                guard stored.commercialContext?.release?.descriptorSHA256
                    == descriptorSHA256,
                      stored.commercialContext?.productId == descriptorProductId else {
                    return nil
                }
                return [OptimisticEntitlementAllowance(
                    featureId: "premium",
                    kind: .boolean,
                    unlimited: false,
                    allowance: nil
                )]
            }

        let firstEpoch = UUID()
        let firstInfo = await MainActor.run {
            Self.projectionFeatureInfo(
                epoch: firstEpoch,
                distinctId: "relaunch-customer"
            )
        }
        let firstFeatures = FeatureService(
            api: mocks.nuxieApi,
            identity: identity,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: firstInfo,
            cacheTTL: NuxieInternalConfiguration().featureCacheTTL
        )
        let firstObserver = TransactionObserver(
            api: UnavailablePurchaseSyncAPI(),
            features: firstFeatures,
            identity: identity,
            settings: NuxieRuntimeSettings(configuration: NuxieConfiguration(
                apiKey: "projection-relaunch"
            )),
            eventSink: TransactionEvidenceEventSink(),
            transactionServiceProvider: { fatalError("unused in this test") },
            evidenceStore: TransactionEvidenceStore(customStoragePath: root),
            descriptorAllowanceProvider: cachedDescriptorProvider,
            projectionPublisher: { evidence, allowances, distinctId, generation in
                await MainActor.run {
                    firstInfo.replaceOptimisticProjection(
                        evidence: evidence,
                        descriptorAllowances: allowances,
                        distinctId: distinctId,
                        publicationEpoch: firstEpoch,
                        publicationGeneration: generation
                    )
                }
            },
            unfinishedRecoveryTransactions: { [] },
            currentEntitlementRecoveryTransactions: { [] }
        )
        let recorded = await firstObserver.recordVerifiedPurchase(
            evidence: StoreTransactionEvidence(
                transactionJws: "relaunch-jws",
                transactionId: "relaunch-transaction",
                originalTransactionId: "relaunch-original",
                productId: product.storeProductId,
                finish: {}
            ),
            product: product,
            distinctId: "relaunch-customer",
            finishRequired: true
        )
        XCTAssertTrue(recorded)
        let beforeRelaunch = await MainActor.run {
            (firstInfo.feature("premium"), firstInfo.state)
        }

        let relaunchedEpoch = UUID()
        let relaunchedInfo = await MainActor.run {
            Self.projectionFeatureInfo(
                epoch: relaunchedEpoch,
                distinctId: "relaunch-customer"
            )
        }
        let relaunchedFeatures = FeatureService(
            api: mocks.nuxieApi,
            identity: identity,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: relaunchedInfo,
            cacheTTL: NuxieInternalConfiguration().featureCacheTTL
        )
        let relaunchedSettings = NuxieRuntimeSettings(
            configuration: NuxieConfiguration(apiKey: "projection-relaunch")
        )
        let relaunchedEventSink = TransactionEvidenceEventSink()
        let relaunchedTransactionService = TransactionService(
            productService: mocks.productService,
            transactionObserver: MockTransactionObserver(),
            pendingPurchaseStore: InMemoryPendingPurchaseStore(),
            dateProvider: mocks.dateProvider,
            settings: relaunchedSettings,
            eventSink: relaunchedEventSink,
            identityService: identity,
            featureService: relaunchedFeatures
        )
        let relaunchedObserver = TransactionObserver(
            api: UnavailablePurchaseSyncAPI(),
            features: relaunchedFeatures,
            identity: identity,
            settings: relaunchedSettings,
            eventSink: relaunchedEventSink,
            transactionServiceProvider: { relaunchedTransactionService },
            evidenceStore: TransactionEvidenceStore(customStoragePath: root),
            descriptorAllowanceProvider: cachedDescriptorProvider,
            projectionPublisher: { evidence, allowances, distinctId, generation in
                await MainActor.run {
                    relaunchedInfo.replaceOptimisticProjection(
                        evidence: evidence,
                        descriptorAllowances: allowances,
                        distinctId: distinctId,
                        publicationEpoch: relaunchedEpoch,
                        publicationGeneration: generation
                    )
                }
            },
            unfinishedRecoveryTransactions: { [] },
            currentEntitlementRecoveryTransactions: { [] }
        )

        await relaunchedObserver.retryStoredEvidence()

        let afterRelaunch = await MainActor.run {
            (relaunchedInfo.feature("premium"), relaunchedInfo.state)
        }
        XCTAssertEqual(beforeRelaunch.0?.allowed, true)
        XCTAssertEqual(beforeRelaunch.0?.type, .boolean)
        XCTAssertEqual(beforeRelaunch.1, .reconciling)
        XCTAssertEqual(afterRelaunch.0?.allowed, beforeRelaunch.0?.allowed)
        XCTAssertEqual(afterRelaunch.0?.unlimited, beforeRelaunch.0?.unlimited)
        XCTAssertEqual(afterRelaunch.0?.balance, beforeRelaunch.0?.balance)
        XCTAssertEqual(afterRelaunch.0?.type, beforeRelaunch.0?.type)
        XCTAssertEqual(afterRelaunch.1, beforeRelaunch.1)
    }

    func testRejectsEvidenceForAnotherStoreProduct() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-1")
        let settings = NuxieRuntimeSettings(
            configuration: NuxieConfiguration(apiKey: "isolated")
        )
        let evidenceStore = InMemoryTransactionEvidenceStore()
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: 300
        )
        let observer = TransactionObserver(
            api: SuccessfulPurchaseSyncAPI(),
            features: features,
            identity: mocks.identityService,
            settings: settings,
            eventSink: TransactionEvidenceEventSink(),
            transactionServiceProvider: { fatalError("unused in this test") },
            evidenceStore: evidenceStore
        )
        let product = StoreProduct(
            productId: "catalog-product",
            storeProductId: "store-product",
            placementId: "placement",
            name: "Product",
            price: "$1.00",
            period: nil
        )
        let mismatched = StoreTransactionEvidence(
            transactionJws: "signed-jws",
            transactionId: "transaction-mismatch",
            originalTransactionId: "original-mismatch",
            productId: "different-store-product",
            finish: {}
        )

        let recorded = await observer.recordVerifiedPurchase(
            evidence: mismatched,
            product: product,
            distinctId: "customer-1",
            finishRequired: true
        )

        XCTAssertFalse(recorded)
        XCTAssertTrue(evidenceStore.load().valueTreatingAbsentAsEmpty([:])!.isEmpty)
    }

    func testVerifiedEvidenceProjectsImmediatelyAndRevocationRemovesIt() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("test-user")
        let settings = NuxieRuntimeSettings(configuration: NuxieConfiguration(
            apiKey: "isolated"
        ))
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: NuxieInternalConfiguration().featureCacheTTL
        )
        let authority = ActiveAuthoritySwitch()
        let pendingService = TransactionService(
            productService: mocks.productService,
            transactionObserver: MockTransactionObserver(),
            pendingPurchaseStore: InMemoryPendingPurchaseStore(),
            dateProvider: mocks.dateProvider,
            settings: settings,
            eventSink: TransactionEvidenceEventSink(),
            identityService: mocks.identityService,
            featureService: features,
            activeProductEvidenceAuthority: { _ in await authority.get() }
        )
        let recorder = OptimisticProjectionRecorder()
        let evidenceStore = InMemoryTransactionEvidenceStore()
        let observer = TransactionObserver(
            api: UnavailablePurchaseSyncAPI(),
            features: features,
            identity: mocks.identityService,
            settings: settings,
            eventSink: TransactionEvidenceEventSink(),
            transactionServiceProvider: { pendingService },
            evidenceStore: evidenceStore,
            descriptorAllowanceProvider: { _ in
                [OptimisticEntitlementAllowance(
                    featureId: "premium",
                    kind: .boolean,
                    unlimited: false,
                    allowance: nil
                )]
            },
            projectionPublisher: { evidence, _, _, _ in
                await recorder.record(evidence)
            }
        )
        let active = VerifiedStoreTransactionUpdate(
            transactionId: "transaction-projection",
            originalTransactionId: "original-projection",
            productId: "product-projection",
            appAccountToken: nil,
            isRevoked: false,
            isUpgraded: false,
            finish: {}
        )

        await observer.handleVerifiedTransaction(
            active,
            jwsRepresentation: "active-jws",
            source: .transactionStream
        )
        let activeProjection = await recorder.latest()
        XCTAssertEqual(activeProjection?.first?.revoked, false)

        await authority.set(.unavailable)
        await observer.handleVerifiedTransaction(
            VerifiedStoreTransactionUpdate(
                transactionId: active.transactionId,
                originalTransactionId: active.originalTransactionId,
                productId: active.productId,
                appAccountToken: nil,
                isRevoked: true,
                isUpgraded: false,
                finish: {}
            ),
            jwsRepresentation: "revoked-jws",
            source: .transactionStream
        )
        let revokedProjection = await recorder.latest()
        XCTAssertEqual(revokedProjection?.first?.revoked, true)
        let retainedAfterBlockedRevocation = evidenceStore.load()
            .valueTreatingAbsentAsEmpty([:])?[active.transactionId]
        XCTAssertEqual(
            retainedAfterBlockedRevocation?.isRevoked,
            true,
            "revocation persists before later authority checks can defer processing"
        )

        await observer.retryStoredEvidence()
        let recomputedProjection = await recorder.latest()
        XCTAssertEqual(
            recomputedProjection?.first?.revoked,
            true,
            "later recomputation must retain verified revocation evidence"
        )
    }

    /// The SDK keeps no revocation memory beyond a purchase's own outbox
    /// entry. A refund StoreKit reports before Nuxie can process the
    /// transaction leaves nothing behind, so a late active write is queued as
    /// an ordinary send and the server, which knows the refund, decides.
    func testLateActiveWriteAfterAnUnrecordedRevocationIsSentForTheServerToDecide() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("test-user")
        let settings = NuxieRuntimeSettings(configuration: NuxieConfiguration(
            apiKey: "isolated"
        ))
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: NuxieInternalConfiguration().featureCacheTTL
        )
        let authority = ActiveAuthoritySwitch()
        await authority.set(.unavailable)
        let pendingService = TransactionService(
            productService: mocks.productService,
            transactionObserver: MockTransactionObserver(),
            pendingPurchaseStore: InMemoryPendingPurchaseStore(),
            dateProvider: mocks.dateProvider,
            settings: settings,
            eventSink: TransactionEvidenceEventSink(),
            identityService: mocks.identityService,
            featureService: features,
            activeProductEvidenceAuthority: { _ in await authority.get() }
        )
        let evidenceStore = InMemoryTransactionEvidenceStore()
        let observer = TransactionObserver(
            api: UnavailablePurchaseSyncAPI(),
            features: features,
            identity: mocks.identityService,
            settings: settings,
            eventSink: TransactionEvidenceEventSink(),
            transactionServiceProvider: { pendingService },
            evidenceStore: evidenceStore
        )
        let transactionId = "transaction-late-active"
        let originalTransactionId = "original-late-active"

        await observer.handleVerifiedTransaction(
            VerifiedStoreTransactionUpdate(
                transactionId: transactionId,
                originalTransactionId: originalTransactionId,
                productId: "product-late-active",
                appAccountToken: nil,
                isRevoked: true,
                isUpgraded: false,
                finish: {}
            ),
            jwsRepresentation: "revoked-jws",
            source: .transactionStream
        )
        XCTAssertTrue(evidenceStore.load().valueTreatingAbsentAsEmpty([:])!.isEmpty)

        let recorded = await observer.recordVerifiedPurchase(
            evidence: StoreTransactionEvidence(
                transactionJws: "late-active-jws",
                transactionId: transactionId,
                originalTransactionId: originalTransactionId,
                productId: "product-late-active",
                finish: {}
            ),
            product: StoreProduct(
                productId: "product-late-active",
                placementId: "placement-late-active",
                name: "Product",
                price: "$1.00",
                period: nil
            ),
            distinctId: "test-user",
            finishRequired: true
        )

        XCTAssertTrue(recorded)
        let entry = evidenceStore.load().valueTreatingAbsentAsEmpty([:])?[transactionId]
        XCTAssertEqual(entry?.isRevoked, false)
        XCTAssertEqual(entry?.isUnsent, true)
        XCTAssertEqual(entry?.unlocksEarly(for: "test-user"), false, "a purchase without the buyer's account token never unlocks early")
    }

    func testExistingRevocationCannotBeDowngradedByPurchaseRecording() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("test-user")
        let settings = NuxieRuntimeSettings(configuration: NuxieConfiguration(
            apiKey: "isolated"
        ))
        let evidenceStore = InMemoryTransactionEvidenceStore()
        let revoked = StoredTransactionEvidence(
            transactionJws: "revoked-jws",
            transactionId: "transaction-revoked-write",
            originalTransactionId: "original-revoked-write",
            productId: "product-revoked-write",
            distinctId: "test-user",
            recordedAt: Date(),
            isRevoked: true
        )
        XCTAssertTrue(evidenceStore.save([revoked.transactionId: revoked]))
        let observer = TransactionObserver(
            api: UnavailablePurchaseSyncAPI(),
            features: FeatureService(
                api: mocks.nuxieApi,
                identity: mocks.identityService,
                profile: mocks.profileService,
                dateProvider: mocks.dateProvider,
                featureInfo: FeatureInfo(),
                cacheTTL: NuxieInternalConfiguration().featureCacheTTL
            ),
            identity: mocks.identityService,
            settings: settings,
            eventSink: TransactionEvidenceEventSink(),
            transactionServiceProvider: { fatalError("unused in this test") },
            evidenceStore: evidenceStore
        )

        let recorded = await observer.recordVerifiedPurchase(
            evidence: StoreTransactionEvidence(
                transactionJws: "late-active-jws",
                transactionId: revoked.transactionId,
                originalTransactionId: revoked.originalTransactionId,
                productId: revoked.productId,
                finish: {}
            ),
            product: StoreProduct(
                productId: revoked.productId,
                placementId: "placement-revoked-write",
                name: "Product",
                price: "$1.00",
                period: nil
            ),
            distinctId: "test-user",
            finishRequired: true
        )

        XCTAssertTrue(recorded)
        XCTAssertEqual(
            evidenceStore.load().valueTreatingAbsentAsEmpty([:])?[revoked.transactionId]?.isRevoked,
            true
        )
        XCTAssertEqual(
            evidenceStore.load().valueTreatingAbsentAsEmpty([:])?[revoked.transactionId]?
                .transactionJws,
            "revoked-jws"
        )
    }

    func testStoredEvidenceDoesNotEmitSyncForAnotherActiveCustomer() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-b")
        let configuration = NuxieConfiguration(apiKey: "isolated")
        let settings = NuxieRuntimeSettings(configuration: configuration)
        let evidenceStore = InMemoryTransactionEvidenceStore()
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: NuxieInternalConfiguration().featureCacheTTL
        )
        let evidence = StoredTransactionEvidence(
            transactionJws: "signed-jws",
            transactionId: "transaction-customer-a",
            originalTransactionId: "original-customer-a",
            productId: "store-product",
            distinctId: "customer-a",
            recordedAt: Date(),
            isRevoked: false,
            finishRequired: false
        )
        XCTAssertTrue(evidenceStore.save([evidence.transactionId: evidence]))
        let eventSink = TransactionEvidenceEventSink()
        let observer = TransactionObserver(
            api: SuccessfulPurchaseSyncAPI(),
            features: features,
            identity: mocks.identityService,
            settings: settings,
            eventSink: eventSink,
            transactionServiceProvider: { fatalError("unused in this test") },
            evidenceStore: evidenceStore
        )

        await observer.retryStoredEvidence()

        XCTAssertFalse(eventSink.names.contains(SystemEventNames.purchaseSynced))
        XCTAssertTrue(evidenceStore.load().valueTreatingAbsentAsEmpty([:])!.values.allSatisfy(\.isSettled))
    }

    func testStoredRevocationAppliesServerStateButKeepsUnmatchedFinishOwnership() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("test-user")
        let configuration = NuxieConfiguration(apiKey: "isolated")
        let settings = NuxieRuntimeSettings(configuration: configuration)
        let evidenceStore = InMemoryTransactionEvidenceStore()
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: NuxieInternalConfiguration().featureCacheTTL
        )
        await features.updateFromPurchase([
            PurchaseFeature(
                id: "feature-revoked",
                extId: nil,
                type: .boolean,
                allowed: true,
                balance: nil,
                unlimited: false
            ),
        ], distinctId: "test-user")
        let evidence = StoredTransactionEvidence(
            transactionJws: "revocation-jws",
            transactionId: "transaction-revoked",
            originalTransactionId: "original-revoked",
            productId: "product-revoked",
            distinctId: "test-user",
            recordedAt: Date(),
            isRevoked: true,
            finishRequired: true
        )
        XCTAssertTrue(evidenceStore.save([evidence.transactionId: evidence]))
        let pendingService = TransactionService(
            productService: mocks.productService,
            transactionObserver: MockTransactionObserver(),
            pendingPurchaseStore: InMemoryPendingPurchaseStore(),
            dateProvider: mocks.dateProvider,
            settings: settings,
            eventSink: TransactionEvidenceEventSink(),
            identityService: mocks.identityService,
            featureService: features
        )
        let observer = TransactionObserver(
            api: RevokedPurchaseSyncAPI(),
            features: features,
            identity: mocks.identityService,
            settings: settings,
            eventSink: TransactionEvidenceEventSink(),
            transactionServiceProvider: { pendingService },
            evidenceStore: evidenceStore
        )

        await observer.retryStoredEvidence()

        let access = await features.getCached(
            featureId: "feature-revoked",
            entityId: nil
        )
        XCTAssertEqual(access?.allowed, false)
        let retained = evidenceStore.load().valueTreatingAbsentAsEmpty([:])![evidence.transactionId]
        XCTAssertEqual(retained?.finishRequired, true)
        XCTAssertEqual(retained?.transactionJws, "")
        XCTAssertNotNil(retained?.answeredAt)
    }

    @MainActor
    private static func projectionFeatureInfo(
        epoch: UUID,
        distinctId: String
    ) -> FeatureInfo {
        let info = FeatureInfo()
        info.beginOptimisticProjectionPublication(
            epoch: epoch,
            distinctId: distinctId
        )
        info.admitProfileSnapshot([
            "premium": FeatureAccess(
                allowed: false,
                unlimited: false,
                balance: nil,
                type: .boolean
            ),
        ], admittedAt: Date())
        return info
    }

    private static func projectionProduct(
        productId: String,
        storeProductId: String
    ) -> StoreProduct {
        var product = StoreProduct(
            productId: productId,
            storeProductId: storeProductId,
            placementId: "projection-placement",
            name: "Projection Product",
            price: "$1.00",
            period: nil
        )
        product.localEntitlementGrants = [StoreProduct.LocalEntitlementGrant(
            featureId: "feature-premium",
            featureExternalId: "premium",
            allowanceType: nil,
            allowance: nil
        )]
        product.purchaseContext = PurchaseCommercialContext(
            offer: .journey(
                release: AuthenticatedJourneyReleaseID(
                    identity: JourneyReleaseIdentity(
                        appId: "projection-app",
                        environment: "live",
                        experienceId: "projection-experience",
                        experienceVersionId: "projection-version",
                        buildId: "projection-build",
                        versionNumber: 1,
                        publishedAt: "2026-08-30T00:00:00Z",
                        publishedAtSeq: 1
                    ),
                    descriptorSHA256: String(repeating: "d", count: 64)
                ),
                placementId: product.placementId!,
                productId: product.productId
            ),
            storeProductId: product.storeProductId
        )
        return product
    }
}
