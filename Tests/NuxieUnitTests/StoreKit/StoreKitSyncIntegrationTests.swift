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
        let settings = NuxieRuntimeSettings(purchaseHandlingMode: .full)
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

        // Recover online -> flushPendingPurchases succeeds, updates facts, clears reconciling!
        await api.setPurchaseHandler { _ in
            SyncPurchaseResponse(now: Date(), facts: SyncFacts(revision: 2, access: ["pro": SyncFactAccess(ends: nil, changed: Date())]))
        }
        await observer.flushPendingPurchases()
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
            offer: .nux(NuxPurchaseOffer(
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
    }
}

private final class HistoryBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [T] = []
    func append(_ v: T) { lock.withLock { values.append(v) } }
    func all() -> [T] { lock.withLock { values } }
}
