import Combine
import Foundation

/// Reactive, MainActor-isolated feature access store exposed as `NuxieSDK.shared.features`.
///
/// Hydrates synchronously from local `sync.db` on `setup()` (frame-0 `.ready` on launch 2+),
/// updates live on every sync, purchase, spend, `/v1/wait` wake, and expiry timer transition,
/// and pairs with `@NuxieFeature` and `NuxieFeatureGate` for fine-grained SwiftUI updates.
@MainActor
public final class FeatureInfo: ObservableObject {

    /// Readiness of the current customer's feature snapshot.
    public enum State: Equatable, Sendable {
        /// No `facts` snapshot has been loaded yet for the current customer.
        case unknown
        /// A local App Store purchase is waiting on `POST /v1/purchase` confirmation.
        case reconciling
        /// Cached or live `facts` are loaded and active for the current customer.
        case ready
    }

    /// Coherent customer-scoped publication combining features, readiness, and generation metadata.
    public struct Snapshot: Equatable, Sendable {
        public let all: [String: FeatureAccess]
        public let state: State
        public let identityGeneration: UInt64
        public let revision: UInt64

        public init(
            all: [String: FeatureAccess] = [:],
            state: State = .unknown,
            identityGeneration: UInt64 = 0,
            revision: UInt64 = 0
        ) {
            self.all = all
            self.state = state
            self.identityGeneration = identityGeneration
            self.revision = revision
        }
    }

    // MARK: - Published State

    /// All currently known features keyed by feature ID.
    @Published public private(set) var all: [String: FeatureAccess] = [:]

    /// Readiness of `all` for the current customer.
    @Published public private(set) var state: State = .unknown

    /// Atomic snapshot combining `all`, `state`, `identityGeneration`, and monotonic `revision`.
    @Published public private(set) var snapshot = Snapshot()

    /// Delegate bridge invoked on MainActor whenever a feature's access transitions.
    internal var onFeatureChange: ((_ featureId: String, _ oldValue: FeatureAccess?, _ newValue: FeatureAccess) -> Void)?

    private var publicationRevision: UInt64 = 0

    // MARK: - Init & Previews

    /// Nonisolated so the composition root can construct the instance before entering MainActor.
    public nonisolated init() {}

    /// Builds a pre-populated `FeatureInfo` for SwiftUI `#Preview` blocks and UI tests.
    public static func preview(
        _ features: [String: FeatureAccess],
        state: State = .ready
    ) -> FeatureInfo {
        let info = FeatureInfo()
        info.publish(features: features, state: state, identityGeneration: 1, notifyDelegate: false)
        return info
    }

    // MARK: - 0ms Synchronous Reads

    /// Returns `true` if `featureId` is allowed and satisfies `requiredBalance` (default `1`).
    public func isAllowed(_ featureId: String, requiredBalance: Int = 1) -> Bool {
        all[featureId]?.canAfford(requiredBalance) ?? false
    }

    /// Returns `true` if `featureId` is unlimited or has a positive remaining balance.
    public func hasBalance(_ featureId: String) -> Bool {
        all[featureId]?.hasBalance ?? false
    }

    /// Returns the remaining integer balance for a metered feature, or `nil` for boolean/absent features.
    public func balance(_ featureId: String) -> Int? {
        all[featureId]?.balance
    }

    /// Returns the full `FeatureAccess` entry if present in the current snapshot.
    public func feature(_ featureId: String) -> FeatureAccess? {
        all[featureId]
    }

    /// Subscript shorthand for `feature(_:)`.
    public subscript(_ featureId: String) -> FeatureAccess? {
        all[featureId]
    }

    // MARK: - Internal Publication

    /// Atomically publishes a newly evaluated feature dictionary and readiness state.
    internal func publish(
        features: [String: FeatureAccess],
        state nextState: State,
        identityGeneration: UInt64,
        notifyDelegate: Bool = true
    ) {
        let previous = all
        guard previous != features || state != nextState || snapshot.identityGeneration != identityGeneration else {
            return
        }

        publicationRevision &+= 1
        let nextSnapshot = Snapshot(
            all: features,
            state: nextState,
            identityGeneration: identityGeneration,
            revision: publicationRevision
        )

        self.state = nextState
        self.all = features
        self.snapshot = nextSnapshot

        guard notifyDelegate, let callback = onFeatureChange else { return }
        let allKeys = Set(previous.keys).union(features.keys).sorted()
        for key in allKeys {
            let oldValue = previous[key]
            let newValue = features[key] ?? .denied(key)
            if oldValue != newValue {
                callback(key, oldValue, newValue)
            }
        }
    }

    /// Resets visible state to `.unknown` on identity switch or SDK shutdown.
    internal func reset(identityGeneration: UInt64, notifyDelegate: Bool = false) {
        publish(
            features: [:],
            state: .unknown,
            identityGeneration: identityGeneration,
            notifyDelegate: notifyDelegate
        )
    }
}
