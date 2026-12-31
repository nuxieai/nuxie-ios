import Foundation
import XCTest
@_spi(Testing) @testable import Nuxie

private actor StoreKitMockSyncApi: NuxieSyncApiProtocol {
    nonisolated let apiKey = "pk_test_storekit"
    nonisolated let baseURL = SyncEndpoints.staging

    var purchaseRequests: [SyncPurchaseRequest] = []
    var testStoreRequests: [SyncTestStorePurchaseRequest] = []
    var purchaseHandler: (@Sendable (SyncPurchaseRequest) async throws -> SyncPurchaseResponse)?
    var testStoreHandler: (@Sendable (SyncTestStorePurchaseRequest) async throws -> SyncPurchaseResponse)?

    func setPurchaseHandler(_ h: @escaping @Sendable (SyncPurchaseRequest) async throws -> SyncPurchaseResponse) { purchaseHandler = h }
    func setTestStoreHandler(_ h: @escaping @Sendable (SyncTestStorePurchaseRequest) async throws -> SyncPurchaseResponse) { testStoreHandler = h }

    func sync(_ request: SyncRequest, baseURL: URL?) async throws -> SyncResponse {
        SyncResponse(taken: request.items.last?.n ?? 0, now: Date(), id: request.person.id, heard: nil, revision: 1)
    }

    func purchase(_ request: SyncPurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
        purchaseRequests.append(request)
        if let purchaseHandler { return try await purchaseHandler(request) }
        return SyncPurchaseResponse(now: Date(), facts: SyncFacts(revision: 2, access: ["pro": SyncFactAccess(ends: nil, changed: Date())]))
    }

    func testStorePurchase(_ request: SyncTestStorePurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
        testStoreRequests.append(request)
        if let testStoreHandler { return try await testStoreHandler(request) }
        return SyncPurchaseResponse(now: Date(), facts: SyncFacts(revision: 2, access: ["pro": SyncFactAccess(ends: nil, changed: Date())]))
    }

    func spend(_ request: SyncSpendRequest, baseURL: URL?) async throws -> SyncSpendResponse {
        SyncSpendResponse(now: Date(), operation: request.operation, feature: request.feature, amount: request.amount, spent: true, balance: 0, unlimited: false)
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

final class StoreKitSyncIntegrationTests: XCTestCase {
    private var tempDir: URL!
    private var stores: [SyncStore] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        stores = []
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("StoreKitSyncTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for store in stores { await store.close() }
        stores = []
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        try await super.tearDown()
    }

    func testTransactionObserverFullVsObserverFinishingAndReconcilingState() async throws {
        let api = StoreKitMockSyncApi()
        let store = try SyncStore(
            databaseURL: tempDir.appendingPathComponent("sync.db"),
            initialDistinctId: "user_1"
        )
        stores.append(store)
        let coordinator = SyncCoordinator(api: api, store: store)
        let identity = IdentityService(initialDistinctId: "user_1", currentDistinctId: "user_1")
        let settings = NuxSettings(purchaseHandlingMode: .full)
        let scope = PurchaseStorageScope(appIdentifier: "com.nuxie.test", apiKey: "pk_test_1", testStoreEnabled: false)

        let reconcilingHistory = HistoryBox<Bool>()
        let observer = TransactionObserver(
            syncCoordinator: coordinator,
            identity: identity,
            settings: settings,
            scope: scope,
            evidenceStore: InMemoryTransactionEvidenceStore(),
            ownershipStore: InMemoryPurchaseAccountOwnershipStore(),
            onReconcilingChanged: { reconcilingHistory.append($0) }
        )

        // First fail transiently -> must stay reconciling and NOT finish transaction!
        await api.setPurchaseHandler { _ in
            throw NuxieSyncApiError.transportError("offline")
        }
        let finishedBox = HistoryBox<Bool>()
        let tx = VerifiedStoreTransaction(
            jwsRepresentation: "header.payload.sig",
            transactionId: "tx_1",
            originalTransactionId: "orig_1",
            productId: "com.app.pro",
            finish: { finishedBox.append(true) }
        )
        let failOutcome = await observer.processVerifiedTransaction(tx, reason: .purchase, requesterDistinctId: "user_1", commercialContext: nil)
        XCTAssertEqual(failOutcome, .failed)
        XCTAssertTrue(finishedBox.all().isEmpty, "Must not finish StoreKit transaction before durable server ack")
        let stillPending = await observer.hasPendingUnsyncedPurchases()
        XCTAssertTrue(stillPending)

        // Recover online -> flushPendingPurchases succeeds, finishes retained handler, updates facts, clears reconciling!
        await api.setPurchaseHandler { _ in
            SyncPurchaseResponse(now: Date(), facts: SyncFacts(revision: 2, access: ["pro": SyncFactAccess(ends: nil, changed: Date())]))
        }
        await observer.flushPendingPurchases()
        XCTAssertEqual(finishedBox.all(), [true], "Outbox retry success must finish retained StoreKit handler")
        let pendingAfterFlush = await observer.hasPendingUnsyncedPurchases()
        XCTAssertFalse(pendingAfterFlush)
        let snap = await coordinator.currentState()
        XCTAssertNotNil(snap.facts?.access["pro"])

        // Observer mode MUST NOT finish StoreKit transactions even on 200 OK.
        settings.setPurchaseHandlingMode(.observer)
        let observerFinished = HistoryBox<Bool>()
        let tx2 = VerifiedStoreTransaction(
            jwsRepresentation: "header.payload2.sig",
            transactionId: "tx_2",
            originalTransactionId: "orig_2",
            productId: "com.app.pro",
            finish: { observerFinished.append(true) }
        )
        let okOutcome = await observer.processVerifiedTransaction(tx2, reason: .purchase, requesterDistinctId: "user_1", commercialContext: nil)
        XCTAssertEqual(okOutcome, .accepted)
        XCTAssertTrue(observerFinished.all().isEmpty, ".observer mode must never call Transaction.finish()")
    }

    func testNuxieTestStoreGrantsNuxExperienceProductByStoreProductId() async throws {
        let api = StoreKitMockSyncApi()
        let store = try SyncStore(
            databaseURL: tempDir.appendingPathComponent("sync-teststore.db"),
            initialDistinctId: "user_test"
        )
        stores.append(store)
        let coordinator = SyncCoordinator(api: api, store: store)
        let testStore = NuxieTestStore(granting: coordinator)

        var product = StoreProduct(
            productId: "com.app.pro.monthly",
            storeProductId: "com.app.pro.monthly",
            placementId: nil,
            name: "Pro Monthly",
            price: "$9.99",
            period: .month
        )
        product.purchaseContext = PurchaseCommercialContext(
            offer: .nux(PrimerPurchaseOffer(
                experienceId: "exp_1",
                experienceVersionId: "ver_1",
                appPlatformId: "ios",
                environment: "test"
            )),
            storeProductId: "com.app.pro.monthly",
            displayPrice: "$9.99"
        )

        let response = await testStore.complete(.purchased, product: product, distinctId: "user_test")
        if case .purchased = response.result {
            let sent = await api.testStoreRequests
            XCTAssertEqual(sent.count, 1)
            XCTAssertEqual(sent[0].type, "test_store")
            XCTAssertEqual(sent[0].productId, "com.app.pro.monthly")
            let snap = await coordinator.currentState()
            XCTAssertNotNil(snap.facts?.access["pro"], "Test Store purchase must commit server facts")
        } else {
            XCTFail("Expected Test Store purchase to succeed for Nux Experience product")
        }

        // Changing identity before Test Store completes must reject the grant cleanly.
        _ = try await coordinator.identify(distinctId: "user_other")
        let rejected = await testStore.complete(.purchased, product: product, distinctId: "user_test")
        if case .failed = rejected.result {
            let sentAfter = await api.testStoreRequests
            XCTAssertEqual(sentAfter.count, 1, "Superseded customer must not submit Test Store grant")
        } else {
            XCTFail("Expected Test Store grant to fail when customer changed while sheet was open")
        }
    }

    func testDeferredCheckoutBindingRecoveryRevocationReadmissionAndPersistenceGatedFinishing() async throws {
        let api = StoreKitMockSyncApi()
        let store = try SyncStore(
            databaseURL: tempDir.appendingPathComponent("sync-recovery.db"),
            initialDistinctId: "buyer_a"
        )
        stores.append(store)
        let coordinator = SyncCoordinator(api: api, store: store)
        let identity = IdentityService(initialDistinctId: "buyer_a", currentDistinctId: "buyer_a")
        let settings = NuxSettings(purchaseHandlingMode: .full)
        let scope = PurchaseStorageScope(appIdentifier: "com.nuxie.test", apiKey: "pk_test_1", testStoreEnabled: false)
        let pendingStore = InMemoryPendingPurchaseStore()
        let evidenceStore = InMemoryTransactionEvidenceStore()
        let token = scope.appAccountToken(distinctId: "buyer_a")

        // 1. Seed a pending Ask-to-Buy binding for buyer_a.
        let binding = PendingPurchaseRecord(
            scope: scope,
            distinctId: "buyer_a",
            appAccountToken: token,
            commercialContext: PurchaseCommercialContext(
                offer: .nux(PrimerPurchaseOffer(
                    experienceId: "exp_1",
                    experienceVersionId: "ver_1",
                    appPlatformId: "ios",
                    environment: "test"
                )),
                storeProductId: "com.app.pro",
                displayPrice: "$9.99"
            ),
            recordedAt: Date(),
            state: .pending,
            priorOriginalTransactionIds: []
        )
        _ = pendingStore.save(["buyer_a::com.app.pro": binding])

        let observer = TransactionObserver(
            syncCoordinator: coordinator,
            identity: identity,
            settings: settings,
            scope: scope,
            evidenceStore: evidenceStore,
            ownershipStore: InMemoryPurchaseAccountOwnershipStore(),
            pendingPurchaseStore: pendingStore
        )

        // Passive `.sync` update matches the deferred checkout binding and upgrades reason to `.purchase`.
        let deferredFinished = HistoryBox<Bool>()
        let deferredTx = VerifiedStoreTransaction(
            jwsRepresentation: "jws.deferred.1",
            transactionId: "tx_def_1",
            originalTransactionId: "orig_def_1",
            productId: "com.app.pro",
            appAccountToken: token,
            isRevoked: false,
            finish: { deferredFinished.append(true) }
        )
        let defOutcome = await observer.processVerifiedTransaction(
            deferredTx,
            reason: .sync,
            requesterDistinctId: nil,
            commercialContext: nil
        )
        XCTAssertEqual(defOutcome, .accepted)
        XCTAssertEqual(deferredFinished.all(), [true])
        let firstReqs = await api.purchaseRequests
        XCTAssertEqual(firstReqs.count, 1)
        XCTAssertEqual(firstReqs[0].reason, .purchase)
        XCTAssertTrue((pendingStore.load().valueTreatingAbsentAsEmpty([:]) ?? [:]).isEmpty)

        // 2. Subsequent refund/revocation for the settled transaction MUST submit to /v1/purchase!
        let revokedTx = VerifiedStoreTransaction(
            jwsRepresentation: "jws.deferred.revoked",
            transactionId: "tx_def_1",
            originalTransactionId: "orig_def_1",
            productId: "com.app.pro",
            appAccountToken: token,
            isRevoked: true,
            finish: {}
        )
        let revOutcome = await observer.processVerifiedTransaction(
            revokedTx,
            reason: .sync,
            requesterDistinctId: "buyer_a",
            commercialContext: nil
        )
        XCTAssertEqual(revOutcome, .accepted)
        let secondReqs = await api.purchaseRequests
        XCTAssertEqual(secondReqs.count, 2, "Revocation of previously settled transaction must be submitted")

        // 3. When evidence store cannot save, MUST NOT call Transaction.finish()!
        let failingEvidenceStore = FailingEvidenceStore()
        let observerNoDisk = TransactionObserver(
            syncCoordinator: coordinator,
            identity: identity,
            settings: settings,
            scope: scope,
            evidenceStore: failingEvidenceStore,
            ownershipStore: InMemoryPurchaseAccountOwnershipStore()
        )
        let unpersistedFinished = HistoryBox<Bool>()
        let unpersistedTx = VerifiedStoreTransaction(
            jwsRepresentation: "jws.unpersisted",
            transactionId: "tx_unpersisted",
            originalTransactionId: "orig_unpersisted",
            productId: "com.app.pro",
            finish: { unpersistedFinished.append(true) }
        )
        let unpersistedOutcome = await observerNoDisk.processVerifiedTransaction(
            unpersistedTx,
            reason: .purchase,
            requesterDistinctId: "buyer_a",
            commercialContext: nil
        )
        XCTAssertEqual(unpersistedOutcome, .accepted)
        XCTAssertTrue(unpersistedFinished.all().isEmpty, "Must never call Transaction.finish() when evidence failed to persist")

        // 4. Refused receipt (HTTP 409) must NOT be finished on subsequent passive recovery.
        await api.setPurchaseHandler { _ in
            throw NuxieSyncApiError.conflict(message: "owned by another customer")
        }
        let refusedFinished = HistoryBox<Bool>()
        let refusedTx = VerifiedStoreTransaction(
            jwsRepresentation: "jws.refused",
            transactionId: "tx_refused",
            originalTransactionId: "orig_refused",
            productId: "com.app.pro",
            finish: { refusedFinished.append(true) }
        )
        let refOutcome = await observer.processVerifiedTransaction(
            refusedTx,
            reason: .purchase,
            requesterDistinctId: "buyer_a",
            commercialContext: nil
        )
        XCTAssertEqual(refOutcome, .refused)
        _ = await observer.processVerifiedTransaction(
            refusedTx,
            reason: .sync,
            requesterDistinctId: "buyer_a",
            commercialContext: nil
        )
        XCTAssertTrue(refusedFinished.all().isEmpty, "Refused receipt must never be finished on passive recovery")
    }

    func testPassiveStoreSyncEnabledVsDisabledInObserverAndDelegateMode() async throws {
        let api = StoreKitMockSyncApi()
        let store = try SyncStore(
            databaseURL: tempDir.appendingPathComponent("sync-passive.db"),
            initialDistinctId: "coexist_user"
        )
        stores.append(store)
        let coordinator = SyncCoordinator(api: api, store: store)
        let identity = IdentityService(initialDistinctId: "coexist_user", currentDistinctId: "coexist_user")
        let scope = PurchaseStorageScope(appIdentifier: "com.nuxie.test", apiKey: "pk_test_1", testStoreEnabled: false)
        let delegate = StubExternalPurchaseDelegate()
        let events = RecordingSystemEventSink()
        let finishedBox = HistoryBox<String>()

        let activeTx = VerifiedStoreTransaction(
            jwsRepresentation: "jws.coexist.sub.1",
            transactionId: "tx_coexist_1",
            originalTransactionId: "orig_coexist_1",
            productId: "com.app.pro.yearly",
            finish: { finishedBox.append("tx_coexist_1") }
        )
        let recoverySources = CountingStoreRecoverySources(
            current: [activeTx],
            unfinished: [activeTx]
        )

        // 1. Opt-out (`passiveStoreSync = false`): zero StoreKit scans on start, recover, delegate purchase, or delegate restore.
        let settings = NuxSettings(
            purchaseDelegate: delegate,
            purchaseHandlingMode: .observer,
            passiveStoreSync: false
        )
        let observer = TransactionObserver(
            syncCoordinator: coordinator,
            identity: identity,
            settings: settings,
            scope: scope,
            evidenceStore: InMemoryTransactionEvidenceStore(),
            ownershipStore: InMemoryPurchaseAccountOwnershipStore(),
            eventSink: events,
            recoverySources: recoverySources
        )
        let service = TransactionService(
            productService: ProductService(),
            transactionObserver: observer,
            identity: identity,
            settings: settings,
            eventSink: events,
            scope: scope,
            pendingPurchaseStore: InMemoryPendingPurchaseStore()
        )

        await observer.start(runInitialRecovery: true)
        await observer.recoverAndFlush()
        XCTAssertEqual(recoverySources.currentReads, 0, "passiveStoreSync=false must skip currentEntitlements scan")
        XCTAssertEqual(recoverySources.unfinishedReads, 0, "passiveStoreSync=false must skip unfinishedTransactions scan")

        let product = StoreProduct(
            productId: "com.app.pro.yearly",
            storeProductId: "com.app.pro.yearly",
            placementId: nil,
            name: "Pro Yearly",
            price: "$49.99",
            period: .year
        )
        try await service.purchase(product)
        let restoreOff = try await service.restore()
        guard case .restored = restoreOff else {
            return XCTFail("Expected .restored from delegate, got \(restoreOff)")
        }

        XCTAssertEqual(recoverySources.currentReads, 0, "Delegate purchase/restore must not scan StoreKit when passiveStoreSync=false")
        let reqsWhenOff = await api.purchaseRequests
        XCTAssertTrue(reqsWhenOff.isEmpty, "No /v1/purchase calls when passiveStoreSync=false")
        XCTAssertEqual(events.count(of: SystemEventNames.purchaseCompleted), 1)
        XCTAssertEqual(events.count(of: SystemEventNames.restoreCompleted), 1)
        XCTAssertTrue(finishedBox.all().isEmpty)

        // 2. Enable passiveStoreSync dynamically -> scans read-only, submits with reason `.sync`, NEVER calls finish(), NEVER duplicates $purchase_completed.
        settings.setPassiveStoreSync(true)
        await observer.handlePurchaseSettingsChanged(runRecovery: true)
        await observer.awaitPendingPassiveSyncs()
        XCTAssertGreaterThan(recoverySources.currentReads, 0)
        XCTAssertTrue(finishedBox.all().isEmpty, "Observer mode with passiveStoreSync=true must NEVER call Transaction.finish()")

        let reqsAfterEnable = await api.purchaseRequests
        XCTAssertEqual(reqsAfterEnable.count, 1, "Deduplicated transaction should be submitted once")
        XCTAssertEqual(reqsAfterEnable[0].reason, .sync)
        XCTAssertEqual(events.count(of: SystemEventNames.purchaseCompleted), 1, "Passive sync must NEVER emit duplicate $purchase_completed")

        // 3. Subsequent delegate purchase with passiveStoreSync=true returns immediately (off the completion path),
        // emits one external_delegate completion, and uploads passively in background with reason `.sync` without finishing.
        let secondTx = VerifiedStoreTransaction(
            jwsRepresentation: "jws.coexist.sub.2",
            transactionId: "tx_coexist_2",
            originalTransactionId: "orig_coexist_2",
            productId: "com.app.pro.yearly",
            finish: { finishedBox.append("tx_coexist_2") }
        )
        recoverySources.set(current: [activeTx, secondTx], unfinished: [])
        try await service.purchase(product)
        XCTAssertEqual(events.count(of: SystemEventNames.purchaseCompleted), 2, "Exactly one $purchase_completed per delegate purchase")
        await observer.awaitPendingPassiveSyncs()

        let reqsAfterSecondPurchase = await api.purchaseRequests
        XCTAssertEqual(reqsAfterSecondPurchase.count, 2)
        XCTAssertEqual(reqsAfterSecondPurchase[1].reason, .sync, "Post-delegate passive sync must submit with reason .sync")
        XCTAssertEqual(events.count(of: SystemEventNames.purchaseCompleted), 2, "Passive background sync must not duplicate $purchase_completed")
        XCTAssertTrue(finishedBox.all().isEmpty, "Post-delegate passive sync must NEVER call Transaction.finish()")

        // 4. Even if purchaseHandlingMode is `.full` and delegate is removed mid-flight, an explicit
        // readOnlyPassive sync never finishes the provider's transaction.
        settings.setPurchaseHandlingMode(.full)
        settings.setPurchaseDelegate(nil)
        let thirdTx = VerifiedStoreTransaction(
            jwsRepresentation: "jws.coexist.sub.3",
            transactionId: "tx_coexist_3",
            originalTransactionId: "orig_coexist_3",
            productId: "com.app.pro.yearly",
            finish: { finishedBox.append("tx_coexist_3") }
        )
        let thirdOutcome = await observer.processVerifiedTransaction(
            thirdTx,
            reason: .sync,
            requesterDistinctId: "coexist_user",
            commercialContext: nil,
            readOnlyPassive: true
        )
        XCTAssertEqual(thirdOutcome, .accepted)
        XCTAssertTrue(finishedBox.all().isEmpty, "readOnlyPassive sync must NEVER call Transaction.finish() even after switching to .full")

        // 5. Existing outbox evidence (already answered with finishRequired=true) encountered during a
        // readOnlyPassive scan MUST NOT call finish() even when current mode is `.full` without delegate.
        let seededAnswered = StoredTransactionEvidence(
            scope: scope,
            transactionJws: "jws.seeded.answered",
            transactionId: "tx_seeded_answered",
            originalTransactionId: "orig_seeded_answered",
            productId: "com.app.pro.yearly",
            distinctId: "coexist_user",
            recordedAt: Date(),
            isRevoked: false,
            finishRequired: true,
            commercialContext: nil,
            answeredAt: Date(),
            appAccountToken: nil,
            reason: .purchase
        )
        let seededStore = InMemoryTransactionEvidenceStore()
        _ = seededStore.save([seededAnswered.transactionId: seededAnswered])
        let seededObserver = TransactionObserver(
            syncCoordinator: coordinator,
            identity: identity,
            settings: settings,
            scope: scope,
            evidenceStore: seededStore,
            ownershipStore: InMemoryPurchaseAccountOwnershipStore(),
            eventSink: events,
            recoverySources: recoverySources
        )
        await seededObserver.start(runInitialRecovery: false)
        let seededTx = VerifiedStoreTransaction(
            jwsRepresentation: "jws.seeded.answered",
            transactionId: "tx_seeded_answered",
            originalTransactionId: "orig_seeded_answered",
            productId: "com.app.pro.yearly",
            finish: { finishedBox.append("tx_seeded_answered") }
        )
        let seededOutcome = await seededObserver.processVerifiedTransaction(
            seededTx,
            reason: .sync,
            requesterDistinctId: "coexist_user",
            commercialContext: nil,
            readOnlyPassive: true
        )
        XCTAssertEqual(seededOutcome, .accepted)
        XCTAssertTrue(finishedBox.all().isEmpty, "readOnlyPassive must NOT finish already-answered evidence even in .full mode")
        await seededObserver.stop()

        await observer.stop()
    }

    func testObserverWithoutDelegatePreservesDeferredNativeCheckoutRecoveryAndStartupOutboxFlush() async throws {
        let api = StoreKitMockSyncApi()
        let store = try SyncStore(
            databaseURL: tempDir.appendingPathComponent("sync-observer-deferred.db"),
            initialDistinctId: "observer_native_user"
        )
        stores.append(store)
        let coordinator = SyncCoordinator(api: api, store: store)
        let identity = IdentityService(initialDistinctId: "observer_native_user", currentDistinctId: "observer_native_user")
        let scope = PurchaseStorageScope(appIdentifier: "com.nuxie.test", apiKey: "pk_test_1", testStoreEnabled: false)
        let pendingStore = InMemoryPendingPurchaseStore()
        let evidenceStore = InMemoryTransactionEvidenceStore()
        let events = RecordingSystemEventSink()
        let token = scope.appAccountToken(distinctId: "observer_native_user")

        // Seed a deferred native Ask-to-Buy binding while in `.observer` mode WITHOUT a delegate.
        let binding = PendingPurchaseRecord(
            scope: scope,
            distinctId: "observer_native_user",
            appAccountToken: token,
            commercialContext: PurchaseCommercialContext(
                offer: .direct(productId: "com.app.pro"),
                storeProductId: "com.app.pro",
                displayPrice: "$9.99"
            ),
            recordedAt: Date(),
            state: .pending,
            priorOriginalTransactionIds: []
        )
        _ = pendingStore.save(["observer_native_user::com.app.pro": binding])

        // Also seed a persisted unsent evidence entry to prove startup flushes the durable outbox even when passiveStoreSync=false.
        let unsent = StoredTransactionEvidence(
            scope: scope,
            transactionJws: "jws.unsent.startup",
            transactionId: "tx_unsent_startup",
            originalTransactionId: "orig_unsent_startup",
            productId: "com.app.pro",
            distinctId: "observer_native_user",
            recordedAt: Date(),
            isRevoked: false,
            finishRequired: false,
            commercialContext: nil,
            appAccountToken: token,
            reason: .purchase
        )
        _ = evidenceStore.save([unsent.transactionId: unsent])

        let settings = NuxSettings(
            purchaseDelegate: nil,
            purchaseHandlingMode: .observer,
            passiveStoreSync: false
        )
        let recoverySources = CountingStoreRecoverySources(current: [], unfinished: [])
        let observer = TransactionObserver(
            syncCoordinator: coordinator,
            identity: identity,
            settings: settings,
            scope: scope,
            evidenceStore: evidenceStore,
            ownershipStore: InMemoryPurchaseAccountOwnershipStore(),
            pendingPurchaseStore: pendingStore,
            eventSink: events,
            recoverySources: recoverySources
        )

        // Startup with passiveStoreSync=false must still flush persisted unsent outbox entries without scanning StoreKit.
        await observer.start(runInitialRecovery: true)
        XCTAssertEqual(recoverySources.currentReads, 0)
        XCTAssertEqual(recoverySources.unfinishedReads, 0)
        let reqsAfterStartup = await api.purchaseRequests
        XCTAssertEqual(reqsAfterStartup.count, 1, "Startup must flush persisted durable outbox entries even when passiveStoreSync=false")

        // Deferred native checkout approval in `.observer` mode without delegate still matches binding and emits completion without finishing.
        let finishedBox = HistoryBox<Bool>()
        let approvedTx = VerifiedStoreTransaction(
            jwsRepresentation: "jws.observer.deferred",
            transactionId: "tx_observer_deferred",
            originalTransactionId: "orig_observer_deferred",
            productId: "com.app.pro",
            appAccountToken: token,
            finish: { finishedBox.append(true) }
        )
        let outcome = await observer.processVerifiedTransaction(
            approvedTx,
            reason: .sync,
            requesterDistinctId: nil,
            commercialContext: nil
        )
        XCTAssertEqual(outcome, .accepted)
        XCTAssertTrue(finishedBox.all().isEmpty, ".observer mode must never finish deferred native transaction")
        let reqsAfterDeferred = await api.purchaseRequests
        XCTAssertEqual(reqsAfterDeferred.count, 2)
        XCTAssertEqual(reqsAfterDeferred[1].reason, .purchase, "Deferred native checkout in .observer mode must preserve .purchase reason")
        XCTAssertEqual(events.count(of: SystemEventNames.purchaseCompleted), 1)

        await observer.stop()
    }

    func testConfigurationSnapshotsPassiveStoreSyncDefaultAndOptOut() {
        let defaultConfig = NuxieConfiguration(apiKey: "pk_test_passive_default")
        XCTAssertTrue(defaultConfig.passiveStoreSync)
        let defaultSnapshot = NuxieSetupConfiguration(from: defaultConfig)
        XCTAssertTrue(defaultSnapshot.passiveStoreSync)

        defaultConfig.passiveStoreSync = false
        XCTAssertTrue(defaultSnapshot.passiveStoreSync, "Mutating builder after snapshot must not alter snapshot")

        let optOutSnapshot = NuxieSetupConfiguration(from: defaultConfig)
        XCTAssertFalse(optOutSnapshot.passiveStoreSync)
    }
}

private final class StubExternalPurchaseDelegate: NuxiePurchaseDelegate, @unchecked Sendable {
    func purchase(product: StoreProduct) async -> PurchaseResult { .purchased }
    func restorePurchases() async -> RestoreResult { .restored }
}

private final class RecordingSystemEventSink: SystemEventSink, @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String] = []

    func emit(_ name: String, properties: [String: Any]?, distinctId: String?) {
        lock.withLock { names.append(name) }
    }

    func count(of name: String) -> Int {
        lock.withLock { names.filter { $0 == name }.count }
    }
}

