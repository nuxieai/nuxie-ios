import Foundation
import os

private let nuxLoaderLogger = Logger(subsystem: "io.nuxie.nux", category: "NuxLoader")

/// Shared registry ensuring concurrent `NuxLoader` instances sharing the same
/// anti-rollback file serialize watermark verification and atomic commits.
private actor NuxAntiRollbackRegistry {
    static let shared = NuxAntiRollbackRegistry()
    private var stores: [String: NuxAntiRollbackStore] = [:]

    func store(for url: URL) -> NuxAntiRollbackStore {
        let key = url.standardizedFileURL.path
        if let existing = stores[key] {
            return existing
        }
        let created = NuxAntiRollbackStore(fileURL: url)
        stores[key] = created
        return created
    }
}

private struct NuxCacheGenerationPointer: Codable, Equatable, Sendable {
    let generation: String
    let etag: String?
}

private struct NuxCachedArchiveSnapshot: Sendable {
    let pointer: NuxCacheGenerationPointer
    let archiveBytes: Data
}

private struct NuxCachedDirectorySnapshot: Sendable {
    let pointer: NuxCacheGenerationPointer
    let manifestBytes: Data
    let signatureBytes: Data?
}

private struct NuxStagedGeneration: Sendable {
    let generation: String
    let etag: String?
    let cacheDirKey: String
}

/// Coordinates coherent, generation-versioned remote bundle cache publication,
/// atomic snapshot reads, and invalidation across concurrent `NuxLoader` instances.
private actor NuxRemoteCacheCoordinator {
    static let shared = NuxRemoteCacheCoordinator()

    private var activeStagedByDir: [String: Set<String>] = [:]
    private var lockedDirs: Set<String> = []
    private var dirWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    /// Resolves symlinks on the nearest existing ancestor and re-appends any
    /// not-yet-created path components so the key is identical before and after
    /// `bundleCacheDir` is created on disk.
    nonisolated static func canonicalDirKey(_ url: URL) -> String {
        let standardized = url.standardizedFileURL
        var suffix: [String] = []
        var cursor = standardized
        let fm = FileManager.default
        while !fm.fileExists(atPath: cursor.path) {
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path { break }
            suffix.append(cursor.lastPathComponent)
            cursor = parent
        }
        var resolved = cursor.resolvingSymlinksInPath().standardizedFileURL
        for component in suffix.reversed() {
            resolved.appendPathComponent(component, isDirectory: true)
        }
        return resolved.path
    }

    private func withDirectoryLock<T>(
        for dirKey: String,
        _ body: () async throws -> T
    ) async rethrows -> T {
        if lockedDirs.contains(dirKey) {
            await withCheckedContinuation { continuation in
                dirWaiters[dirKey, default: []].append(continuation)
            }
        } else {
            lockedDirs.insert(dirKey)
        }
        defer {
            if var waiters = dirWaiters[dirKey], !waiters.isEmpty {
                let next = waiters.removeFirst()
                if waiters.isEmpty {
                    dirWaiters.removeValue(forKey: dirKey)
                } else {
                    dirWaiters[dirKey] = waiters
                }
                next.resume()
            } else {
                lockedDirs.remove(dirKey)
            }
        }
        return try await body()
    }

    func readCurrent(in bundleCacheDir: URL) async -> NuxCacheGenerationPointer? {
        let dirKey = Self.canonicalDirKey(bundleCacheDir)
        return await withDirectoryLock(for: dirKey) {
            readCurrentLocked(in: bundleCacheDir)
        }
    }

    private func readCurrentLocked(in bundleCacheDir: URL) -> NuxCacheGenerationPointer? {
        let pointerURL = bundleCacheDir.appendingPathComponent("current.json", isDirectory: false)
        guard let data = try? Data(contentsOf: pointerURL),
              let pointer = try? JSONDecoder().decode(NuxCacheGenerationPointer.self, from: data),
              pointer.generation.hasPrefix("gen-"),
              !pointer.generation.contains("/"),
              !pointer.generation.contains("..") else {
            return nil
        }
        return pointer
    }

    /// Reads the active archive pointer and `bundle.nux` atomically inside the
    /// coordinator so concurrent promotion/pruning cannot race readers.
    func readArchiveSnapshot(
        in bundleCacheDir: URL,
        expectedGeneration: String? = nil
    ) async throws -> NuxCachedArchiveSnapshot? {
        let dirKey = Self.canonicalDirKey(bundleCacheDir)
        return try await withDirectoryLock(for: dirKey) {
            guard let pointer = readCurrentLocked(in: bundleCacheDir) else {
                return nil
            }
            if let expectedGeneration, pointer.generation != expectedGeneration {
                return nil
            }
            let archiveFile = bundleCacheDir
                .appendingPathComponent(pointer.generation, isDirectory: true)
                .appendingPathComponent("bundle.nux", isDirectory: false)
            guard FileManager.default.fileExists(atPath: archiveFile.path) else {
                invalidateLocked(in: bundleCacheDir, expectedGeneration: pointer.generation)
                return nil
            }
            let bytes = try NuxLoader.readBoundedLocalFile(
                at: archiveFile,
                maxBytes: NuxArchiveLimits.defaultMaxArchiveFileBytes,
                label: "cached bundle.nux"
            )
            return NuxCachedArchiveSnapshot(pointer: pointer, archiveBytes: bytes)
        }
    }

    /// Reads the active directory pointer, `manifest.json`, and optional `signature.json`
    /// atomically inside the coordinator so concurrent promotion/pruning cannot race readers.
    func readDirectorySnapshot(
        in bundleCacheDir: URL,
        requiresSignature: Bool,
        expectedGeneration: String? = nil
    ) async throws -> NuxCachedDirectorySnapshot? {
        let dirKey = Self.canonicalDirKey(bundleCacheDir)
        return try await withDirectoryLock(for: dirKey) {
            guard let pointer = readCurrentLocked(in: bundleCacheDir) else {
                return nil
            }
            if let expectedGeneration, pointer.generation != expectedGeneration {
                return nil
            }
            let genDir = bundleCacheDir.appendingPathComponent(pointer.generation, isDirectory: true)
            let manifestFile = genDir.appendingPathComponent("manifest.json", isDirectory: false)
            let sigFile = genDir.appendingPathComponent("signature.json", isDirectory: false)
            guard FileManager.default.fileExists(atPath: manifestFile.path) else {
                invalidateLocked(in: bundleCacheDir, expectedGeneration: pointer.generation)
                return nil
            }
            let manifestBytes = try NuxLoader.readBoundedLocalFile(
                at: manifestFile,
                maxBytes: NuxBundleManifest.maxManifestBytes,
                label: "cached manifest.json"
            )
            let sigBytes: Data?
            if requiresSignature {
                guard FileManager.default.fileExists(atPath: sigFile.path) else {
                    throw NuxError.missingSignature
                }
                sigBytes = try NuxLoader.readBoundedLocalFile(
                    at: sigFile,
                    maxBytes: NuxSignatureVerifier.maxSignatureBytes,
                    label: "cached signature.json"
                )
            } else {
                sigBytes = nil
            }
            return NuxCachedDirectorySnapshot(
                pointer: pointer,
                manifestBytes: manifestBytes,
                signatureBytes: sigBytes
            )
        }
    }

    func stageArchive(
        _ data: Data,
        etag: String?,
        in bundleCacheDir: URL,
        expectedCurrentGeneration: String? = nil
    ) async throws -> NuxStagedGeneration? {
        try FileManager.default.createDirectory(at: bundleCacheDir, withIntermediateDirectories: true)
        let dirKey = Self.canonicalDirKey(bundleCacheDir)
        return try await withDirectoryLock(for: dirKey) {
            if let expectedCurrentGeneration, readCurrentLocked(in: bundleCacheDir)?.generation != expectedCurrentGeneration {
                return nil
            }
            let generation = "gen-\(UUID().uuidString)"
            let genDir = bundleCacheDir.appendingPathComponent(generation, isDirectory: true)
            try NuxLoader.writeAtomic(
                data,
                to: genDir.appendingPathComponent("bundle.nux", isDirectory: false),
                creatingDirectory: genDir
            )
            activeStagedByDir[dirKey, default: []].insert(generation)
            return NuxStagedGeneration(
                generation: generation,
                etag: etag,
                cacheDirKey: dirKey
            )
        }
    }

    func stageDirectory(
        manifestBytes: Data,
        signatureBytes: Data?,
        etag: String?,
        in bundleCacheDir: URL,
        expectedCurrentGeneration: String? = nil
    ) async throws -> NuxStagedGeneration? {
        try FileManager.default.createDirectory(at: bundleCacheDir, withIntermediateDirectories: true)
        let dirKey = Self.canonicalDirKey(bundleCacheDir)
        return try await withDirectoryLock(for: dirKey) {
            if let expectedCurrentGeneration, readCurrentLocked(in: bundleCacheDir)?.generation != expectedCurrentGeneration {
                return nil
            }
            let generation = "gen-\(UUID().uuidString)"
            let genDir = bundleCacheDir.appendingPathComponent(generation, isDirectory: true)
            try NuxLoader.writeAtomic(
                manifestBytes,
                to: genDir.appendingPathComponent("manifest.json", isDirectory: false),
                creatingDirectory: genDir
            )
            if let signatureBytes {
                try NuxLoader.writeAtomic(
                    signatureBytes,
                    to: genDir.appendingPathComponent("signature.json", isDirectory: false),
                    creatingDirectory: genDir
                )
            }
            activeStagedByDir[dirKey, default: []].insert(generation)
            return NuxStagedGeneration(
                generation: generation,
                etag: etag,
                cacheDirKey: dirKey
            )
        }
    }

    /// Serializes generation check, `current.json` publication, and optional anti-rollback
    /// watermark commit under the per-directory lock:
    /// - A stale refresh whose `expectedCurrentGeneration` no longer matches is discarded
    ///   BEFORE advancing any anti-rollback watermark.
    /// - Writing `current.json` runs BEFORE committing the watermark so a pointer-write
    ///   failure (e.g. read-only / immutable pointer) leaves both the previous cached
    ///   generation and watermark intact and offline-usable.
    /// - If `commitWatermark` subsequently fails, `current.json` is rolled back to the
    ///   previous pointer before the directory lock is released.
    func promoteStagedGeneration(
        _ staged: NuxStagedGeneration,
        in bundleCacheDir: URL,
        expectedCurrentGeneration: String? = nil,
        commitWatermark: (@Sendable () async throws -> Void)? = nil
    ) async throws -> Bool {
        return try await withDirectoryLock(for: staged.cacheDirKey) {
            defer { releaseStagedMarker(staged) }
            let genDir = bundleCacheDir.appendingPathComponent(staged.generation, isDirectory: true)
            let previousPointer = readCurrentLocked(in: bundleCacheDir)
            if let expectedCurrentGeneration, previousPointer?.generation != expectedCurrentGeneration {
                try? FileManager.default.removeItem(at: genDir)
                return false
            }
            do {
                try writePointer(
                    NuxCacheGenerationPointer(generation: staged.generation, etag: staged.etag),
                    in: bundleCacheDir
                )
            } catch {
                // `current.json` was not updated; leave previous cache + watermark untouched.
                try? FileManager.default.removeItem(at: genDir)
                throw error
            }
            if let commitWatermark {
                do {
                    try await commitWatermark()
                } catch {
                    if let previousPointer {
                        try? writePointer(previousPointer, in: bundleCacheDir)
                    } else {
                        try? FileManager.default.removeItem(
                            at: bundleCacheDir.appendingPathComponent("current.json", isDirectory: false)
                        )
                    }
                    try? FileManager.default.removeItem(at: genDir)
                    throw error
                }
            }
            var protected = activeStagedByDir[staged.cacheDirKey] ?? []
            protected.insert(staged.generation)
            pruneOldGenerations(in: bundleCacheDir, keeping: protected)
            return true
        }
    }

    private func releaseStagedMarker(_ staged: NuxStagedGeneration) {
        guard var active = activeStagedByDir[staged.cacheDirKey] else { return }
        active.remove(staged.generation)
        if active.isEmpty {
            activeStagedByDir.removeValue(forKey: staged.cacheDirKey)
        } else {
            activeStagedByDir[staged.cacheDirKey] = active
        }
    }

    func invalidate(in bundleCacheDir: URL, expectedGeneration: String?) async {
        let dirKey = Self.canonicalDirKey(bundleCacheDir)
        await withDirectoryLock(for: dirKey) {
            invalidateLocked(in: bundleCacheDir, expectedGeneration: expectedGeneration)
        }
    }

    private func invalidateLocked(in bundleCacheDir: URL, expectedGeneration: String?) {
        let current = readCurrentLocked(in: bundleCacheDir)
        if let expectedGeneration, let current, current.generation != expectedGeneration {
            try? FileManager.default.removeItem(
                at: bundleCacheDir.appendingPathComponent(expectedGeneration, isDirectory: true)
            )
            return
        }
        try? FileManager.default.removeItem(at: bundleCacheDir.appendingPathComponent("current.json", isDirectory: false))
        if let gen = expectedGeneration ?? current?.generation {
            try? FileManager.default.removeItem(at: bundleCacheDir.appendingPathComponent(gen, isDirectory: true))
        }
    }

    private func writePointer(_ pointer: NuxCacheGenerationPointer, in bundleCacheDir: URL) throws {
        let encoded: Data
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoded = try encoder.encode(pointer)
        } catch {
            throw NuxError.ioError("failed encoding cache pointer: \(error.localizedDescription)")
        }
        try NuxLoader.writeAtomic(
            encoded,
            to: bundleCacheDir.appendingPathComponent("current.json", isDirectory: false),
            creatingDirectory: bundleCacheDir
        )
    }

    private func pruneOldGenerations(in bundleCacheDir: URL, keeping protectedGenerations: Set<String>) {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: bundleCacheDir,
            includingPropertiesForKeys: nil
        ) else {
            return
        }
        for item in items {
            let name = item.lastPathComponent
            if name.hasPrefix("gen-"), !protectedGenerations.contains(name) {
                try? FileManager.default.removeItem(at: item)
            }
        }
    }
}

