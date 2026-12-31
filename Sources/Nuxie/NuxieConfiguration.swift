import Foundation
import Nux

/// Service environment for the Nuxie SDK.
public enum Environment: String, Sendable {
    case production = "production"
    @_spi(Companion) case staging = "staging"
    case development = "development"

    var defaultEndpoint: URL {
        switch self {
        case .production:
            return SyncEndpoints.production
        case .staging, .development:
            return SyncEndpoints.staging
        }
    }

    var defaultWebApiEndpoint: URL {
        switch self {
        case .production:
            return WebFunnelEndpoints.production
        case .staging, .development:
            return WebFunnelEndpoints.staging
        }
    }
}

/// SDK log verbosity levels.
public enum LogLevel: String, Sendable {
    case verbose = "verbose"
    case debug = "debug"
    case info = "info"
    case warning = "warning"
    case error = "error"
    case none = "none"
}

/// Controls when the SDK permits Host-App `PreviewSession` redemption and persisted restoration.
public enum NuxiePreviewMode: String, Equatable, Hashable, Sendable {
    /// Allows preview sessions in Debug, Simulator, TestFlight/Sandbox builds, and
    /// bundle-ID-differentiated QA builds (when synced `platform_runtime_identifier`
    /// strictly differs from `Bundle.main.bundleIdentifier`). Fails closed on public
    /// App Store builds (default).
    case automatic = "automatic"
    /// Explicitly allows preview sessions on any build (gated by a native confirmation
    /// dialog on non-Debug builds).
    case enabled = "enabled"
    /// Completely disables preview link handling, redemption, and persisted restoration.
    case disabled = "disabled"
}

/// Test-only overrides intentionally absent from the customer setup interface.
@_spi(Testing)
public struct NuxieTestingOverrides: Sendable {
    /// Overrides the selected environment's API origin.
    public var apiEndpoint: URL?

    /// Overrides the selected environment's Web Funnel API origin (`/v1/web/*`).
    /// When `nil`, falls back to `apiEndpoint` if set, otherwise the environment's default web API origin.
    public var webApiEndpoint: URL?

    /// Overrides the root directory used by SDK persistence (`sync.db`, purchase stores, Nux files).
    public var customStoragePath: URL?

    /// Overrides the `URLSession` used by SDK HTTP clients.
    public var urlSession: URLSession?

    /// Suppresses automatic startup network/background loops for deterministic unit tests.
    public var suppressBackgroundWork: Bool = false

    public init() {}
}

struct NuxieInternalConfiguration: Sendable {
    let apiEndpointOverride: URL?
    let webApiEndpointOverride: URL?
    let customStoragePath: URL?
    let urlSession: URLSession?
    let suppressBackgroundWork: Bool

    init(testingOverrides: NuxieTestingOverrides = .init()) {
        self.apiEndpointOverride = testingOverrides.apiEndpoint
        self.webApiEndpointOverride = testingOverrides.webApiEndpoint
        self.customStoragePath = testingOverrides.customStoragePath
        self.urlSession = testingOverrides.urlSession
        self.suppressBackgroundWork = testingOverrides.suppressBackgroundWork
    }
}

/// Mutable configuration builder passed to `NuxieSDK.shared.setup(with:)`.
/// Setup snapshots every value; subsequent mutations have no effect on a running SDK.
public final class NuxieConfiguration {
    /// Publishable API key (`pk_live_*`, or legacy `pk_test_*`).
    public let apiKey: String

    /// Base channel mode derived from `apiKey` (`.production` or `.legacyTest`).
    public var channelMode: NuxieRuntimeMode {
        NuxieRuntimeMode.forPublishableKey(apiKey)
    }

    /// Target service environment (default: `.production`).
    public var environment: Environment = .production

    /// Internal engine overrides exposed only to SDK test harnesses.
    @_spi(Testing)
    public var testingOverrides = NuxieTestingOverrides()

    /// Enables the iOS-only Nuxie Test Store for debug purchase testing without App Store Connect.
    /// Accepted only with a `pk_test_*` API key in a Debug build.
    public var testStoreEnabled: Bool = false

    /// Logging configuration.
    public var logLevel: LogLevel = .warning
    public var enableConsoleLogging: Bool = true
    public var redactSensitiveData: Bool = true

    /// How the SDK handles StoreKit transaction finishing.
    public enum PurchaseHandlingMode: Sendable {
        /// Nuxie owns native transaction finishing after durable submission (default).
        case full
        /// The host app or another billing SDK (e.g. RevenueCat, Superwall) owns `Transaction.finish()`.
        case observer
    }

    /// Transaction finishing ownership (default: `.full`).
    public var purchaseHandlingMode: PurchaseHandlingMode = .full

    /// Optional purchase delegate for RevenueCat, Superwall, Adapty, or custom checkout.
    public var purchaseDelegate: NuxiePurchaseDelegate?

