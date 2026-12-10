#if canImport(SwiftUI)
import Combine
import SwiftUI

// MARK: - SwiftUI Environment

private struct NuxieFeaturesEnvironmentKey: EnvironmentKey {
    static var defaultValue: FeatureInfo {
        NuxieSDK.shared.features
    }
}

public extension EnvironmentValues {
    /// The `FeatureInfo` store read by `@NuxieFeature` and `NuxieFeatureGate`.
    /// Defaults to `NuxieSDK.shared.features`; override in `#Preview` or tests via `.nuxiePreviewFeatures(...)`.
    var nuxieFeatures: FeatureInfo {
        get { self[NuxieFeaturesEnvironmentKey.self] }
        set { self[NuxieFeaturesEnvironmentKey.self] = newValue }
    }
}

public extension View {
    /// Injects a custom `FeatureInfo` instance into the SwiftUI environment.
    func nuxieFeatures(_ features: FeatureInfo) -> some View {
        environment(\.nuxieFeatures, features)
    }

    /// Injects preview feature access into `#Preview` blocks or UI tests without calling `NuxieSDK.shared.setup(with:)`.
    @MainActor
    func nuxiePreviewFeatures(
        _ features: [String: FeatureAccess],
        state: FeatureInfo.State = .ready
    ) -> some View {
        environment(\.nuxieFeatures, FeatureInfo.preview(features, state: state))
    }
}

// MARK: - Scoped Feature State Value

/// Snapshot of a single feature observed via `@NuxieFeature`.
public struct NuxieFeatureState: Equatable, Sendable {
    public let featureId: String
    public let access: FeatureAccess?
    public let state: FeatureInfo.State

    public var isAllowed: Bool { access?.allowed ?? false }
    public var isMetered: Bool { access?.isMetered ?? false }
    public var isUnlimited: Bool { access?.unlimited ?? false }
    public var balance: Int? { access?.balance }
    public var hasBalance: Bool { access?.hasBalance ?? false }
    public var ends: Date? { access?.ends }
    public var isLoading: Bool { state == .unknown }
    public var isReconciling: Bool { state == .reconciling }

    public func canAfford(_ requiredBalance: Int = 1) -> Bool {
        access?.canAfford(requiredBalance) ?? false
    }

    public init(featureId: String, access: FeatureAccess?, state: FeatureInfo.State) {
        self.featureId = featureId
        self.access = access
        self.state = state
    }
}

// MARK: - Fine-Grained Per-Feature Property Wrapper

@MainActor
private final class ScopedFeatureObserver: ObservableObject {
    @Published private(set) var value: NuxieFeatureState

    private var featureId: String
    private weak var subscribedSource: FeatureInfo?
    private var cancellable: AnyCancellable?

    init(featureId: String) {
        self.featureId = featureId
        self.value = NuxieFeatureState(featureId: featureId, access: nil, state: .unknown)
    }

    func bind(to source: FeatureInfo, featureId: String) {
        guard subscribedSource !== source || self.featureId != featureId else { return }
        self.subscribedSource = source
        self.featureId = featureId

        let initial = Self.extract(featureId: featureId, from: source.snapshot)
        if value != initial {
            value = initial
        }

        let targetId = featureId
        cancellable = source.$snapshot
            .map { Self.extract(featureId: targetId, from: $0) }
            .removeDuplicates()
            .sink { [weak self] next in
                guard let self, self.value != next else { return }
                self.value = next
            }
    }

    private static func extract(featureId: String, from snapshot: FeatureInfo.Snapshot) -> NuxieFeatureState {
        NuxieFeatureState(
            featureId: featureId,
            access: snapshot.all[featureId],
            state: snapshot.state
        )
    }
}

/// Fine-grained SwiftUI property wrapper that observes a single Nuxie feature.
///
/// Unlike observing the entire `NuxieSDK.shared.features` dictionary, `@NuxieFeature`
/// deduplicates updates per feature so changing an unrelated feature's credit balance
/// never invalidates this view's `body`.
///
/// ```swift
/// struct ProBadge: View {
///     @NuxieFeature("pro") var pro
///
///     var body: some View {
///         if pro.isAllowed {
///             Label("Pro", systemImage: "star.fill")
///         }
///     }
/// }
/// ```
@propertyWrapper
public struct NuxieFeature: @preconcurrency DynamicProperty {
    @SwiftUI.Environment(\.nuxieFeatures) private var source
    @StateObject private var observer: ScopedFeatureObserver
    private let featureId: String

    @MainActor
    public init(_ featureId: String) {
        self.featureId = featureId
        _observer = StateObject(wrappedValue: ScopedFeatureObserver(featureId: featureId))
    }

    @MainActor
    public mutating func update() {
        observer.bind(to: source, featureId: featureId)
    }

    @MainActor
    public var wrappedValue: NuxieFeatureState {
        observer.value
    }
}

// MARK: - Declarative Feature Gate View

/// Declarative SwiftUI gate view that renders `content` when the user has access,
/// `locked` when access is denied, and `loading` while initial `facts` are still loading.
///
/// On launch 2+, cached `facts` hydrate synchronously from `sync.db` during `setup()`,
/// so `loading` never flashes.
public struct NuxieFeatureGate<Content: View, Locked: View, Loading: View>: View {
    @NuxieFeature private var feature: NuxieFeatureState
    private let requiredBalance: Int
    private let content: () -> Content
    private let locked: () -> Locked
    private let loading: () -> Loading

    public init(
        _ featureId: String,
        requiredBalance: Int = 1,
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder locked: @escaping () -> Locked,
        @ViewBuilder loading: @escaping () -> Loading
    ) {
        _feature = NuxieFeature(featureId)
        self.requiredBalance = requiredBalance
        self.content = content
        self.locked = locked
        self.loading = loading
    }

    public var body: some View {
        if feature.canAfford(requiredBalance) {
            content()
        } else if feature.isLoading {
            loading()
        } else {
            locked()
        }
    }
}

public extension NuxieFeatureGate where Loading == EmptyView {
    init(
        _ featureId: String,
        requiredBalance: Int = 1,
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder locked: @escaping () -> Locked
    ) {
        self.init(
            featureId,
            requiredBalance: requiredBalance,
            content: content,
            locked: locked,
            loading: { EmptyView() }
        )
    }
}
#endif