/// Deduplicates automatic background cache refreshes per remote bundle cache directory
/// across all `NuxLoader` instances sharing a cache root so concurrent callers trigger
/// at most one in-flight network revalidation without delaying cached returns.
private actor NuxBackgroundRefreshCoordinator {
    static let shared = NuxBackgroundRefreshCoordinator()

    private struct Entry {
        let token: UUID
        let cacheRootPath: String
        let task: Task<Void, Never>
    }

    private var entries: [String: Entry] = [:]

    func schedule(
        key: String,
        cacheRootPath: String,
        operation: @escaping @Sendable () async -> Void
    ) {
        guard !Task.isCancelled else { return }
        if entries[key] != nil {
            return
        }
        let token = UUID()
        let task = Task {
            await operation()
            await NuxBackgroundRefreshCoordinator.shared.finish(key: key, token: token)
        }
        entries[key] = Entry(token: token, cacheRootPath: cacheRootPath, task: task)
    }

    private func finish(key: String, token: UUID) {
        if entries[key]?.token == token {
            entries.removeValue(forKey: key)
        }
    }

    func waitForAll(cacheRootPath: String) async {
        while true {
            let matching = entries.values
                .filter { $0.cacheRootPath == cacheRootPath }
                .map(\.task)
            if matching.isEmpty {
                return
            }
            for task in matching {
                await task.value
            }
        }
    }
}

/// Standalone Nux bundle loader supporting app-bundled directories/archives,
/// local filesystem bundles, and developer self-hosted BYO OTA URLs with zero
/// Nuxie Cloud dependency.
public final class NuxLoader: Sendable {
    public static let shared = NuxLoader()

    private let httpClient: NuxStrictHTTPClient
    private let cacheRootURL: URL
    private let mainBundleRootProvider: @Sendable () -> URL
    private let nowProvider: @Sendable () -> Date

    /// Creates a standalone loader with optional custom `URLSessionConfiguration`,
    /// cache directory, and clock (primarily for deterministic testing).
    public init(
        sessionConfiguration: URLSessionConfiguration = .ephemeral,
        cacheDirectory: URL? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.httpClient = NuxStrictHTTPClient(configuration: sessionConfiguration)
        self.cacheRootURL = cacheDirectory ?? Self.defaultCacheDirectory()
        self.mainBundleRootProvider = { Bundle.main.bundleURL }
        self.nowProvider = now
    }

    package init(
        sessionConfiguration: URLSessionConfiguration = .ephemeral,
        cacheDirectory: URL? = nil,
        mainBundleURL: @escaping @Sendable () -> URL,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.httpClient = NuxStrictHTTPClient(configuration: sessionConfiguration)
        self.cacheRootURL = cacheDirectory ?? Self.defaultCacheDirectory()
        self.mainBundleRootProvider = mainBundleURL
        self.nowProvider = now
    }

