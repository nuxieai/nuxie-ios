import CryptoKit
import Foundation

/// Durable preview session record persisted on disk so active preview sessions resume across
/// launches and fail-closed `.ended` sessions NEVER silently fall back to Production/Staging
/// even after app restart until the user explicitly exits or reconnects.
package struct PersistedPreviewSession: Codable, Equatable, Sendable {
    package var sessionToken: String
    package var info: PreviewSessionInfo
    package var lastHandledPushSeq: Int
    package var hasPresentedInitialExperience: Bool
    package var endedReason: PreviewSessionEndedReason?

    package init(
        sessionToken: String,
        info: PreviewSessionInfo,
        lastHandledPushSeq: Int = 0,
        hasPresentedInitialExperience: Bool = false,
        endedReason: PreviewSessionEndedReason? = nil
    ) {
        self.sessionToken = sessionToken
        self.info = info
        self.lastHandledPushSeq = max(0, lastHandledPushSeq)
        self.hasPresentedInitialExperience = hasPresentedInitialExperience
        self.endedReason = endedReason
    }

    package var previewState: PreviewSessionState {
        if let endedReason {
            return .ended(session: info, reason: endedReason)
        }
        return .active(info)
    }
}

/// Cached per-`(origin, apiKey)` platform metadata persisted outside preview session storage so
/// `setup(with:)` can evaluate `previewMode = .automatic` synchronously before restoring a
/// persisted preview session or opening Production `sync.db`.
package struct CachedPlatformPreviewMetadata: Codable, Equatable, Sendable {
    package var platformRuntimeIdentifier: String?
    /// Exact `(bundleId|shortVersion|buildVersion)` build stamp that verified as `.sandbox`/`.xcode`
    /// via StoreKit 2 `AppTransaction.shared`. Automatically invalidates when an App Store upgrade
    /// updates `CFBundleVersion` or `CFBundleShortVersionString`.
    package var verifiedSandboxBuildStamp: String?

    package init(
        platformRuntimeIdentifier: String? = nil,
        verifiedSandboxBuildStamp: String? = nil
    ) {
        self.platformRuntimeIdentifier = platformRuntimeIdentifier
        self.verifiedSandboxBuildStamp = verifiedSandboxBuildStamp
    }
}

