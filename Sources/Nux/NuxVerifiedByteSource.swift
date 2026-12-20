import Foundation
#if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import NuxMachine
#endif

/// Internal storage backing for verified asset reads inside a `NuxLoadedBundle`.
package protocol NuxVerifiedStorageBacking: Sendable {
    /// Reads raw bytes for `key` (bounded to `maxBytes`), without trusting the
    /// storage layer; `NuxVerifiedByteSource` always re-verifies `sizeBytes`
    /// and SHA-256 in memory on the returned buffer (zero TOCTOU).
    func readBytes(key: String, expectedSha256: String, expectedSize: UInt64, maxBytes: Int) async throws -> Data

    /// Optional hook invoked when an on-disk cached blob fails in-memory size or
    /// SHA-256 verification. Returns freshly fetched bytes when recovery succeeds,
    /// or `nil` when this backing has no remote origin to recover from.
    func recoverCorruptAsset(
        key: String,
        expectedSha256: String,
        expectedSize: UInt64,
        maxBytes: Int
    ) async throws -> Data?
}

package extension NuxVerifiedStorageBacking {
    func recoverCorruptAsset(
        key: String,
        expectedSha256: String,
        expectedSize: UInt64,
        maxBytes: Int
    ) async throws -> Data? {
        nil
    }
}

/// Verified, zero-TOCTOU in-memory asset reader for a loaded standalone Nux bundle.
///
/// Every asset read verifies `bytes.count == asset.sizeBytes` and
/// `SHA256(bytes) == asset.sha256` on the in-memory `Data` buffer before
/// returning it. Native shaders and compiled scripts additionally enforce the
/// bundle's `NuxTrustPolicy` (`trustsNativeShaders` / `trustsScripts`), asset
/// `kind`, MIME type, and `shaderSpec` provenance.
public struct NuxVerifiedByteSource: Sendable {
    public static let supportedVideoContentTypes: Set<String> = [
        "video/mp4",
        "video/quicktime",
        "video/webm",
    ]
    public static let supportedShaderContentType = "application/octet-stream"

    public let manifest: NuxBundleManifest
    public let trustPolicy: NuxTrustPolicy
    private let backing: any NuxVerifiedStorageBacking

    package init(
        manifest: NuxBundleManifest,
        trustPolicy: NuxTrustPolicy,
        backing: any NuxVerifiedStorageBacking
    ) {
        self.manifest = manifest
        self.trustPolicy = trustPolicy
        self.backing = backing
    }

    /// Reads and verifies an asset by its manifest `path` (e.g. `"assets/hero.png"`).
    /// Enforces trust-tier restrictions for `shader` and `script` assets as well as
    /// video media-type checks so generic reads never bypass policy gates.
    public func bytes(for path: String) async throws -> Data {
        try validateRequestedPath(path)
        guard let asset = manifest.asset(forPath: path) else {
            throw NuxError.bundleNotFound("manifest has no asset at path '\(path)'")
        }
        if NuxSignatureVerifier.utf8Equal(asset.kind, "shader") {
            return try await shaderBytes(for: path)
        }
        if NuxSignatureVerifier.utf8Equal(asset.kind, "script") {
            return try await scriptBytes(for: path)
        }
        if NuxSignatureVerifier.utf8Equal(asset.kind, "video") {
            let normalizedType = asset.contentType.lowercased()
            guard Self.supportedVideoContentTypes.contains(normalizedType) else {
                throw NuxError.integrityMismatch(
                    path: path,
                    reason: "unsupported video contentType '\(asset.contentType)'"
                )
            }
        }
        return try await readAndVerifyAsset(asset)
    }

