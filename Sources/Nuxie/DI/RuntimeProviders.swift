import Foundation

/// Sink for SDK-authored system events (lifecycle and purchase/restore outcomes).
protocol SystemEventSink: AnyObject, Sendable {
    func emit(_ name: String, properties: [String: Any]?, distinctId: String?)
}

extension SystemEventSink {
    func emit(_ name: String, properties: [String: Any]?) {
        emit(name, properties: properties, distinctId: nil)
    }
}

final class DiscardingSystemEventSink: SystemEventSink, Sendable {
    func emit(_ name: String, properties: [String: Any]?, distinctId: String?) {}
}

/// Routes SDK-authored system events directly into `SyncCoordinator.trackEvent(...)`.
final class SyncSystemEventSink: SystemEventSink, Sendable {
    private let coordinator: SyncCoordinator
    private let contextBuilder: NuxieContextBuilder

    init(coordinator: SyncCoordinator, contextBuilder: NuxieContextBuilder) {
        self.coordinator = coordinator
        self.contextBuilder = contextBuilder
    }

    func emit(_ name: String, properties: [String: Any]?, distinctId: String?) {
        let sanitized = EventSanitizer.sanitize(properties)
        let merged = contextBuilder.buildProperties(custom: sanitized)
        let codableProps = merged.mapValues(AnyCodable.init)
        let coordinator = self.coordinator
        Task {
            _ = try? await coordinator.trackEvent(
                id: UUID.v7().uuidString.lowercased(),
                name: name,
                at: Date(),
                properties: codableProps,
                expectedDistinctId: distinctId
            )
        }
    }
}

/// Server-authoritative checkout owner during opt-in remote migration cutover (`Decision D6`).
public enum NuxieBillingAuthority: String, Codable, Equatable, Sendable {
    case incumbent
    case nuxie
}

/// Server-authoritative provider migration cutover state returned by `POST /v1/sync`.
public struct NuxieMigrationState: Codable, Equatable, Sendable {
    public let phase: String
    public let experienceCanaryPercent: Int
    public let isInExperienceCanaryCohort: Bool
    /// Present only when the app opted into remote checkout authority switching (`Decision D6`).
    public let billingAuthority: NuxieBillingAuthority?

    public init(
        phase: String,
        experienceCanaryPercent: Int,
        isInExperienceCanaryCohort: Bool,
        billingAuthority: NuxieBillingAuthority? = nil
    ) {
        self.phase = phase
        self.experienceCanaryPercent = experienceCanaryPercent
        self.isInExperienceCanaryCohort = isInExperienceCanaryCohort
        self.billingAuthority = billingAuthority
    }

    private enum CodingKeys: String, CodingKey {
        case phase
        case experienceCanaryPercent = "experience_canary_percent"
        case isInExperienceCanaryCohort = "experience_canary_in_cohort"
        case billingAuthority = "billing_authority"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.phase = try container.decode(String.self, forKey: .phase)
        self.experienceCanaryPercent = try container.decode(Int.self, forKey: .experienceCanaryPercent)
        self.isInExperienceCanaryCohort = try container.decode(Bool.self, forKey: .isInExperienceCanaryCohort)
        if let rawAuthority = try container.decodeIfPresent(String.self, forKey: .billingAuthority) {
            self.billingAuthority = NuxieBillingAuthority(rawValue: rawAuthority)
        } else {
            self.billingAuthority = nil
        }
    }
}

/// Atomic checkout route resolved under `NuxSettings.lock`.
enum CheckoutAuthorityRoute {
    case delegate(NuxiePurchaseDelegate)
    case native
    case incumbentBlocked
}

/// Live purchase settings read by `TransactionService` and `TransactionObserver`.
protocol PurchaseSettingsProviding: AnyObject, Sendable {
    func purchaseDelegate() -> NuxiePurchaseDelegate?
    func purchaseHandlingMode() -> NuxieConfiguration.PurchaseHandlingMode
    func passiveStoreSync() -> Bool
    func isIncumbentAuthorityBlocked() -> Bool
    func checkoutAuthorityRoute() -> CheckoutAuthorityRoute
}

extension PurchaseSettingsProviding {
    func isIncumbentAuthorityBlocked() -> Bool { false }

    func checkoutAuthorityRoute() -> CheckoutAuthorityRoute {
        if let delegate = purchaseDelegate() {
            return .delegate(delegate)
        }
        return isIncumbentAuthorityBlocked() ? .incumbentBlocked : .native
    }
}

