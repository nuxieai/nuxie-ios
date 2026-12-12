import Foundation
import StoreKit
@testable import Nuxie
@testable import NuxieTestSupport

final class NativeStoreKitServiceFixture: @unchecked Sendable {
    static let customerId = "storekit-test-customer"

    let settings: NuxieRuntimeSettings
    let identity: IdentityService
    let dateProvider: MockDateProvider
    let api: StoreKitRecordingSyncAPI
    let syncStore: SyncStore
    let syncCoordinator: SyncCoordinator
    let evidenceStore: InMemoryTransactionEvidenceStore
    let ownershipStore: InMemoryPurchaseAccountOwnershipStore
    let pendingStore: InMemoryPendingPurchaseStore
    let observer: TransactionObserver
    let scope: PurchaseStorageScope
    let service: TransactionService

    init(
        mode: NuxieConfiguration.PurchaseHandlingMode,
        delegate: NuxiePurchaseDelegate? = nil
    ) {
        let configuration = NuxieConfiguration(apiKey: "pk_test_storekit")
        configuration.purchaseHandlingMode = mode
        configuration.purchaseDelegate = delegate

        let settings = NuxieRuntimeSettings(
            purchaseDelegate: delegate,
            purchaseHandlingMode: mode
        )
        let identity = IdentityService(
            initialDistinctId: Self.customerId,
            currentDistinctId: Self.customerId
        )
        let dateProvider = MockDateProvider()
        let api = StoreKitRecordingSyncAPI()
        let syncStore = try! SyncStore(
            databaseURL: URL(fileURLWithPath: ":memory:"),
            initialDistinctId: Self.customerId,
            nowProvider: { dateProvider.now() }
        )
        let syncCoordinator = SyncCoordinator(api: api, store: syncStore)
        let evidenceStore = InMemoryTransactionEvidenceStore()
        let ownershipStore = InMemoryPurchaseAccountOwnershipStore()
        let pendingStore = InMemoryPendingPurchaseStore()
        let scope = PurchaseStorageScope(
            appIdentifierHash: "storekit-test-app",
            environment: "qualification",
            storeEnvironment: .appStore
        )
        let observer = TransactionObserver(
            syncCoordinator: syncCoordinator,
            identity: identity,
            settings: settings,
            scope: scope,
            evidenceStore: evidenceStore,
            ownershipStore: ownershipStore,
            pendingPurchaseStore: pendingStore,
            dateProvider: dateProvider
        )

        self.settings = settings
        self.identity = identity
        self.dateProvider = dateProvider
        self.api = api
        self.syncStore = syncStore
        self.syncCoordinator = syncCoordinator
        self.evidenceStore = evidenceStore
        self.ownershipStore = ownershipStore
        self.pendingStore = pendingStore
        self.observer = observer
        self.scope = scope
        self.service = TransactionService(
            productService: MockProductService(),
            transactionObserver: observer,
            identity: identity,
            settings: settings,
            eventSink: StoreKitRecordingEventSink(),
            nativePurchaseAdapter: NativeStoreKitPurchaseAdapter(),
            testStore: nil,
            scope: scope,
            pendingPurchaseStore: pendingStore,
            dateProvider: dateProvider
        )
    }

    func preparedProduct(
        from store: NativeStoreKitTestHarness,
        id: NativeStoreKitTestProduct = .consumable
    ) async throws -> StoreProduct {
        var product = try await store.product(id: id)
        product.purchaseContext = PurchaseCommercialContext(
            offer: .nux(PrimerPurchaseOffer(
                experienceId: "storekit-test-experience",
                experienceVersionId: "storekit-test-version",
                appPlatformId: "ios",
                environment: "qualification"
            )),
            storeProductId: product.storeProductId,
            displayPrice: product.price
        )
        return product
    }

    func makeRecoveryObserver(api: StoreKitRecordingSyncAPI) -> TransactionObserver {
        let recoveryStore = try! SyncStore(
            databaseURL: URL(fileURLWithPath: ":memory:"),
            initialDistinctId: Self.customerId,
            nowProvider: { [dateProvider] in dateProvider.now() }
        )
        let coordinator = SyncCoordinator(api: api, store: recoveryStore)
        return TransactionObserver(
            syncCoordinator: coordinator,
            identity: identity,
            settings: settings,
            scope: scope,
            evidenceStore: evidenceStore,
            ownershipStore: ownershipStore,
            pendingPurchaseStore: pendingStore,
            dateProvider: dateProvider
        )
    }
}

actor StoreKitRecordingSyncAPI: NuxieSyncApiProtocol {
    nonisolated let apiKey = "pk_test_storekit"
    nonisolated let baseURL = SyncEndpoints.staging

    private var purchaseRequests: [SyncPurchaseRequest] = []

    func sync(_ request: SyncRequest, baseURL: URL?) async throws -> SyncResponse {
        SyncResponse(
            taken: request.items.last?.n ?? 0,
            now: Date(),
            id: request.person.id,
            heard: Date(),
            revision: 1,
            facts: SyncFacts(revision: 1, access: [:])
        )
    }

    func purchase(_ request: SyncPurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
        purchaseRequests.append(request)
        return SyncPurchaseResponse(now: Date(), facts: SyncFacts(revision: Int64(purchaseRequests.count), access: [:]))
    }

    func testStorePurchase(_ request: SyncTestStorePurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
        SyncPurchaseResponse(now: Date(), facts: SyncFacts(revision: 1, access: [:]))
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

    func callCount() -> Int { purchaseRequests.count }
    func requests() -> [SyncPurchaseRequest] { purchaseRequests }
}

final class StoreKitRecordingEventSink: SystemEventSink, @unchecked Sendable {
    func emit(_ name: String, properties: [String: Any]?, distinctId: String?) {}
}

final class StoreKitProviderPurchaseDelegate: NuxiePurchaseDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedTransactionId: String?
    private var calls = 0

    var purchaseCallCount: Int { lock.withLock { calls } }
    var transactionId: String? { lock.withLock { recordedTransactionId } }

    func purchase(product: StoreProduct) async -> PurchaseResult {
        lock.withLock { calls += 1 }
        guard let rawProduct = product.rawProduct else {
            return .failed(StoreKitError.productNotFound(product.storeProductId))
        }
        do {
            switch try await rawProduct.purchase(options: product.storeKitPurchaseOptions) {
            case .success(.verified(let transaction)):
                lock.withLock { recordedTransactionId = String(transaction.id) }
                return .purchased
            case .success(.unverified(_, let error)):
                return .failed(error)
            case .userCancelled:
                return .cancelled
            case .pending:
                return .pending
            @unknown default:
                return .failed(StoreKitError.unknown(underlying: nil))
            }
        } catch {
            return .failed(error)
        }
    }

    func restorePurchases() async -> RestoreResult { .noPurchases }
}
