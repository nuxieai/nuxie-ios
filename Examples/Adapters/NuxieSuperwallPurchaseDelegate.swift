import Foundation
import Nuxie
import StoreKit
#if canImport(SuperwallKit)
@preconcurrency import SuperwallKit
#endif

enum NuxieSuperwallBridgeError: LocalizedError {
    case unknownRestoreFailure
    case storeKitProductUnavailable(identifier: String)
    case unsupportedPlatform

    var errorDescription: String? {
        switch self {
        case .unknownRestoreFailure:
            return "Restore failed without an underlying error from Superwall."
        case .storeKitProductUnavailable(let identifier):
            return "StoreKit product unavailable for identifier \(identifier)."
        case .unsupportedPlatform:
            return "Superwall checkout is available only when SuperwallKit can be imported."
        }
    }
}

#if canImport(SuperwallKit)
/// Nuxie's concrete Superwall checkout adapter. Superwall owns the exact
/// StoreKit purchase; Nuxie records only the checkout outcome, with no Feature grant.
final class NuxieSuperwallPurchaseDelegate:
    NuxiePurchaseDelegate, @unchecked Sendable
{
    private let superwall: Superwall

    init(superwall: Superwall = .shared) {
        self.superwall = superwall
    }

    /// Configures `configuration` for Superwall coexistence:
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

    func purchase(product: Nuxie.StoreProduct) async -> Nuxie.PurchaseResult {
        guard let rawProduct = product.rawProduct else {
            return .failed(NuxieSuperwallBridgeError.storeKitProductUnavailable(
                identifier: product.storeProductId
            ))
        }
        do {
            switch try await rawProduct.purchase(options: product.storeKitPurchaseOptions) {
            case .success(let verification):
                switch verification {
                case .verified:
                    // Superwall observes, syncs, and finishes this transaction.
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
                return .failed(NuxieSuperwallBridgeError.storeKitProductUnavailable(
                    identifier: product.storeProductId
                ))
            }
        } catch StoreKit.StoreKitError.userCancelled {
            return .cancelled
        } catch {
            return .failed(error)
        }
    }

    func restorePurchases() async -> Nuxie.RestoreResult {
        switch await superwall.restorePurchases() {
        case .restored:
            let active = await MainActor.run {
                if case let .active(entitlements) = superwall.subscriptionStatus {
                    return !entitlements.isEmpty
                }
                return false
            }
            return active ? .restored : .noPurchases
        case .failed(let error):
            return .failed(error ?? NuxieSuperwallBridgeError.unknownRestoreFailure)
        }
    }
}
#else
final class NuxieSuperwallPurchaseDelegate:
    NuxiePurchaseDelegate, @unchecked Sendable
{

    init() {}

    func configure(
        _ configuration: NuxieConfiguration,
        passiveStoreSync: Bool = true
    ) {
        configuration.purchaseHandlingMode = .observer
        configuration.passiveStoreSync = passiveStoreSync
        configuration.purchaseDelegate = self
    }

    func purchase(product: Nuxie.StoreProduct) async -> Nuxie.PurchaseResult {
        .failed(NuxieSuperwallBridgeError.unsupportedPlatform)
    }

    func restorePurchases() async -> Nuxie.RestoreResult {
        .failed(NuxieSuperwallBridgeError.unsupportedPlatform)
    }
}
#endif