    /// Reads and verifies a compiled shader asset, enforcing trust-tier admission
    /// (`trustsNativeShaders == true`), `kind == "shader"`, `contentType == "application/octet-stream"`,
    /// required `shaderSpec`, and in-memory length + SHA-256 verification.
    public func shaderBytes(for path: String) async throws -> Data {
        guard trustPolicy.trustsNativeShaders else {
            throw NuxError.untrustedFeature(
                "native Metal shaders are blocked under trust policy \(trustPolicy)"
            )
        }
        try validateRequestedPath(path)
        guard let asset = manifest.asset(forPath: path) else {
            throw NuxError.bundleNotFound("manifest has no shader asset at path '\(path)'")
        }
        guard NuxSignatureVerifier.utf8Equal(asset.kind, "shader") else {
            throw NuxError.invalidShaderAsset(
                path: path,
                reason: "expected asset kind 'shader', found '\(asset.kind)'"
            )
        }
        guard asset.contentType.lowercased() == Self.supportedShaderContentType else {
            throw NuxError.invalidShaderAsset(
                path: path,
                reason: "expected contentType '\(Self.supportedShaderContentType)', found '\(asset.contentType)'"
            )
        }
        guard asset.shaderSpec != nil else {
            throw NuxError.invalidShaderAsset(
                path: path,
                reason: "shader asset is missing required shaderSpec"
            )
        }
        return try await readAndVerifyAsset(asset)
    }

    /// Reads and verifies a compiled Luau script asset, enforcing trust-tier
    /// admission (`trustsScripts == true`), `kind == "script"`, and in-memory
    /// length + SHA-256 verification.
    public func scriptBytes(for path: String) async throws -> Data {
        guard trustPolicy.trustsScripts else {
            throw NuxError.untrustedFeature(
                "compiled Luau scripts are blocked under trust policy \(trustPolicy)"
            )
        }
        try validateRequestedPath(path)
        guard let asset = manifest.asset(forPath: path) else {
            throw NuxError.bundleNotFound("manifest has no script asset at path '\(path)'")
        }
        guard NuxSignatureVerifier.utf8Equal(asset.kind, "script") else {
            throw NuxError.integrityMismatch(
                path: path,
                reason: "expected asset kind 'script', found '\(asset.kind)'"
            )
        }
        return try await readAndVerifyAsset(asset)
    }

    private func validateRequestedPath(_ path: String) throws {
        do {
            try NuxBundleManifest.validateRelativePath(path, label: "asset.path")
        } catch {
            throw NuxError.outsideAppBundle("asset path '\(path)' escapes bundle folder")
        }
    }

    private func readAndVerifyAsset(_ asset: NuxManifestAsset) async throws -> Data {
        guard asset.sizeBytes <= NuxBundleManifest.maxFileBytes else {
            throw NuxError.limitExceeded(
                what: "asset '\(asset.path)'",
                limit: NuxBundleManifest.maxFileBytes,
                actual: asset.sizeBytes
            )
        }
        let maxBytes = Int(asset.sizeBytes)
        do {
            let data = try await backing.readBytes(
                key: asset.key,
                expectedSha256: asset.sha256,
                expectedSize: asset.sizeBytes,
                maxBytes: maxBytes
            )
            if Self.verifyInMemory(data: data, expectedSize: asset.sizeBytes, expectedSha256: asset.sha256) {
                return data
            }
        } catch let error as NuxError {
            switch error {
            case .limitExceeded, .integrityMismatch, .cacheCorrupt, .invalidArchive:
                break
            default:
                throw error
            }
        }

        // Integrity failed on cached/local bytes: attempt one eviction + refetch recovery if supported.
        if let recovered = try await backing.recoverCorruptAsset(
            key: asset.key,
            expectedSha256: asset.sha256,
            expectedSize: asset.sizeBytes,
            maxBytes: maxBytes
        ) {
            if Self.verifyInMemory(data: recovered, expectedSize: asset.sizeBytes, expectedSha256: asset.sha256) {
                return recovered
            }
        }

        throw NuxError.integrityMismatch(
            path: asset.path,
            reason: "bytes did not match manifest sizeBytes (\(asset.sizeBytes)) and SHA-256 (\(asset.sha256))"
        )
    }

    package static func verifyInMemory(
        data: Data,
        expectedSize: UInt64,
        expectedSha256: String
    ) -> Bool {
        guard UInt64(data.count) == expectedSize else { return false }
        let digest = NuxSignatureVerifier.sha256Hex(data)
        return NuxSignatureVerifier.utf8Equal(digest, expectedSha256)
    }
}

