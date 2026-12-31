import Foundation
import Nuxie
import StoreKit
@preconcurrency import RevenueCat

enum NuxieRevenueCatBridgeError: LocalizedError {
    case productNotFound(identifier: String)

    var errorDescription: String? {
        switch self {
        case .productNotFound(let identifier):
            return "RevenueCat product not found for identifier \(identifier)."
        }
    }
}

/// Nuxie's concrete RevenueCat checkout adapter.
final class NuxieRevenueCatPurchaseDelegate:
    NuxiePurchaseDelegate, @unchecked Sendable
{
    private enum Constants { static let errorDomain = "RevenueCat.ErrorCode" }
    private let purchases: PurchasesType

    init() {
        purchases = Purchases.shared
    }

    init(purchases: PurchasesType) {
        self.purchases = purchases
    }

    /// Configures `configuration` for RevenueCat coexistence:
    /// `.observer` finishing ownership, `passiveStoreSync` (default `true`, opt-out available),
    /// and `self` as `purchaseDelegate`.
    func configure(
        _ configuration: NuxieConfiguration,
        passiveStoreSync: Bool = true
    ) {
        configuration.purchaseHandlingMode = .observer
        configuration.passiveStoreSync = passiveStoreSync
        configuration.purchaseDelegate = self
    }

    func purchase(product: Nuxie.StoreProduct) async -> PurchaseResult {
        // Open StoreKit with Nuxie's retained Product/options to purchase the
        // exact terms shown, including introductory eligibility and billing
        // plan options when available. Nuxie's account token is installed only
        // for native checkout, not for this delegate checkout.
        await purchaseExactStoreKitTerms(product)
    }

    func restorePurchases() async -> RestoreResult {
        do {
            let info = try await purchases.restorePurchases()
            return info.entitlements.active.isEmpty ? .noPurchases : .restored
        } catch {
            return .failed(extractErrorCode(from: error) ?? error)
        }
    }

    private func purchaseExactStoreKitTerms(
        _ product: Nuxie.StoreProduct
    ) async -> PurchaseResult {
        guard let rawProduct = product.rawProduct else {
            return .failed(NuxieRevenueCatBridgeError.productNotFound(
                identifier: product.storeProductId
            ))
        }
        do {
            switch try await rawProduct.purchase(options: product.storeKitPurchaseOptions) {
            case .success(let verification):
                switch verification {
                case .verified:
                    // RevenueCat observes, syncs, and finishes this transaction.
                    // Nuxie records the checkout declaration immediately and, when
                    // `passiveStoreSync` is enabled (default), silently observes the
                    // verified StoreKit 2 JWS with `reason: "sync"` without ever
                    // finishing the transaction.
                    return .purchased
                case .unverified(_, let error): return .failed(error)
                }
            case .userCancelled: return .cancelled
            case .pending: return .pending
            @unknown default:
                return .failed(NuxieRevenueCatBridgeError.productNotFound(
                    identifier: product.storeProductId
                ))
            }
        } catch StoreKit.StoreKitError.userCancelled {
            return .cancelled
        } catch {
            return .failed(error)
        }
    }

    private func extractErrorCode(from error: Error) -> ErrorCode? {
        if let errorCode = error as? ErrorCode { return errorCode }
        let nsError = error as NSError
        guard nsError.domain == Constants.errorDomain else { return nil }
        return ErrorCode(rawValue: nsError.code)
    }
}
