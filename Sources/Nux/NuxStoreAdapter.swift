import Foundation
import StoreKit
#if os(iOS) && !targetEnvironment(macCatalyst)
import UIKit
#endif

/// Introductory offer kind matching `nux/store`'s `Product.offer` enum.
public enum NuxStoreOfferKind: String, Equatable, Hashable, Sendable {
    case freeTrial = "free_trial"
    case payAsYouGo = "pay_as_you_go"
    case payUpFront = "pay_up_front"
}

/// Introductory offer metadata for a standalone `NuxStoreProduct`.
public struct NuxStoreOffer: Equatable, Hashable, Sendable {
    public let kind: NuxStoreOfferKind
    public let price: String?
    public let period: String?
    public let units: Double?
    public let periods: Double?
    public let eligible: Bool

    public init(
        kind: NuxStoreOfferKind,
        price: String? = nil,
        period: String? = nil,
        units: Double? = nil,
        periods: Double? = nil,
        eligible: Bool = true
    ) {
        self.kind = kind
        self.price = price
        self.period = period
        self.units = units
        self.periods = periods
        self.eligible = eligible
    }
}

/// Standalone store product model matching all twelve fields of `nux/store`'s `Product` shape.
public struct NuxStoreProduct: Equatable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let price: String
    public let period: String
    public let perMonth: String?
    public let owned: Bool
    public let offer: NuxStoreOffer?

    public init(
        id: String,
        title: String,
        price: String,
        period: String = "",
        perMonth: String? = nil,
        owned: Bool = false,
        offer: NuxStoreOffer? = nil
    ) {
        self.id = id
        self.title = title
        self.price = price
        self.period = period
        self.perMonth = perMonth
        self.owned = owned
        self.offer = offer
    }

    /// Encodes this product as the ordered twelve-field payload required by `library/nux/store.pr`.
    package var orderedPrimerFields: [NuxValue] {
        [
            .string(id),
            .string(title),
            .string(price),
            .string(period),
            perMonth.map(NuxValue.string) ?? .null,
            .bool(owned),
            offer.map { .string($0.kind.rawValue) } ?? .null,
            offer?.price.map(NuxValue.string) ?? .null,
            offer?.period.map(NuxValue.string) ?? .null,
            offer?.units.map(NuxValue.number) ?? .null,
            offer?.periods.map(NuxValue.number) ?? .null,
            offer.map { .bool($0.eligible) } ?? .null,
        ]
    }
}

/// Outcome of a standalone `nux/store` `purchase` or `restore` call.
/// Raw values match `library/nux/store.pr`'s `Purchase.status` enum (`canceled` with one `l`).
public enum NuxStorePurchaseStatus: String, Equatable, Hashable, Sendable {
    case completed
    case canceled
    case failed
    case pending
}

/// Outcome of `nux/store`'s `requestReview` call (`ReviewOutcome.status`).
public enum NuxStoreReviewOutcome: String, Equatable, Hashable, Sendable {
    case completed
    case notShown = "not_shown"
}

/// Outcome of `nux/store`'s `manageSubscriptions` or `redeemOfferCode` call (`StoreSheetOutcome.status`).
public enum NuxStoreSheetOutcome: String, Equatable, Hashable, Sendable {
    case completed
    case canceled
    case unavailable
}

/// Store error classification mapped to Primer's structured `Failure.code`.
public enum NuxStoreError: Error, Equatable, Sendable {
    case offline
    case timeout
    case other(String)
}

/// Minimal delegate answering `nux/store` calls (`product`, `purchase`, `restore`,
/// `requestReview`, `manageSubscriptions`, `redeemOfferCode`) without requiring
/// any Nuxie Cloud connection.
public protocol NuxStoreDelegate: Sendable {
    func product(id: String) async throws -> NuxStoreProduct?
    func purchase(productId: String) async -> NuxStorePurchaseStatus
    func restore() async -> NuxStorePurchaseStatus
    func has(id: String) async throws -> Bool
    func requestReview() async -> NuxStoreReviewOutcome
    func manageSubscriptions(productId: String?) async -> NuxStoreSheetOutcome
    func redeemOfferCode() async -> NuxStoreSheetOutcome
}

