import Foundation
import StoreKit

/// The SDK's own store as a Nux Experience reaches it: products through the
/// product service, purchases and restores through the transaction service,
/// so a purchase delegate or the Test Store the app set is the one used, as
/// it is for the SDK's other Experiences.
struct NuxieStoreService: PrimerStoreService {
    let products: ProductService
    let transactions: TransactionService
    let webFunnel: WebFunnelService?
    let webCheckoutRouting: NuxieConfiguration.WebCheckoutRouting
    private let resolver = StoreProductResolver()

    init(
        products: ProductService,
        transactions: TransactionService,
        webFunnel: WebFunnelService? = nil,
        webCheckoutRouting: NuxieConfiguration.WebCheckoutRouting = .experienceControlled
    ) {
        self.products = products
        self.transactions = transactions
        self.webFunnel = webFunnel
        self.webCheckoutRouting = webCheckoutRouting
    }

    var prefersWebBreakout: Bool {
        webCheckoutRouting == .preferWebBreakout && webFunnel != nil
    }

    /// The product `id`, with its StoreKit introductory offer and the
    /// eligibility decision checkout takes ([`StoreProductResolver`]).
    func product(id: String) async throws -> PrimerStoreProduct? {
        let fetched: (any AppStoreProduct)?
        let resolved: StoreProduct?
        do {
            fetched = try await products.fetchProducts(for: [id]).first(where: { $0.id == id })
            if let fetched {
                resolved = try await resolver.resolve(
                    experienceVersionId: "", authorization: nil, productId: id, placementId: nil,
                    productType: fetched.productType, appStoreProduct: fetched, options: .default)
            } else {
                resolved = nil
            }
        } catch {
            throw PrimerStoreFailure(storeError: error)
        }
        guard let found = fetched, let resolved else { return nil }
        let renews = found.productType == .autoRenewable
        let offer = found.introductoryTerms(for: .default).map { terms in
            PrimerStoreOffer(
                kind: Self.offerKind(terms.paymentMode),
                price: terms.price,
                period: terms.period == .lifetime ? nil : terms.period.rawValue,
                units: Double(terms.periodCount),
                periods: Double(terms.cycles),
                eligible: resolved.introductoryTerms != nil)
        }
        return PrimerStoreProduct(
            id: found.id,
            title: found.displayName,
            price: found.displayPrice,
            period: renews ? (found.subscriptionPeriod.map { $0.unit.rawValue } ?? "") : "",
            perMonth: renews ? Self.perMonth(found) : nil,
            owned: await Self.owned(found.id),
            offer: offer)
    }

    /// Whether the person currently holds a verified transaction for `id`.
    func has(id: String) async throws -> Bool {
        await Self.owned(id)
    }

    /// Checkout for the product `id`, offered by `publication`'s version: a
    /// purchase of it is attributed to that version, with no placement and
    /// no catalog product (the server takes the product from the purchase
    /// the store signed). Checkout refuses it, `failed`, when `person` is no
    /// longer here as it begins.
    func purchase(id: String, for person: UInt64, from publication: PrimerPublication) async -> PrimerPurchaseStatus {
        do {
            guard let found = try await products.fetchProducts(for: [id]).first(where: { $0.id == id }) else {
                LogWarning("Nux: purchase of \(id): the store has no such product")
                return .failed
            }
            var product = try await resolver.resolve(
                experienceVersionId: publication.experienceVersionId, authorization: nil, productId: id,
                placementId: nil, productType: found.productType, appStoreProduct: found, options: .default)
            product.purchaseContext = PurchaseCommercialContext(
                offer: .nux(PrimerPurchaseOffer(
                    experienceId: publication.experienceId,
                    experienceVersionId: publication.experienceVersionId,
                    appPlatformId: publication.appPlatformId,
                    environment: publication.environment)),
                storeProductId: found.id,
                displayPrice: product.price,
                price: NSDecimalNumber(decimal: found.price).doubleValue)
            try await transactions.purchase(product, for: person)
            return .completed
        } catch is StoreCallForPersonGone {
            LogInfo("Nux: purchase of \(id) refused: the person it was asked for is no longer here")
            return .failed
        } catch StoreKitError.purchaseCancelled {
            return .cancelled
        } catch StoreKitError.purchasePending {
            return .pending
        } catch {
            LogWarning("Nux: purchase of \(id) failed: \(error)")
            return .failed
        }
    }