#if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
/// Adapter exposing `NuxVerifiedByteSource` as `NuxMachineByteSource` for `NuxMachineEdge`.
package struct NuxMachineVerifiedByteSourceAdapter: NuxMachineByteSource {
    private let source: NuxVerifiedByteSource

    package init(_ source: NuxVerifiedByteSource) {
        self.source = source
    }

    package func bytes(for path: String) async throws -> Data {
        do {
            return try await source.bytes(for: path)
        } catch let error as NuxError {
            throw Self.mapToMachineFault(error, path: path)
        }
    }

    package func shaderBytes(for path: String) async throws -> Data {
        do {
            return try await source.shaderBytes(for: path)
        } catch let error as NuxError {
            throw Self.mapToMachineFault(error, path: path)
        }
    }

    private static func mapToMachineFault(_ error: NuxError, path: String) -> Error {
        switch error {
        case .offline:
            return URLError(.notConnectedToInternet)
        case .bundleNotFound:
            return NuxMachineByteSourceFault.noFile(path)
        case .outsideAppBundle, .symlinkRejected:
            return NuxMachineByteSourceFault.outsideFolder(path)
        case .integrityMismatch, .limitExceeded, .cacheCorrupt, .invalidArchive:
            return NuxMachineByteSourceFault.integrityMismatch(path: path)
        case .invalidShaderAsset(let assetPath, let reason):
            if reason.contains("contentType") {
                return NuxMachineByteSourceFault.unsupportedMediaType(path: assetPath, contentType: reason)
            }
            return NuxMachineByteSourceFault.unexpectedAssetKind(
                path: assetPath,
                expected: "shader",
                actual: reason
            )
        default:
            return error
        }
    }
}
#endif

/// A verified, ready-to-run standalone Nux bundle loaded into memory (`plan.bin`
/// verified in memory with zero TOCTOU, plus a verified asset byte source).
public struct NuxLoadedBundle: Sendable {
    public let manifest: NuxBundleManifest
    /// Verbatim `manifest.json` SHA-256 hex digest.
    public let manifestSha256: String
    /// Verified `plan.bin` binary payload (`PLAN_FORMAT_VERSION` in `33...35`).
    public let planBytes: Data
    /// Verified Ed25519 signature metadata when loaded under `.signed(...)`.
    public let verifiedSignature: NuxVerifiedSignature?
    /// Trust policy enforced during load and asset reads.
    public let trustPolicy: NuxTrustPolicy
    /// Verified asset byte source bound to this bundle's manifest and trust policy.
    public let byteSource: NuxVerifiedByteSource

    public var trustsNativeShaders: Bool { trustPolicy.trustsNativeShaders }
    public var trustsScripts: Bool { trustPolicy.trustsScripts }
    public var allowsHostExterns: Bool { trustPolicy.allowsHostExterns }

    package init(
        manifest: NuxBundleManifest,
        manifestSha256: String,
        planBytes: Data,
        verifiedSignature: NuxVerifiedSignature?,
        trustPolicy: NuxTrustPolicy,
        byteSource: NuxVerifiedByteSource
    ) {
        self.manifest = manifest
        self.manifestSha256 = manifestSha256
        self.planBytes = planBytes
        self.verifiedSignature = verifiedSignature
        self.trustPolicy = trustPolicy
        self.byteSource = byteSource
    }

    public func bytes(for path: String) async throws -> Data {
        try await byteSource.bytes(for: path)
    }

    public func shaderBytes(for path: String) async throws -> Data {
        try await byteSource.shaderBytes(for: path)
    }

    public func scriptBytes(for path: String) async throws -> Data {
        try await byteSource.scriptBytes(for: path)
    }

    #if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
    package func makeMachineByteSource() -> any NuxMachineByteSource {
        NuxMachineVerifiedByteSourceAdapter(byteSource)
    }
    #endif
}