private final class CountingStoreRecoverySources: StoreTransactionRecoverySources, @unchecked Sendable {
    private let lock = NSLock()
    private var currentEntries: [VerifiedStoreTransaction]
    private var unfinishedEntries: [VerifiedStoreTransaction]
    private var _currentReads = 0
    private var _unfinishedReads = 0

    init(current: [VerifiedStoreTransaction], unfinished: [VerifiedStoreTransaction]) {
        self.currentEntries = current
        self.unfinishedEntries = unfinished
    }

    var currentReads: Int { lock.withLock { _currentReads } }
    var unfinishedReads: Int { lock.withLock { _unfinishedReads } }

    func set(current: [VerifiedStoreTransaction], unfinished: [VerifiedStoreTransaction]) {
        lock.withLock {
            self.currentEntries = current
            self.unfinishedEntries = unfinished
        }
    }

    func currentEntitlements() async -> [VerifiedStoreTransaction] {
        lock.withLock {
            _currentReads += 1
            return currentEntries
        }
    }

    func unfinishedTransactions() async -> [VerifiedStoreTransaction] {
        lock.withLock {
            _unfinishedReads += 1
            return unfinishedEntries
        }
    }
}

private final class FailingEvidenceStore: TransactionEvidenceStoreProtocol {
    func load() -> StoreReadResult<[String: StoredTransactionEvidence]> { .absent }
    func save(_ entries: [String: StoredTransactionEvidence]) -> Bool { false }
}

private final class HistoryBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [T] = []
    func append(_ v: T) { lock.withLock { values.append(v) } }
    func all() -> [T] { lock.withLock { values } }
}
