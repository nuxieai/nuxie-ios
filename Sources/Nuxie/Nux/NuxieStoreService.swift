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

    /// What a purchase begun from a Nux Experience names as its placement.
    static let placement = "nux"

    init(products: ProductService, transactions: TransactionService) {
        self.products = products
        self.transactions = transactions
    }

    func product(id: String) async throws -> NuxStoreProduct? {
        guard let found = try await products.fetchProducts(for: [id]).first(where: { $0.id == id }) else {
            return nil
        }
        let renews = found.productType == .autoRenewable
        let terms = await found.isEligibleForIntroOffer() ? found.introductoryTerms(for: .default) : nil
        let trialDays = terms.flatMap { terms -> Double? in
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

    func purchase(id: String) async -> NuxPurchaseStatus {
        do {
            guard let found = try await products.fetchProducts(for: [id]).first(where: { $0.id == id }) else {
                LogWarning("Nux: purchase of \(id): the store has no such product")
                return .failed
            }
            let product = try await resolver.resolve(
                experienceVersionId: "", authorization: nil, productId: id, placementId: Self.placement,
                productType: found.productType, appStoreProduct: found, options: .default)
            try await transactions.purchase(product)
            return .completed
        } catch StoreKitError.purchaseCancelled {
            return .cancelled
        } catch StoreKitError.purchasePending {
            return .pending
        } catch {
            LogWarning("Nux: purchase of \(id) failed: \(error)")
            return .failed
        }
    }

    func restore() async -> NuxPurchaseStatus {
        do {
            try await transactions.restore()
            return .completed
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
