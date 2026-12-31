import Foundation
import Nuxie
import StoreKit
#if canImport(Adapty)
@preconcurrency import Adapty
#endif

enum NuxieAdaptyBridgeError: LocalizedError {
    case storeKitProductUnavailable(identifier: String)
    case unsupportedPlatform

    var errorDescription: String? {
        switch self {
        case .storeKitProductUnavailable(let identifier):
            return "StoreKit product unavailable for identifier \(identifier)."
        case .unsupportedPlatform:
            return "Adapty checkout is available only when Adapty can be imported."
        }
    }
}

#if canImport(Adapty)
/// Nuxie's concrete Adapty checkout adapter.
///
/// Adapty observes, syncs, and finishes StoreKit 2 transactions. When configured via
/// `configure(_:passiveStoreSync:)`, Nuxie runs in `.observer` mode with `passiveStoreSync`
/// enabled by default so verified JWS receipts stay warm without ever calling `finish()`.
final class NuxieAdaptyPurchaseDelegate:
    NuxiePurchaseDelegate, @unchecked Sendable
{
    private let restoreActiveAccessCheck: @Sendable () async throws -> Bool

    init() {
        self.restoreActiveAccessCheck = {
            let profile = try await Adapty.restorePurchases()
            return profile.accessLevels.values.contains(where: \.isActive)
        }
    }

    init(restoreActiveAccessCheck: @escaping @Sendable () async throws -> Bool) {
        self.restoreActiveAccessCheck = restoreActiveAccessCheck
    }

    /// Configures `configuration` for Adapty coexistence:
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
            return .failed(NuxieAdaptyBridgeError.storeKitProductUnavailable(
                identifier: product.storeProductId
            ))
        }
        do {
            switch try await rawProduct.purchase(options: product.storeKitPurchaseOptions) {
            case .success(let verification):
                switch verification {
                case .verified:
                    // Adapty observes, syncs, and finishes this transaction.
                    // Nuxie records the checkout declaration immediately and, when
                    // `passiveStoreSync` is enabled (default), silently observes the
                    // verified StoreKit 2 JWS with `reason: "sync"` without ever
                    // finishing the transaction.
                    return .purchased
                case .unverified(_, let error):
                    return .failed(error)
                }
            case .userCancelled:
                return .cancelled
            case .pending:
                return .pending
            @unknown default:
                return .failed(NuxieAdaptyBridgeError.storeKitProductUnavailable(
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
        do {
            let hasActiveAccess = try await restoreActiveAccessCheck()
            return hasActiveAccess ? .restored : .noPurchases
        } catch {
            return .failed(error)
        }
    }
}
#else
final class NuxieAdaptyPurchaseDelegate:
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
        .failed(NuxieAdaptyBridgeError.unsupportedPlatform)
    }

    func restorePurchases() async -> Nuxie.RestoreResult {
        .failed(NuxieAdaptyBridgeError.unsupportedPlatform)
    }
}
#endif
