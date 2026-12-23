import Foundation

/// Grants a Test Store purchase on `apps/nuxie-device` (`POST /v1/purchase`, `type: "test_store"`).
protocol TestStoreGranting: Sendable {
    func currentInstallId() async -> UUID?
    func grantTestStorePurchase(
        productId: String,
        transactionId: String,
        expectedInstallId: UUID?,
        expectedDistinctId: String?
    ) async throws -> SyncPurchaseResponse
}

extension SyncCoordinator: TestStoreGranting {
    package func currentInstallId() async -> UUID? {
        await installState().installId
    }

    func grantTestStorePurchase(
        productId: String,
        transactionId: String,
        expectedInstallId: UUID?,
        expectedDistinctId: String?
    ) async throws -> SyncPurchaseResponse {
        try await submitTestStorePurchase(
            productId: productId,
            transactionId: transactionId,
            expectedInstallId: expectedInstallId,
            expectedDistinctId: expectedDistinctId
        )
    }
}

/// The small internal result returned by the isolated Test Store adapter.
/// Test Store purchases intentionally carry no StoreKit transaction evidence;
/// the server grants real `facts` directly into `SyncStore` on `POST /v1/purchase`.
struct NuxieTestStorePurchaseResponse: Sendable {
    let result: NativePurchaseResult
    let transactionId: String?

    init(
        result: NativePurchaseResult,
        transactionId: String? = nil
    ) {
        self.result = result
        self.transactionId = transactionId
    }
}

struct NuxieTestStoreRestoreResponse: Sendable {
    let result: TestStoreRestoreResult
    let products: [StoreProduct]

    init(result: TestStoreRestoreResult, products: [StoreProduct] = []) {
        self.result = result
        self.products = products
    }
}

enum TestStoreRestoreResult: Sendable {
    case restored
    case failed(Error)
    case noPurchases
}

protocol NuxieTestStorePurchasing: Sendable {
    func purchase(
        product: StoreProduct,
        distinctId: String
    ) async -> NuxieTestStorePurchaseResponse
    func restorePurchases(distinctId: String) async -> NuxieTestStoreRestoreResponse
}

/// A deliberately unmistakable checkout surface for qualifying Experiences
/// and Journey branches in a debug build before App Store purchases are
/// configured. It never creates a StoreKit transaction or calls a host
/// purchase delegate. A purchase asks the server to grant the Product's
/// Features, as RevenueCat's Test Store does; without that grant it fails.
actor NuxieTestStore: NuxieTestStorePurchasing {
    private let granting: any TestStoreGranting
    private var purchasedProductsByDistinctId: [String: [String: StoreProduct]] = [:]
    /// Grants whose outcome is unknown (the server may have committed them)
    /// keep their transaction IDs, oldest first, so the customer's next
    /// Purchased of the same Product replays one instead of granting again. A
    /// purchase takes its ID while it runs, so one that overlaps it is a
    /// purchase of its own.
    private var unsettledTransactionIds: [String: [String]] = [:]

    init(granting: any TestStoreGranting) {
        self.granting = granting
    }

    func purchase(
        product: StoreProduct,
        distinctId: String
    ) async -> NuxieTestStorePurchaseResponse {
        let initiatingInstallId = await granting.currentInstallId()
        let choice = await Self.presentPurchaseSheet(for: product)
        return await complete(
            choice,
            product: product,
            distinctId: distinctId,
            initiatingInstallId: initiatingInstallId
        )
    }

    /// The outcome of the tester's choice. Purchased asks the server to grant
    /// the Product's Features via `POST /v1/purchase` (`type: "test_store"`),
    /// matching by App Store `product_id` so Nux Experiences and standalone
    /// checkouts work identically.
    func complete(
        _ choice: TestStorePurchaseChoice,
        product: StoreProduct,
        distinctId: String,
        initiatingInstallId: UUID? = nil
    ) async -> NuxieTestStorePurchaseResponse {
        guard case .purchased = choice else {
            return purchaseResponse(for: choice, product: product, distinctId: distinctId)
        }
        let storeProductId = product.storeProductId.isEmpty ? product.productId : product.storeProductId
        let attempt = "\(distinctId)\u{0}\(storeProductId)"
        let transactionId = takeUnsettledTransactionId(for: attempt)
            ?? "nuxie-test-\(UUID().uuidString)"
        do {
            guard !storeProductId.isEmpty else {
                throw StoreKitError.apiMisuse(
                    reason: "Test Store purchases need a StoreKit product ID"
                )
            }
            do {
                _ = try await granting.grantTestStorePurchase(
                    productId: storeProductId,
                    transactionId: transactionId,
                    expectedInstallId: initiatingInstallId,
                    expectedDistinctId: distinctId
                )
            } catch {
                if !Self.refusesGrant(error) {
                    unsettledTransactionIds[attempt, default: []].append(transactionId)
                }
                throw error
            }
            return purchaseResponse(
                for: .purchased,
                product: product,
                distinctId: distinctId,
                transactionId: transactionId
            )
        } catch {
            LogWarning("NuxieTestStore: grant failed: \(error)")
            return NuxieTestStorePurchaseResponse(
                result: .failed(StoreKitError.purchaseFailed(error))
            )
        }
    }

    private func takeUnsettledTransactionId(for attempt: String) -> String? {
        guard var unsettled = unsettledTransactionIds[attempt], !unsettled.isEmpty else {
            return nil
        }
        let transactionId = unsettled.removeFirst()
        unsettledTransactionIds[attempt] = unsettled.isEmpty ? nil : unsettled
        return transactionId
    }

    /// The server answered and granted nothing; any other failure may have
    /// committed the grant.
    private static func refusesGrant(_ error: Error) -> Bool {
        if let coordError = error as? SyncCoordinatorError {
            switch coordError {
            case .tombstoned, .installResetInFlight, .identityChangedInFlight:
                return true
            }
        }
        if let storeError = error as? SyncStoreError {
            switch storeError {
            case .tombstoned, .installMismatch, .identityMismatch:
                return true
            default:
                break
            }
        }
        guard let apiError = error as? NuxieSyncApiError else {
            return false
        }
        switch apiError {
        case .badRequest, .unauthorized, .notFound, .conflict, .gone, .payloadTooLarge:
            return true
        case .httpError(let statusCode, _, _):
            return (400..<500).contains(statusCode) && statusCode != 408 && statusCode != 429
        default:
            return false
        }
    }

    func purchaseResponse(
        for choice: TestStorePurchaseChoice,
        product: StoreProduct,
        distinctId: String,
        transactionId: String? = nil
    ) -> NuxieTestStorePurchaseResponse {
        switch choice {
        case .purchased:
            var products = purchasedProductsByDistinctId[distinctId, default: [:]]
            products[product.productId] = product
            purchasedProductsByDistinctId[distinctId] = products
            return NuxieTestStorePurchaseResponse(
                result: .purchased(nil),
                transactionId: transactionId ?? "nuxie-test-\(UUID().uuidString)"
            )
        case .pending:
            return NuxieTestStorePurchaseResponse(result: .pending)
        case .cancelled:
            return NuxieTestStorePurchaseResponse(result: .cancelled)
        case .failed:
            return NuxieTestStorePurchaseResponse(
                result: .failed(StoreKitError.purchaseFailed(nil))
            )
        }
    }

    func restorePurchases(distinctId: String) async -> NuxieTestStoreRestoreResponse {
        let choice = await Self.presentRestoreSheet()
        return restoreResponse(for: choice, distinctId: distinctId)
    }

    func restoreResponse(
        for choice: TestStoreRestoreChoice,
        distinctId: String
    ) -> NuxieTestStoreRestoreResponse {
        switch choice {
        case .restored:
            let purchasedProducts = purchasedProductsByDistinctId[distinctId, default: [:]]
            return NuxieTestStoreRestoreResponse(
                result: .restored,
                products: Array(purchasedProducts.values)
            )
        case .noPurchases:
            return NuxieTestStoreRestoreResponse(result: .noPurchases)
        case .failed:
            return NuxieTestStoreRestoreResponse(
                result: .failed(StoreKitError.restoreFailed(nil))
            )
        }
    }
}

