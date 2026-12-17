import Foundation

/// Configuration for opt-in monotonic anti-rollback protection on signed bundles.
public struct NuxAntiRollbackConfiguration: Equatable, Sendable {
    /// Logical trust domain isolating version watermarks across signing key sets.
    /// When `nil`, derived deterministically from the pinned public key fingerprints.
    public let trustDomain: String?
    /// Optional explicit file URL for persisting watermarks. Defaults to
    /// `Application Support/Nux/anti-rollback.json`.
    public let storageURL: URL?

    public init(trustDomain: String? = nil, storageURL: URL? = nil) {
        self.trustDomain = trustDomain
        self.storageURL = storageURL
    }
}

/// Trust tier policy governing signature verification, native shader admission,
/// script execution, and host extern dispatch for a standalone Nux bundle.
public enum NuxTrustPolicy: Equatable, Sendable {
    /// Tier (b): Immutable bundle shipped inside `Bundle.main` (covered by the
    /// App Store binary signature). Enforces strict `Bundle.main.bundleURL`
    /// containment, rejects symlinks, and verifies in-memory SHA-256 on every read.
    case appBundle

    /// Tier (c): Developer-signed OTA or local bundle verified via Ed25519
    /// (`nux.signature.v1`) against `1...16` pinned public keys BEFORE parsing
    /// `manifest.json`.
    case signed(
        publicKeys: [NuxPublicKey],
        bundleId: String? = nil,
        minimumVersion: UInt64? = nil,
        enforceExpiration: Bool = true,
        clockSkewTolerance: TimeInterval = 300,
        antiRollback: NuxAntiRollbackConfiguration? = nil
    )

    /// Tier (a): Explicit local development / simulator authoring mode.
    /// Allows native shaders and scripts without Ed25519 signing; logs a loud
    /// warning when used outside `DEBUG` builds.
    case development

    /// Escape hatch for untrusted remote bundles without Ed25519 signatures.
    /// Still enforces origin/base-path containment, streaming size caps, and
    /// in-memory SHA-256 checks, while HARD-BLOCKING native shaders and compiled
    /// Luau scripts (and disabling host externs unless `allowHostExterns: true`).
    case unsignedRemoteUnsafe(allowHostExterns: Bool = false)

    /// Whether compiled native Metal shaders may be registered from this bundle.
    public var trustsNativeShaders: Bool {
        switch self {
        case .appBundle, .signed, .development:
            return true
        case .unsignedRemoteUnsafe:
            return false
        }
    }

    /// Whether compiled Luau scripts may be registered from this bundle.
    public var trustsScripts: Bool {
        switch self {
        case .appBundle, .signed, .development:
            return true
        case .unsignedRemoteUnsafe:
            return false
        }
    }

    /// Whether host extern handlers (`send client` / `source client`) may be invoked.
    public var allowsHostExterns: Bool {
        switch self {
        case .appBundle, .signed, .development:
            return true
        case .unsignedRemoteUnsafe(let allowHostExterns):
            return allowHostExterns
        }
    }

    /// Whether a detached Ed25519 `signature.json` is mandatory.
    public var requiresSignature: Bool {
        if case .signed = self { return true }
        return false
    }
}

/// Caching strategy for remote standalone Nux bundles (`.remote(...)`).
public enum NuxCachePolicy: Equatable, Sendable {
    /// Return a valid re-verified cached bundle immediately when present and
    /// schedule a deduplicated background refresh from origin (using `If-None-Match`
    /// when available); callers may also await an explicit refresh via `NuxLoader.refresh(_:)`.
    case cacheFirstThenRefresh
    /// Fetch from network first (using `If-None-Match` when cached), falling
    /// back to a valid re-verified cached bundle if the network is unavailable.
    case networkFirstWithFallback
    /// Never perform network requests; return a valid re-verified cached bundle
    /// or throw `NuxError.cacheMiss` / `NuxError.cacheCorrupt`.
    case cacheOnly
}

/// Descriptor identifying where to load a standalone Nux bundle from and which
/// trust/cache policies govern it.
public enum NuxBundle: Equatable, Sendable {
    /// Tier (b): Unpacked `.nux` directory or single-file `.nux` archive embedded
    /// inside an immutable app bundle (must reside inside `Bundle.main.bundleURL`).
    case appBundle(named: String, bundleURL: URL)

    /// Tier (c) (or `.development` / `.unsignedRemoteUnsafe`): Remote unpacked
    /// directory URL or single-file `.nux` archive URL on a developer-owned server/CDN.
    case remote(url: URL, trust: NuxTrustPolicy, cache: NuxCachePolicy = .cacheFirstThenRefresh)

    /// Local filesystem directory containing `manifest.json`, `plan.bin`, and `sha256/`.
    case localDirectory(url: URL, trust: NuxTrustPolicy)

    /// Local filesystem `.nux` ZIP archive file.
    case archive(url: URL, trust: NuxTrustPolicy)

    /// Creates an app-bundled descriptor referencing `name` inside `bundle`
    /// (defaults to `Bundle.main`). Uses `bundle.resourceURL ?? bundle.bundleURL`
    /// so resources resolve cleanly on both iOS and macOS bundle layouts while
    /// `NuxLoader` enforces containment strictly inside `Bundle.main.bundleURL`.
    public static func appBundle(named name: String, in bundle: Bundle = .main) -> NuxBundle {
        .appBundle(named: name, bundleURL: bundle.resourceURL ?? bundle.bundleURL)
    }

    /// Effective trust policy for this bundle descriptor.
    public var trustPolicy: NuxTrustPolicy {
        switch self {
        case .appBundle:
            return .appBundle
        case .remote(_, let trust, _),
             .localDirectory(_, let trust),
             .archive(_, let trust):
            return trust
        }
    }
}
