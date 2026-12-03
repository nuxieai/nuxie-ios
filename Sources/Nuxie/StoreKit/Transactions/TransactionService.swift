import Foundation
import StoreKit

func optimisticLocalEntitlementGrants(
    _ grants: [StoreProduct.LocalEntitlementGrant]
) -> [StoreProduct.LocalEntitlementGrant] {
    grants.filter {
        let allowanceType = $0.allowanceType?.lowercased()
        // Boolean ownership can be proven from the signed Product mapping.
        // Quotas and credits remain server-authoritative because a local
        // retry cannot safely determine their current balance.
        return allowanceType == nil
            || allowanceType == "boolean"
            || allowanceType == "unlimited"
    }
}

func storeProductFeatureIds(
    _ grants: [StoreProduct.LocalEntitlementGrant]
) -> [String] {
    Array(Set(grants.flatMap { grant in
        ([grant.featureId, grant.featureExternalId] + grant.purchaseUsageFeatureIds)
            .compactMap { featureId in
                guard let featureId, !featureId.isEmpty else { return nil }
                return featureId
            }
    })).sorted()
}

struct PurchaseSyncResult: Sendable {
    public let syncTask: Task<Bool, Never>?

    public init(syncTask: Task<Bool, Never>? = nil) {
        self.syncTask = syncTask
    }
}

struct CommerceOutcomeCorrelation: Equatable, Sendable {
    let eventId: String
    let distinctId: String
    let journeyId: String?

    init(eventId: String, distinctId: String, journeyId: String? = nil) {
        self.eventId = eventId
        self.distinctId = distinctId
        self.journeyId = journeyId
    }
}

/// A purchase or a restore asked for a person who is no longer on the
/// device as it begins: identify named someone else, or the SDK was reset.
/// Nothing was bought or restored for anyone.
struct StoreCallForPersonGone: Error, Equatable {}