    /// Controls passive read-only StoreKit 2 observation (`Transaction.updates`,
    /// `Transaction.currentEntitlements`, and post-delegate sync) when `purchaseHandlingMode == .observer`
    /// or a `purchaseDelegate` is installed (default: `true`).
    ///
    /// When `true` in `.observer` mode, Nuxie uploads verified StoreKit 2 JWS receipts silently
    /// with `reason: "sync"` so revenue attribution and entitlement verification stay warm without
    /// ever calling `Transaction.finish()` or emitting duplicate `$purchase_completed` events.
    /// Set to `false` to disable passive StoreKit observation completely when another SDK owns billing.
    public var passiveStoreSync: Bool = true

    /// Opt-in flag permitting server-driven checkout authority switching
    /// (`SyncResponse.migration.billing_authority`, Decision D6) for apps
    /// deploying observer-mode dual builds (default: `false`).
    ///
    /// When `false` (default), remote `billing_authority` directives are ignored
    /// and checkout authority follows `purchaseDelegate` / `purchaseHandlingMode`.
    /// When `true`, receiving `billing_authority == "nuxie"` switches runtime
    /// checkout to native StoreKit 2 (`.full`, bypassing `purchaseDelegate`), and
    /// receiving `"incumbent"` or `nil` reverts immediately to `.observer` + delegate.
    public var allowRemoteBillingAuthoritySwitch: Bool = false

    /// Enables published Nux Experience execution on iOS when `NuxMachine` is linked (default: `true`).
    ///
    /// Set to `false` to disable experience presentation and file downloads while continuing to use
    /// feature gating, event tracking, and StoreKit billing. On macOS, Mac Catalyst, or builds
    /// without a linked `NuxMachine` library, no experience runner starts even when enabled.
    public var experiencesEnabled: Bool = true

    /// Enables native haptic actuation for presented Nux Experiences (default: `true`).
    public var hapticsEnabled: Bool = true

    /// Optional custom haptic adapter overriding or observing default platform haptics.
    public var hapticAdapter: (any NuxHapticAdapter)?

    /// Automatically displays the subtle floating preview pill and fail-closed `410` reconnect/exit
    /// sheet on iOS while a `PreviewSession` is active or ended (default: `true`).
    public var showPreviewOverlay: Bool = true

    /// Controls when the SDK allows Host-App `PreviewSession` links and persisted session restoration
    /// (default: `.automatic`, fail-closed on App Store production binaries).
    public var previewMode: NuxiePreviewMode = .automatic

    /// Package-internal Nux Experience runner override for SDK tests.
    package var nuxExperiences: (any PrimerExperienceRunner)?

    public init(apiKey: String) {
        self.apiKey = apiKey
    }
}

/// Immutable snapshot of `NuxieConfiguration` captured atomically inside `setup(with:)`.
struct NuxieSetupConfiguration: Sendable {
    let apiKey: String
    let channelMode: NuxieRuntimeMode
    let environment: Environment
    let apiEndpoint: URL
    let webApiEndpoint: URL
    let testStoreEnabled: Bool
    let logLevel: LogLevel
    let enableConsoleLogging: Bool
    let redactSensitiveData: Bool
    let purchaseHandlingMode: NuxieConfiguration.PurchaseHandlingMode
    let purchaseDelegate: NuxiePurchaseDelegate?
    let passiveStoreSync: Bool
    let allowRemoteBillingAuthoritySwitch: Bool
    let experiencesEnabled: Bool
    let hapticsEnabled: Bool
    let hapticAdapter: (any NuxHapticAdapter)?
    let showPreviewOverlay: Bool
    let previewMode: NuxiePreviewMode
    let nuxExperiences: (any PrimerExperienceRunner)?
    let internalConfiguration: NuxieInternalConfiguration

    init(from builder: NuxieConfiguration) {
        let trimmedKey = builder.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apiKey = trimmedKey
        self.channelMode = NuxieRuntimeMode.forPublishableKey(trimmedKey)
        self.environment = builder.environment
        let internalConfig = NuxieInternalConfiguration(testingOverrides: builder.testingOverrides)
        self.internalConfiguration = internalConfig
        self.apiEndpoint = internalConfig.apiEndpointOverride ?? builder.environment.defaultEndpoint
        self.webApiEndpoint = internalConfig.webApiEndpointOverride
            ?? internalConfig.apiEndpointOverride
            ?? builder.environment.defaultWebApiEndpoint
        self.testStoreEnabled = builder.testStoreEnabled
        self.logLevel = builder.logLevel
        self.enableConsoleLogging = builder.enableConsoleLogging
        self.redactSensitiveData = builder.redactSensitiveData
        self.purchaseHandlingMode = builder.purchaseHandlingMode
        self.purchaseDelegate = builder.purchaseDelegate
        self.passiveStoreSync = builder.passiveStoreSync
        self.allowRemoteBillingAuthoritySwitch = builder.allowRemoteBillingAuthoritySwitch
        self.experiencesEnabled = builder.experiencesEnabled
        self.hapticsEnabled = builder.hapticsEnabled
        self.hapticAdapter = builder.hapticAdapter
        self.showPreviewOverlay = builder.showPreviewOverlay
        self.previewMode = builder.previewMode
        self.nuxExperiences = builder.nuxExperiences
    }
}
