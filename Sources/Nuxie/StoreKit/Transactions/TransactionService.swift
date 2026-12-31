import Foundation
import StoreKit

/// A purchase or restore requested for a person who is no longer on the device
/// when checkout begins (`identify` switched customers or `reset()` ran).
struct StoreCallForPersonGone: Error, Equatable {}

/// Why a native Restore that found purchases restored none of them.
enum RestoreClaimError: LocalizedError, Equatable, Sendable {
    case ownedByAnotherAccount
    case unconfirmed

    var errorDescription: String? {
        switch self {
        case .ownedByAnotherAccount:
            return "These purchases belong to another account, so they weren't restored. Sign in to that account to use them."
        case .unconfirmed:
            return "Your purchases couldn't be restored right now. Check your connection and try again."
        }
    }
}

/// Raised when remote checkout authority (`Decision D6`) is set to `incumbent`
/// on an opted-in build but no `NuxiePurchaseDelegate` is currently configured.
struct IncumbentBillingAuthorityUnavailableError: LocalizedError, Equatable, Sendable {
    var errorDescription: String? {
        "Remote billing authority is set to incumbent, but no NuxiePurchaseDelegate is configured."
    }
}

/// Manages product purchases and purchase restoration across:
/// 1. `NuxieTestStore` (debug + `pk_test_*` when `testStoreEnabled == true`),
/// 2. Host-provided `NuxiePurchaseDelegate` (RevenueCat, Superwall, custom),
/// 3. Native StoreKit 2 (`NativeStoreKitPurchaseAdapter` + `PendingPurchaseStore` + `TransactionObserver`).
actor TransactionService {
    private let productService: ProductService
    private let transactionObserver: TransactionObserver
    private let identity: IdentityService
    private let settings: PurchaseSettingsProviding
    private let eventSink: SystemEventSink
    private let nativePurchaseAdapter: any NativeStoreKitPurchasing
    private let previewPurchaseStore: (any NuxieTestStorePurchasing)?
    private let testStore: (any NuxieTestStorePurchasing)?
    private let scope: PurchaseStorageScope
    private let pendingPurchaseStore: PendingPurchaseStoreProtocol
    private let dateProvider: DateProviderProtocol

    private var cachedPendingPurchases: [String: PendingPurchaseRecord]?

    init(
        productService: ProductService,
        transactionObserver: TransactionObserver,
        identity: IdentityService,
        settings: PurchaseSettingsProviding,
        eventSink: SystemEventSink,
        nativePurchaseAdapter: any NativeStoreKitPurchasing = NativeStoreKitPurchaseAdapter(),
        previewPurchaseStore: (any NuxieTestStorePurchasing)? = nil,
        testStore: (any NuxieTestStorePurchasing)? = nil,
        scope: PurchaseStorageScope,
        pendingPurchaseStore: PendingPurchaseStoreProtocol,
        dateProvider: DateProviderProtocol = SystemDateProvider()
    ) {
        self.productService = productService
        self.transactionObserver = transactionObserver
        self.identity = identity
        self.settings = settings
        self.eventSink = eventSink
        self.nativePurchaseAdapter = nativePurchaseAdapter
        self.previewPurchaseStore = previewPurchaseStore
        self.testStore = testStore
        self.scope = scope
        self.pendingPurchaseStore = pendingPurchaseStore
        self.dateProvider = dateProvider
    }

    // MARK: - Purchase

    /// Purchases `product`, optionally verifying that `expectedPerson` is still active on the device.
    func purchase(_ product: StoreProduct, for expectedPerson: UInt64? = nil) async throws {
        let current = identity.distinctIdAndPerson()
        if let expectedPerson, current.person != expectedPerson {
            throw StoreCallForPersonGone()
        }
        let distinctId = current.distinctId
        let context = product.purchaseContext ?? PurchaseCommercialContext(
            offer: .direct(productId: product.storeProductId.isEmpty ? product.productId : product.storeProductId),
            storeProductId: product.storeProductId.isEmpty ? product.productId : product.storeProductId,
            displayPrice: product.price
        )

        // 0. Active PreviewSession simulated checkout (`/v1/preview/simulate-purchase`).
        //    Keeps real StoreKit 2 and host purchase delegates completely untouched.
        if let previewPurchaseStore {
            let response = await previewPurchaseStore.purchase(product: product, distinctId: distinctId)
            switch response.result {
            case .purchased:
                eventSink.emit(
                    SystemEventNames.purchaseCompleted,
                    properties: purchaseCompletionProperties(
                        context: context,
                        transactionId: response.transactionId,
                        testStore: false,
                        storeEnvironment: "simulated",
                        source: .checkout
                    ),
                    distinctId: distinctId
                )
                return
            case .pending:
                eventSink.emit(SystemEventNames.purchasePending, properties: ["store_product_id": context.storeProductId, "simulated": true], distinctId: distinctId)
                throw StoreKitError.purchasePending
            case .cancelled:
                eventSink.emit(SystemEventNames.purchaseCancelled, properties: ["store_product_id": context.storeProductId, "simulated": true], distinctId: distinctId)
                throw StoreKitError.purchaseCancelled
            case .failed(let error):
                eventSink.emit(SystemEventNames.purchaseFailed, properties: ["store_product_id": context.storeProductId, "simulated": true, "error": error.localizedDescription], distinctId: distinctId)
                throw error
            case .alreadyOwned, .subscriptionChangeRequired, .productTermsChanged, .invalidEligibilityOverride:
                throw StoreKitError.purchaseFailed(nil)
            }
        }

        // 1. Nuxie Test Store (debug + pk_test_* only; never touches StoreKit or purchaseDelegate).
        if let testStore {
            let response = await testStore.purchase(product: product, distinctId: distinctId)
            switch response.result {
            case .purchased:
                eventSink.emit(
                    SystemEventNames.purchaseCompleted,
                    properties: purchaseCompletionProperties(
                        context: context,
                        transactionId: response.transactionId,
                        testStore: true,
                        storeEnvironment: nil,
                        source: .checkout
                    ),
                    distinctId: distinctId
                )
                return
            case .pending:
                eventSink.emit(SystemEventNames.purchasePending, properties: ["store_product_id": context.storeProductId, "test_store": true], distinctId: distinctId)
                throw StoreKitError.purchasePending
            case .cancelled:
                eventSink.emit(SystemEventNames.purchaseCancelled, properties: ["store_product_id": context.storeProductId, "test_store": true], distinctId: distinctId)
                throw StoreKitError.purchaseCancelled
            case .failed(let error):
                eventSink.emit(SystemEventNames.purchaseFailed, properties: ["store_product_id": context.storeProductId, "test_store": true, "error": error.localizedDescription], distinctId: distinctId)
                throw error
            case .alreadyOwned, .subscriptionChangeRequired, .productTermsChanged, .invalidEligibilityOverride:
                throw StoreKitError.purchaseFailed(nil)
            }
        }

        // 2. Host-provided Purchase Delegate (RevenueCat, Superwall, Adapty, custom).
        switch settings.checkoutAuthorityRoute() {
        case .delegate(let delegate):
            let result = await delegate.purchase(product: product)
            switch result {
            case .purchased:
                eventSink.emit(
                    SystemEventNames.purchaseCompleted,
                    properties: purchaseCompletionProperties(
                        context: context,
                        transactionId: nil,
                        testStore: false,
                        storeEnvironment: nil,
                        source: .externalDelegate
                    ),
                    distinctId: distinctId
                )
                // When passiveStoreSync is enabled (default), schedule an orthogonal read-only
                // StoreKit 2 entitlement sync with `reason: .sync` off the delegate completion
                // path so checkout returns and advances journeys immediately without ever
                // finishing transactions or emitting a duplicate `$purchase_completed`.
                if settings.passiveStoreSync() {
                    await transactionObserver.schedulePassiveEntitlementSync(for: distinctId)
                }
                return
            case .pending:
                eventSink.emit(SystemEventNames.purchasePending, properties: ["store_product_id": context.storeProductId], distinctId: distinctId)
                throw StoreKitError.purchasePending
            case .cancelled:
                eventSink.emit(SystemEventNames.purchaseCancelled, properties: ["store_product_id": context.storeProductId], distinctId: distinctId)
                throw StoreKitError.purchaseCancelled
            case .failed(let error):
                eventSink.emit(SystemEventNames.purchaseFailed, properties: ["store_product_id": context.storeProductId, "error": error.localizedDescription], distinctId: distinctId)
                throw StoreKitError.purchaseFailed(error)
            }
        case .incumbentBlocked:
            let error = IncumbentBillingAuthorityUnavailableError()
            eventSink.emit(
                SystemEventNames.purchaseFailed,
                properties: [
                    "store_product_id": context.storeProductId,
                    "error": error.localizedDescription,
                ],
                distinctId: distinctId
            )
            throw StoreKitError.purchaseFailed(error)
        case .native:
            break
        }

        // 3. Native StoreKit 2 checkout.
        let appAccountToken = scope.appAccountToken(distinctId: distinctId)
        let checkoutProduct = product.preparedForNativeCheckout(appAccountToken: appAccountToken)

        let pendingKey = "\(distinctId)::\(context.storeProductId)"
        let priorIds = await nativePurchaseAdapter.heldOriginalTransactionIds(productId: context.storeProductId)
        recordPendingCheckout(
            key: pendingKey,
            distinctId: distinctId,
            appAccountToken: appAccountToken,
            context: context,
            state: .checkout,
            priorOriginalTransactionIds: priorIds
        )

        let nativeResult = await nativePurchaseAdapter.purchase(product: checkoutProduct)
        switch nativeResult {
        case .purchased(let evidence):
            removePendingCheckout(key: pendingKey)
            if let evidence {
                let verified = VerifiedStoreTransaction(
                    jwsRepresentation: evidence.transactionJws,
                    transactionId: evidence.transactionId,
                    originalTransactionId: evidence.originalTransactionId,
                    productId: evidence.productId,
                    appAccountToken: appAccountToken,
                    isRevoked: false,
                    finish: evidence.finish
                )
                let outcome = await transactionObserver.processVerifiedTransaction(
                    verified,
                    reason: .purchase,
                    requesterDistinctId: distinctId,
                    commercialContext: context
                )
                if outcome == .refused {
                    throw StoreKitError.purchaseFailed(RestoreClaimError.ownedByAnotherAccount)
                }
            } else {
                _ = await transactionObserver.syncCurrentEntitlements(
                    purpose: .purchase(storeProductId: context.storeProductId),
                    for: distinctId
                )
                eventSink.emit(
                    SystemEventNames.purchaseCompleted,
                    properties: purchaseCompletionProperties(
                        context: context,
                        transactionId: nil,
                        testStore: false,
                        storeEnvironment: nil,
                        source: .checkout
                    ),
                    distinctId: distinctId
                )
            }
        case .alreadyOwned:
            removePendingCheckout(key: pendingKey)
            let summary = await transactionObserver.syncCurrentEntitlements(
                purpose: .purchase(storeProductId: context.storeProductId),
                for: distinctId
            )
            if summary.refused > 0 && summary.granted == 0 {
                throw StoreKitError.purchaseFailed(RestoreClaimError.ownedByAnotherAccount)
            }
            eventSink.emit(
                SystemEventNames.purchaseCompleted,
                properties: purchaseCompletionProperties(
                    context: context,
                    transactionId: nil,
                    testStore: false,
                    storeEnvironment: nil,
                    source: .checkout
                ),
                distinctId: distinctId
            )
        case .pending:
            recordPendingCheckout(
                key: pendingKey,
                distinctId: distinctId,
                appAccountToken: appAccountToken,
                context: context,
                state: .pending,
                priorOriginalTransactionIds: priorIds
            )
            eventSink.emit(SystemEventNames.purchasePending, properties: ["store_product_id": context.storeProductId], distinctId: distinctId)
            throw StoreKitError.purchasePending
        case .cancelled:
            removePendingCheckout(key: pendingKey)
            eventSink.emit(SystemEventNames.purchaseCancelled, properties: ["store_product_id": context.storeProductId], distinctId: distinctId)
            throw StoreKitError.purchaseCancelled
        case .subscriptionChangeRequired:
            removePendingCheckout(key: pendingKey)
            throw StoreKitError.purchaseFailed(nil)
        case .productTermsChanged:
            removePendingCheckout(key: pendingKey)
            await productService.invalidate([context.storeProductId])
            throw StoreKitError.productNotFound(context.storeProductId)
        case .invalidEligibilityOverride(let error), .failed(let error):
            removePendingCheckout(key: pendingKey)
            eventSink.emit(SystemEventNames.purchaseFailed, properties: ["store_product_id": context.storeProductId, "error": error.localizedDescription], distinctId: distinctId)
            throw error
        }
    }

    // MARK: - Restore

    /// Restores purchases via Test Store, host `NuxiePurchaseDelegate`, or native StoreKit 2 `AppStore.sync()`.
    func restore(for expectedPerson: UInt64? = nil) async throws -> RestoreResult {
        let current = identity.distinctIdAndPerson()
        if let expectedPerson, current.person != expectedPerson {
            throw StoreCallForPersonGone()
        }
        let distinctId = current.distinctId

        if let previewPurchaseStore {
            let response = await previewPurchaseStore.restorePurchases(distinctId: distinctId)
            switch response.result {
            case .restored:
                eventSink.emit(SystemEventNames.restoreCompleted, properties: ["simulated": true], distinctId: distinctId)
                return .restored
            case .noPurchases:
                eventSink.emit(SystemEventNames.restoreNoPurchases, properties: ["simulated": true], distinctId: distinctId)
                return .noPurchases
            case .failed(let error):
                eventSink.emit(SystemEventNames.restoreFailed, properties: ["simulated": true, "error": error.localizedDescription], distinctId: distinctId)
                return .failed(error)
            }
        }

        if let testStore {
            let response = await testStore.restorePurchases(distinctId: distinctId)
            switch response.result {
            case .restored:
                eventSink.emit(SystemEventNames.restoreCompleted, properties: ["test_store": true], distinctId: distinctId)
                return .restored
            case .noPurchases:
                eventSink.emit(SystemEventNames.restoreNoPurchases, properties: ["test_store": true], distinctId: distinctId)
                return .noPurchases
            case .failed(let error):
                eventSink.emit(SystemEventNames.restoreFailed, properties: ["test_store": true, "error": error.localizedDescription], distinctId: distinctId)
                return .failed(error)
            }
        }

        switch settings.checkoutAuthorityRoute() {
        case .delegate(let delegate):
            let result = await delegate.restorePurchases()
            switch result {
            case .restored:
                eventSink.emit(SystemEventNames.restoreCompleted, properties: ["source": "external_delegate"], distinctId: distinctId)
                if settings.passiveStoreSync() {
                    await transactionObserver.schedulePassiveEntitlementSync(for: distinctId)
                }
            case .noPurchases:
                eventSink.emit(SystemEventNames.restoreNoPurchases, properties: ["source": "external_delegate"], distinctId: distinctId)
            case .failed(let error):
                eventSink.emit(SystemEventNames.restoreFailed, properties: ["source": "external_delegate", "error": error.localizedDescription], distinctId: distinctId)
            }
            return result
        case .incumbentBlocked:
            let error = IncumbentBillingAuthorityUnavailableError()
            eventSink.emit(
                SystemEventNames.restoreFailed,
                properties: ["error": error.localizedDescription],
                distinctId: distinctId
            )
            return .failed(error)
        case .native:
            break
        }

        let nativeRestore = await nativePurchaseAdapter.restorePurchases()
        switch nativeRestore {
        case .failed(let error):
            eventSink.emit(SystemEventNames.restoreFailed, properties: ["error": error.localizedDescription], distinctId: distinctId)
            return .failed(error)
        case .noPurchases:
            eventSink.emit(SystemEventNames.restoreNoPurchases, properties: nil, distinctId: distinctId)
            return .noPurchases
        case .restored:
            break
        }

        let summary = await transactionObserver.syncCurrentEntitlements(purpose: .restore, for: distinctId)
        if summary.granted > 0 {
            eventSink.emit(SystemEventNames.restoreCompleted, properties: ["restored_count": summary.granted], distinctId: distinctId)
            return .restored
        }
        if summary.isEmpty {
            eventSink.emit(SystemEventNames.restoreNoPurchases, properties: nil, distinctId: distinctId)
            return .noPurchases
        }
        if summary.refused > 0 && summary.failed == 0 {
            eventSink.emit(SystemEventNames.restoreFailed, properties: ["reason": "owned_by_another_account"], distinctId: distinctId)
            return .failed(RestoreClaimError.ownedByAnotherAccount)
        }
        eventSink.emit(SystemEventNames.restoreFailed, properties: ["reason": "unconfirmed"], distinctId: distinctId)
        return .failed(RestoreClaimError.unconfirmed)
    }

    // MARK: - Pending Purchase Persistence

    private func loadPendingPurchases() -> [String: PendingPurchaseRecord] {
        if let cachedPendingPurchases { return cachedPendingPurchases }
        let loaded: [String: PendingPurchaseRecord]
        switch pendingPurchaseStore.load() {
        case .value(let entries):
            loaded = entries.filter { $0.value.scope == scope }
        case .absent, .unreadable:
            loaded = [:]
        }
        cachedPendingPurchases = loaded
        return loaded
    }

    private func recordPendingCheckout(
        key: String,
        distinctId: String,
        appAccountToken: UUID,
        context: PurchaseCommercialContext,
        state: PendingPurchaseState,
        priorOriginalTransactionIds: Set<String>
    ) {
        var entries = loadPendingPurchases()
        entries[key] = PendingPurchaseRecord(
            scope: scope,
            distinctId: distinctId,
            appAccountToken: appAccountToken,
            commercialContext: context,
            recordedAt: dateProvider.now(),
            state: state,
            evidenceAuthority: .nativeStoreKit,
            priorOriginalTransactionIds: priorOriginalTransactionIds
        )
        if pendingPurchaseStore.save(entries) {
            cachedPendingPurchases = entries
        } else {
            let observer = transactionObserver
            Task { await observer.outboxCannotSave() }
        }
    }

    private func removePendingCheckout(key: String) {
        var entries = loadPendingPurchases()
        guard entries.removeValue(forKey: key) != nil else { return }
        if pendingPurchaseStore.save(entries) {
            cachedPendingPurchases = entries
        }
    }
}
