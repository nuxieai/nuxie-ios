import Foundation
import StoreKit

/// The SDK's own store as a Nux Experience reaches it: products through the
/// product service, purchases and restores through the transaction service,
/// so a purchase delegate or the Test Store the app set is the one used, as
/// it is for the SDK's other Experiences.
struct NuxieStoreService: NuxStoreService {
    let products: ProductService
    let transactions: TransactionService
    private let resolver = StoreProductResolver()

    init(products: ProductService, transactions: TransactionService) {
        self.products = products
        self.transactions = transactions
    }

    /// The product `id`, with the trial checkout would offer: its terms
    /// come from the same eligibility decision a purchase takes
    /// ([`StoreProductResolver`]).
    func product(id: String) async throws -> NuxStoreProduct? {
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
            throw NuxStoreFailure(storeError: error)
        }
        guard let found = fetched, let resolved else { return nil }
        let renews = found.productType == .autoRenewable
        let trialDays = resolved.introductoryTerms.flatMap { terms -> Double? in
            guard terms.paymentMode == .freeTrial else { return nil }
            return Self.days(in: terms.period, count: terms.periodCount * max(terms.cycles, 1))
        }
        return NuxStoreProduct(
            id: found.id,
            title: found.displayName,
            price: found.displayPrice,
            period: renews ? (found.subscriptionPeriod.map { $0.unit.rawValue } ?? "") : "",
            trialDays: trialDays,
            perMonth: renews ? Self.perMonth(found) : nil,
            owned: await Self.owned(found.id))
    }

    /// Checkout for the product `id`, offered by `publication`'s version: a
    /// purchase of it is attributed to that version, with no placement and
    /// no catalog product (the server takes the product from the purchase
    /// the store signed). Checkout refuses it, `failed`, when `person` is no
    /// longer here as it begins.
    func purchase(id: String, for person: UInt64, from publication: NuxPublication) async -> NuxPurchaseStatus {
        do {
            guard let found = try await products.fetchProducts(for: [id]).first(where: { $0.id == id }) else {
                LogWarning("Nux: purchase of \(id): the store has no such product")
                return .failed
            }
            var product = try await resolver.resolve(
                experienceVersionId: publication.experienceVersionId, authorization: nil, productId: id,
                placementId: nil, productType: found.productType, appStoreProduct: found, options: .default)
            product.purchaseContext = PurchaseCommercialContext(
                offer: .nux(NuxPurchaseOffer(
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

    /// Completed only when the restore found a purchase: one that found
    /// none, like one that failed or one refused because `person` is no
    /// longer here as it begins, is `failed`.
    func restore(for person: UInt64) async -> NuxPurchaseStatus {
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

    /// How many days `count` of `period` are from now, on the person's calendar.
    static func days(in period: ProductPeriod, count: Int, from now: Date = Date(),
                     calendar: Calendar = .current) -> Double? {
        let component: Calendar.Component
        switch period {
        case .day: component = .day
        case .week: component = .weekOfYear
        case .month: component = .month
        case .year: component = .year
        case .lifetime: return nil
        }
        guard let end = calendar.date(byAdding: component, value: count, to: now),
              let days = calendar.dateComponents([.day], from: now, to: end).day else { return nil }
        return Double(days)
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

extension NuxStoreFailure {
    /// A product request's error as Nux names it: no connection is
    /// `offline` and a request that ran out of time `timeout`, whether the
    /// SDK's product service, StoreKit or the URL system says so, the cause
    /// a wrapping error carries included; anything else is `other`.
    init(storeError error: Error) {
        switch error {
        case let failure as NuxStoreFailure:
            self = failure
            return
        case StoreKitError.networkUnavailable:
            self = .offline
            return
        case StoreKitError.timeout:
            self = .timeout
            return
        case StoreKitError.unknown(underlying: let underlying?), StoreKitError.productsRequestFailed(let underlying?):
            let cause = NuxStoreFailure(storeError: underlying)
            if case .other = cause { break }
            self = cause
            return
        case StoreKit.StoreKitError.networkError(let underlying):
            self = NuxStoreFailure(storeError: underlying)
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