/// Manages isolated on-disk persistence for active/ended `PreviewSession` metadata and storage roots.
///
/// Every preview session stores its `sync.db`, Nux files, and purchase stores under:
/// `<base>/nuxie/preview/<baseScopeHash>/<sessionScopeHash>/`
/// keeping Production (`pk_live_*`), Staging (`pk_draft_*`), legacy Test (`pk_test_*`), and
/// `PreviewSession` (`ps:*`) namespaces strictly disjoint on disk.
package final class PreviewSessionStore: @unchecked Sendable {
    private let lock = NSLock()
    private let baseStoragePath: URL?
    private let apiKey: String
    private let endpoint: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    package init(
        customStoragePath: URL?,
        apiKey: String,
        endpoint: URL
    ) {
        self.baseStoragePath = customStoragePath
        self.apiKey = apiKey
        self.endpoint = endpoint
        self.encoder = SyncJSONCodec.makeEncoder()
        self.decoder = SyncJSONCodec.makeDecoder()
    }

    package var baseScopeHash: String {
        Self.scopeHash(apiKey: apiKey, endpoint: endpoint)
    }

    package var stateFileURL: URL {
        nuxieRootDirectory()
            .appendingPathComponent("preview-state-\(baseScopeHash).json", isDirectory: false)
    }

    package var platformMetadataFileURL: URL {
        nuxieRootDirectory()
            .appendingPathComponent("preview-platform-meta-\(baseScopeHash).json", isDirectory: false)
    }

    package var previewRootDirectory: URL {
        nuxieRootDirectory()
            .appendingPathComponent("preview", isDirectory: true)
            .appendingPathComponent(baseScopeHash, isDirectory: true)
    }

    /// Returns the isolated custom storage root directory for one `(sessionId, stateGeneration)`.
    /// Passing this URL as the preview `NuxieCore`'s storage root isolates `sync.db`, Nux files,
    /// and purchase stores completely from Production/Staging caches.
    package func storageRoot(sessionId: String, stateGeneration: Int) -> URL {
        let genHash = Self.shortHash("ps:\(sessionId)_g\(max(1, stateGeneration))")
        return previewRootDirectory
            .appendingPathComponent("ps-\(genHash)", isDirectory: true)
    }

    /// Loads the persisted preview session, if any.
    package func load() -> PersistedPreviewSession? {
        lock.withLock {
            let url = stateFileURL
            guard let data = try? Data(contentsOf: url) else {
                return nil
            }
            do {
                return try decoder.decode(PersistedPreviewSession.self, from: data)
            } catch {
                LogWarning("PreviewSessionStore failed to decode persisted preview state: \(error)")
                return nil
            }
        }
    }

    /// Atomically persists the preview session state.
    @discardableResult
    package func save(_ session: PersistedPreviewSession) -> Bool {
        lock.withLock {
            do {
                let root = nuxieRootDirectory()
                try FileManager.default.createDirectory(
                    at: root,
                    withIntermediateDirectories: true,
                    attributes: nil
                )
                let data = try encoder.encode(session)
                #if os(iOS)
                let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
                #else
                let options: Data.WritingOptions = [.atomic]
                #endif
                try data.write(to: stateFileURL, options: options)
                return true
            } catch {
                LogWarning("PreviewSessionStore failed to save preview state: \(error)")
                return false
            }
        }
    }

    /// Deletes the isolated storage directory for a specific `(sessionId, stateGeneration)`.
    package func removeStorage(sessionId: String, stateGeneration: Int) {
        lock.withLock {
            let dir = storageRoot(sessionId: sessionId, stateGeneration: stateGeneration)
            try? FileManager.default.removeItem(at: dir)
        }
    }

    /// Deletes the persisted preview session record AND wipes all isolated preview caches for
    /// this `(apiKey, endpoint)` scope, leaving Production/Staging files and cached platform
    /// identity metadata completely untouched.
    package func clearAllPreviewState() {
        lock.withLock {
            try? FileManager.default.removeItem(at: stateFileURL)
            try? FileManager.default.removeItem(at: previewRootDirectory)
        }
    }

    /// Loads cached per-`(origin, apiKey)` platform identity metadata synchronously.
    package func loadPlatformMetadata() -> CachedPlatformPreviewMetadata {
        lock.withLock {
            guard let data = try? Data(contentsOf: platformMetadataFileURL),
                  let decoded = try? decoder.decode(CachedPlatformPreviewMetadata.self, from: data) else {
                return CachedPlatformPreviewMetadata()
            }
            return decoded
        }
    }

    /// Atomically updates the cached `platform_runtime_identifier` returned by non-preview `/v1/sync`.
    @discardableResult
    package func saveCachedPlatformRuntimeIdentifier(_ identifier: String) -> Bool {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return updatePlatformMetadata { meta in
            guard meta.platformRuntimeIdentifier != trimmed else { return false }
            meta.platformRuntimeIdentifier = trimmed
            return true
        }
    }

    /// Atomically records a StoreKit 2 verified sandbox build stamp so subsequent launches of the
    /// same TestFlight build can validate synchronously during `setup(with:)`.
    @discardableResult
    package func saveVerifiedSandboxBuildStamp(_ buildStamp: String) -> Bool {
        let trimmed = buildStamp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return updatePlatformMetadata { meta in
            guard meta.verifiedSandboxBuildStamp != trimmed else { return false }
            meta.verifiedSandboxBuildStamp = trimmed
            return true
        }
    }

    private func updatePlatformMetadata(_ mutate: (inout CachedPlatformPreviewMetadata) -> Bool) -> Bool {
        lock.withLock {
            var current: CachedPlatformPreviewMetadata
            if let data = try? Data(contentsOf: platformMetadataFileURL),
               let decoded = try? decoder.decode(CachedPlatformPreviewMetadata.self, from: data) {
                current = decoded
            } else {
                current = CachedPlatformPreviewMetadata()
            }
            guard mutate(&current) else { return true }
            do {
                let root = nuxieRootDirectory()
                try FileManager.default.createDirectory(
                    at: root,
                    withIntermediateDirectories: true,
                    attributes: nil
                )
                let data = try encoder.encode(current)
                #if os(iOS)
                let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
                #else
                let options: Data.WritingOptions = [.atomic]
                #endif
                try data.write(to: platformMetadataFileURL, options: options)
                return true
            } catch {
                LogWarning("PreviewSessionStore failed to save platform metadata: \(error)")
                return false
            }
        }
    }

    private func nuxieRootDirectory() -> URL {
        let base = baseStoragePath
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("nuxie", isDirectory: true)
    }

    private static func scopeHash(apiKey: String, endpoint: URL) -> String {
        let normalizedOrigin = endpoint.absoluteString
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
        return shortHash("\(normalizedOrigin)|\(apiKey)")
    }

    private static func shortHash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .prefix(8)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}
