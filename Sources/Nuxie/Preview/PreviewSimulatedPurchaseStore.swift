import Foundation
#if canImport(UIKit) && os(iOS)
import UIKit
#endif

/// User selection in the simulated preview purchase confirmation sheet.
package enum SimulatedPurchaseChoice: Equatable, Sendable {
    case confirm
    case cancelled
    case failed
}

/// Abstracts `POST /v1/preview/simulate-purchase` submission on `SyncCoordinator`.
package protocol PreviewPurchaseSimulating: Sendable {
    func currentInstallId() async -> UUID?
    func submitSimulatedPreviewPurchase(
        productId: String,
        transactionId: String?,
        expectedInstallId: UUID?,
        expectedDistinctId: String?
    ) async throws -> PreviewSimulatePurchaseResponse
    func syncAfterSimulatedRestore() async throws
}

/// Simulated purchase and restore handler active ONLY inside a `PreviewSession` (`ps:*`).
///
/// Routes every checkout to `POST /v1/preview/simulate-purchase` and keeps real StoreKit 2
/// and host `NuxiePurchaseDelegate` completely untouched.
actor PreviewSimulatedPurchaseStore: NuxieTestStorePurchasing {
    private let simulator: any PreviewPurchaseSimulating
    private let confirmPurchase: @Sendable (StoreProduct) async -> SimulatedPurchaseChoice
    private var purchasedProductsByDistinctId: [String: [String: StoreProduct]] = [:]

    init(
        simulator: any PreviewPurchaseSimulating,
        confirmPurchase: (@Sendable (StoreProduct) async -> SimulatedPurchaseChoice)? = nil
    ) {
        self.simulator = simulator
        self.confirmPurchase = confirmPurchase ?? { product in
            await Self.presentConfirmationSheet(for: product)
        }
    }

    func purchase(
        product: StoreProduct,
        distinctId: String
    ) async -> NuxieTestStorePurchaseResponse {
        let initiatingInstallId = await simulator.currentInstallId()
        let choice = await confirmPurchase(product)
        return await complete(
            choice,
            product: product,
            distinctId: distinctId,
            initiatingInstallId: initiatingInstallId
        )
    }

    func complete(
        _ choice: SimulatedPurchaseChoice,
        product: StoreProduct,
        distinctId: String,
        initiatingInstallId: UUID? = nil
    ) async -> NuxieTestStorePurchaseResponse {
        switch choice {
        case .cancelled:
            return NuxieTestStorePurchaseResponse(result: .cancelled)
        case .failed:
            return NuxieTestStorePurchaseResponse(
                result: .failed(StoreKitError.purchaseFailed(nil))
            )
        case .confirm:
            let storeProductId = product.storeProductId.isEmpty ? product.productId : product.storeProductId
            guard !storeProductId.isEmpty else {
                return NuxieTestStorePurchaseResponse(
                    result: .failed(StoreKitError.apiMisuse(reason: "Simulated purchase requires a product ID"))
                )
            }
            let transactionId = "sim_\(UUID.v7().uuidString.replacingOccurrences(of: "-", with: "").lowercased())"
            do {
                let response = try await simulator.submitSimulatedPreviewPurchase(
                    productId: storeProductId,
                    transactionId: transactionId,
                    expectedInstallId: initiatingInstallId,
                    expectedDistinctId: distinctId
                )
                var products = purchasedProductsByDistinctId[distinctId, default: [:]]
                products[storeProductId] = product
                purchasedProductsByDistinctId[distinctId] = products
                return NuxieTestStorePurchaseResponse(
                    result: .purchased(nil),
                    transactionId: response.transactionId
                )
            } catch {
                LogWarning("PreviewSimulatedPurchaseStore: simulated purchase failed: \(error)")
                return NuxieTestStorePurchaseResponse(
                    result: .failed(StoreKitError.purchaseFailed(error))
                )
            }
        }
    }

    func hasSimulatedPurchase(productId: String, distinctId: String) -> Bool {
        purchasedProductsByDistinctId[distinctId]?[productId] != nil
    }

    func restorePurchases(distinctId: String) async -> NuxieTestStoreRestoreResponse {
        do {
            try await simulator.syncAfterSimulatedRestore()
            let products = Array(purchasedProductsByDistinctId[distinctId, default: [:]].values)
            if products.isEmpty {
                return NuxieTestStoreRestoreResponse(result: .noPurchases)
            }
            return NuxieTestStoreRestoreResponse(result: .restored, products: products)
        } catch {
            return NuxieTestStoreRestoreResponse(result: .failed(error))
        }
    }

    #if canImport(UIKit) && os(iOS)
    @MainActor
    private static func presentConfirmationSheet(for product: StoreProduct) async -> SimulatedPurchaseChoice {
        await withCheckedContinuation { continuation in
            guard #available(iOS 15.0, *),
                  let root = UIApplication.shared.activeWindow?.rootViewController else {
                continuation.resume(returning: .confirm)
                return
            }
            let presenter = topViewController(from: root)
            let displayName = product.name.isEmpty ? product.productId : product.name
            let priceLine = product.price.isEmpty ? "" : "\n\(product.price)"
            let alert = UIAlertController(
                title: "Simulated Preview Purchase",
                message: "SIMULATED PURCHASE — no App Store charge, no StoreKit transaction.\n\n\(displayName)\(priceLine)",
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "Simulate Purchase", style: .default) { _ in
                continuation.resume(returning: .confirm)
            })
            alert.addAction(UIAlertAction(title: "Simulate Failure", style: .destructive) { _ in
                continuation.resume(returning: .failed)
            })
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
                continuation.resume(returning: .cancelled)
            })
            presenter.present(alert, animated: true)
        }
    }

    @MainActor
    private static func topViewController(from root: UIViewController) -> UIViewController {
        if let presented = root.presentedViewController {
            return topViewController(from: presented)
        }
        if let navigation = root as? UINavigationController,
           let visible = navigation.visibleViewController {
            return topViewController(from: visible)
        }
        if let tab = root as? UITabBarController,
           let selected = tab.selectedViewController {
            return topViewController(from: selected)
        }
        return root
    }
    #else
    private static func presentConfirmationSheet(for _: StoreProduct) async -> SimulatedPurchaseChoice {
        .confirm
    }
    #endif
}