    private static func defaultCacheDirectory() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("io.nuxie.nux.bundles", isDirectory: true)
    }

    /// Loads and verifies a standalone Nux bundle according to its `NuxBundle`
    /// source and `NuxTrustPolicy`.
    public func load(_ bundle: NuxBundle) async throws -> NuxLoadedBundle {
        try validateTrustPolicy(bundle.trustPolicy)
        emitDevelopmentWarningIfNeeded(bundle.trustPolicy)

        switch bundle {
        case .appBundle(let name, let bundleURL):
            return try await loadAppBundle(named: name, in: bundleURL)
        case .localDirectory(let url, let trust):
            return try await loadLocalDirectory(url: url, trust: trust)
        case .archive(let url, let trust):
            return try await loadLocalArchive(url: url, trust: trust)
        case .remote(let url, let trust, let cache):
            return try await loadRemote(url: url, trust: trust, cache: cache)
        }
    }

    /// Explicitly refreshes a remote bundle from its origin (using `If-None-Match`
    /// when cached) without falling back to stale cache on verification errors.
    public func refresh(_ bundle: NuxBundle) async throws -> NuxLoadedBundle {
        guard case .remote(let url, let trust, _) = bundle else {
            return try await load(bundle)
        }
        try validateTrustPolicy(trust)
        emitDevelopmentWarningIfNeeded(trust)
        return try await loadRemote(url: url, trust: trust, cache: .networkFirstWithFallback, allowFallbackOnNetworkError: false)
    }

    /// Awaits all in-flight automatic background refreshes started by `.cacheFirstThenRefresh` loads
    /// sharing this loader's cache directory.
    package func waitForBackgroundRefreshesForTesting() async {
        await NuxBackgroundRefreshCoordinator.shared.waitForAll(
            cacheRootPath: NuxRemoteCacheCoordinator.canonicalDirKey(cacheRootURL)
        )
    }

    // MARK: - Trust Policy Validation

    private func validateTrustPolicy(_ trust: NuxTrustPolicy) throws {
        if case .signed(let publicKeys, _, _, _, let clockSkewTolerance, _) = trust {
            guard !publicKeys.isEmpty, publicKeys.count <= NuxSignatureVerifier.maxPinnedKeys else {
                throw NuxError.invalidTrustPolicy(
                    "signed trust policy requires 1...\(NuxSignatureVerifier.maxPinnedKeys) pinned public keys"
                )
            }
            guard clockSkewTolerance.isFinite, clockSkewTolerance >= 0 else {
                throw NuxError.invalidTrustPolicy("clockSkewTolerance must be finite and non-negative")
            }
        }
    }

    private func emitDevelopmentWarningIfNeeded(_ trust: NuxTrustPolicy) {
        #if !DEBUG
        if case .development = trust {
            nuxLoaderLogger.fault(
                "SECURITY WARNING: NuxTrustPolicy.development is active in a non-DEBUG build; switch to .appBundle or .signed(...) for production releases."
            )
        }
        #endif
    }

    // MARK: - Tier (b): Immutable App Bundle

    private func loadAppBundle(named name: String, in bundleURL: URL) async throws -> NuxLoadedBundle {
        try NuxBundleManifest.validateRelativePath(name, label: "appBundle.name")

        let mainRoot = mainBundleRootProvider()
        let canonicalMainRoot = try canonicalDirectory(mainRoot)
        let canonicalContainer = try assertInsideImmutableAppBundle(bundleURL, mainBundleRoot: canonicalMainRoot)

        let directTargetURL = try resolveSafePathUnderRoot(
            relativePath: name,
            rootURL: canonicalContainer,
            enforceContainmentIn: canonicalMainRoot
        )

        var isDirectory: ObjCBool = false
        let targetURL: URL
        if FileManager.default.fileExists(atPath: directTargetURL.path, isDirectory: &isDirectory) {
            targetURL = directTargetURL
        } else {
            // Support macOS app bundle layout (`Contents/Resources/<name>`) when caller
            // passed `bundle.bundleURL` directly instead of `bundle.resourceURL`.
            let resourcesTargetURL = try resolveSafePathUnderRoot(
                relativePath: "Contents/Resources/\(name)",
                rootURL: canonicalContainer,
                enforceContainmentIn: canonicalMainRoot
            )
            guard FileManager.default.fileExists(atPath: resourcesTargetURL.path, isDirectory: &isDirectory) else {
                throw NuxError.bundleNotFound("app bundle entry '\(name)' not found inside \(canonicalContainer.path)")
            }
            targetURL = resourcesTargetURL
        }

        if isDirectory.boolValue {
            return try await loadVerifiedDirectory(
                rootURL: targetURL,
                trust: .appBundle,
                immutableRootBoundary: canonicalMainRoot
            )
        } else {
            return try await loadVerifiedArchiveFile(
                fileURL: targetURL,
                trust: .appBundle,
                immutableRootBoundary: canonicalMainRoot
            )
        }
    }

    // MARK: - Local Directory & Local Archive

    private func loadLocalDirectory(url: URL, trust: NuxTrustPolicy) async throws -> NuxLoadedBundle {
        guard url.isFileURL else {
            throw NuxError.invalidURL("localDirectory requires a file:// URL")
        }
        let immutableBoundary: URL?
        if case .appBundle = trust {
            let canonicalMainRoot = try canonicalDirectory(mainBundleRootProvider())
            _ = try assertInsideImmutableAppBundle(url, mainBundleRoot: canonicalMainRoot)
            immutableBoundary = canonicalMainRoot
        } else {
            immutableBoundary = nil
        }

        try rejectSymlinkAtPath(url)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw NuxError.bundleNotFound("local directory not found at \(url.path)")
        }
        let canonicalRoot = url.standardizedFileURL.resolvingSymlinksInPath()
        return try await loadVerifiedDirectory(
            rootURL: canonicalRoot,
            trust: trust,
            immutableRootBoundary: immutableBoundary
        )
    }

    private func loadLocalArchive(url: URL, trust: NuxTrustPolicy) async throws -> NuxLoadedBundle {
        guard url.isFileURL else {
            throw NuxError.invalidURL("archive requires a file:// URL")
        }
        let immutableBoundary: URL?
        if case .appBundle = trust {
            let canonicalMainRoot = try canonicalDirectory(mainBundleRootProvider())
            _ = try assertInsideImmutableAppBundle(url, mainBundleRoot: canonicalMainRoot)
            immutableBoundary = canonicalMainRoot
        } else {
            immutableBoundary = nil
        }

        try rejectSymlinkAtPath(url)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw NuxError.bundleNotFound("local archive file not found at \(url.path)")
        }
        return try await loadVerifiedArchiveFile(
            fileURL: url,
            trust: trust,
            immutableRootBoundary: immutableBoundary
        )
    }

    // MARK: - Verified Directory & Archive Pipelines

    private func loadVerifiedDirectory(
        rootURL: URL,
        trust: NuxTrustPolicy,
        immutableRootBoundary: URL?
    ) async throws -> NuxLoadedBundle {
        let boundary = immutableRootBoundary ?? rootURL
        let manifestURL = try resolveSafePathUnderRoot(
            relativePath: "manifest.json",
            rootURL: rootURL,
            enforceContainmentIn: boundary
        )
        let manifestBytes = try Self.readBoundedLocalFile(
            at: manifestURL,
            maxBytes: NuxBundleManifest.maxManifestBytes,
            label: "manifest.json"
        )
        let sigBytes: Data?
        if trust.requiresSignature {
            let sigURL = try resolveSafePathUnderRoot(
                relativePath: "signature.json",
                rootURL: rootURL,
                enforceContainmentIn: boundary
            )
            guard FileManager.default.fileExists(atPath: sigURL.path) else {
                throw NuxError.missingSignature
            }
            sigBytes = try Self.readBoundedLocalFile(
                at: sigURL,
                maxBytes: NuxSignatureVerifier.maxSignatureBytes,
                label: "signature.json"
            )
        } else {
            sigBytes = nil
        }

        let verified = try await verifyManifestAndPolicy(
            manifestBytes: manifestBytes,
            signatureBytes: sigBytes,
            trust: trust
        )
        let planURL = try resolveSafePathUnderRoot(
            relativePath: verified.manifest.program.key,
            rootURL: rootURL,
            enforceContainmentIn: boundary
        )
        let planBytes = try Self.readBoundedLocalFile(
            at: planURL,
            maxBytes: Int(verified.manifest.program.sizeBytes),
            label: verified.manifest.program.key,
            treatOverflowAsIntegrityMismatch: true
        )
        try verifyPlanBytes(planBytes, expected: verified.manifest.program)

        try await commitAntiRollbackIfNeeded(
            trust: trust,
            manifest: verified.manifest,
            manifestSha256: verified.manifestSha256
        )

        let backing = LocalDirectoryBacking(rootURL: rootURL, containmentBoundary: boundary)
        let byteSource = NuxVerifiedByteSource(
            manifest: verified.manifest,
            trustPolicy: trust,
            backing: backing
        )
        return NuxLoadedBundle(
            manifest: verified.manifest,
            manifestSha256: verified.manifestSha256,
            planBytes: planBytes,
            verifiedSignature: verified.signature,
            trustPolicy: trust,
            byteSource: byteSource
        )
    }

    private func loadVerifiedArchiveFile(
        fileURL: URL,
        trust: NuxTrustPolicy,
        immutableRootBoundary: URL?
    ) async throws -> NuxLoadedBundle {
        if let boundary = immutableRootBoundary {
            _ = try assertInsideImmutableAppBundle(fileURL, mainBundleRoot: boundary)
        }
        try rejectSymlinkAtPath(fileURL)
        let archiveBytes = try Self.readBoundedLocalFile(
            at: fileURL,
            maxBytes: NuxArchiveLimits.defaultMaxArchiveFileBytes,
            label: fileURL.lastPathComponent
        )
        return try await loadVerifiedArchiveBytes(archiveBytes, trust: trust)
    }

    private func loadVerifiedArchiveBytes(
        _ archiveBytes: Data,
        trust: NuxTrustPolicy,
        commitWatermark: Bool = true,
        archiveRecovery: (@Sendable () async throws -> (reader: NuxArchiveReader, manifestSha256: String)?)? = nil
    ) async throws -> NuxLoadedBundle {
        let reader = try NuxArchiveReader(data: archiveBytes)
        let manifestBytes = try reader.readEntry(
            at: "manifest.json",
            maxBytes: NuxBundleManifest.maxManifestBytes
        )
        let sigBytes: Data?
        if trust.requiresSignature {
            guard reader.contains("signature.json") else {
                throw NuxError.missingSignature
            }
            sigBytes = try reader.readEntry(
                at: "signature.json",
                maxBytes: NuxSignatureVerifier.maxSignatureBytes
            )
        } else {
            sigBytes = nil
        }

        let verified = try await verifyManifestAndPolicy(
            manifestBytes: manifestBytes,
            signatureBytes: sigBytes,
            trust: trust
        )
        try validateArchiveEntryInventory(reader: reader, manifest: verified.manifest)

        let planBytes: Data
        do {
            planBytes = try reader.readEntry(
                at: verified.manifest.program.key,
                maxBytes: Int(verified.manifest.program.sizeBytes)
            )
        } catch NuxError.limitExceeded {
            throw NuxError.integrityMismatch(
                path: verified.manifest.program.key,
                reason: "archive entry exceeds declared program sizeBytes (\(verified.manifest.program.sizeBytes))"
            )
        }
        try verifyPlanBytes(planBytes, expected: verified.manifest.program)

        if commitWatermark {
            try await commitAntiRollbackIfNeeded(
                trust: trust,
                manifest: verified.manifest,
                manifestSha256: verified.manifestSha256
            )
        }

        let backing = ArchiveStorageBacking(
            reader: reader,
            expectedManifestSha256: verified.manifestSha256,
            recoverArchive: archiveRecovery
        )
        let byteSource = NuxVerifiedByteSource(
            manifest: verified.manifest,
            trustPolicy: trust,
            backing: backing
        )
        return NuxLoadedBundle(
            manifest: verified.manifest,
            manifestSha256: verified.manifestSha256,
            planBytes: planBytes,
            verifiedSignature: verified.signature,
            trustPolicy: trust,
            byteSource: byteSource
        )
    }

    /// Ensures every archive entry under `sha256/` or `web-dom/` is declared in `manifest.json`
    /// and that every manifest-declared file exists in the archive.
    private func validateArchiveEntryInventory(
        reader: NuxArchiveReader,
        manifest: NuxBundleManifest
    ) throws {
        var declaredKeys: Set<String> = [manifest.program.key]
        for asset in manifest.assets {
            declaredKeys.insert(asset.key)
        }
        for webFile in manifest.webDomFiles {
            declaredKeys.insert(webFile.key)
        }
        for key in declaredKeys {
            guard reader.contains(key) else {
                throw NuxError.invalidArchive("archive missing declared file '\(key)'")
            }
        }
        for path in reader.entryPaths {
            if path == "manifest.json" || path == "signature.json" || declaredKeys.contains(path) {
                continue
            }
            if path.hasPrefix("sha256/") || path.hasPrefix("web-dom/") {
                throw NuxError.invalidArchive("unreferenced file '\(path)' inside archive")
            }
        }
    }

    // MARK: - Tier (c): Remote BYO OTA

    private func loadRemote(
        url: URL,
        trust: NuxTrustPolicy,
        cache: NuxCachePolicy,
        allowFallbackOnNetworkError: Bool = true
    ) async throws -> NuxLoadedBundle {
        if case .appBundle = trust {
            throw NuxError.invalidTrustPolicy(
                "NuxTrustPolicy.appBundle cannot be used for remote URLs; use .signed(...)"
            )
        }
        let scope = try NuxRemoteScope(url: url, trust: trust)
        // Isolate signed vs unsigned remote caches per URL so unsigned/development loads
        // never clobber signed generations (and remain visible to unsigned callers).
        let trustPrefix = trust.requiresSignature ? "signed" : "unsigned"
        let bundleCacheDir = cacheRootURL
            .appendingPathComponent("bundles", isDirectory: true)
            .appendingPathComponent("\(trustPrefix)-\(scope.cacheKey)", isDirectory: true)
        let blobsDir = cacheRootURL.appendingPathComponent("blobs", isDirectory: true)

        if scope.isArchiveURL {
            return try await loadRemoteArchive(
                scope: scope,
                trust: trust,
                cache: cache,
                bundleCacheDir: bundleCacheDir,
                allowFallbackOnNetworkError: allowFallbackOnNetworkError
            )
        } else {
            return try await loadRemoteDirectory(
                scope: scope,
                trust: trust,
                cache: cache,
                bundleCacheDir: bundleCacheDir,
                blobsDir: blobsDir,
                allowFallbackOnNetworkError: allowFallbackOnNetworkError
            )
        }
    }

    private func makeArchiveRecoveryClosure(
        scope: NuxRemoteScope,
        trust: NuxTrustPolicy,
        bundleCacheDir: URL,
        generationBox: NuxGenerationBox,
        allowOnlineRefetch: Bool
    ) -> @Sendable () async throws -> (reader: NuxArchiveReader, manifestSha256: String)? {
        // Retain `self` for the lifetime of the returned `NuxLoadedBundle` so callers
        // using a temporary `NuxLoader` can still recover corrupt cached archives later.
        return {
            await NuxRemoteCacheCoordinator.shared.invalidate(
                in: bundleCacheDir,
                expectedGeneration: generationBox.get()
            )
            guard allowOnlineRefetch else {
                return nil
            }
            let fresh = try await self.httpClient.fetch(
                url: scope.originalURL,
                scope: scope,
                maxBytes: NuxArchiveLimits.defaultMaxArchiveFileBytes,
                ifNoneMatch: nil
            )
            let verified = try await self.loadVerifiedArchiveBytes(
                fresh.data,
                trust: trust,
                commitWatermark: false
            )
            guard let staged = try await NuxRemoteCacheCoordinator.shared.stageArchive(
                fresh.data,
                etag: fresh.etag,
                in: bundleCacheDir
            ) else {
                throw NuxError.ioError("failed staging recovered archive generation")
            }
            _ = try await NuxRemoteCacheCoordinator.shared.promoteStagedGeneration(
                staged,
                in: bundleCacheDir
            ) {
                try await self.commitAntiRollbackIfNeeded(
                    trust: trust,
                    manifest: verified.manifest,
                    manifestSha256: verified.manifestSha256
                )
            }
            generationBox.set(staged.generation)
            let freshReader = try NuxArchiveReader(data: fresh.data)
            return (reader: freshReader, manifestSha256: verified.manifestSha256)
        }
    }

    private func loadRemoteArchive(
        scope: NuxRemoteScope,
        trust: NuxTrustPolicy,
        cache: NuxCachePolicy,
        bundleCacheDir: URL,
        allowFallbackOnNetworkError: Bool
    ) async throws -> NuxLoadedBundle {
        func loadCachedArchive(
            evictOnCorrupt: Bool,
            allowOnlineAssetRecovery: Bool
        ) async throws -> (loaded: NuxLoadedBundle, pointer: NuxCacheGenerationPointer)? {
            guard let snapshot = try await NuxRemoteCacheCoordinator.shared.readArchiveSnapshot(
                in: bundleCacheDir
            ) else {
                return nil
            }
            let generationBox = NuxGenerationBox(snapshot.pointer.generation)
            do {
                let loaded = try await loadVerifiedArchiveBytes(
                    snapshot.archiveBytes,
                    trust: trust,
                    archiveRecovery: makeArchiveRecoveryClosure(
                        scope: scope,
                        trust: trust,
                        bundleCacheDir: bundleCacheDir,
                        generationBox: generationBox,
                        allowOnlineRefetch: allowOnlineAssetRecovery
                    )
                )
                return (loaded, snapshot.pointer)
            } catch let error as NuxError {
                if evictOnCorrupt && Self.isEvictableCacheError(error) {
                    await NuxRemoteCacheCoordinator.shared.invalidate(
                        in: bundleCacheDir,
                        expectedGeneration: snapshot.pointer.generation
                    )
                }
                throw error
            }
        }

        switch cache {
        case .cacheOnly:
            do {
                guard let cached = try await loadCachedArchive(
                    evictOnCorrupt: true,
                    allowOnlineAssetRecovery: false
                ) else {
                    throw NuxError.cacheMiss("no cached archive for \(scope.originalURL.absoluteString)")
                }
                return cached.loaded
            } catch let error as NuxError where Self.isEvictableCacheError(error) {
                throw NuxError.cacheCorrupt("cached archive failed verification and was evicted: \(error.localizedDescription)")
            }

        case .cacheFirstThenRefresh:
            do {
                if let cached = try await loadCachedArchive(
                    evictOnCorrupt: true,
                    allowOnlineAssetRecovery: true
                ) {
                    if !Task.isCancelled {
                        let canonicalBundlePath = NuxRemoteCacheCoordinator.canonicalDirKey(bundleCacheDir)
                        let canonicalCacheRoot = NuxRemoteCacheCoordinator.canonicalDirKey(cacheRootURL)
                        let refreshKey = "archive:\(canonicalBundlePath)"
                        let startingPointer = cached.pointer
                        await NuxBackgroundRefreshCoordinator.shared.schedule(
                            key: refreshKey,
                            cacheRootPath: canonicalCacheRoot
                        ) {
                            let current = await NuxRemoteCacheCoordinator.shared.readCurrent(in: bundleCacheDir)
                            guard current?.generation == startingPointer.generation else {
                                return
                            }
                            do {
                                try await self.refreshRemoteArchiveInBackground(
                                    scope: scope,
                                    trust: trust,
                                    bundleCacheDir: bundleCacheDir,
                                    startingPointer: startingPointer
                                )
                            } catch {
                                nuxLoaderLogger.debug(
                                    "Background archive refresh retained verified cache for key \(bundleCacheDir.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .private)"
                                )
                            }
                        }
                    }
                    return cached.loaded
                }
            } catch let error as NuxError where Self.isStaleOrInvalidCachedBundleError(error) {
                // Corrupt, expired, or policy-stale cached archive; fetch compliant copy from origin.
            }
            return try await fetchAndCacheRemoteArchive(
                scope: scope,
                trust: trust,
                bundleCacheDir: bundleCacheDir,
                cachedPointer: nil
            )

        case .networkFirstWithFallback:
            let existingPointer = await NuxRemoteCacheCoordinator.shared.readCurrent(in: bundleCacheDir)
            do {
                return try await fetchAndCacheRemoteArchive(
                    scope: scope,
                    trust: trust,
                    bundleCacheDir: bundleCacheDir,
                    cachedPointer: existingPointer
                )
            } catch let error as NuxError {
                guard allowFallbackOnNetworkError, Self.isTransientNetworkError(error) else {
                    throw error
                }
                if let cached = try await loadCachedArchive(
                    evictOnCorrupt: true,
                    allowOnlineAssetRecovery: true
                ) {
                    return cached.loaded
                }
                throw error
            }
        }
    }

    private func refreshRemoteArchiveInBackground(
        scope: NuxRemoteScope,
        trust: NuxTrustPolicy,
        bundleCacheDir: URL,
        startingPointer: NuxCacheGenerationPointer
    ) async throws {
        let response = try await httpClient.fetch(
            url: scope.originalURL,
            scope: scope,
            maxBytes: NuxArchiveLimits.defaultMaxArchiveFileBytes,
            ifNoneMatch: startingPointer.etag
        )
        // Short-circuit unchanged 304 responses without re-reading the archive from disk
        // or allocating a second NuxArchiveReader.
        if response.statusCode == 304 {
            return
        }
        let loaded = try await loadVerifiedArchiveBytes(
            response.data,
            trust: trust,
            commitWatermark: false
        )
        guard let staged = try await NuxRemoteCacheCoordinator.shared.stageArchive(
            response.data,
            etag: response.etag,
            in: bundleCacheDir,
            expectedCurrentGeneration: startingPointer.generation
        ) else {
            return
        }
        _ = try await NuxRemoteCacheCoordinator.shared.promoteStagedGeneration(
            staged,
            in: bundleCacheDir,
            expectedCurrentGeneration: startingPointer.generation
        ) {
            try await self.commitAntiRollbackIfNeeded(
                trust: trust,
                manifest: loaded.manifest,
                manifestSha256: loaded.manifestSha256
            )
        }
    }

    private func fetchAndCacheRemoteArchive(
        scope: NuxRemoteScope,
        trust: NuxTrustPolicy,
        bundleCacheDir: URL,
        cachedPointer: NuxCacheGenerationPointer?
    ) async throws -> NuxLoadedBundle {
        let response = try await httpClient.fetch(
            url: scope.originalURL,
            scope: scope,
            maxBytes: NuxArchiveLimits.defaultMaxArchiveFileBytes,
            ifNoneMatch: cachedPointer?.etag
        )
        if response.statusCode == 304, let pointer = cachedPointer {
            do {
                guard let snapshot = try await NuxRemoteCacheCoordinator.shared.readArchiveSnapshot(
                    in: bundleCacheDir,
                    expectedGeneration: pointer.generation
                ) else {
                    // Concurrent publication replaced the generation; refetch unconditionally.
                    return try await fetchAndCacheRemoteArchive(
                        scope: scope,
                        trust: trust,
                        bundleCacheDir: bundleCacheDir,
                        cachedPointer: nil
                    )
                }
                let generationBox = NuxGenerationBox(pointer.generation)
                return try await loadVerifiedArchiveBytes(
                    snapshot.archiveBytes,
                    trust: trust,
                    archiveRecovery: makeArchiveRecoveryClosure(
                        scope: scope,
                        trust: trust,
                        bundleCacheDir: bundleCacheDir,
                        generationBox: generationBox,
                        allowOnlineRefetch: true
                    )
                )
            } catch let error as NuxError where Self.isStaleOrInvalidCachedBundleError(error) || Self.isBundleNotFoundError(error) {
                await NuxRemoteCacheCoordinator.shared.invalidate(
                    in: bundleCacheDir,
                    expectedGeneration: pointer.generation
                )
                return try await fetchAndCacheRemoteArchive(
                    scope: scope,
                    trust: trust,
                    bundleCacheDir: bundleCacheDir,
                    cachedPointer: nil
                )
            }
        }
        let generationBox = NuxGenerationBox(nil)
        // Verify archive BEFORE staging into cache, and stage payload BEFORE advancing
        // the anti-rollback watermark so a disk-write error never locks out offline loads,
        // while keeping `current.json` untouched until watermark commit succeeds.
        let loaded = try await loadVerifiedArchiveBytes(
            response.data,
            trust: trust,
            commitWatermark: false,
            archiveRecovery: makeArchiveRecoveryClosure(
                scope: scope,
                trust: trust,
                bundleCacheDir: bundleCacheDir,
                generationBox: generationBox,
                allowOnlineRefetch: true
            )
        )
        guard let staged = try await NuxRemoteCacheCoordinator.shared.stageArchive(
            response.data,
            etag: response.etag,
            in: bundleCacheDir
        ) else {
            return loaded
        }
        _ = try await NuxRemoteCacheCoordinator.shared.promoteStagedGeneration(
            staged,
            in: bundleCacheDir
        ) {
            try await self.commitAntiRollbackIfNeeded(
                trust: trust,
                manifest: loaded.manifest,
                manifestSha256: loaded.manifestSha256
            )
        }
        generationBox.set(staged.generation)
        return loaded
    }

    private func loadRemoteDirectory(
        scope: NuxRemoteScope,
        trust: NuxTrustPolicy,
        cache: NuxCachePolicy,
        bundleCacheDir: URL,
        blobsDir: URL,
        allowFallbackOnNetworkError: Bool
    ) async throws -> NuxLoadedBundle {
        func loadCachedDirectory(allowRemoteAssetFetch: Bool) async throws -> (loaded: NuxLoadedBundle, pointer: NuxCacheGenerationPointer)? {
            let snapshot: NuxCachedDirectorySnapshot
            do {
                guard let read = try await NuxRemoteCacheCoordinator.shared.readDirectorySnapshot(
                    in: bundleCacheDir,
                    requiresSignature: trust.requiresSignature
                ) else {
                    return nil
                }
                snapshot = read
            } catch let error as NuxError {
                if Self.isEvictableCacheError(error) {
                    await NuxRemoteCacheCoordinator.shared.invalidate(
                        in: bundleCacheDir,
                        expectedGeneration: nil
                    )
                }
                throw error
            }
            do {
                let verified = try await verifyManifestAndPolicy(
                    manifestBytes: snapshot.manifestBytes,
                    signatureBytes: snapshot.signatureBytes,
                    trust: trust
                )
                let planBlobURL = Self.blobURL(in: blobsDir, sha256: verified.manifest.program.sha256)
                guard FileManager.default.fileExists(atPath: planBlobURL.path) else {
                    throw NuxError.cacheMiss("cached plan.bin blob missing")
                }
                let planBytes = try Self.readBoundedLocalFile(
                    at: planBlobURL,
                    maxBytes: Int(verified.manifest.program.sizeBytes),
                    label: verified.manifest.program.key,
                    treatOverflowAsIntegrityMismatch: true
                )
                do {
                    try verifyPlanBytes(planBytes, expected: verified.manifest.program)
                } catch {
                    Self.invalidateBlobIfCorrupt(at: planBlobURL, expectedSha256: verified.manifest.program.sha256)
                    throw error
                }
                try await commitAntiRollbackIfNeeded(
                    trust: trust,
                    manifest: verified.manifest,
                    manifestSha256: verified.manifestSha256
                )
                let backing = RemoteDirectoryBacking(
                    scope: scope,
                    blobsDir: blobsDir,
                    httpClient: allowRemoteAssetFetch ? httpClient : nil
                )
                let byteSource = NuxVerifiedByteSource(
                    manifest: verified.manifest,
                    trustPolicy: trust,
                    backing: backing
                )
                let loaded = NuxLoadedBundle(
                    manifest: verified.manifest,
                    manifestSha256: verified.manifestSha256,
                    planBytes: planBytes,
                    verifiedSignature: verified.signature,
                    trustPolicy: trust,
                    byteSource: byteSource
                )
                return (loaded, snapshot.pointer)
            } catch let error as NuxError {
                if Self.isEvictableCacheError(error) {
                    await NuxRemoteCacheCoordinator.shared.invalidate(
                        in: bundleCacheDir,
                        expectedGeneration: snapshot.pointer.generation
                    )
                }
                throw error
            }
        }

        switch cache {
        case .cacheOnly:
            do {
                guard let cached = try await loadCachedDirectory(allowRemoteAssetFetch: false) else {
                    throw NuxError.cacheMiss("no cached bundle for \(scope.originalURL.absoluteString)")
                }
                return cached.loaded
            } catch let error as NuxError where Self.isEvictableCacheError(error) {
                throw NuxError.cacheCorrupt("cached bundle failed verification and was evicted: \(error.localizedDescription)")
            }

        case .cacheFirstThenRefresh:
            do {
                if let cached = try await loadCachedDirectory(allowRemoteAssetFetch: true) {
                    if !Task.isCancelled {
                        let canonicalBundlePath = NuxRemoteCacheCoordinator.canonicalDirKey(bundleCacheDir)
                        let canonicalCacheRoot = NuxRemoteCacheCoordinator.canonicalDirKey(cacheRootURL)
                        let refreshKey = "dir:\(canonicalBundlePath)"
                        let startingPointer = cached.pointer
                        await NuxBackgroundRefreshCoordinator.shared.schedule(
                            key: refreshKey,
                            cacheRootPath: canonicalCacheRoot
                        ) {
                            let current = await NuxRemoteCacheCoordinator.shared.readCurrent(in: bundleCacheDir)
                            guard current?.generation == startingPointer.generation else {
                                return
                            }
                            do {
                                try await self.refreshRemoteDirectoryInBackground(
                                    scope: scope,
                                    trust: trust,
                                    bundleCacheDir: bundleCacheDir,
                                    blobsDir: blobsDir,
                                    startingPointer: startingPointer
                                )
                            } catch {
                                nuxLoaderLogger.debug(
                                    "Background directory refresh retained verified cache for key \(bundleCacheDir.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .private)"
                                )
                            }
                        }
                    }
                    return cached.loaded
                }
            } catch let error as NuxError where Self.isStaleOrInvalidCachedBundleError(error) || Self.isCacheMissError(error) {
                // Corrupt, expired, stale, or incomplete cached bundle; fetch fresh copy.
            }
            return try await fetchAndCacheRemoteDirectory(
                scope: scope,
                trust: trust,
                bundleCacheDir: bundleCacheDir,
                blobsDir: blobsDir,
                cachedPointer: nil
            )

        case .networkFirstWithFallback:
            let existingPointer = await NuxRemoteCacheCoordinator.shared.readCurrent(in: bundleCacheDir)
            do {
                return try await fetchAndCacheRemoteDirectory(
                    scope: scope,
                    trust: trust,
                    bundleCacheDir: bundleCacheDir,
                    blobsDir: blobsDir,
                    cachedPointer: existingPointer
                )
            } catch let error as NuxError {
                guard allowFallbackOnNetworkError, Self.isTransientNetworkError(error) else {
                    throw error
                }
                // Keep httpClient enabled on fallback so lazy assets can download once connectivity returns.
                if let cached = try await loadCachedDirectory(allowRemoteAssetFetch: true) {
                    return cached.loaded
                }
                throw error
            }
        }
    }

    private func refreshRemoteDirectoryInBackground(
        scope: NuxRemoteScope,
        trust: NuxTrustPolicy,
        bundleCacheDir: URL,
        blobsDir: URL,
        startingPointer: NuxCacheGenerationPointer
    ) async throws {
        let manifestURL = try scope.resolveRelativeFile("manifest.json")
        let manifestResponse = try await httpClient.fetch(
            url: manifestURL,
            scope: scope,
            maxBytes: NuxBundleManifest.maxManifestBytes,
            ifNoneMatch: startingPointer.etag
        )
        if manifestResponse.statusCode == 304 {
            return
        }
        let manifestBytes = manifestResponse.data
        let sigBytes: Data?
        if trust.requiresSignature {
            let sigURL = try scope.resolveRelativeFile("signature.json")
            do {
                let sigResponse = try await httpClient.fetch(
                    url: sigURL,
                    scope: scope,
                    maxBytes: NuxSignatureVerifier.maxSignatureBytes,
                    ifNoneMatch: nil
                )
                sigBytes = sigResponse.data
            } catch NuxError.httpStatus(404, _) {
                throw NuxError.missingSignature
            }
        } else {
            sigBytes = nil
        }
        let verified = try await verifyManifestAndPolicy(
            manifestBytes: manifestBytes,
            signatureBytes: sigBytes,
            trust: trust
        )
        let planBlobURL = Self.blobURL(in: blobsDir, sha256: verified.manifest.program.sha256)
        let planBytes: Data
        if let cachedPlan = Self.tryReadVerifiedBlob(
            at: planBlobURL,
            expectedSize: verified.manifest.program.sizeBytes,
            expectedSha256: verified.manifest.program.sha256
        ) {
            planBytes = cachedPlan
        } else {
            let planURL = try scope.resolveRelativeFile(verified.manifest.program.key)
            let planResponse: NuxHTTPResponse
            do {
                planResponse = try await httpClient.fetch(
                    url: planURL,
                    scope: scope,
                    maxBytes: Int(verified.manifest.program.sizeBytes),
                    ifNoneMatch: nil
                )
            } catch NuxError.limitExceeded {
                throw NuxError.integrityMismatch(
                    path: verified.manifest.program.key,
                    reason: "remote plan.bin exceeds declared sizeBytes (\(verified.manifest.program.sizeBytes))"
                )
            }
            planBytes = planResponse.data
            try verifyPlanBytes(planBytes, expected: verified.manifest.program)
            try Self.writeAtomic(planBytes, to: planBlobURL, creatingDirectory: blobsDir)
        }
        try NuxBundleManifest.validatePlanBinaryHeader(planBytes)

        guard let staged = try await NuxRemoteCacheCoordinator.shared.stageDirectory(
            manifestBytes: manifestBytes,
            signatureBytes: sigBytes,
            etag: manifestResponse.etag,
            in: bundleCacheDir,
            expectedCurrentGeneration: startingPointer.generation
        ) else {
            return
        }
        _ = try await NuxRemoteCacheCoordinator.shared.promoteStagedGeneration(
            staged,
            in: bundleCacheDir,
            expectedCurrentGeneration: startingPointer.generation
        ) {
            try await self.commitAntiRollbackIfNeeded(
                trust: trust,
                manifest: verified.manifest,
                manifestSha256: verified.manifestSha256
            )
        }
    }

    private func fetchAndCacheRemoteDirectory(
        scope: NuxRemoteScope,
        trust: NuxTrustPolicy,
        bundleCacheDir: URL,
        blobsDir: URL,
        cachedPointer: NuxCacheGenerationPointer?
    ) async throws -> NuxLoadedBundle {
        let manifestURL = try scope.resolveRelativeFile("manifest.json")
        let manifestResponse = try await httpClient.fetch(
            url: manifestURL,
            scope: scope,
            maxBytes: NuxBundleManifest.maxManifestBytes,
            ifNoneMatch: cachedPointer?.etag
        )

        let manifestBytes: Data
        let sigBytes: Data?
        let responseETag: String?
        let verified: VerifiedManifestResult

        if manifestResponse.statusCode == 304, let pointer = cachedPointer {
            do {
                guard let snapshot = try await NuxRemoteCacheCoordinator.shared.readDirectorySnapshot(
                    in: bundleCacheDir,
                    requiresSignature: trust.requiresSignature,
                    expectedGeneration: pointer.generation
                ) else {
                    return try await fetchAndCacheRemoteDirectory(
                        scope: scope,
                        trust: trust,
                        bundleCacheDir: bundleCacheDir,
                        blobsDir: blobsDir,
                        cachedPointer: nil
                    )
                }
                manifestBytes = snapshot.manifestBytes
                sigBytes = snapshot.signatureBytes
                responseETag = manifestResponse.etag ?? pointer.etag
                verified = try await verifyManifestAndPolicy(
                    manifestBytes: manifestBytes,
                    signatureBytes: sigBytes,
                    trust: trust
                )
            } catch let error as NuxError where Self.isStaleOrInvalidCachedBundleError(error) || Self.isBundleNotFoundError(error) {
                await NuxRemoteCacheCoordinator.shared.invalidate(
                    in: bundleCacheDir,
                    expectedGeneration: pointer.generation
                )
                return try await fetchAndCacheRemoteDirectory(
                    scope: scope,
                    trust: trust,
                    bundleCacheDir: bundleCacheDir,
                    blobsDir: blobsDir,
                    cachedPointer: nil
                )
            }
        } else {
            manifestBytes = manifestResponse.data
            responseETag = manifestResponse.etag
            if trust.requiresSignature {
                let sigURL = try scope.resolveRelativeFile("signature.json")
                do {
                    let sigResponse = try await httpClient.fetch(
                        url: sigURL,
                        scope: scope,
                        maxBytes: NuxSignatureVerifier.maxSignatureBytes,
                        ifNoneMatch: nil
                    )
                    sigBytes = sigResponse.data
                } catch NuxError.httpStatus(404, _) {
                    throw NuxError.missingSignature
                }
            } else {
                sigBytes = nil
            }
            verified = try await verifyManifestAndPolicy(
                manifestBytes: manifestBytes,
                signatureBytes: sigBytes,
                trust: trust
            )
        }

        // Load or fetch plan.bin, always verifying in-memory size + SHA-256 + PRMP format (33...35) header.
        let planBlobURL = Self.blobURL(in: blobsDir, sha256: verified.manifest.program.sha256)
        let planBytes: Data
        if let cachedPlan = Self.tryReadVerifiedBlob(
            at: planBlobURL,
            expectedSize: verified.manifest.program.sizeBytes,
            expectedSha256: verified.manifest.program.sha256
        ) {
            planBytes = cachedPlan
        } else {
            let planURL = try scope.resolveRelativeFile(verified.manifest.program.key)
            let planResponse: NuxHTTPResponse
            do {
                planResponse = try await httpClient.fetch(
                    url: planURL,
                    scope: scope,
                    maxBytes: Int(verified.manifest.program.sizeBytes),
                    ifNoneMatch: nil
                )
            } catch NuxError.limitExceeded {
                throw NuxError.integrityMismatch(
                    path: verified.manifest.program.key,
                    reason: "remote plan.bin exceeds declared sizeBytes (\(verified.manifest.program.sizeBytes))"
                )
            }
            planBytes = planResponse.data
            try verifyPlanBytes(planBytes, expected: verified.manifest.program)
            try Self.writeAtomic(planBytes, to: planBlobURL, creatingDirectory: blobsDir)
        }
        try NuxBundleManifest.validatePlanBinaryHeader(planBytes)

        // Stage generation BEFORE promoting `current.json` and committing anti-rollback
        // inside the per-directory lock so pointer-write failures never advance the watermark.
        if manifestResponse.statusCode != 304,
           let staged = try await NuxRemoteCacheCoordinator.shared.stageDirectory(
               manifestBytes: manifestBytes,
               signatureBytes: sigBytes,
               etag: responseETag,
               in: bundleCacheDir
           ) {
            _ = try await NuxRemoteCacheCoordinator.shared.promoteStagedGeneration(
                staged,
                in: bundleCacheDir
            ) {
                try await self.commitAntiRollbackIfNeeded(
                    trust: trust,
                    manifest: verified.manifest,
                    manifestSha256: verified.manifestSha256
                )
            }
        } else {
            try await commitAntiRollbackIfNeeded(
                trust: trust,
                manifest: verified.manifest,
                manifestSha256: verified.manifestSha256
            )
        }

        let backing = RemoteDirectoryBacking(
            scope: scope,
            blobsDir: blobsDir,
            httpClient: httpClient
        )
        let byteSource = NuxVerifiedByteSource(
            manifest: verified.manifest,
            trustPolicy: trust,
            backing: backing
        )
        return NuxLoadedBundle(
            manifest: verified.manifest,
            manifestSha256: verified.manifestSha256,
            planBytes: planBytes,
            verifiedSignature: verified.signature,
            trustPolicy: trust,
            byteSource: byteSource
        )
    }

    // MARK: - Verification Pipeline (Verify Signature BEFORE Parsing Manifest)

    private struct VerifiedManifestResult {
        let manifest: NuxBundleManifest
        let manifestSha256: String
        let signature: NuxVerifiedSignature?
    }

    private func verifyManifestAndPolicy(
        manifestBytes: Data,
        signatureBytes: Data?,
        trust: NuxTrustPolicy
    ) async throws -> VerifiedManifestResult {
        let verifiedSig: NuxVerifiedSignature?
        switch trust {
        case .signed(let publicKeys, _, _, _, _, _):
            guard let signatureBytes else {
                throw NuxError.missingSignature
            }
            verifiedSig = try NuxSignatureVerifier.verifyManifestSignature(
                manifestBytes: manifestBytes,
                signatureJSON: signatureBytes,
                pinnedKeys: publicKeys
            )
        case .appBundle, .development, .unsignedRemoteUnsafe:
            verifiedSig = nil
        }

        let manifestSha256 = NuxSignatureVerifier.sha256Hex(manifestBytes)
        let manifest = try NuxBundleManifest.parse(from: manifestBytes)

        switch trust {
        case .signed(let publicKeys, let expectedBundleId, let minimumVersion, let enforceExpiration, let clockSkewTolerance, let antiRollback):
            try manifest.validatePolicy(
                expectedBundleId: expectedBundleId,
                minimumVersion: minimumVersion,
                enforceExpiration: enforceExpiration,
                clockSkewTolerance: clockSkewTolerance,
                now: nowProvider()
            )
            if let antiRollback {
                guard let bundleId = manifest.bundleId, let version = manifest.version else {
                    throw NuxError.invalidManifest(
                        "antiRollback requires both bundleId and version in manifest.json"
                    )
                }
                let storeURL = try antiRollback.storageURL ?? NuxAntiRollbackStore.defaultStorageURL()
                let store = await NuxAntiRollbackRegistry.shared.store(for: storeURL)
                let domain = NuxAntiRollbackStore.trustDomain(
                    configured: antiRollback.trustDomain,
                    pinnedKeys: publicKeys
                )
                try await store.verifyCandidate(
                    trustDomain: domain,
                    bundleId: bundleId,
                    version: version,
                    manifestSha256: manifestSha256
                )
            }
        case .appBundle, .development, .unsignedRemoteUnsafe:
            try manifest.validatePolicy(
                expectedBundleId: nil,
                minimumVersion: nil,
                enforceExpiration: false,
                clockSkewTolerance: 0,
                now: nowProvider()
            )
        }

        return VerifiedManifestResult(
            manifest: manifest,
            manifestSha256: manifestSha256,
            signature: verifiedSig
        )
    }

    private func verifyPlanBytes(_ planBytes: Data, expected: NuxManifestFile) throws {
        guard NuxVerifiedByteSource.verifyInMemory(
            data: planBytes,
            expectedSize: expected.sizeBytes,
            expectedSha256: expected.sha256
        ) else {
            throw NuxError.integrityMismatch(
                path: expected.key,
                reason: "plan.bin failed sizeBytes (\(expected.sizeBytes)) or SHA-256 (\(expected.sha256)) check"
            )
        }
        try NuxBundleManifest.validatePlanBinaryHeader(planBytes)
    }

    private func commitAntiRollbackIfNeeded(
        trust: NuxTrustPolicy,
        manifest: NuxBundleManifest,
        manifestSha256: String
    ) async throws {
        guard case .signed(let publicKeys, _, _, _, _, let antiRollback?) = trust else {
            return
        }
        guard let bundleId = manifest.bundleId, let version = manifest.version else {
            throw NuxError.invalidManifest("antiRollback requires both bundleId and version in manifest.json")
        }
        let storeURL = try antiRollback.storageURL ?? NuxAntiRollbackStore.defaultStorageURL()
        let store = await NuxAntiRollbackRegistry.shared.store(for: storeURL)
        let domain = NuxAntiRollbackStore.trustDomain(
            configured: antiRollback.trustDomain,
            pinnedKeys: publicKeys
        )
        try await store.commit(
            trustDomain: domain,
            bundleId: bundleId,
            version: version,
            manifestSha256: manifestSha256
        )
    }

    // MARK: - Filesystem Boundary, Symlink Defense & Bounded File I/O

    private func canonicalDirectory(_ url: URL) throws -> URL {
        guard url.isFileURL else {
            throw NuxError.invalidURL("expected file URL: \(url.absoluteString)")
        }
        return url.standardizedFileURL.resolvingSymlinksInPath()
    }

    private func assertInsideImmutableAppBundle(_ candidate: URL, mainBundleRoot: URL) throws -> URL {
        guard candidate.isFileURL else {
            throw NuxError.outsideAppBundle("non-file URL cannot reside inside Bundle.main")
        }
        let rawMainRoot = mainBundleRootProvider().standardizedFileURL
        let canonical = candidate.standardizedFileURL.resolvingSymlinksInPath()
        guard Self.isPath(canonical.path, equalToOrInside: mainBundleRoot.path) else {
            throw NuxError.outsideAppBundle("'\(candidate.path)' is outside Bundle.main (\(mainBundleRoot.path))")
        }
        try rejectSymlinksBetween(
            canonicalRoot: mainBundleRoot,
            rawRoot: rawMainRoot,
            target: candidate.standardizedFileURL
        )
        return canonical
    }

    fileprivate static func isPath(_ candidate: String, equalToOrInside root: String) -> Bool {
        let normalizedRoot = root.hasSuffix("/") ? String(root.dropLast()) : root
        if candidate == normalizedRoot {
            return true
        }
        return candidate.hasPrefix(normalizedRoot + "/")
    }

    private func rejectSymlinkAtPath(_ url: URL) throws {
        if Self.isSymbolicLink(atPath: url.path) {
            throw NuxError.symlinkRejected("symbolic link rejected at '\(url.path)'")
        }
    }

    private func rejectSymlinksBetween(canonicalRoot: URL, rawRoot: URL, target: URL) throws {
        let canonicalRootPath = canonicalRoot.path.hasSuffix("/") ? String(canonicalRoot.path.dropLast()) : canonicalRoot.path
        let rawRootPath = rawRoot.path.hasSuffix("/") ? String(rawRoot.path.dropLast()) : rawRoot.path
        let targetPath = target.path

        let suffix: Substring
        if targetPath == canonicalRootPath || targetPath == rawRootPath {
            return
        } else if targetPath.hasPrefix(canonicalRootPath + "/") {
            suffix = targetPath.dropFirst(canonicalRootPath.count + 1)
        } else if targetPath.hasPrefix(rawRootPath + "/") {
            suffix = targetPath.dropFirst(rawRootPath.count + 1)
        } else {
            // Candidate only reached inside Bundle.main via a symlink located outside Bundle.main.
            throw NuxError.symlinkRejected("symbolic link outside Bundle.main rejected at '\(targetPath)'")
        }

        var current = canonicalRoot
        for component in suffix.split(separator: "/") {
            current.appendPathComponent(String(component), isDirectory: false)
            if Self.isSymbolicLink(atPath: current.path) {
                throw NuxError.symlinkRejected("symbolic link component rejected at '\(current.path)'")
            }
        }
    }

    fileprivate static func isSymbolicLink(atPath path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    fileprivate func resolveSafePathUnderRoot(
        relativePath: String,
        rootURL: URL,
        enforceContainmentIn boundaryRoot: URL
    ) throws -> URL {
        try NuxBundleManifest.validateRelativePath(relativePath, label: "path")
        var current = rootURL
        for segment in relativePath.split(separator: "/") {
            current.appendPathComponent(String(segment), isDirectory: false)
            if Self.isSymbolicLink(atPath: current.path) {
                throw NuxError.symlinkRejected("symbolic link rejected at '\(current.path)'")
            }
        }
        let resolved = current.standardizedFileURL.resolvingSymlinksInPath()
        guard Self.isPath(resolved.path, equalToOrInside: rootURL.path),
              Self.isPath(resolved.path, equalToOrInside: boundaryRoot.path) else {
            throw NuxError.outsideAppBundle("'\(relativePath)' resolves outside bundle boundary")
        }
        return resolved
    }

    fileprivate static func readBoundedLocalFile(
        at url: URL,
        maxBytes: Int,
        label: String,
        treatOverflowAsIntegrityMismatch: Bool = false
    ) throws -> Data {
        if isSymbolicLink(atPath: url.path) {
            throw NuxError.symlinkRejected("symbolic link rejected at '\(url.path)'")
        }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        if fd < 0 {
            let err = errno
            if err == ELOOP {
                throw NuxError.symlinkRejected("O_NOFOLLOW rejected symlink at '\(url.path)'")
            }
            if err == ENOENT {
                throw NuxError.bundleNotFound("file not found: '\(label)'")
            }
            throw NuxError.ioError("failed opening '\(label)': \(String(cString: strerror(err)))")
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw NuxError.ioError("failed inspecting '\(label)'")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw NuxError.ioError("'\(label)' is not a regular file")
        }
        if st.st_size < 0 || UInt64(st.st_size) > UInt64(maxBytes) {
            if treatOverflowAsIntegrityMismatch {
                throw NuxError.integrityMismatch(
                    path: label,
                    reason: "file size \(st.st_size) exceeds declared \(maxBytes) bytes"
                )
            }
            throw NuxError.limitExceeded(
                what: label,
                limit: UInt64(maxBytes),
                actual: st.st_size < 0 ? UInt64.max : UInt64(st.st_size)
            )
        }

        var result = Data()
        result.reserveCapacity(Int(st.st_size))
        let chunkSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        while true {
            let bytesRead = read(fd, &buffer, chunkSize)
            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw NuxError.ioError("failed reading '\(label)': \(String(cString: strerror(errno)))")
            }
            if bytesRead == 0 {
                break
            }
            if result.count + bytesRead > maxBytes {
                if treatOverflowAsIntegrityMismatch {
                    throw NuxError.integrityMismatch(
                        path: label,
                        reason: "file stream exceeded declared \(maxBytes) bytes"
                    )
                }
                throw NuxError.limitExceeded(
                    what: label,
                    limit: UInt64(maxBytes),
                    actual: UInt64(result.count + bytesRead)
                )
            }
            result.append(contentsOf: buffer[0..<bytesRead])
        }
        return result
    }

    // MARK: - Cache Helpers

    fileprivate static func blobURL(in blobsDir: URL, sha256: String) -> URL {
        blobsDir.appendingPathComponent(sha256, isDirectory: false)
    }

    fileprivate static func tryReadVerifiedBlob(
        at url: URL,
        expectedSize: UInt64,
        expectedSha256: String
    ) -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        do {
            let data = try readBoundedLocalFile(
                at: url,
                maxBytes: Int(expectedSize),
                label: url.lastPathComponent,
                treatOverflowAsIntegrityMismatch: true
            )
            if NuxVerifiedByteSource.verifyInMemory(
                data: data,
                expectedSize: expectedSize,
                expectedSha256: expectedSha256
            ) {
                return data
            }
        } catch {
            // Fall through to digest-aware eviction.
        }
        invalidateBlobIfCorrupt(at: url, expectedSha256: expectedSha256)
        return nil
    }

    /// Removes a shared content-addressed blob ONLY if it is unreadable or its
    /// actual SHA-256 on disk differs from `expectedSha256`. Preserves valid
    /// blobs when an untrusted/mismatched manifest merely declared a wrong `sizeBytes`.
    fileprivate static func invalidateBlobIfCorrupt(at url: URL, expectedSha256: String) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return
        }
        do {
            let data = try readBoundedLocalFile(
                at: url,
                maxBytes: Int(NuxBundleManifest.maxFileBytes),
                label: url.lastPathComponent
            )
            let actualDigest = NuxSignatureVerifier.sha256Hex(data)
            if NuxSignatureVerifier.utf8Equal(actualDigest, expectedSha256) {
                return
            }
        } catch {
            // Unreadable, oversized, or symlinked blob: evict it.
        }
        try? FileManager.default.removeItem(at: url)
    }

    fileprivate static func writeAtomic(_ data: Data, to fileURL: URL, creatingDirectory dir: URL) throws {
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            throw NuxError.ioError("failed writing cache file '\(fileURL.lastPathComponent)': \(error.localizedDescription)")
        }
    }

    private static func isEvictableCacheError(_ error: NuxError) -> Bool {
        switch error {
        case .invalidArchive, .invalidManifest, .invalidSignature, .missingSignature,
             .integrityMismatch, .limitExceeded, .cacheCorrupt, .expired, .symlinkRejected:
            return true
        default:
            return false
        }
    }

    /// Errors indicating a cached bundle is corrupt, expired, or no longer satisfies
    /// the caller's updated version/bundle/runtime policy, so online modes should
    /// refetch from origin (while still validating the network response strictly).
    private static func isStaleOrInvalidCachedBundleError(_ error: NuxError) -> Bool {
        if isEvictableCacheError(error) { return true }
        switch error {
        case .versionTooLow, .rollbackRejected, .bundleIdMismatch,
             .unsupportedPlanFormat, .unsupportedEngineApi:
            return true
        default:
            return false
        }
    }

    private static func isBundleNotFoundError(_ error: NuxError) -> Bool {
        if case .bundleNotFound = error { return true }
        return false
    }

    private static func isCacheMissError(_ error: NuxError) -> Bool {
        if case .cacheMiss = error { return true }
        return false
    }

    private static func isTransientNetworkError(_ error: NuxError) -> Bool {
        switch error {
        case .offline, .networkError:
            return true
        case .httpStatus(let code, _):
            return code >= 500 || code == 429
        default:
            return false
        }
    }
}

