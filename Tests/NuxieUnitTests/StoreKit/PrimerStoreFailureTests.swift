import Foundation
import StoreKit
import XCTest
@_spi(Testing) @testable import Nuxie
import NuxieTestSupport

/// A product request's error as a Nux Experience's `nux/store` hears it:
/// the product service hands its errors on normalized (no connection is
/// `networkUnavailable`, anything it does not name is `unknown` around the
/// cause), so each form a missing connection or a timeout reaches the Nux
/// store in is named.
final class PrimerStoreFailureTests: XCTestCase {
    func testNoConnectionIsOfflineInEachFormItArrives() {
        let forms: [any Error] = [
            StoreKitError.networkUnavailable,
            URLError(.notConnectedToInternet),
            URLError(.networkConnectionLost),
            URLError(.dataNotAllowed),
            StoreKitError.unknown(underlying: URLError(.notConnectedToInternet)),
            StoreKitError.productsRequestFailed(URLError(.networkConnectionLost)),
            StoreKit.StoreKitError.networkError(URLError(.notConnectedToInternet)),
            StoreKitError.from(storeKit2Error: URLError(.notConnectedToInternet)),
        ]
        for error in forms {
            XCTAssertEqual(PrimerStoreFailure(storeError: error), .offline, "\(error)")
        }
    }

    func testRunningOutOfTimeIsTimeoutInEachFormItArrives() {
        let forms: [any Error] = [
            StoreKitError.timeout,
            URLError(.timedOut),
            StoreKitError.unknown(underlying: URLError(.timedOut)),
            StoreKitError.from(storeKit2Error: URLError(.timedOut)),
            StoreKit.StoreKitError.networkError(URLError(.timedOut)),
        ]
        for error in forms {
            XCTAssertEqual(PrimerStoreFailure(storeError: error), .timeout, "\(error)")
        }
    }

    func testAnythingElseIsOther() {
        let forms: [any Error] = [
            StoreKitError.noProductsAvailable,
            StoreKitError.unknown(underlying: CocoaError(.fileReadUnknown)),
            StoreKitError.unknown(underlying: nil),
            URLError(.badServerResponse),
        ]
        for error in forms {
            guard case .other = PrimerStoreFailure(storeError: error) else {
                return XCTFail("\(error) is not other")
            }
        }
    }
}

final class NuxieStoreServiceOwnershipTests: XCTestCase {
    private var tempDir: URL!
    private var stores: [SyncStore] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        stores = []
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NuxieStoreOwnership-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for store in stores { await store.close() }
        stores = []
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        try await super.tearDown()
    }

    func testOwnershipConsultsRecoverySourcesIgnoresRevokedAndReflectsDynamicUpdates() async throws {
        let productId = "com.nuxie.qualification.premium"
        let provider = StubProductProvider(products: [
            MockStoreProduct(
                id: productId,
                displayName: "Qualification Premium",
                price: 9.99,
                displayPrice: "$9.99",
                productType: .autoRenewable,
                subscriptionPeriod: SubscriptionPeriod(value: 1, unit: .month)
            ),
        ])
        let productService = ProductService(productProvider: provider)
        let recoverySources = StubRecoverySources()

        let store = try SyncStore(
            databaseURL: tempDir.appendingPathComponent("sync.db"),
            initialDistinctId: "customer_1"
        )
        stores.append(store)
        let coordinator = SyncCoordinator(api: OwnershipStubSyncApi(), store: store)
        let identity = IdentityService(initialDistinctId: "customer_1", currentDistinctId: "customer_1")
        let settings = NuxSettings(purchaseHandlingMode: .full)
        let scope = PurchaseStorageScope(appIdentifier: "com.nuxie.test", apiKey: "pk_test_1", testStoreEnabled: false)
        let observer = TransactionObserver(
            syncCoordinator: coordinator,
            identity: identity,
            settings: settings,
            scope: scope,
            evidenceStore: InMemoryTransactionEvidenceStore(),
            ownershipStore: InMemoryPurchaseAccountOwnershipStore(),
            recoverySources: recoverySources
        )
        let transactions = TransactionService(
            productService: productService,
            transactionObserver: observer,
            identity: identity,
            settings: settings,
            eventSink: NoopSystemEventSink(),
            scope: scope,
            pendingPurchaseStore: InMemoryPendingPurchaseStore()
        )
        let service = NuxieStoreService(
            products: productService,
            transactions: transactions,
            recoverySources: recoverySources
        )

        // Initially unowned
        let initiallyHas = try await service.has(id: productId)
        XCTAssertFalse(initiallyHas)
        let initialProduct = try await service.product(id: productId)
        XCTAssertEqual(initialProduct?.owned, false)

        // Revoked entitlement must not count as owned
        recoverySources.set([
            VerifiedStoreTransaction(
                jwsRepresentation: "jws.revoked",
                transactionId: "tx_revoked",
                originalTransactionId: "orig_revoked",
                productId: productId,
                isRevoked: true
            ),
        ])
        let revokedHas = try await service.has(id: productId)
        XCTAssertFalse(revokedHas)
        let revokedProduct = try await service.product(id: productId)
        XCTAssertEqual(revokedProduct?.owned, false)

        // Active entitlement counts as owned in both has(id:) and product(id:)
        recoverySources.set([
            VerifiedStoreTransaction(
                jwsRepresentation: "jws.active",
                transactionId: "tx_active",
                originalTransactionId: "orig_active",
                productId: productId,
                isRevoked: false
            ),
        ])
        let activeHas = try await service.has(id: productId)
        XCTAssertTrue(activeHas)
        let activeProduct = try await service.product(id: productId)
        XCTAssertEqual(activeProduct?.owned, true)
        let otherHas = try await service.has(id: "com.nuxie.other")
        XCTAssertFalse(otherHas)
    }
}

private final class NoopSystemEventSink: SystemEventSink {
    func emit(_ name: String, properties: [String: Any]?, distinctId: String?) {}
}

private struct StubProductProvider: StoreKitProductProvider {
    let products: [any AppStoreProduct]

    func products(for identifiers: Set<String>) async throws -> [any AppStoreProduct] {
        products.filter { identifiers.contains($0.id) }
    }
}

private final class StubRecoverySources: StoreTransactionRecoverySources, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [VerifiedStoreTransaction] = []

    func set(_ next: [VerifiedStoreTransaction]) {
        lock.withLock { entries = next }
    }

    func currentEntitlements() async -> [VerifiedStoreTransaction] {
        lock.withLock { entries }
    }

    func unfinishedTransactions() async -> [VerifiedStoreTransaction] {
        []
    }
}

private actor OwnershipStubSyncApi: NuxieSyncApiProtocol {
    nonisolated let apiKey = "pk_test_ownership"
    nonisolated let baseURL = SyncEndpoints.staging

    func sync(_ request: SyncRequest, baseURL: URL?) async throws -> SyncResponse {
        SyncResponse(taken: request.items.last?.n ?? 0, now: Date(), id: request.person.id, heard: nil, revision: 1)
    }
    func purchase(_ request: SyncPurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
        SyncPurchaseResponse(now: Date(), facts: SyncFacts(revision: 1))
    }
    func testStorePurchase(_ request: SyncTestStorePurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
        SyncPurchaseResponse(now: Date(), facts: SyncFacts(revision: 1))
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