/// Thread-safe holder for mutable runtime settings updated after `setup(with:)`.
final class NuxSettings: PurchaseSettingsProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var _purchaseDelegate: NuxiePurchaseDelegate?
    private var _purchaseHandlingMode: NuxieConfiguration.PurchaseHandlingMode
    private var _passiveStoreSync: Bool
    private let _allowRemoteBillingAuthoritySwitch: Bool
    private var _migrationState: NuxieMigrationState?
    private var _migrationDistinctId: String?

    init(
        purchaseDelegate: NuxiePurchaseDelegate? = nil,
        purchaseHandlingMode: NuxieConfiguration.PurchaseHandlingMode = .full,
        passiveStoreSync: Bool = true,
        allowRemoteBillingAuthoritySwitch: Bool = false,
        initialMigrationState: NuxieMigrationState? = nil,
        initialMigrationDistinctId: String? = nil
    ) {
        self._purchaseDelegate = purchaseDelegate
        self._purchaseHandlingMode = purchaseHandlingMode
        self._passiveStoreSync = passiveStoreSync
        self._allowRemoteBillingAuthoritySwitch = allowRemoteBillingAuthoritySwitch
        self._migrationState = initialMigrationState
        self._migrationDistinctId = initialMigrationDistinctId
    }

    private func effectiveDelegateLocked() -> NuxiePurchaseDelegate? {
        if _allowRemoteBillingAuthoritySwitch && _migrationState?.billingAuthority == .nuxie {
            return nil
        }
        return _purchaseDelegate
    }

    private func effectiveHandlingModeLocked() -> NuxieConfiguration.PurchaseHandlingMode {
        guard _allowRemoteBillingAuthoritySwitch,
              let authority = _migrationState?.billingAuthority else {
            return _purchaseHandlingMode
        }
        switch authority {
        case .nuxie:
            return .full
        case .incumbent:
            return .observer
        }
    }

    private func isIncumbentAuthorityBlockedLocked() -> Bool {
        _allowRemoteBillingAuthoritySwitch
            && _migrationState?.billingAuthority == .incumbent
            && _purchaseDelegate == nil
    }

    func purchaseDelegate() -> NuxiePurchaseDelegate? {
        lock.withLock { effectiveDelegateLocked() }
    }

    func setPurchaseDelegate(_ delegate: NuxiePurchaseDelegate?) {
        lock.withLock { _purchaseDelegate = delegate }
    }

    func purchaseHandlingMode() -> NuxieConfiguration.PurchaseHandlingMode {
        lock.withLock { effectiveHandlingModeLocked() }
    }

    func setPurchaseHandlingMode(_ mode: NuxieConfiguration.PurchaseHandlingMode) {
        lock.withLock { _purchaseHandlingMode = mode }
    }

    func passiveStoreSync() -> Bool {
        lock.withLock { _passiveStoreSync }
    }

    func setPassiveStoreSync(_ enabled: Bool) {
        lock.withLock { _passiveStoreSync = enabled }
    }

    func isIncumbentAuthorityBlocked() -> Bool {
        lock.withLock { isIncumbentAuthorityBlockedLocked() }
    }

    func checkoutAuthorityRoute() -> CheckoutAuthorityRoute {
        lock.withLock {
            if let delegate = effectiveDelegateLocked() {
                return .delegate(delegate)
            }
            if isIncumbentAuthorityBlockedLocked() {
                return .incumbentBlocked
            }
            return .native
        }
    }

    func migrationState(forDistinctId activeDistinctId: String) -> NuxieMigrationState? {
        lock.withLock {
            guard let state = _migrationState,
                  let owner = _migrationDistinctId,
                  IdentityService.utf8Equal(owner, activeDistinctId) else {
                return nil
            }
            return state
        }
    }

    /// Updates cached migration state bound to `distinctId` and returns `true`
    /// iff effective checkout authority (effective delegate presence,
    /// `purchaseHandlingMode`, or incumbent-block state) changed.
    @discardableResult
    func setMigrationState(_ state: NuxieMigrationState?, forDistinctId distinctId: String?) -> Bool {
        lock.withLock {
            let beforeHasDelegate = effectiveDelegateLocked() != nil
            let beforeMode = effectiveHandlingModeLocked()
            let beforeBlocked = isIncumbentAuthorityBlockedLocked()
            _migrationState = state
            _migrationDistinctId = state == nil ? nil : distinctId
            let afterHasDelegate = effectiveDelegateLocked() != nil
            let afterMode = effectiveHandlingModeLocked()
            let afterBlocked = isIncumbentAuthorityBlockedLocked()
            return beforeHasDelegate != afterHasDelegate
                || beforeMode != afterMode
                || beforeBlocked != afterBlocked
        }
    }
}