private final class NuxGenerationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    init(_ initial: String?) {
        self.value = initial
    }

    func set(_ generation: String) {
        lock.lock()
        value = generation
        lock.unlock()
    }

    func get() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

// MARK: - Storage Backings

private struct LocalDirectoryBacking: NuxVerifiedStorageBacking {
    let rootURL: URL
    let containmentBoundary: URL

    func readBytes(key: String, expectedSha256: String, expectedSize: UInt64, maxBytes: Int) async throws -> Data {
        try NuxBundleManifest.validateRelativePath(key, label: "asset.key")
        var current = rootURL
        for segment in key.split(separator: "/") {
            current.appendPathComponent(String(segment), isDirectory: false)
            if NuxLoader.isSymbolicLink(atPath: current.path) {
                throw NuxError.symlinkRejected("symbolic link rejected at '\(current.path)'")
            }
        }
        let resolved = current.standardizedFileURL.resolvingSymlinksInPath()
        guard NuxLoader.isPath(resolved.path, equalToOrInside: rootURL.path),
              NuxLoader.isPath(resolved.path, equalToOrInside: containmentBoundary.path) else {
            throw NuxError.outsideAppBundle("asset key '\(key)' resolves outside bundle root")
        }
        return try NuxLoader.readBoundedLocalFile(
            at: resolved,
            maxBytes: maxBytes,
            label: key,
            treatOverflowAsIntegrityMismatch: true
        )
    }
}