/// Why a native Restore that found purchases restored none of them.
enum RestoreClaimError: LocalizedError, Equatable, Sendable {
    /// The server keeps the purchases with the account that owns them.
    case ownedByAnotherAccount
    /// The server has not answered; the purchases are sent again later.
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

enum PendingPurchaseOwnershipResolution: Sendable {
    case none
    case unique(PendingPurchaseRecord)
    case ambiguous
    case unavailable
}

/// Service responsible for managing StoreKit transactions
actor TransactionService {
    private let productService: ProductService
    private let transactionObserver: TransactionObserverProtocol
    private let settings: PurchaseSettingsProviding
    private let eventSink: SystemEventSink
    private let nativePurchaseAdapter: any NativeStoreKitPurchasing
    private let introEligibilityTokenProvider: any IntroEligibilityTokenProviding
    private let introEligibilityOverrideHealth: IntroEligibilityOverrideHealth
    private let featureService: FeatureServiceProtocol?
    private let testStore: (any NuxieTestStorePurchasing)?
    private let purchaseStorageScope: PurchaseStorageScope
    private let accountOwnershipStore: PurchaseAccountOwnershipStoreProtocol
    private let activeProductEvidenceAuthority:
        @Sendable (String) async -> ActiveProductEvidenceAuthorityResolution

    /// Purchase delegate from configuration (injected, not reached through
    /// the NuxieSDK singleton)
    private var purchaseDelegate: NuxiePurchaseDelegate? {
        settings.purchaseDelegate()
    }

    private let pendingPurchaseStore: PendingPurchaseStoreProtocol
    private let dateProvider: DateProviderProtocol
    private let identityService: IdentityServiceProtocol?

    /// How long unresolved checkout recovery stays valid. This covers both the
    /// multi-day Ask-to-Buy/SCA approval window.
    static let pendingPurchaseTTL: TimeInterval = 30 * 24 * 3600

    /// A `.checkout` marker may be the only durable evidence that StoreKit
    /// returned `.pending` when the checkout -> pending write failed. Keep it
    /// for the full deferred-purchase window, but permit a same-context retry
    /// after this shorter abandonment window.
    static let checkoutRecoveryTTL: TimeInterval = 15 * 60

    /// Exact pre-checkout contexts, including deferred purchases. Durable,
    /// loaded lazily, scope-checked, and pruned by TTL.
    private var cachedPendingPurchases: [String: PendingPurchaseRecord]?
    private var pendingPurchaseStateUnreadable = false
    /// Process-local Journey authority. Durable checkout records preserve
    /// commercial attribution after relaunch, but only a checkout still
    /// executing in this process may route an ordinary checkout completion.
    /// Counted, so a checkout that ends never clears another still open for
    /// the same customer and product.
    private var activeCheckoutCounts: [String: Int] = [:]

    private func activeCheckoutKey(
        appAccountToken: UUID,
        productId: String
    ) -> String {
        "\(appAccountToken.uuidString.lowercased())::\(productId)"
    }

    func isActiveCheckout(
        appAccountToken: UUID?,
        productId: String,
        originalTransactionId: String? = nil,
        distinctId: String
    ) -> Bool {
        guard let appAccountToken,
              appAccountToken == purchaseStorageScope.appAccountToken(
                distinctId: distinctId
              ) else { return false }
        // A purchase the store already held when the checkout began is not
        // that checkout's delivery.
        if let binding = checkoutRecoveryRecord(
               appAccountToken: appAccountToken,
               productId: productId
           ),
           !Self.purchase(
               originalTransactionId: originalTransactionId,
               isNewTo: binding
           ) {
            return false
        }
        return (activeCheckoutCounts[activeCheckoutKey(
            appAccountToken: appAccountToken,
            productId: productId
        )] ?? 0) > 0
    }

    private func pendingKey(productId: String, distinctId: String) -> String {
        "\(distinctId)::\(productId)"
    }

    /// Resolve a StoreKit transaction to a deferred customer only when the
    /// durable marker set has one unambiguous owner for this store product.
    /// With multiple customers pending the same product, StoreKit's product ID
    /// alone is insufficient authority and synchronization must wait.
    func pendingPurchaseOwnership(
        productId: String,
        originalTransactionId: String? = nil
    ) -> PendingPurchaseOwnershipResolution {
        let suffix = "::\(productId)"
        let matches = pendingPurchases().filter {
            $0.key.hasSuffix(suffix) && $0.value.state == .pending
                && Self.purchase(
                    originalTransactionId: originalTransactionId,
                    isNewTo: $0.value
                )
        }
        guard !pendingPurchaseStateUnreadable else { return .unavailable }
        switch matches.count {
        case 0:
            return .none
        case 1:
            guard let record = matches.first?.value else { return .none }
            return .unique(record)
        default:
            return .ambiguous
        }
    }

    /// The current (TTL-pruned) marker set, loading from disk on first use.
    private func pendingPurchases() -> [String: PendingPurchaseRecord] {
        let loaded: [String: PendingPurchaseRecord]
        if let cachedPendingPurchases {
            loaded = cachedPendingPurchases
        } else {
            switch pendingPurchaseStore.load() {
            case .absent:
                loaded = [:]
            case .value(let entries):
                loaded = entries
            case .unreadable:
                pendingPurchaseStateUnreadable = true
                return [:]
            }
        }
        pendingPurchaseStateUnreadable = false
        let pruned = loaded.filter {
            guard $0.value.scope == purchaseStorageScope else { return false }
            // Unified external declarations never create native recovery
            // markers. Drop any provider/ambiguous marker decoded from an
            // earlier SDK before it can influence StoreKit evidence ownership.
            guard $0.value.evidenceAuthority == .nativeStoreKit else {
                return false
            }
            let cutoff = dateProvider.date(
                byAddingTimeInterval: -Self.pendingPurchaseTTL,
                to: dateProvider.now()
            )
            return $0.value.recordedAt > cutoff
        }
        if pruned.count != loaded.count {
            setPendingPurchases(pruned)
        } else {
            cachedPendingPurchases = pruned
        }
        return pruned
    }

    @discardableResult
    private func setPendingPurchases(_ entries: [String: PendingPurchaseRecord]) -> Bool {
        guard !pendingPurchaseStateUnreadable, pendingPurchaseStore.save(entries) else {
            reportOutboxCannotSave()
            return false
        }
        cachedPendingPurchases = entries
        return true
    }

    /// A checkout binding or catalog-mapping write failed, so the purchase
    /// outbox is off for the rest of the session.
    private func reportOutboxCannotSave() {
        let observer = transactionObserver
        Task { await observer.outboxCannotSave() }
    }

    func checkoutRecoveryRecord(
        appAccountToken: UUID?,
        productId: String,
        originalTransactionId: String? = nil
    ) -> PendingPurchaseRecord? {
        guard let appAccountToken else { return nil }
        return pendingPurchases().values.first {
            $0.scope == purchaseStorageScope
                && $0.appAccountToken == appAccountToken
                && $0.commercialContext.storeProductId == productId
                && Self.purchase(
                    originalTransactionId: originalTransactionId,
                    isNewTo: $0
                )
        }
    }

    /// A checkout binding is matched only by a purchase the store did not
    /// already hold when that checkout began, so a completion only ever comes
    /// from the checkout's own new purchase. The binding recorded the
    /// original transaction ids the store held for its product; a purchase
    /// that shares one (an older purchase delivered again, a renewal of a
    /// subscription the customer already had) is not the checkout's. Without
    /// a purchase, the binding itself is looked up.
    private static func purchase(
        originalTransactionId: String?,
        isNewTo binding: PendingPurchaseRecord
    ) -> Bool {
        guard let originalTransactionId else { return true }
        return !binding.priorOriginalTransactionIds.contains(originalTransactionId)
    }

    func pendingPurchaseStoreIsUnreadable() -> Bool {
        if cachedPendingPurchases == nil { _ = pendingPurchases() }
        return pendingPurchaseStateUnreadable
    }

    func activePurchaseEvidenceAuthority(
        productId: String
    ) async -> ActiveProductEvidenceAuthorityResolution {
        await activeProductEvidenceAuthority(productId)
    }

    func durablePurchaseEvidenceAuthority(
        appAccountToken: UUID?,
        productId: String
    ) -> StoreReadResult<PurchaseEvidenceAuthority> {
        let entries: [String: StoredPurchaseAccountOwnership]
        switch accountOwnershipStore.load() {
        case .absent:
            return .absent
        case .unreadable:
            return .unreadable
        case .value(let loaded):
            entries = loaded
        }
        if let appAccountToken,
           let ownership = entries[appAccountToken.uuidString],
           ownership.scope == purchaseStorageScope,
           let authority = ownership.productAuthorities[productId] {
            return .value(authority)
        }
        guard let activeDistinctId = identityService?.getDistinctId() else {
            return .absent
        }
        let token = purchaseStorageScope.appAccountToken(
            distinctId: activeDistinctId
        )
        guard let ownership = entries[token.uuidString],
              ownership.scope == purchaseStorageScope,
              let authority = ownership.productAuthorities[productId] else {
            return .absent
        }
        return .value(authority)
    }

    /// One checkout's binding, found by its own identity.
    func checkoutBinding(named checkoutId: String) -> PendingPurchaseRecord? {
        pendingPurchases().values.first {
            $0.scope == purchaseStorageScope && $0.checkoutCompletionEventId == checkoutId
        }
    }

    /// Retires one checkout's binding by its own identity, the check and the
    /// write in one step. Another checkout's binding, even for the same
    /// customer and product, is left alone. Succeeds when that binding is
    /// durably absent: retired now, earlier, or replaced by a newer
    /// checkout's.
    func retireCheckoutBinding(named checkoutId: String) -> Bool {
        var entries = pendingPurchases()
        guard !pendingPurchaseStateUnreadable else { return false }
        guard let key = entries.first(where: {
            $0.value.scope == purchaseStorageScope
                && $0.value.checkoutCompletionEventId == checkoutId
        })?.key else { return true }
        entries.removeValue(forKey: key)
        return setPendingPurchases(entries)
    }

    init(
        productService: ProductService,
        transactionObserver: TransactionObserverProtocol,
        pendingPurchaseStore: PendingPurchaseStoreProtocol,
        accountOwnershipStore: PurchaseAccountOwnershipStoreProtocol =
            InMemoryPurchaseAccountOwnershipStore(),
        dateProvider: DateProviderProtocol,
        settings: PurchaseSettingsProviding,
        eventSink: SystemEventSink,
        purchaseStorageScope: PurchaseStorageScope = .testFixture,
        identityService: IdentityServiceProtocol? = nil,
        introEligibilityTokenProvider: any IntroEligibilityTokenProviding =
            UnavailableIntroEligibilityTokenProvider(),
        introEligibilityOverrideHealth: IntroEligibilityOverrideHealth =
            IntroEligibilityOverrideHealth(),
        nativePurchaseAdapter: any NativeStoreKitPurchasing = NativeStoreKitPurchaseAdapter(),
        featureService: FeatureServiceProtocol? = nil,
        testStore: (any NuxieTestStorePurchasing)? = nil,
        activeProductEvidenceAuthority: @escaping @Sendable (String) async ->
            ActiveProductEvidenceAuthorityResolution = { _ in .readyNoMatch }
    ) {
        self.productService = productService
        self.transactionObserver = transactionObserver
        self.pendingPurchaseStore = pendingPurchaseStore
        self.accountOwnershipStore = accountOwnershipStore
        self.activeProductEvidenceAuthority = activeProductEvidenceAuthority
        self.dateProvider = dateProvider
        self.settings = settings
        self.eventSink = eventSink
        self.purchaseStorageScope = purchaseStorageScope
        self.identityService = identityService
        self.introEligibilityTokenProvider = introEligibilityTokenProvider
        self.introEligibilityOverrideHealth = introEligibilityOverrideHealth
        self.nativePurchaseAdapter = nativePurchaseAdapter
        self.featureService = featureService
        self.testStore = testStore
    }
    
    /// Purchase a product
    /// - Parameter product: The exact StoreProduct retained after presentation.
    /// - Parameter outcomeCorrelation: Stable Journey event ownership for the
    ///   resulting purchase outcome, when checkout began in a Journey.
    /// - Throws: StoreKitError when checkout does not complete.
    @discardableResult
    public func purchase(
        _ product: StoreProduct,
        outcomeCorrelation: CommerceOutcomeCorrelation? = nil
    ) async throws -> PurchaseSyncResult {
        try await checkout(product, outcomeCorrelation: outcomeCorrelation, person: nil)
    }

    /// Purchase a product for `person`, a person on the device
    /// ([`IdentityServiceProtocol.distinctIdAndPerson()`]): a Nux
    /// Experience's purchase is its record's person's. Checkout begins only
    /// while she is still here, and then for her current distinct ID, read
    /// with her key as it begins, so an anonymous person who has signed in
    /// since buys as her signed-in self.
    /// - Throws: [`StoreCallForPersonGone`] when she is no longer on the
    ///   device as it begins; StoreKitError when checkout does not complete.
    @discardableResult
    func purchase(_ product: StoreProduct, for person: UInt64) async throws -> PurchaseSyncResult {
        try await checkout(product, outcomeCorrelation: nil, person: person)
    }

    /// One checkout, for the Journey `outcomeCorrelation` names or for
    /// `person`; only the two entry points above call it, so it is never
    /// asked for both.
    private func checkout(
        _ product: StoreProduct,
        outcomeCorrelation: CommerceOutcomeCorrelation?,
        person: UInt64?
    ) async throws -> PurchaseSyncResult {
        // Work on a checkout-owned value; catalog products remain reusable.
        var product = product
        product.purchaseContext?.journeyId = outcomeCorrelation?.journeyId
        LogDebug("TransactionService: Starting purchase for product: \(product.productId)")

        var activeCheckoutKeyToClear: String?
        defer {
            if let activeCheckoutKeyToClear,
               let count = activeCheckoutCounts[activeCheckoutKeyToClear] {
                activeCheckoutCounts[activeCheckoutKeyToClear] = count > 1 ? count - 1 : nil
            }
        }
        // The binding this checkout writes, by its own identity.
        var checkoutBindingId: String?

        // Checkout belongs to the customer who initiated it. Every store and
        // provider call below can suspend while identify/reset changes the
        // active SDK identity, so never re-read mutable identity for purchase
        // attribution after this point.
        let initiatingDistinctId: String
        if let person {
            guard let here = identityService?.distinctIdAndPerson(), here.person == person else {
                LogInfo("TransactionService: Purchase refused: the person it was asked for is no longer here")
                throw StoreCallForPersonGone()
            }
            initiatingDistinctId = here.distinctId
        } else {
            initiatingDistinctId = outcomeCorrelation?.distinctId
                ?? identityService?.getDistinctId()
                ?? "anonymous"
        }
        // Whether that customer signed in is read now, with the same identity:
        // the server lets only a signed-in buyer take a purchase another
        // customer owns.
        let initiatingCustomerKind = identityService?.purchaseCustomerKind(
            of: initiatingDistinctId
        )
        var checkoutProduct: StoreProduct
        var checkoutBindingSaved = true
        let outcome: NativePurchaseResult?
        let purchaseOutcome: PurchaseOutcome
        let usesTestStore = testStore != nil
        // The delegate is checkout identity. Capture it before any suspension
        // so a concurrent configuration change cannot change who owns
        // checkout and receipt processing for this attempt.
        let checkoutDelegate = purchaseDelegate
        let usesNativeStoreKit = checkoutDelegate == nil && !usesTestStore
        if let testStore {
            checkoutProduct = product
            let response = await testStore.purchase(
                product: product,
                distinctId: initiatingDistinctId
            )
            // The server granted this purchase's Features: unlock them now,
            // before the purchase is announced, as a store purchase sync does.
            if let features = response.features,
               identityService?.getDistinctId() == initiatingDistinctId {
                await featureService?.updateFromPurchase(
                    features,
                    distinctId: initiatingDistinctId
                )
            }
            outcome = response.result
            purchaseOutcome = makePurchaseOutcome(
                response.result,
                product: checkoutProduct,
                distinctId: initiatingDistinctId,
                customerKind: initiatingCustomerKind,
                testStoreTransactionId: response.transactionId,
                usesTestStore: true,
                outcomeCorrelation: outcomeCorrelation
            )
        } else {
            let checkoutToken = try await checkoutIntroEligibilityToken(
                for: product,
                distinctId: initiatingDistinctId
            )
            checkoutProduct = product.preparedForCheckout(
                introEligibilityToken: checkoutToken
            )
            if let delegate = checkoutDelegate {
                guard let context = checkoutProduct.purchaseContext else {
                    throw StoreKitError.apiMisuse(
                        reason: "External checkout requires an authenticated release context"
                    )
                }
                switch await delegate.purchase(product: checkoutProduct) {
                case .purchased:
                    outcome = nil
                    purchaseOutcome = .external(
                        ExternalPurchaseDeclaration(
                            operationId: UUID().uuidString.lowercased(),
                            distinctId: initiatingDistinctId,
                            kind: .purchased(
                                context: context,
                                transactionId: nil,
                                testStore: false
                            ),
                            outcomeEventId: outcomeCorrelation?.eventId
                        ),
                        source: .externalDelegate
                    )
                case .cancelled:
                    outcome = .cancelled
                    purchaseOutcome = .cancelled(source: .externalDelegate)
                case .failed(let error):
                    if isProductUnavailable(error) {
                        outcome = .productTermsChanged
                    } else if checkoutProduct.introEligibilityTokenRequest != nil,
                              invalidatesIntroEligibilityOverride(error) {
                        outcome = .invalidEligibilityOverride(error)
                    } else {
                        outcome = .failed(error)
                    }
                    purchaseOutcome = .failed(
                        reason: error.localizedDescription,
                        source: .externalDelegate
                    )
                case .pending:
                    outcome = .pending
                    purchaseOutcome = .pending(source: .externalDelegate)
                }
            } else {
                // What the store already holds for the product as the
                // checkout begins; none of it is ever this checkout's purchase.
                let priorOriginalTransactionIds = await nativePurchaseAdapter
                    .heldOriginalTransactionIds(
                        productId: checkoutProduct.storeProductId
                    )
                let prepared = try prepareStoreKitCheckout(
                    product: checkoutProduct,
                    distinctId: initiatingDistinctId,
                    evidenceAuthority: .nativeStoreKit,
                    localEntitlementGrants: optimisticLocalEntitlementGrants(
                        checkoutProduct.localEntitlementGrants
                    ),
                    outcomeEventId: outcomeCorrelation?.eventId,
                    priorOriginalTransactionIds: priorOriginalTransactionIds
                )
                checkoutProduct = prepared.product
                checkoutBindingSaved = prepared.bindingSaved
                checkoutBindingId = prepared.bindingId
                if !prepared.bindingSaved {
                    // The checkout carries on with its in-memory context;
                    // the outbox is off before its purchase is delivered.
                    await transactionObserver.outboxCannotSave()
                }
                if let appAccountToken = checkoutProduct.nativeCheckoutAppAccountToken {
                    let key = activeCheckoutKey(
                        appAccountToken: appAccountToken,
                        productId: checkoutProduct.storeProductId
                    )
                    activeCheckoutCounts[key, default: 0] += 1
                    activeCheckoutKeyToClear = key
                }
                let nativeOutcome = await nativePurchaseAdapter.purchase(
                    product: checkoutProduct
                )
                outcome = nativeOutcome
                purchaseOutcome = makePurchaseOutcome(
                    nativeOutcome,
                    product: checkoutProduct,
                    distinctId: initiatingDistinctId,
                    customerKind: initiatingCustomerKind,
                    testStoreTransactionId: nil,
                    usesTestStore: false,
                    outcomeCorrelation: outcomeCorrelation,
                    checkoutBindingId: prepared.bindingId
                )
            }
        }

        let commitResult = await transactionObserver.commit(purchaseOutcome)
        guard let outcome else {
            guard commitResult.committed else {
                throw StoreKitError.purchaseFailed(nil)
            }
            LogInfo(
                "TransactionService: External purchase declared for product: \(product.productId)"
            )
            return PurchaseSyncResult(syncTask: commitResult.syncTask)
        }

        switch outcome {
        case .purchased:
            guard commitResult.committed else {
                throw StoreKitError.purchaseFailed(nil)
            }
            LogInfo(
                "TransactionService: Purchase completed successfully for product: \(product.productId)"
            )
            return PurchaseSyncResult(syncTask: commitResult.syncTask)
            
        case .alreadyOwned:
            removeCheckoutBinding(checkoutBindingId)
            LogInfo("TransactionService: Product already owned; reconciling access for \(product.productId)")
            if usesNativeStoreKit {
                // The customer asked to buy what this Apple Account owns, so
                // that entitlement is sent as their purchase.
                _ = await transactionObserver.syncCurrentEntitlements(
                    distinctId: initiatingDistinctId,
                    purpose: .purchase(storeProductId: checkoutProduct.storeProductId)
                )
            }
            await publishPurchaseFailed(
                Self.purchaseFailedProperties(
                    product, testStore: usesTestStore, reason: "already_owned"
                ),
                correlation: outcomeCorrelation,
                initiatingDistinctId: initiatingDistinctId
            )
            return PurchaseSyncResult()

        case .subscriptionChangeRequired:
            removeCheckoutBinding(checkoutBindingId)
            let error = StoreKitError.subscriptionChangeRequired(product.storeProductId)
            LogInfo("TransactionService: Subscription change required for product: \(product.productId)")
            await publishPurchaseFailed(
                Self.purchaseFailedProperties(
                    product, testStore: usesTestStore, reason: "subscription_change_required"
                ),
                correlation: outcomeCorrelation,
                initiatingDistinctId: initiatingDistinctId
            )
            throw error

        case .cancelled:
            removeCheckoutBinding(checkoutBindingId)
            LogInfo("TransactionService: Purchase cancelled by user for product: \(product.productId)")
            throw StoreKitError.purchaseCancelled
            
        case .failed(let error):
            removeCheckoutBinding(checkoutBindingId)
            if usesNativeStoreKit {
                await productService.invalidate([product.storeProductId])
            }
            LogError("TransactionService: Purchase failed for product: \(product.productId), error: \(error)")
            await publishPurchaseFailed(
                Self.purchaseFailedProperties(
                    product, testStore: usesTestStore, error: error.localizedDescription
                ),
                correlation: outcomeCorrelation,
                initiatingDistinctId: initiatingDistinctId
            )
            throw StoreKitError.purchaseFailed(error)
            
        case .pending:
            LogInfo("TransactionService: Purchase pending for product: \(product.productId)")
            // Native Ask-to-Buy/SCA remains correlated through the durable
            // pre-checkout marker. External delegates own their pending state.
            if usesNativeStoreKit {
                var entries = pendingPurchases()
                // The checkout marks its own binding deferred, by its own
                // identity; a binding that replaced it is not its.
                let key = checkoutBindingId.flatMap { id in
                    entries.first { $0.value.checkoutCompletionEventId == id }?.key
                }
                if let key, let existing = entries[key] {
                    entries[key] = PendingPurchaseRecord(
                        scope: existing.scope,
                        distinctId: existing.distinctId,
                        appAccountToken: existing.appAccountToken,
                        commercialContext: existing.commercialContext,
                        recordedAt: existing.recordedAt,
                        productFeatureIds: existing.productFeatureIds,
                        localEntitlementGrants: existing.localEntitlementGrants,
                        state: .pending,
                        evidenceAuthority: existing.evidenceAuthority,
                        checkoutCompletionEventId: existing.checkoutCompletionEventId,
                        priorOriginalTransactionIds: existing.priorOriginalTransactionIds
                    )
                    // A failed write turns the outbox off; the approval is
                    // still sent when StoreKit delivers it.
                    setPendingPurchases(entries)
                } else if checkoutBindingSaved {
                    // Every StoreKit-capable checkout must install its exact
                    // marker before invoking the delegate/adapter. Never
                    // invent token-bearing attribution after an uncorrelated
                    // checkout already returned pending.
                    throw StoreKitError.purchaseFailed(nil)
                }
            }
            throw StoreKitError.purchasePending

        case .productTermsChanged:
            removeCheckoutBinding(checkoutBindingId)
            await productService.invalidate([product.storeProductId])
            throw StoreKitError.productTermsChanged(product.storeProductId)

        case .invalidEligibilityOverride:
            removeCheckoutBinding(checkoutBindingId)
            if let request = checkoutProduct.introEligibilityTokenRequest {
                await introEligibilityOverrideHealth.suppress(request)
            }
            await productService.invalidate([product.storeProductId])
            throw StoreKitError.productTermsChanged(product.storeProductId)
        }
    }

    private func makePurchaseOutcome(
        _ result: NativePurchaseResult,
        product: StoreProduct,
        distinctId: String,
        customerKind: PurchaseCustomerKind?,
        testStoreTransactionId: String?,
        usesTestStore: Bool,
        outcomeCorrelation: CommerceOutcomeCorrelation?,
        checkoutBindingId: String? = nil
    ) -> PurchaseOutcome {
        switch result {
        case .purchased(let evidence):
            if usesTestStore, let context = product.purchaseContext {
                return .external(
                    ExternalPurchaseDeclaration(
                        operationId: testStoreTransactionId
                            ?? UUID().uuidString.lowercased(),
                        distinctId: distinctId,
                            kind: .purchased(
                                context: context,
                                transactionId: testStoreTransactionId,
                                testStore: true
                            ),
                            outcomeEventId: outcomeCorrelation?.eventId
                    ),
                    source: .checkout
                )
            }
            guard let evidence else {
                return .failed(
                    reason: "verified_evidence_unavailable",
                    source: .checkout
                )
            }
            return .verified(
                VerifiedPurchaseEvidence(
                    transactionJws: evidence.transactionJws,
                    transactionId: evidence.transactionId,
                    originalTransactionId: evidence.originalTransactionId,
                    productId: evidence.productId,
                    appAccountToken: product.nativeCheckoutAppAccountToken,
                    requester: .named(distinctId),
                    recordedAt: dateProvider.now(),
                    productFeatureIds: storeProductFeatureIds(
                        product.localEntitlementGrants
                    ),
                    commercialContext: product.purchaseContext,
                    // The binding's identity is the checkout's completion
                    // event id.
                    checkoutCompletionEventId: checkoutBindingId
                        ?? outcomeCorrelation?.eventId,
                    checkoutBindingId: checkoutBindingId,
                    finishRequired: settings.purchaseHandlingMode() != .observer,
                    resolvesPendingPurchase: true,
                    allowsDurableCheckoutAuthority: true,
                    requiresAuthorityResolution: false,
                    syncReason: .purchase,
                    customerKind: customerKind,
                    finish: evidence.finish
                ),
                source: .checkout
            )
        case .alreadyOwned:
            return .failed(reason: "already_owned", source: .checkout)
        case .subscriptionChangeRequired:
            return .failed(
                reason: "subscription_change_required",
                source: .checkout
            )
        case .cancelled:
            return .cancelled(source: .checkout)
        case .pending:
            return .pending(source: .checkout)
        case .productTermsChanged:
            return .failed(reason: "product_terms_changed", source: .checkout)
        case .invalidEligibilityOverride(let error), .failed(let error):
            return .failed(
                reason: error.localizedDescription,
                source: .checkout
            )
        }
    }

    /// Retires a checkout's own binding when the checkout ends without a
    /// purchase.
    private func removeCheckoutBinding(_ checkoutBindingId: String?) {
        guard let checkoutBindingId else { return }
        _ = retireCheckoutBinding(named: checkoutBindingId)
    }

    /// Persists exact checkout attribution and installs the same deterministic
    /// account token before Nuxie's native StoreKit adapter opens checkout.
    private func prepareStoreKitCheckout(
        product: StoreProduct,
        distinctId: String,
        evidenceAuthority: PurchaseEvidenceAuthority,
        localEntitlementGrants: [StoreProduct.LocalEntitlementGrant],
        outcomeEventId: String?,
        priorOriginalTransactionIds: Set<String>
    ) throws -> (product: StoreProduct, bindingSaved: Bool, bindingId: String) {
        guard let commercialContext = product.purchaseContext else {
            throw StoreKitError.apiMisuse(
                reason: "StoreKit checkout requires an authenticated release context"
            )
        }
        let appAccountToken = purchaseStorageScope.appAccountToken(
            distinctId: distinctId
        )
        // The catalog mapping and the binding are written before checkout.
        // When either write fails the outbox is off for the session, and the
        // checkout carries on with its in-memory context.
        var bindingSaved = accountOwnershipStore.upsert(StoredPurchaseAccountOwnership(
            scope: purchaseStorageScope,
            appAccountToken: appAccountToken,
            distinctId: distinctId,
            productAuthorities: [
                product.storeProductId: evidenceAuthority.durableProductAuthority,
            ]
        ))
        let recordedAt = dateProvider.now()
        let recovery = PendingPurchaseRecord(
            scope: purchaseStorageScope,
            distinctId: distinctId,
            appAccountToken: appAccountToken,
            commercialContext: commercialContext,
            recordedAt: recordedAt,
            productFeatureIds: storeProductFeatureIds(
                product.localEntitlementGrants
            ),
            localEntitlementGrants: localEntitlementGrants.map {
                StoredLocalEntitlementGrant(
                    featureId: $0.featureId,
                    featureExternalId: $0.featureExternalId,
                    allowanceType: $0.allowanceType,
                    allowance: $0.allowance
                )
            },
            state: .checkout,
            evidenceAuthority: evidenceAuthority,
            checkoutCompletionEventId: outcomeEventId
                ?? (["purchase-completed-checkout"]
                    + purchaseStorageScope.storageComponents
                    + [UUID().uuidString.lowercased()]).joined(separator: ":"),
            priorOriginalTransactionIds: priorOriginalTransactionIds
        )
        var entries = pendingPurchases()
        let recoveryKey = pendingKey(
            productId: product.storeProductId,
            distinctId: distinctId
        )
        if let existing = entries[recoveryKey] {
            let retryCutoff = dateProvider.date(
                byAddingTimeInterval: -Self.checkoutRecoveryTTL,
                to: dateProvider.now()
            )
            let isSafeSameContextRetry = existing.state == .checkout
                && existing.recordedAt <= retryCutoff
                && existing.commercialContext == recovery.commercialContext
            guard isSafeSameContextRetry else {
                throw StoreKitError.apiMisuse(
                    reason: "A purchase is already unresolved for this customer and product"
                )
            }
        }
        entries[recoveryKey] = recovery
        if !setPendingPurchases(entries) {
            bindingSaved = false
        }
        var prepared = product.preparedForNativeCheckout(
            appAccountToken: appAccountToken
        )
        // Record only the signed grants the verified-evidence path may project.
        prepared.localEntitlementGrants = localEntitlementGrants
        return (prepared, bindingSaved, recovery.checkoutCompletionEventId)
    }

    private func checkoutIntroEligibilityToken(
        for shown: StoreProduct,
        distinctId: String
    ) async throws -> String? {
        guard let request = shown.introEligibilityTokenRequest else { return nil }
        // Eligibility authority is customer-scoped. A controller can remain on
        // screen while identify/reset changes the active SDK identity, so a
        // request prepared for the previous customer must never be signed for
        // checkout under the new one.
        guard request.authorization.distinctId == distinctId else {
            throw StoreKitError.productTermsChanged(shown.storeProductId)
        }
        guard await !introEligibilityOverrideHealth.isSuppressed(request) else {
            throw StoreKitError.productTermsChanged(shown.storeProductId)
        }
        do {
            guard let token = normalizedCompactJWS(
                try await introEligibilityTokenProvider.token(for: request)
            ) else {
                throw StoreKitError.productTermsChanged(shown.storeProductId)
            }
            return token
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw StoreKitError.productTermsChanged(shown.storeProductId)
        }
    }

    private func isProductUnavailable(_ error: Error) -> Bool {
        guard let purchaseError = error as? Product.PurchaseError else { return false }
        return purchaseError == .productUnavailable
    }

    private func isActiveCustomer(_ distinctId: String) -> Bool {
        (identityService?.getDistinctId() ?? "anonymous") == distinctId
    }
    
    /// Restore previous purchases
    /// - Parameter outcomeCorrelation: Stable Journey event ownership for the
    ///   resulting restore outcome, when restore began in a Journey.
    /// - Throws: StoreKitError when restore fails.
    @discardableResult
    public func restore(
        outcomeCorrelation: CommerceOutcomeCorrelation? = nil
    ) async throws -> RestoreResult {
        try await runRestore(outcomeCorrelation: outcomeCorrelation, person: nil)
    }

    /// Restore previous purchases for `person`, a person on the device
    /// ([`IdentityServiceProtocol.distinctIdAndPerson()`]): a Nux
    /// Experience's restore is its record's person's. It begins only while
    /// she is still here, and then for her current distinct ID, read with
    /// her key as it begins.
    /// - Throws: [`StoreCallForPersonGone`] when she is no longer on the
    ///   device as it begins; StoreKitError when restore fails.
    @discardableResult
    func restore(for person: UInt64) async throws -> RestoreResult {
        try await runRestore(outcomeCorrelation: nil, person: person)
    }

    /// One restore, for the Journey `outcomeCorrelation` names or for
    /// `person`; only the two entry points above call it, so it is never
    /// asked for both.
    private func runRestore(
        outcomeCorrelation: CommerceOutcomeCorrelation?,
        person: UInt64?
    ) async throws -> RestoreResult {
        LogDebug("TransactionService: Starting restore purchases")

        let initiatingDistinctId: String
        if let person {
            guard let here = identityService?.distinctIdAndPerson(), here.person == person else {
                LogInfo("TransactionService: Restore refused: the person it was asked for is no longer here")
                throw StoreCallForPersonGone()
            }
            initiatingDistinctId = here.distinctId
        } else {
            initiatingDistinctId = outcomeCorrelation?.distinctId
                ?? identityService?.getDistinctId()
                ?? "anonymous"
        }
        // Test Store is an isolated billing environment and has the same
        // precedence for purchase and restore. A configured host delegate is
        // consulted only when Test Store is not active.
        if testStore == nil, let delegate = purchaseDelegate {
            switch await delegate.restorePurchases() {
            case .restored:
                let result = await transactionObserver.commit(.external(
                    ExternalPurchaseDeclaration(
                        operationId: UUID().uuidString.lowercased(),
                        distinctId: initiatingDistinctId,
                        kind: .restored(testStore: false),
                        outcomeEventId: outcomeCorrelation?.eventId
                    ),
                    source: .externalDelegate
                ))
                guard result.committed else {
                    throw StoreKitError.restoreFailed(nil)
                }
                LogInfo("TransactionService: External restore declared successfully")
                return .restored
            case .failed(let error):
                LogError("TransactionService: Restore failed, error: \(error)")
                if outcomeCorrelation != nil || isActiveCustomer(initiatingDistinctId) {
                    await publishCommerceOutcome(
                        SystemEventNames.restoreFailed,
                        properties: [
                        "error": error.localizedDescription,
                        "test_store": false,
                        ],
                        correlation: outcomeCorrelation
                    )
                }
                throw StoreKitError.restoreFailed(error)
            case .noPurchases:
                LogInfo("TransactionService: No purchases to restore")
                if outcomeCorrelation != nil || isActiveCustomer(initiatingDistinctId) {
                    await publishCommerceOutcome(
                        SystemEventNames.restoreNoPurchases,
                        properties: [:],
                        correlation: outcomeCorrelation
                    )
                }
                return .noPurchases
            }
        }

        enum RestoreOutcome {
            case restored
            case testStoreRestored
            case failed(Error)
            case noPurchases
        }
        var result: RestoreOutcome
        let usesTestStore = testStore != nil
        if let testStore {
            let response = await testStore.restorePurchases(
                distinctId: initiatingDistinctId
            )
            switch response.result {
            case .restored: result = .testStoreRestored
            case .failed(let error): result = .failed(error)
            case .noPurchases: result = .noPurchases
            }
        } else {
            switch await nativePurchaseAdapter.restorePurchases() {
            case .restored: result = .restored
            case .failed(let error): result = .failed(error)
            case .noPurchases: result = .noPurchases
            }
        }
        
        if case .restored = result {
            // Restored transactions do not re-emit through Transaction.updates,
            // so send current entitlements to the backend explicitly, as this
            // customer's Restore. StoreKit holding a purchase is not access:
            // the Restore succeeds only once the server grants the customer at
            // least one restored purchase.
            let claims: CurrentEntitlementSyncResult
            if isActiveCustomer(initiatingDistinctId) {
                claims = await transactionObserver.syncCurrentEntitlements(
                    distinctId: initiatingDistinctId,
                    purpose: .restore
                )
            } else {
                // The customer changed during the Restore; nothing was sent.
                claims = CurrentEntitlementSyncResult(failed: 1)
            }
            if claims.granted == 0 {
                if claims.isEmpty {
                    result = .noPurchases
                } else {
                    // Owned by another account only when every claim was
                    // refused; an unanswered claim may be the customer's,
                    // so the Restore is unconfirmed and worth trying again.
                    let error: RestoreClaimError = claims.refused > 0 && claims.failed == 0
                        ? .ownedByAnotherAccount
                        : .unconfirmed
                    LogWarning(
                        "TransactionService: Restore found purchases but the server granted none (\(claims.refused, privacy: .publicValue) refused)"
                    )
                    result = .failed(error)
                }
            }
        }

        switch result {
        case .restored, .testStoreRestored:
            LogInfo("TransactionService: Restore completed successfully")
            // Track successful restore event
            if outcomeCorrelation != nil || isActiveCustomer(initiatingDistinctId) {
                await publishCommerceOutcome(
                    SystemEventNames.restoreCompleted,
                    properties: usesTestStore ? ["test_store": true] : nil,
                    correlation: outcomeCorrelation
                )
            }
            return .restored
        case .failed(let error):
            LogError("TransactionService: Restore failed, error: \(error)")
            // Track failed restore event
            if outcomeCorrelation != nil || isActiveCustomer(initiatingDistinctId) {
                await publishCommerceOutcome(
                    SystemEventNames.restoreFailed,
                    properties: [
                    "error": error.localizedDescription,
                    "test_store": usesTestStore
                    ],
                    correlation: outcomeCorrelation
                )
            }
            throw StoreKitError.restoreFailed(error)
            
        case .noPurchases:
            LogInfo("TransactionService: No purchases to restore")
            // Track no purchases event
            if outcomeCorrelation != nil || isActiveCustomer(initiatingDistinctId) {
                await publishCommerceOutcome(
                    SystemEventNames.restoreNoPurchases,
                    properties: usesTestStore ? ["test_store": true] : nil,
                    correlation: outcomeCorrelation
                )
            }
            return .noPurchases
        }
    }

    /// `$purchase_failed`'s properties for `product`. The catalog Product and
    /// the Placement are named only for a purchase offered with them, which
    /// a Nux Experience's purchase is not.
    private static func purchaseFailedProperties(
        _ product: StoreProduct,
        testStore: Bool,
        reason: String? = nil,
        error: String? = nil
    ) -> [String: Any] {
        var properties: [String: Any] = [
            "store_product_id": product.storeProductId,
            "test_store": testStore,
        ]
        switch product.purchaseContext?.offer {
        case .nux?: break
        default: properties["product_id"] = product.productId
        }
        properties["placement_id"] = product.placementId
        properties["reason"] = reason
        properties["error"] = error
        return properties
    }

    /// `$purchase_failed` for a checkout `initiatingDistinctId` began. One a
    /// Journey's `correlation` names is captured for its customer. An
    /// uncorrelated one is tracked for whoever is active, so it is emitted
    /// only while that is still the customer who began checkout, as a
    /// restore's failure is: after identify or reset it is dropped rather
    /// than recorded for someone else.
    private func publishPurchaseFailed(
        _ properties: [String: Any],
        correlation: CommerceOutcomeCorrelation?,
        initiatingDistinctId: String
    ) async {
        guard correlation != nil || isActiveCustomer(initiatingDistinctId) else {
            LogInfo("TransactionService: $purchase_failed not tracked: the customer who began checkout is no longer active")
            return
        }
        await publishCommerceOutcome(
            SystemEventNames.purchaseFailed,
            properties: properties,
            correlation: correlation
        )
    }

    private func publishCommerceOutcome(
        _ name: String,
        properties: [String: Any]?,
        correlation: CommerceOutcomeCorrelation?
    ) async {
        let properties = UncheckedSendable(properties)
        guard await eventSink.emitOrCaptureCommerceOutcome(
            name,
            properties: properties,
            correlation: correlation
        ) else {
            LogError(
                "TransactionService: correlated commerce outcome has no capture retry owner"
            )
            return
        }
    }
}
