import Foundation

/// Persisted monotonic anti-rollback watermark for a `(trustDomain, bundleId)` pair.
package struct NuxAntiRollbackWatermark: Codable, Equatable, Sendable {
    package let highestVersion: UInt64
    package let manifestSha256: String
}

/// Actor-isolated, cross-process file-locked, atomic persistent store enforcing
/// monotonic version watermarks keyed by `(trustDomain, bundleId) -> (highestVersion, manifestSha256)`.
///
/// Always consults the current persisted state on disk under an advisory file lock
/// (`flock(LOCK_EX)`) so case-insensitive path aliases, multiple `NuxLoader`
/// instances, and separate processes sharing an App Group container observe a
/// single consistent monotonic watermark.
package actor NuxAntiRollbackStore {
    private struct PersistedState: Codable {
        var schema: String = "nux.anti-rollback.v1"
        var watermarks: [String: NuxAntiRollbackWatermark] = [:]
    }

    private let fileURL: URL
    private let lockFileURL: URL

    package init(fileURL: URL) {
        self.fileURL = fileURL
        self.lockFileURL = URL(fileURLWithPath: fileURL.path + ".lock")
    }

    package static func defaultStorageURL() throws -> URL {
        let appSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return appSupport
            .appendingPathComponent("Nux", isDirectory: true)
            .appendingPathComponent("anti-rollback.json", isDirectory: false)
    }

    /// Derives a deterministic trust domain string from pinned public keys when
    /// the caller did not supply an explicit `trustDomain`.
    package static func trustDomain(
        configured: String?,
        pinnedKeys: [NuxPublicKey]
    ) -> String {
        if let configured, !configured.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return configured
        }
        let sortedFingerprints = pinnedKeys.map(\.fingerprintSha256).sorted().joined(separator: ",")
        let digest = NuxSignatureVerifier.sha256Hex(Data(sortedFingerprints.utf8))
        return "keys:\(digest.prefix(32))"
    }

    private func withFileLock<T>(_ body: () throws -> T) throws -> T {
        let parent = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        } catch {
            throw NuxError.ioError("failed creating anti-rollback directory: \(error.localizedDescription)")
        }
        let fd = open(lockFileURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw NuxError.ioError("failed opening anti-rollback lock: \(String(cString: strerror(errno)))")
        }
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw NuxError.ioError("failed locking anti-rollback store: \(String(cString: strerror(errno)))")
        }
        return try body()
    }

    private func readCurrentStateFromDisk() throws -> PersistedState {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return PersistedState()
        }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw NuxError.ioError("failed reading anti-rollback store: \(error.localizedDescription)")
        }
        do {
            return try JSONDecoder().decode(PersistedState.self, from: data)
        } catch {
            throw NuxError.cacheCorrupt("anti-rollback store is corrupt: \(error.localizedDescription)")
        }
    }

    private func compositeKey(trustDomain: String, bundleId: String) -> String {
        "\(trustDomain)\u{0000}\(bundleId)"
    }

    /// Checks a candidate `(bundleId, version, manifestSha256)` against the latest
    /// persisted watermark without advancing it.
    package func verifyCandidate(
        trustDomain: String,
        bundleId: String,
        version: UInt64,
        manifestSha256: String
    ) throws {
        try withFileLock {
            let current = try readCurrentStateFromDisk()
            let key = compositeKey(trustDomain: trustDomain, bundleId: bundleId)
            guard let watermark = current.watermarks[key] else {
                return
            }
            if version < watermark.highestVersion {
                throw NuxError.rollbackRejected(
                    bundleId: bundleId,
                    highestVersion: watermark.highestVersion,
                    candidateVersion: version
                )
            }
            if version == watermark.highestVersion,
               !NuxSignatureVerifier.utf8Equal(watermark.manifestSha256, manifestSha256) {
                throw NuxError.rollbackRejected(
                    bundleId: bundleId,
                    highestVersion: watermark.highestVersion,
                    candidateVersion: version
                )
            }
        }
    }

    /// Re-verifies against the current persisted state under file lock and atomically
    /// advances the watermark ONLY after bundle admission and cache publication succeed.
    package func commit(
        trustDomain: String,
        bundleId: String,
        version: UInt64,
        manifestSha256: String
    ) throws {
        try withFileLock {
            var current = try readCurrentStateFromDisk()
            let key = compositeKey(trustDomain: trustDomain, bundleId: bundleId)
            if let watermark = current.watermarks[key] {
                if version < watermark.highestVersion {
                    throw NuxError.rollbackRejected(
                        bundleId: bundleId,
                        highestVersion: watermark.highestVersion,
                        candidateVersion: version
                    )
                }
                if version == watermark.highestVersion {
                    guard NuxSignatureVerifier.utf8Equal(watermark.manifestSha256, manifestSha256) else {
                        throw NuxError.rollbackRejected(
                            bundleId: bundleId,
                            highestVersion: watermark.highestVersion,
                            candidateVersion: version
                        )
                    }
                    return
                }
            }

            current.watermarks[key] = NuxAntiRollbackWatermark(
                highestVersion: version,
                manifestSha256: manifestSha256
            )
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let encoded = try encoder.encode(current)
                try encoded.write(to: fileURL, options: .atomic)
            } catch {
                throw NuxError.ioError("failed persisting anti-rollback watermark: \(error.localizedDescription)")
            }
        }
    }

    package func watermark(trustDomain: String, bundleId: String) throws -> NuxAntiRollbackWatermark? {
        try withFileLock {
            let current = try readCurrentStateFromDisk()
            return current.watermarks[compositeKey(trustDomain: trustDomain, bundleId: bundleId)]
        }
    }
}
