import Foundation
import NuxEngine

/// Terminal outcome emitted by a standalone Nux experience session or view.
public enum NuxOutcome: Equatable, Sendable {
    /// The experience reached a normal end (`finished` or `exited`).
    case exited
    /// The experience was dismissed (by the user, host, or a `dismiss` transition).
    case dismissed(reason: String? = nil)
    /// Loading, verification, startup, or runtime execution failed.
    case failed(NuxError)
}

/// Structured failure classification returned to a Primer program when a host
/// `source client` or `send client` extern call fails.
public enum NuxFailureCode: String, Equatable, Hashable, Sendable {
    case offline
    case timeout
    case refused
    case shape
    case error
}

/// Key identifying a client extern declaration by optional library path
/// (e.g. `"acme/account"`, `"nux/app"`, `"nux/store"`, or `nil` for a local
/// declaration in the Experience itself) and extern name.
public struct NuxExternKey: Hashable, Sendable {
    public let library: String?
    public let name: String

    public init(library: String? = nil, name: String) {
        self.library = library
        self.name = name
    }

    /// Qualified display label used in diagnostics (`"<library>::<name>"` or `"<name>"`).
    public var displayName: String {
        if let library, !library.isEmpty {
            return "\(library)::\(name)"
        }
        return name
    }
}

/// Incoming client extern invocation routed from a running Primer program.
public struct NuxExternCall: Equatable, Sendable {
    public let library: String?
    public let name: String
    public let awaited: Bool
    public let arguments: [String: NuxValue]

    public init(
        library: String? = nil,
        name: String,
        awaited: Bool,
        arguments: [String: NuxValue] = [:]
    ) {
        self.library = library
        self.name = name
        self.awaited = awaited
        self.arguments = arguments
    }

    public var key: NuxExternKey {
        NuxExternKey(library: library, name: name)
    }
}

/// Reply returned by a host extern handler to a Primer program.
public enum NuxExternResult: Equatable, Sendable {
    /// Successful reply carrying an optional scalar value (or empty answer when `nil`
    /// for fire-and-forget / void externs).
    case ok(NuxValue? = nil)
    /// Successful reply carrying ordered positional fields for a multi-field Primer `shape`.
    case fields([NuxValue])
    /// Structured Primer `Failure` reply (`code`, `reason`, `message`).
    case failure(code: NuxFailureCode = .error, reason: String, message: String)
}

/// Async closure handling a client `send` or `source` extern call.
public typealias NuxExternHandler = @Sendable ([String: NuxValue]) async throws -> NuxExternResult

/// Controls how child routes (`sheet`, `cover`) are presented relative to an
/// inline `NuxView` or `NuxViewController`.
public enum NuxPresentationMode: Equatable, Hashable, Sendable {
    /// Embed the root route inline and present child `sheet`/`cover` routes natively.
    case automatic
    /// Keep all routes (including child `sheet`/`cover` routes) contained inside the inline bounds.
    case inlineOnly
    /// Present child `sheet`/`cover` routes using native UIKit modal presentations.
    case nativeModals
}

/// Color scheme override applied to a standalone Nux experience surface.
public enum NuxColorSchemeMode: Equatable, Hashable, Sendable {
    case system
    case light
    case dark

    package var engineMode: ExperienceColorSchemeMode {
        switch self {
        case .system: return .system
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// Configuration for running a standalone Nux experience via `NuxSession`,
/// `NuxViewController`, `NuxPresenter`, or `NuxView`.
public struct NuxConfiguration: Sendable {
    /// Initial host-supplied `resource client` values keyed by Primer resource name.
    public var resources: [String: NuxValue]
    /// Explicit start event name. When `nil`, the runtime auto-selects a single
    /// declared client start event or `$app_opened`.
    public var startEvent: String?
    /// Arguments passed to `startEvent` when starting a new experience record.
    public var startArguments: [String: NuxValue]
    /// How child routes (`sheet`, `cover`) present from an inline container.
    public var presentationMode: NuxPresentationMode
    /// Color scheme policy for the rendered surface.
    public var colorScheme: NuxColorSchemeMode
    /// Optional local file URL where standalone `persist` checkpoints are saved
    /// across app launches and resumed automatically on reopen.
    public var persistenceURL: URL?
    /// Loader used when starting from an unloaded `NuxBundle`.
    public var loader: NuxLoader
    /// Standalone adapter servicing `nux/app` externs.
    public var app: (any NuxAppAdapter)?
    /// Standalone adapter servicing `nux/store` externs.
    public var store: (any NuxStoreDelegate)?
    /// Standalone adapter servicing `nux/health` externs (opt in via `NuxHealth` `NuxHealthKitAdapter`).
    public var health: (any NuxHealthAdapter)?
    /// Standalone adapter servicing `nux/auth` externs.
    public var auth: (any NuxAuthAdapter)?
    /// Standalone adapter servicing `nux/system` externs (`share`, `pickMedia`, `pickContact`).
    public var system: (any NuxSystemAdapter)?
    /// Enables haptic actuation for this standalone experience (default: `true`).
    public var hapticsEnabled: Bool
    /// Optional custom haptic adapter overriding or observing default platform haptics.
    public var hapticAdapter: (any NuxHapticAdapter)?
    /// Custom handlers for client `send` externs keyed by `(library, name)`.
    public var sendHandlers: [NuxExternKey: NuxExternHandler]
    /// Custom handlers for client `source` externs keyed by `(library, name)`.
    public var sourceHandlers: [NuxExternKey: NuxExternHandler]
    /// Optional callback invoked when the experience exits, dismisses, or fails.
    public var onOutcome: (@MainActor @Sendable (NuxOutcome) -> Void)?

    public init(
        resources: [String: NuxValue] = [:],
        startEvent: String? = nil,
        startArguments: [String: NuxValue] = [:],
        presentationMode: NuxPresentationMode = .automatic,
        colorScheme: NuxColorSchemeMode = .system,
        persistenceURL: URL? = nil,
        loader: NuxLoader = NuxLoader(),
        app: (any NuxAppAdapter)? = NuxDefaultAppAdapter(),
        store: (any NuxStoreDelegate)? = NuxStoreKitAdapter(),
        health: (any NuxHealthAdapter)? = NuxUnavailableHealthAdapter(),
        auth: (any NuxAuthAdapter)? = NuxDefaultAuthAdapter(),
        system: (any NuxSystemAdapter)? = NuxDefaultSystemAdapter(),
        hapticsEnabled: Bool = true,
        hapticAdapter: (any NuxHapticAdapter)? = nil,
        sendHandlers: [NuxExternKey: NuxExternHandler] = [:],
        sourceHandlers: [NuxExternKey: NuxExternHandler] = [:],
        onOutcome: (@MainActor @Sendable (NuxOutcome) -> Void)? = nil
    ) {
        self.resources = resources
        self.startEvent = startEvent
        self.startArguments = startArguments
        self.presentationMode = presentationMode
        self.colorScheme = colorScheme
        self.persistenceURL = persistenceURL
        self.loader = loader
        self.app = app
        self.store = store
        self.health = health
        self.auth = auth
        self.system = system
        self.hapticsEnabled = hapticsEnabled
        self.hapticAdapter = hapticAdapter
        self.sendHandlers = sendHandlers
        self.sourceHandlers = sourceHandlers
        self.onOutcome = onOutcome
    }
}
