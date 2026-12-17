import Foundation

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
    /// Publishable API key (`pk_live_*` or `pk_test_*`).
    public let apiKey: String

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

    /// Controls how native Experience `purchase()` actions route when a product defines a `web` ID.
    public enum WebCheckoutRouting: String, Sendable, Equatable {
        /// Native Experience `purchase()` actions use StoreKit unless the Experience explicitly
        /// requests `checkout: "web_breakout"` (default).
        case experienceControlled = "experience_controlled"
        /// Native Experience `purchase()` actions route through Web Breakout whenever the product
        /// declares a `web` identifier, unless the Experience explicitly requests `checkout: "native"`.
        case preferWebBreakout = "prefer_web_breakout"
    }

    /// Checkout routing policy for native Experience `purchase()` actions (default: `.experienceControlled`).
    public var webCheckoutRouting: WebCheckoutRouting = .experienceControlled

    /// Optional purchase delegate for RevenueCat, Superwall, or custom checkout.
    public var purchaseDelegate: NuxiePurchaseDelegate?

    /// Enables published Nux Experience execution on iOS when `NuxMachine` is linked (default: `true`).
    ///
    /// Set to `false` to disable experience presentation and file downloads while continuing to use
    /// feature gating, event tracking, and StoreKit billing. On macOS, Mac Catalyst, or builds
    /// without a linked `NuxMachine` library, no experience runner starts even when enabled.
    public var experiencesEnabled: Bool = true

    /// Package-internal Nux Experience runner override for SDK tests.
    package var nuxExperiences: (any PrimerExperienceRunner)?

    public init(apiKey: String) {
        self.apiKey = apiKey
    }
}

/// Immutable snapshot of `NuxieConfiguration` captured atomically inside `setup(with:)`.
struct NuxieSetupConfiguration: Sendable {
    let apiKey: String
    let environment: Environment
    let apiEndpoint: URL
    let webApiEndpoint: URL
    let testStoreEnabled: Bool
    let logLevel: LogLevel
    let enableConsoleLogging: Bool
    let redactSensitiveData: Bool
    let purchaseHandlingMode: NuxieConfiguration.PurchaseHandlingMode
    let webCheckoutRouting: NuxieConfiguration.WebCheckoutRouting
    let purchaseDelegate: NuxiePurchaseDelegate?
    let experiencesEnabled: Bool
    let nuxExperiences: (any PrimerExperienceRunner)?
    let internalConfiguration: NuxieInternalConfiguration

    init(from builder: NuxieConfiguration) {
        self.apiKey = builder.apiKey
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
        self.webCheckoutRouting = builder.webCheckoutRouting
        self.purchaseDelegate = builder.purchaseDelegate
        self.experiencesEnabled = builder.experiencesEnabled
        self.nuxExperiences = builder.nuxExperiences
    }
}