private final class ArchiveStorageBacking: NuxVerifiedStorageBacking, @unchecked Sendable {
    private let lock = NSLock()
    private var currentReader: NuxArchiveReader
    private let expectedManifestSha256: String
    private let recoverArchive: (@Sendable () async throws -> (reader: NuxArchiveReader, manifestSha256: String)?)?

    init(
        reader: NuxArchiveReader,
        expectedManifestSha256: String,
        recoverArchive: (@Sendable () async throws -> (reader: NuxArchiveReader, manifestSha256: String)?)?
    ) {
        self.currentReader = reader
        self.expectedManifestSha256 = expectedManifestSha256
        self.recoverArchive = recoverArchive
    }

    private func getReader() -> NuxArchiveReader {
        lock.lock()
        defer { lock.unlock() }
        return currentReader
    }

    private func setReader(_ reader: NuxArchiveReader) {
        lock.lock()
        currentReader = reader
        lock.unlock()
    }

    func readBytes(key: String, expectedSha256: String, expectedSize: UInt64, maxBytes: Int) async throws -> Data {
        let reader = getReader()
        do {
            return try reader.readEntry(at: key, maxBytes: maxBytes)
        } catch NuxError.limitExceeded {
            throw NuxError.integrityMismatch(
                path: key,
                reason: "archive entry exceeds declared sizeBytes (\(expectedSize))"
            )
        }
    }

