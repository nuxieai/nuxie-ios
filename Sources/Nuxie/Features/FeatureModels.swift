import Foundation

// MARK: - Feature Access

/// Access snapshot for a single Nuxie feature evaluated against the user's current `facts`.
public struct FeatureAccess: Equatable, Sendable {
    /// Feature key configured in Nuxie.
    public let featureId: String

    /// Whether the user currently has access (active and, for metered features, unlimited or balance >= required).
    public let allowed: Bool

    /// Whether this feature carries a metered balance / unlimited allowance.
    public let isMetered: Bool

    /// Whether an unlimited metered source currently grants this feature.
    public let unlimited: Bool

    /// Current exact integer balance for metered features; `nil` for boolean features or when not granted.
    public let balance: Int?

    /// When access ends (subscription expiry, billing grace end, or grant end); `nil` for lifetime access.
    public let ends: Date?

    /// Next timestamp when time alone changes a metered feature's balance (rollover or credit lot expiry).
    public let staleAt: Date?

    /// Convenience alias for `allowed`.
    public var hasAccess: Bool { allowed }

    /// Convenience: `true` if unlimited or `balance > 0`.
    public var hasBalance: Bool {
        unlimited || (balance ?? 0) > 0
    }

    public init(
        featureId: String,
        allowed: Bool,
        isMetered: Bool = false,
        unlimited: Bool = false,
        balance: Int? = nil,
        ends: Date? = nil,
        staleAt: Date? = nil
    ) {
        self.featureId = featureId
        self.allowed = allowed
        self.isMetered = isMetered
        self.unlimited = unlimited
        self.balance = balance
        self.ends = ends
        self.staleAt = staleAt
    }

    /// Returns `true` if this access satisfies `requiredBalance` units.
    public func canAfford(_ requiredBalance: Int = 1) -> Bool {
        guard allowed else { return false }
        if !isMetered || unlimited { return true }
        return (balance ?? 0) >= max(1, requiredBalance)
    }

    /// Returns a denied placeholder for a feature not present in the user's `facts`.
    public static func denied(_ featureId: String) -> FeatureAccess {
        FeatureAccess(featureId: featureId, allowed: false)
    }

    /// Evaluates a wire `SyncFactAccess` entry against a server-clock-adjusted `now`.
    package static func evaluate(
        featureId: String,
        entry: SyncFactAccess?,
        requiredBalance: Int = 1,
        at now: Date
    ) -> FeatureAccess {
        guard let entry else {
            return .denied(featureId)
        }
        let isActive: Bool
        if let ends = entry.ends {
            isActive = ends > now
        } else {
            isActive = true
        }
        let isMetered = entry.isMetered
        let unlimited = isActive && (entry.unlimited ?? false)
        let balance: Int?
        if isMetered {
            if isActive {
                balance = entry.balance.map { Int(clamping: $0) }
            } else {
                balance = 0
            }
        } else {
            balance = nil
        }

        let allowed: Bool
        if !isActive {
            allowed = false
        } else if !isMetered || unlimited {
            allowed = true
        } else {
            allowed = (balance ?? 0) >= max(1, requiredBalance)
        }

        return FeatureAccess(
            featureId: featureId,
            allowed: allowed,
            isMetered: isMetered,
            unlimited: unlimited,
            balance: balance,
            ends: entry.ends,
            staleAt: entry.stale
        )
    }
}

// MARK: - Spend Result

/// Authoritative server outcome for `NuxieSDK.shared.spendFeature(_:amount:operation:)`.
public struct SpendResult: Equatable, Sendable {
    /// Metered feature key that was spent.
    public let featureId: String

    /// Idempotent operation ID sent to `POST /v1/spend`.
    public let operation: String

    /// Requested whole-number spend amount.
    public let amount: Int

    /// `true` if the server deducted the units (or an unlimited source covered the spend).
    public let spent: Bool

    /// Server refusal reason when `spent == false` (for example, `"not_enough"`).
    public let reason: String?

    /// Authoritative remaining balance after the spend.
    public let balance: Int

    /// Whether an unlimited metered source currently grants this feature.
    public let unlimited: Bool

    public init(
        featureId: String,
        operation: String,
        amount: Int,
        spent: Bool,
        reason: String? = nil,
        balance: Int,
        unlimited: Bool
    ) {
        self.featureId = featureId
        self.operation = operation
        self.amount = amount
        self.spent = spent
        self.reason = reason
        self.balance = balance
        self.unlimited = unlimited
    }

    package init(response: SyncSpendResponse) {
        self.featureId = response.feature
        self.operation = response.operation
        self.amount = Int(clamping: response.amount)
        self.spent = response.spent
        self.reason = response.reason
        self.balance = Int(clamping: response.balance)
        self.unlimited = response.unlimited
    }
}