    /// App2Web Breakout checkout for `webProductId`, offered by `publication`'s version:
    /// prepares and opens `/b/<entry_token>` and suspends until matching `breakout_return`
    /// redemption or foreground reconciliation settles without dismissing the paywall.
    func purchaseViaWebBreakout(
        webProductId: String,
        for person: UInt64,
        from publication: PrimerPublication
    ) async -> PrimerPurchaseStatus {
        guard let webFunnel else {
            LogWarning("Nux: Web Breakout purchase of \(webProductId) unavailable: WebFunnelService is not configured")
            return .failed
        }
        let request = WebBreakoutRequest(
            experienceId: publication.experienceId,
            productId: webProductId,
            locale: Self.bcp47LocaleIdentifier(for: Locale.current)
        )
        switch await webFunnel.purchaseViaBreakout(request, expectedPersonGeneration: person) {
        case .completed:
            return .completed
        case .canceled:
            return .cancelled
        case .failed:
            return .failed
        }
    }

    private static func bcp47LocaleIdentifier(for locale: Locale) -> String {
        let base = locale.identifier
            .split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init) ?? locale.identifier
        return base.replacingOccurrences(of: "_", with: "-")
    }

    /// Completed only when the restore found a purchase: one that found
    /// none, like one that failed or one refused because `person` is no
    /// longer here as it begins, is `failed`.
    func restore(for person: UInt64) async -> PrimerPurchaseStatus {
        do {
            switch try await transactions.restore(for: person) {
            case .restored:
                return .completed
            case .noPurchases:
                LogInfo("Nux: restore found no purchases")
                return .failed
            case .failed(let error):
                LogWarning("Nux: restore failed: \(error)")
                return .failed
            }
        } catch StoreKitError.purchaseCancelled {
            return .cancelled
        } catch {
            LogWarning("Nux: restore failed: \(error)")
            return .failed
        }
    }

    /// StoreKit's introductory payment mode as `nux/store`'s offer kind.
    private static func offerKind(_ mode: StoreProduct.IntroductoryTerms.PaymentMode) -> PrimerStoreOffer.Kind {
        switch mode {
        case .freeTrial: return .freeTrial
        case .payAsYouGo: return .payAsYouGo
        case .payUpFront: return .payUpFront
        }
    }

    /// The price of one month of a product that renews monthly or yearly, in
    /// the store's currency; none for any other period.
    static func perMonth(_ product: any AppStoreProduct) -> String? {
        guard let period = product.subscriptionPeriod, period.value > 0 else { return nil }
        let months: Int
        switch period.unit {
        case .month: months = period.value
        case .year: months = 12 * period.value
        case .day, .week: return nil
        }
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.locale = product.priceLocale
        return formatter.string(from: (product.price / Decimal(months)) as NSDecimalNumber)
    }

    /// Whether the person's current entitlements hold a verified transaction
    /// for the product `id`.
    static func owned(_ id: String) async -> Bool {
        for await result in Transaction.currentEntitlements {
            if case .verified(let transaction) = result, transaction.productID == id { return true }
        }
        return false
    }
}

extension PrimerStoreFailure {
    /// A product request's error as Nux names it: no connection is
    /// `offline` and a request that ran out of time `timeout`, whether the
    /// SDK's product service, StoreKit or the URL system says so, the cause
    /// a wrapping error carries included; anything else is `other`.
    init(storeError error: Error) {
        switch error {
        case let failure as PrimerStoreFailure:
            self = failure
            return
        case StoreKitError.networkUnavailable:
            self = .offline
            return
        case StoreKitError.timeout:
            self = .timeout
            return
        case StoreKitError.unknown(underlying: let underlying?), StoreKitError.productsRequestFailed(let underlying?):
            let cause = PrimerStoreFailure(storeError: underlying)
            if case .other = cause { break }
            self = cause
            return
        case StoreKit.StoreKitError.networkError(let underlying):
            self = PrimerStoreFailure(storeError: underlying)
            return
        default:
            break
        }
        let described = error as NSError
        switch (described.domain, described.code) {
        case (NSURLErrorDomain, NSURLErrorNotConnectedToInternet), (NSURLErrorDomain, NSURLErrorNetworkConnectionLost),
             (NSURLErrorDomain, NSURLErrorDataNotAllowed):
            self = .offline
        case (NSURLErrorDomain, NSURLErrorTimedOut):
            self = .timeout
        default:
            self = .other("\(error)")
        }
    }
}