    func recoverCorruptAsset(
        key: String,
        expectedSha256: String,
        expectedSize: UInt64,
        maxBytes: Int
    ) async throws -> Data? {
        guard let recoverArchive else { return nil }
        guard let recovered = try await recoverArchive() else { return nil }
        let bytes: Data
        do {
            bytes = try recovered.reader.readEntry(at: key, maxBytes: maxBytes)
        } catch NuxError.limitExceeded {
            throw NuxError.integrityMismatch(
                path: key,
                reason: "recovered archive entry exceeds declared sizeBytes (\(expectedSize))"
            )
        }
        // Retain the repaired reader for subsequent reads when it matches this bundle's manifest.
        if NuxSignatureVerifier.utf8Equal(recovered.manifestSha256, expectedManifestSha256) {
            setReader(recovered.reader)
        }
        return bytes
    }
}

private struct RemoteDirectoryBacking: NuxVerifiedStorageBacking {
    let scope: NuxRemoteScope
    let blobsDir: URL
    let httpClient: NuxStrictHTTPClient?

    func readBytes(key: String, expectedSha256: String, expectedSize: UInt64, maxBytes: Int) async throws -> Data {
        let blobURL = NuxLoader.blobURL(in: blobsDir, sha256: expectedSha256)
        if FileManager.default.fileExists(atPath: blobURL.path) {
            return try NuxLoader.readBoundedLocalFile(
                at: blobURL,
                maxBytes: maxBytes,
                label: key,
                treatOverflowAsIntegrityMismatch: true
            )
        }
        return try await fetchAndCache(
            key: key,
            expectedSha256: expectedSha256,
            expectedSize: expectedSize,
            maxBytes: maxBytes,
            blobURL: blobURL
        )
    }

