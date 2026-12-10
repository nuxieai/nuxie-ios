import Foundation

/// Canonical names for `$`-prefixed system events emitted by the SDK.
///
/// The canonical machine catalog is `fixtures/events/catalog.json`.
enum SystemEventNames {
    // App lifecycle
    static let appInstalled = "$app_installed"
    static let appUpdated = "$app_updated"
    static let appOpened = "$app_opened"
    static let appBackgrounded = "$app_backgrounded"

    // Purchases / restores
    static let purchaseCompleted = "$purchase_completed"
    static let purchaseFailed = "$purchase_failed"
    static let purchaseCancelled = "$purchase_cancelled"
    static let purchasePending = "$purchase_pending"
    static let restoreCompleted = "$restore_completed"
    static let restoreFailed = "$restore_failed"
    static let restoreNoPurchases = "$restore_no_purchases"
}