public extension NuxStoreDelegate {
    func has(id: String) async throws -> Bool {
        try await product(id: id)?.owned ?? false
    }

    func requestReview() async -> NuxStoreReviewOutcome { .notShown }

    func manageSubscriptions(productId: String?) async -> NuxStoreSheetOutcome { .unavailable }

    func redeemOfferCode() async -> NuxStoreSheetOutcome { .unavailable }
}

/// Standalone StoreKit 2 adapter for `nux/store` with zero Nuxie Cloud dependency.
/// Fetches `Product` metadata directly from Apple StoreKit, inspects local verified
/// `Transaction.currentEntitlements`, and executes native `purchase()` / `AppStore.sync()`.
public struct NuxStoreKitAdapter: NuxStoreDelegate, Sendable {
    #if os(iOS) && !targetEnvironment(macCatalyst)
    private let windowSceneProvider: (@MainActor @Sendable () -> UIWindowScene?)?

    public init(windowSceneProvider: (@MainActor @Sendable () -> UIWindowScene?)? = nil) {
        self.windowSceneProvider = windowSceneProvider
    }

    package var hasCustomWindowSceneProvider: Bool {
        windowSceneProvider != nil
    }
    #else
    public init() {}
    #endif

    public func product(id: String) async throws -> NuxStoreProduct? {
        let products: [Product]
        do {
            products = try await Product.products(for: [id])
        } catch {
            throw Self.classifyError(error)
        }
        guard let product = products.first(where: { $0.id == id }) else {
            return nil
        }
        let owned = await Self.isOwned(productID: product.id)
        let isAutoRenewable = product.type == .autoRenewable
        let period = isAutoRenewable ? (product.subscription.map { Self.periodName($0.subscriptionPeriod.unit) } ?? "") : ""
        let perMonth = isAutoRenewable ? Self.perMonthPrice(for: product) : nil

        let offer: NuxStoreOffer?
        if let subscription = product.subscription, let intro = subscription.introductoryOffer {
            let eligible = await subscription.isEligibleForIntroOffer
            offer = NuxStoreOffer(
                kind: Self.offerKind(intro.paymentMode),
                price: intro.displayPrice,
                period: Self.periodName(intro.period.unit),
                units: Double(intro.period.value),
                periods: Double(intro.periodCount),
                eligible: eligible
            )
        } else {
            offer = nil
        }

        return NuxStoreProduct(
            id: product.id,
            title: product.displayName,
            price: product.displayPrice,
            period: period,
            perMonth: perMonth,
            owned: owned,
            offer: offer
        )
    }

    public func has(id: String) async throws -> Bool {
        await Self.isOwned(productID: id)
    }