    func recoverCorruptAsset(
        key: String,
        expectedSha256: String,
        expectedSize: UInt64,
        maxBytes: Int
    ) async throws -> Data? {
        let blobURL = NuxLoader.blobURL(in: blobsDir, sha256: expectedSha256)
        NuxLoader.invalidateBlobIfCorrupt(at: blobURL, expectedSha256: expectedSha256)
        guard httpClient != nil else {
            return nil
        }
        return try await fetchAndCache(
            key: key,
            expectedSha256: expectedSha256,
            expectedSize: expectedSize,
            maxBytes: maxBytes,
            blobURL: blobURL
        )
    }

    private func fetchAndCache(
        key: String,
        expectedSha256: String,
        expectedSize: UInt64,
        maxBytes: Int,
        blobURL: URL
    ) async throws -> Data {
        guard let httpClient else {
            throw NuxError.cacheMiss("asset '\(key)' not cached and cacheOnly mode forbids network fetches")
        }
        let url = try scope.resolveRelativeFile(key)
        let response: NuxHTTPResponse
        do {
            response = try await httpClient.fetch(
                url: url,
                scope: scope,
                maxBytes: maxBytes,
                ifNoneMatch: nil
            )
        } catch NuxError.limitExceeded {
            throw NuxError.integrityMismatch(
                path: key,
                reason: "remote asset exceeds declared sizeBytes (\(expectedSize))"
            )
        }
        guard NuxVerifiedByteSource.verifyInMemory(
            data: response.data,
            expectedSize: expectedSize,
            expectedSha256: expectedSha256
        ) else {
            throw NuxError.integrityMismatch(
                path: key,
                reason: "remote asset failed sizeBytes or SHA-256 verification"
            )
        }
        try NuxLoader.writeAtomic(response.data, to: blobURL, creatingDirectory: blobsDir)
        return response.data
    }
}

// MARK: - Strict Same-Origin & Base-Path Containment + Streaming HTTP Fetcher

private struct NuxRemoteScope: Sendable {
    let originalURL: URL
    let scheme: String
    let host: String
    let port: Int
    let baseDirectoryPath: String
    let percentEncodedQuery: String?
    let isArchiveURL: Bool
    let cacheKey: String

    init(url: URL, trust: NuxTrustPolicy) throws {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let rawScheme = components.scheme?.lowercased(),
              let rawHost = components.host?.lowercased(),
              !rawHost.isEmpty else {
            throw NuxError.invalidURL("remote bundle URL must include scheme and host")
        }
        if components.user != nil || components.password != nil {
            throw NuxError.invalidURL("remote bundle URL must not contain embedded credentials")
        }
        let isLoopback = rawHost == "localhost" || rawHost == "127.0.0.1" || rawHost == "::1" || rawHost == "[::1]"
        if rawScheme == "https" {
            // Allowed for all remote trust tiers.
        } else if rawScheme == "http" {
            guard case .development = trust, isLoopback else {
                throw NuxError.invalidURL("remote bundle URL must use HTTPS (HTTP allowed only for loopback in .development)")
            }
        } else {
            throw NuxError.invalidURL("unsupported URL scheme '\(rawScheme)'")
        }

        let effectivePort = components.port ?? (rawScheme == "https" ? 443 : 80)
        let rawEncodedPath = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        guard let normalizedPath = Self.normalizeURLPath(rawEncodedPath) else {
            throw NuxError.invalidURL("remote bundle URL path contains invalid traversal segments")
        }
        let encodedQuery = components.percentEncodedQuery

        let isArchive = normalizedPath.lowercased().hasSuffix(".nux")
        let baseDir: String
        if isArchive {
            if let slashIdx = normalizedPath.lastIndex(of: "/") {
                baseDir = String(normalizedPath[...slashIdx])
            } else {
                baseDir = "/"
            }
        } else {
            baseDir = normalizedPath.hasSuffix("/") ? normalizedPath : (normalizedPath + "/")
        }

        self.originalURL = url
        self.scheme = rawScheme
        self.host = rawHost
        self.port = effectivePort
        self.baseDirectoryPath = baseDir
        self.percentEncodedQuery = encodedQuery
        self.isArchiveURL = isArchive
        let canonicalPathForCacheKey = isArchive ? normalizedPath : baseDir
        let identity = "\(rawScheme)\u{0000}\(rawHost)\u{0000}\(effectivePort)\u{0000}\(canonicalPathForCacheKey)\u{0000}\(encodedQuery ?? "")"
        self.cacheKey = NuxSignatureVerifier.sha256Hex(Data(identity.utf8))
    }