enum TestStorePurchaseChoice: Sendable {
    case purchased
    case pending
    case cancelled
    case failed
}

enum TestStoreRestoreChoice: Sendable {
    case restored
    case noPurchases
    case failed
}

#if canImport(UIKit)
import UIKit

private extension NuxieTestStore {
    @MainActor
    static func presentPurchaseSheet(for product: StoreProduct) async -> TestStorePurchaseChoice {
        await withCheckedContinuation { continuation in
            presentAlert(
                title: "Nuxie Test Store",
                message: "TEST PURCHASE — no charge, no App Store transaction.\n\n\(product.name)\n\(product.price)",
                actions: [
                    ("Purchased", .purchased),
                    ("Pending", .pending),
                    ("Cancelled", .cancelled),
                    ("Failed", .failed),
                ],
                continuation: continuation
            )
        }
    }

    @MainActor
    static func presentRestoreSheet() async -> TestStoreRestoreChoice {
        await withCheckedContinuation { continuation in
            presentAlert(
                title: "Nuxie Test Store — Restore",
                message: "TEST RESTORE — no App Store account is contacted.",
                actions: [
                    ("Restored", .restored),
                    ("No Purchases", .noPurchases),
                    ("Failed", .failed),
                ],
                continuation: continuation
            )
        }
    }

    @MainActor
    static func presentAlert<Choice: Sendable>(
        title: String,
        message: String,
        actions: [(String, Choice)],
        continuation: CheckedContinuation<Choice, Never>
    ) {
        guard #available(iOS 15.0, *),
              let root = UIApplication.shared.activeWindow?.rootViewController else {
            continuation.resume(returning: actions.last!.1)
            return
        }
        let presenter = topViewController(from: root)
        let alert = UIAlertController(
            title: title,
            message: message,
            preferredStyle: .alert
        )
        for (title, choice) in actions {
            alert.addAction(UIAlertAction(title: title, style: .default) { _ in
                continuation.resume(returning: choice)
            })
        }
        presenter.present(alert, animated: true)
    }

    @MainActor
    static func topViewController(from root: UIViewController) -> UIViewController {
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
}
#else
private extension NuxieTestStore {
    static func presentPurchaseSheet(for _: StoreProduct) async -> TestStorePurchaseChoice {
        .failed
    }

    static func presentRestoreSheet() async -> TestStoreRestoreChoice {
        .failed
    }
}
#endif