    public func purchase(productId: String) async -> NuxStorePurchaseStatus {
        do {
            guard let product = try await Product.products(for: [productId]).first(where: { $0.id == productId }) else {
                return .failed
            }
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                switch verification {
                case .verified(let transaction):
                    await transaction.finish()
                    return .completed
                case .unverified:
                    return .failed
                }
            case .userCancelled:
                return .canceled
            case .pending:
                return .pending
            @unknown default:
                return .failed
            }
        } catch StoreKitError.userCancelled {
            return .canceled
        } catch {
            return .failed
        }
    }

    public func restore() async -> NuxStorePurchaseStatus {
        do {
            try await AppStore.sync()
            for await verification in Transaction.currentEntitlements {
                if case .verified = verification {
                    return .completed
                }
            }
            return .failed
        } catch StoreKitError.userCancelled {
            return .canceled
        } catch {
            return .failed
        }
    }

    public func requestReview() async -> NuxStoreReviewOutcome {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        return await MainActor.run {
            guard let scene = self.resolveWindowScene() else {
                return .notShown
            }
            if #available(iOS 16.0, *) {
                AppStore.requestReview(in: scene)
            } else {
                SKStoreReviewController.requestReview(in: scene)
            }
            return .completed
        }
        #else
        return .notShown
        #endif
    }

    public func manageSubscriptions(productId: String?) async -> NuxStoreSheetOutcome {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        return await self.presentManageSubscriptionsOnMainActor()
        #else
        return .unavailable
        #endif
    }

    public func redeemOfferCode() async -> NuxStoreSheetOutcome {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        return await self.presentRedeemOfferCodeOnMainActor()
        #else
        return .unavailable
        #endif
    }

    #if os(iOS) && !targetEnvironment(macCatalyst)
    @MainActor
    private func resolveWindowScene() -> UIWindowScene? {
        if let windowSceneProvider {
            guard let provided = windowSceneProvider(),
                  provided.activationState == .foregroundActive else {
                return nil
            }
            return provided
        }
        let foregroundScenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
        if let keyScene = foregroundScenes.first(where: { $0.windows.contains(where: \.isKeyWindow) }) {
            return keyScene
        }
        return foregroundScenes.first
    }

    @MainActor
    private func presentManageSubscriptionsOnMainActor() async -> NuxStoreSheetOutcome {
        guard let scene = resolveWindowScene() else {
            return .unavailable
        }
        do {
            try await AppStore.showManageSubscriptions(in: scene)
            return .completed
        } catch StoreKitError.userCancelled {
            return .canceled
        } catch {
            return .unavailable
        }
    }

    @MainActor
    private func presentRedeemOfferCodeOnMainActor() async -> NuxStoreSheetOutcome {
        guard #available(iOS 16.0, *), let scene = resolveWindowScene() else {
            return .unavailable
        }
        do {
            try await AppStore.presentOfferCodeRedeemSheet(in: scene)
            return .completed
        } catch StoreKitError.userCancelled {
            return .canceled
        } catch {
            return .unavailable
        }
    }
    #endif

    private static func isOwned(productID: String) async -> Bool {
        for await verification in Transaction.currentEntitlements {
            if case .verified(let transaction) = verification, transaction.productID == productID {
                return true
            }
        }
        return false
    }

    private static func offerKind(_ mode: Product.SubscriptionOffer.PaymentMode) -> NuxStoreOfferKind {
        switch mode {
        case .freeTrial: return .freeTrial
        case .payAsYouGo: return .payAsYouGo
        case .payUpFront: return .payUpFront
        default: return .payAsYouGo
        }
    }

    private static func periodName(_ unit: Product.SubscriptionPeriod.Unit) -> String {
        switch unit {
        case .day: return "day"
        case .week: return "week"
        case .month: return "month"
        case .year: return "year"
        @unknown default: return ""
        }
    }

    private static func perMonthPrice(for product: Product) -> String? {
        guard let period = product.subscription?.subscriptionPeriod, period.value > 0 else {
            return nil
        }
        let months: Int
        switch period.unit {
        case .month: months = period.value
        case .year: months = 12 * period.value
        case .day, .week: return nil
        @unknown default: return nil
        }
        let monthly = product.price / Decimal(months)
        return product.priceFormatStyle.format(monthly)
    }

    private static func classifyError(_ error: Error) -> NuxStoreError {
        if let storeError = error as? NuxStoreError {
            return storeError
        }
        if case StoreKitError.networkError(let underlying) = error {
            return classifyError(underlying)
        }
        let nsError = error as NSError
        switch (nsError.domain, nsError.code) {
        case (NSURLErrorDomain, NSURLErrorNotConnectedToInternet),
             (NSURLErrorDomain, NSURLErrorNetworkConnectionLost),
             (NSURLErrorDomain, NSURLErrorDataNotAllowed):
            return .offline
        case (NSURLErrorDomain, NSURLErrorTimedOut):
            return .timeout
        default:
            return .other(error.localizedDescription)
        }
    }
}