    func resolveRelativeFile(_ relativePath: String) throws -> URL {
        try NuxBundleManifest.validateRelativePath(relativePath, label: "remote.path")
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        let defaultPort = (scheme == "https" ? 443 : 80)
        if port != defaultPort {
            components.port = port
        }
        components.path = baseDirectoryPath + relativePath
        components.percentEncodedQuery = percentEncodedQuery
        guard let resolved = components.url else {
            throw NuxError.invalidURL("could not construct remote URL for '\(relativePath)'")
        }
        try validateTargetURL(resolved)
        return resolved
    }

    func validateTargetURL(_ candidate: URL) throws {
        guard let components = URLComponents(url: candidate, resolvingAgainstBaseURL: true),
              let candidateScheme = components.scheme?.lowercased(),
              let candidateHost = components.host?.lowercased(),
              !candidateHost.isEmpty else {
            throw NuxError.redirectBlocked("redirect target missing scheme or host")
        }
        if components.user != nil || components.password != nil {
            throw NuxError.redirectBlocked("redirect target contains embedded credentials")
        }
        let candidatePort = components.port ?? (candidateScheme == "https" ? 443 : 80)
        guard candidateScheme == scheme else {
            throw NuxError.redirectBlocked(
                "scheme mismatch/downgrade blocked: expected '\(scheme)', got '\(candidateScheme)'"
            )
        }
        guard candidateHost == host, candidatePort == port else {
            throw NuxError.redirectBlocked(
                "cross-origin redirect blocked: expected '\(host):\(port)', got '\(candidateHost):\(candidatePort)'"
            )
        }
        let rawEncodedPath = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        guard let normalizedPath = Self.normalizeURLPath(rawEncodedPath) else {
            throw NuxError.redirectBlocked("redirect path contains invalid traversal or encoded separators")
        }
        guard normalizedPath.hasPrefix(baseDirectoryPath) else {
            throw NuxError.redirectBlocked(
                "redirect path '\(normalizedPath)' escapes base path '\(baseDirectoryPath)'"
            )
        }
    }

    /// Rejects raw or percent-encoded `..`, `.`, `\`, NUL, or `%2f` path confusion
    /// and returns a canonical leading-`/` path.
    private static func normalizeURLPath(_ percentEncodedPath: String) -> String? {
        let lower = percentEncodedPath.lowercased()
        if lower.contains("%2f") || lower.contains("%5c") || lower.contains("%00") || percentEncodedPath.contains("\\") {
            return nil
        }
        guard let decoded = percentEncodedPath.removingPercentEncoding else {
            return nil
        }
        guard !decoded.contains("\0"), !decoded.contains("\\") else {
            return nil
        }
        let leadingSlash = decoded.hasPrefix("/") ? decoded : ("/" + decoded)
        let hadTrailingSlash = leadingSlash.count > 1 && leadingSlash.hasSuffix("/")
        let parts = leadingSlash.split(separator: "/", omittingEmptySubsequences: false)
        var cleaned: [Substring] = []
        for (idx, part) in parts.enumerated() {
            if idx == 0 && part.isEmpty { continue }
            if idx == parts.count - 1 && part.isEmpty { continue }
            if part.isEmpty || part == "." || part == ".." {
                return nil
            }
            cleaned.append(part)
        }
        if cleaned.isEmpty {
            return "/"
        }
        return "/" + cleaned.joined(separator: "/") + (hadTrailingSlash ? "/" : "")
    }
}

private struct NuxHTTPResponse: Sendable {
    let statusCode: Int
    let data: Data
    let etag: String?
}

/// Hardened HTTP client enforcing same-origin + base-path containment on every
/// redirect hop (max 5 hops) and streaming byte ceilings before buffering.
private final class NuxStrictHTTPClient: @unchecked Sendable {
    private let session: URLSession
    private let delegate: Delegate

    init(configuration: URLSessionConfiguration) {
        let copy = (configuration.copy() as? URLSessionConfiguration) ?? .ephemeral
        let delegate = Delegate()
        self.delegate = delegate
        self.session = URLSession(configuration: copy, delegate: delegate, delegateQueue: nil)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    func fetch(
        url: URL,
        scope: NuxRemoteScope,
        maxBytes: Int,
        ifNoneMatch: String?
    ) async throws -> NuxHTTPResponse {
        try scope.validateTargetURL(url)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if #available(iOS 15.0, macOS 12.0, *), url.scheme?.lowercased() == "https" {
            request.assumesHTTP3Capable = true
        }
        if let ifNoneMatch, !ifNoneMatch.isEmpty {
            request.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match")
        }

        let cancelBox = CancelBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                delegate.register(
                    taskIdentifier: task.taskIdentifier,
                    state: TaskState(
                        scope: scope,
                        maxBytes: maxBytes,
                        continuation: continuation
                    )
                )
                if cancelBox.bind(task) {
                    task.resume()
                } else {
                    task.cancel()
                    delegate.completeCancelled(taskIdentifier: task.taskIdentifier)
                }
            }
        } onCancel: {
            cancelBox.cancel()
        }
    }

    private final class CancelBox: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private weak var task: URLSessionDataTask?

        /// Binds `task` and returns `true` if the task should be resumed,
        /// or `false` if cancellation already arrived before binding.
        func bind(_ task: URLSessionDataTask) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            self.task = task
            return !cancelled
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let current = task
            lock.unlock()
            current?.cancel()
        }
    }

    private final class TaskState {
        static let maxRedirectHops = 5

        let scope: NuxRemoteScope
        let maxBytes: Int
        var continuation: CheckedContinuation<NuxHTTPResponse, Error>?
        var redirectHops = 0
        var statusCode = 0
        var etag: String?
        var buffer = Data()
        var failure: NuxError?

        init(
            scope: NuxRemoteScope,
            maxBytes: Int,
            continuation: CheckedContinuation<NuxHTTPResponse, Error>
        ) {
            self.scope = scope
            self.maxBytes = maxBytes
            self.continuation = continuation
        }
    }

    private final class Delegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var tasks: [Int: TaskState] = [:]

        func register(taskIdentifier: Int, state: TaskState) {
            lock.lock()
            tasks[taskIdentifier] = state
            lock.unlock()
        }

        func completeCancelled(taskIdentifier: Int) {
            lock.lock()
            guard let state = tasks.removeValue(forKey: taskIdentifier),
                  let continuation = state.continuation else {
                lock.unlock()
                return
            }
            state.continuation = nil
            lock.unlock()
            continuation.resume(throwing: CancellationError())
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            lock.lock()
            guard let state = tasks[task.taskIdentifier] else {
                lock.unlock()
                completionHandler(nil)
                return
            }
            state.redirectHops += 1
            if state.redirectHops > TaskState.maxRedirectHops {
                state.failure = .redirectBlocked("exceeded maximum redirect hops (\(TaskState.maxRedirectHops))")
                lock.unlock()
                task.cancel()
                completionHandler(nil)
                return
            }
            guard let nextURL = request.url else {
                state.failure = .redirectBlocked("redirect missing target URL")
                lock.unlock()
                task.cancel()
                completionHandler(nil)
                return
            }
            do {
                try state.scope.validateTargetURL(nextURL)
            } catch let error as NuxError {
                state.failure = error
                lock.unlock()
                task.cancel()
                completionHandler(nil)
                return
            } catch {
                state.failure = .redirectBlocked(error.localizedDescription)
                lock.unlock()
                task.cancel()
                completionHandler(nil)
                return
            }
            lock.unlock()
            completionHandler(request)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            lock.lock()
            guard let state = tasks[dataTask.taskIdentifier] else {
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            guard let http = response as? HTTPURLResponse else {
                state.failure = .networkError("non-HTTP response received")
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            state.statusCode = http.statusCode
            state.etag = http.value(forHTTPHeaderField: "ETag")
            if http.statusCode == 304 {
                lock.unlock()
                completionHandler(.allow)
                return
            }
            guard (200...299).contains(http.statusCode) else {
                state.failure = .httpStatus(http.statusCode, HTTPURLResponse.localizedString(forStatusCode: http.statusCode))
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            if http.expectedContentLength > 0 && http.expectedContentLength > Int64(state.maxBytes) {
                state.failure = .limitExceeded(
                    what: "remote response",
                    limit: UInt64(state.maxBytes),
                    actual: UInt64(http.expectedContentLength)
                )
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            lock.unlock()
            completionHandler(.allow)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive data: Data
        ) {
            lock.lock()
            guard let state = tasks[dataTask.taskIdentifier] else {
                lock.unlock()
                return
            }
            if state.failure != nil {
                lock.unlock()
                return
            }
            if state.buffer.count + data.count > state.maxBytes {
                state.failure = .limitExceeded(
                    what: "remote response stream",
                    limit: UInt64(state.maxBytes),
                    actual: UInt64(state.buffer.count + data.count)
                )
                lock.unlock()
                dataTask.cancel()
                return
            }
            state.buffer.append(data)
            lock.unlock()
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didCompleteWithError error: Error?
        ) {
            lock.lock()
            guard let state = tasks.removeValue(forKey: task.taskIdentifier),
                  let continuation = state.continuation else {
                lock.unlock()
                return
            }
            state.continuation = nil
            let failure = state.failure
            let statusCode = state.statusCode
            let data = state.buffer
            let etag = state.etag
            lock.unlock()

            if let failure {
                continuation.resume(throwing: failure)
                return
            }
            if let error {
                if let urlError = error as? URLError {
                    switch urlError.code {
                    case .cancelled:
                        continuation.resume(throwing: CancellationError())
                        return
                    case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
                        continuation.resume(throwing: NuxError.offline(urlError.localizedDescription))
                        return
                    default:
                        break
                    }
                }
                let nsError = error as NSError
                if nsError.domain == NSURLErrorDomain {
                    if nsError.code == NSURLErrorCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if nsError.code == NSURLErrorNotConnectedToInternet
                        || nsError.code == NSURLErrorDataNotAllowed
                        || nsError.code == NSURLErrorInternationalRoamingOff {
                        continuation.resume(throwing: NuxError.offline(error.localizedDescription))
                        return
                    }
                }
                continuation.resume(throwing: NuxError.networkError(error.localizedDescription))
                return
            }
            continuation.resume(returning: NuxHTTPResponse(statusCode: statusCode, data: data, etag: etag))
        }
    }
}
