import Foundation

/// Errors produced when loading, verifying, or interacting with a standalone Nux bundle.
public enum NuxError: Error, Equatable, Sendable, LocalizedError {
    case invalidPublicKey(String)
    case invalidTrustPolicy(String)
    case bundleNotFound(String)
    case outsideAppBundle(String)
    case symlinkRejected(String)
    case invalidURL(String)
    case redirectBlocked(String)
    case offline(String)
    case networkError(String)
    case httpStatus(Int, String)
    case missingSignature
    case invalidSignature(String)
    case invalidManifest(String)
    case unsupportedPlanFormat(required: Int, supported: Int)
    case unsupportedEngineApi(required: Int, supported: Int)
    case bundleIdMismatch(expected: String, actual: String?)
    case versionTooLow(minimum: UInt64, actual: UInt64?)
    case rollbackRejected(bundleId: String, highestVersion: UInt64, candidateVersion: UInt64)
    case expired(expiresAt: String)
    case invalidArchive(String)
    case limitExceeded(what: String, limit: UInt64, actual: UInt64)
    case integrityMismatch(path: String, reason: String)
    case invalidShaderAsset(path: String, reason: String)
    case untrustedFeature(String)
    case cacheCorrupt(String)
    case cacheMiss(String)
    case invalidValue(String)
    case ioError(String)
    case startFailed(String)
    case machineFault(code: String, detail: String)
    case unsupportedPlatform(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPublicKey(let message):
            return "Invalid Nux public key: \(message)"
        case .invalidTrustPolicy(let message):
            return "Invalid Nux trust policy: \(message)"
        case .bundleNotFound(let message):
            return "Nux bundle not found: \(message)"
        case .outsideAppBundle(let message):
            return "Path escapes immutable app bundle: \(message)"
        case .symlinkRejected(let message):
            return "Symbolic link rejected: \(message)"
        case .invalidURL(let message):
            return "Invalid Nux bundle URL: \(message)"
        case .redirectBlocked(let message):
            return "Redirect blocked by origin/path containment: \(message)"
        case .offline(let message):
            return "Device is offline: \(message)"
        case .networkError(let message):
            return "Nux network error: \(message)"
        case .httpStatus(let code, let message):
            return "HTTP \(code): \(message)"
        case .missingSignature:
            return "Missing detached signature.json for signed trust policy"
        case .invalidSignature(let message):
            return "Invalid Nux bundle signature: \(message)"
        case .invalidManifest(let message):
            return "Invalid Nux bundle manifest: \(message)"
        case .unsupportedPlanFormat(let required, let supported):
            return "Bundle requires plan format \(required); runtime supports \(supported)"
        case .unsupportedEngineApi(let required, let supported):
            return "Bundle requires engine API \(required); runtime supports \(supported)"
        case .bundleIdMismatch(let expected, let actual):
            return "Bundle ID mismatch: expected '\(expected)', found '\(actual ?? "<none>")'"
        case .versionTooLow(let minimum, let actual):
            return "Bundle version \(actual.map(String.init) ?? "<none>") is below minimum \(minimum)"
        case .rollbackRejected(let bundleId, let highest, let candidate):
            return "Anti-rollback rejected bundle '\(bundleId)': candidate version \(candidate) against watermark \(highest)"
        case .expired(let expiresAt):
            return "Bundle expired at \(expiresAt)"
        case .invalidArchive(let message):
            return "Invalid .nux archive: \(message)"
        case .limitExceeded(let what, let limit, let actual):
            return "Limit exceeded for \(what): \(actual) > \(limit)"
        case .integrityMismatch(let path, let reason):
            return "Integrity mismatch for '\(path)': \(reason)"
        case .invalidShaderAsset(let path, let reason):
            return "Invalid shader asset '\(path)': \(reason)"
        case .untrustedFeature(let message):
            return "Feature blocked by trust policy: \(message)"
        case .cacheCorrupt(let message):
            return "Corrupt Nux bundle cache: \(message)"
        case .cacheMiss(let message):
            return "Nux bundle cache miss: \(message)"
        case .invalidValue(let message):
            return "Invalid Nux value: \(message)"
        case .ioError(let message):
            return "Nux I/O error: \(message)"
        case .startFailed(let message):
            return "Failed to start Nux experience: \(message)"
        case .machineFault(let code, let detail):
            return "Nux runtime fault [\(code)]: \(detail)"
        case .unsupportedPlatform(let message):
            return "Nux experience runtime unavailable on this platform: \(message)"
        }
    }
}
