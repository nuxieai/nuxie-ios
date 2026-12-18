import Darwin
import Foundation

/// Why a Nux Experience's file is not on this device.
package enum PrimerFileFault: Error, Equatable, Sendable {
    /// The key names no file under the base: it is empty, absolute, has an
    /// empty, `.` or `..` part, or holds a character other than ASCII
    /// letters, digits, `-`, `_`, `.`, `~` and `/`.
    case unsafeKey(String)
    /// The base is neither `https:`, `http:` nor `file:`.
    case unsupportedBase(String)
}

/// The SHA-256 of every stored file the runner still names, as it last
/// said ([`PrimerFiles.keep(_:)`] asks it of each file as the prune reaches
/// it).
package final class PrimerKeptFiles: @unchecked Sendable {
    private enum Mode {
        case full(named: Set<String>)
        /// While a catalog is incomplete, `baseline` preserves every file that
        /// was already on disk when partial mode began (including shared assets
        /// of omitted experiences across cold restarts) while still pruning
        /// newly-fetched files superseded by later partial updates.
        case partial(named: Set<String>, baseline: Set<String>?)
    }

    private let lock = NSLock()
    private var mode: Mode = .full(named: [])

    package init() {}

    /// The runner names `hashes`, and no other. Once this returns, no
    /// prune removes a file it names, and normal pruning resumes.
    package func name(_ hashes: Set<String>) {
        lock.lock()
        mode = .full(named: hashes)
        lock.unlock()
    }

    /// Names `hashes` for an incomplete catalog: immediately protects all
    /// existing on-disk files (snapshotted once on entry) so omitted experiences'
    /// shared assets survive even across restarts, while later superseded fetches
    /// outside `baseline` and `hashes` are still pruned.
    package func namePartial(_ hashes: Set<String>) {
        lock.lock()
        switch mode {
        case .full:
            mode = .partial(named: hashes, baseline: nil)
        case .partial(_, let existingBaseline):
            mode = .partial(named: hashes, baseline: existingBaseline)
        }
        lock.unlock()
    }

    fileprivate func initializePartialBaselineIfNeeded(_ existingNames: [String]) {
        lock.lock()
        defer { lock.unlock() }
        if case .partial(let named, nil) = mode {
            mode = .partial(named: named, baseline: Set(existingNames))
        }
    }

    /// Remove the file at `place` unless protected by the current pruning mode:
    /// the check and the removal are one step, so a file named while a prune
    /// runs stays.
    fileprivate func removeUnlessNamed(_ sha256: String, at place: URL) {
        lock.lock()
        defer { lock.unlock() }
        switch mode {
        case .full(let named):
            guard !named.contains(sha256) else { return }
        case .partial(let named, let baseline):
            guard let baseline, !named.contains(sha256), !baseline.contains(sha256) else { return }
        }
        try? FileManager.default.removeItem(at: place)
    }
}

/// The stored files of the Nux Experiences on this device: a plan, its views
/// and each picture and font, each named by the SHA-256 of its exact bytes.
///
/// A file is fetched from its key under the base the profile gives (a
/// `file:` base is read from this device), checked against the length and
/// SHA-256 the publication names, and written once, by an atomic rename, to
/// `<directory>/sha256/<hex>`. A file already there is not fetched again.
/// Bytes that do not match are refused and nothing is written. These are the
/// program's files, not a cache: a file stays while a listed publication
/// names it ([`keep(_:)`]).
package actor PrimerFiles {
    private let directory: URL
    private let session: URLSession
    /// A fetch under way and the asks that wait for it.
    private struct Fetch {
        let work: Task<URL, Error>
        var asks: Set<UUID>
    }

    /// The fetch of each file under way, by its SHA-256, so one file is
    /// fetched once however many ask for it. A fetch no ask waits for any
    /// longer is stopped and leaves this list; the last ask returns only
    /// once it has stopped, so whoever asked owns it until then.
    private var fetching: [String: Fetch] = [:]
    /// Closed: nothing more is fetched ([`close()`]).
    private var closed = false

    /// The files under `directory`, fetched with `session`.
    package init(directory: URL, session: URLSession) {
        self.directory = directory
        self.session = session
    }

    /// Where the file with these bytes is on this device, fetched from `key`
    /// under `base` and checked first if it is not there yet. A fetch that
    /// could not reach the server throws the transport's own error (a
    /// `URLError` when the device has no connection). Once the files are
    /// closed, a file not yet there is not fetched: `CancellationError`.
    /// An ask whose task is cancelled no longer keeps the fetch going; once
    /// no ask does, the fetch is stopped, and the next ask fetches afresh.
    /// A cancelled ask still returns only when the fetch has ended, so no
    /// fetch it started runs or writes after it returns.
    package func ensure(key: String, sha256: String, sizeBytes: Int, base: URL) async throws -> URL {
        let destination = place(sha256)
        if FileManager.default.fileExists(atPath: destination.path) { return destination }
        if closed { throw CancellationError() }
        let ask = UUID()
        let work: Task<URL, Error>
        if let running = fetching[sha256] {
            work = running.work
        } else {
            work = try fetch(key: key, base: base, to: destination, sha256: sha256, sizeBytes: sizeBytes)
            fetching[sha256] = Fetch(work: work, asks: [])
        }
        fetching[sha256]?.asks.insert(ask)
        defer { leave(sha256, work, ask, stopping: false) }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            Task { await self.leave(sha256, work, ask, stopping: true) }
        }
    }

    /// The ask `ask` no longer waits for `work`. Once none does, `work`
    /// leaves the list, stopped first when `stopping`.
    private func leave(_ sha256: String, _ work: Task<URL, Error>, _ ask: UUID, stopping: Bool) {
        guard var running = fetching[sha256], running.work == work,
              running.asks.remove(ask) != nil else { return }
        guard running.asks.isEmpty else {
            fetching[sha256] = running
            return
        }
        fetching[sha256] = nil
        if stopping { work.cancel() }
    }

    /// Fetch the file at `key` under `base`, check it, and write it to
    /// `destination`.
    private func fetch(key: String, base: URL, to destination: URL, sha256: String,
                       sizeBytes: Int) throws -> Task<URL, Error> {
        let source = try Self.resolve(key: key, under: base)
        return Task { [directory, session] in
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if source.isFileURL {
                _ = try BoundedFileIO.copyVerified(
                    from: source, to: destination, expectedSize: sizeBytes,
                    expectedSHA256: sha256, maximumBytes: sizeBytes)
            } else {
                let incoming = directory.appendingPathComponent("incoming", isDirectory: true)
                try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
                let download: BoundedHTTPDownload
                do {
                    download = try await BoundedHTTPAcquisition.download(
                        from: source, using: session, maximumBytes: sizeBytes, temporaryDirectory: incoming)
                } catch let failed as BoundedHTTPTransportError {
                    // The transport's own error, so a page's recovery can
                    // tell no connection from anything else.
                    throw failed.underlyingError
                }
                defer { try? FileManager.default.removeItem(at: download.temporaryURL) }
                _ = try BoundedFileIO.promotePreverified(
                    from: download.temporaryURL,
                    to: destination,
                    digest: BoundedFileDigest(byteCount: download.byteCount, sha256: download.sha256),
                    expectedSize: sizeBytes,
                    expectedSHA256: sha256
                )
            }
            return destination
        }
    }

    /// Stop every fetch under way and fetch nothing more: returns once each
    /// has stopped. One already stopped because no ask waits for it is its
    /// last ask's until it ends. What is stored stays.
    package func close() async {
        closed = true
        let running = fetching.values.map(\.work)
        running.forEach { $0.cancel() }
        for fetch in running { _ = await fetch.result }
    }

    /// Remove every stored file whose SHA-256 `kept` does not name as the
    /// prune reaches that file, not when the prune was asked for or began:
    /// a file named since stays. A file still being fetched is left: what
    /// asked for it is kept until its ask returns, and keeps the files
    /// again as it goes.
    package func keep(_ kept: PrimerKeptFiles) {
        let stored = directory.appendingPathComponent("sha256", isDirectory: true)
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: stored.path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            names = []
        } catch {
            if !FileManager.default.fileExists(atPath: stored.path) {
                names = []
            } else {
                // Transient read error while `sha256/` exists: leave partial baseline
                // uninitialized so the next prune retries instead of capturing empty.
                return
            }
        }
        kept.initializePartialBaselineIfNeeded(names)
        for name in names where fetching[name] == nil {
            kept.removeUnlessNamed(name, at: stored.appendingPathComponent(name))
        }
        pruneVideoAliases(kept)
    }

    /// Ensures the verified video file is stored under `sha256/<hex>` and exposes
    /// an extension-preserved hardlink under `video/<hex>.<ext>` so `AVURLAsset`
    /// can read directly from disk without loading multi-MB video bytes into RAM
    /// or rewriting a temporary copy.
    package func ensureVideoFile(
        key: String,
        sha256: String,
        sizeBytes: Int,
        base: URL,
        fileExtension: String
    ) async throws -> URL {
        let stored = try await ensure(key: key, sha256: sha256, sizeBytes: sizeBytes, base: base)
        let ext = Self.sanitizedVideoExtension(fileExtension)
        let videoDir = directory.appendingPathComponent("video", isDirectory: true)
        try FileManager.default.createDirectory(at: videoDir, withIntermediateDirectories: true)
        let alias = videoDir.appendingPathComponent("\(sha256).\(ext)", isDirectory: false)
        if Self.isSameInode(stored, alias) {
            return alias
        }
        // When the filesystem forced a copy fallback (different inode), reuse the
        // existing alias if its on-disk size and SHA-256 still match.
        if FileManager.default.fileExists(atPath: alias.path) {
            do {
                let digest = try BoundedFileIO.inspect(at: alias, maximumBytes: sizeBytes)
                if digest.byteCount == sizeBytes, digest.sha256 == sha256 {
                    return alias
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Corrupt, truncated, or unreadable alias; rebuild atomically below.
            }
        }
        try Task.checkCancellation()
        let tempAlias = videoDir.appendingPathComponent(".\(sha256).\(ext).\(UUID().uuidString).tmp", isDirectory: false)
        var linked = false
        let linkResult = stored.withUnsafeFileSystemRepresentation { sourcePath in
            tempAlias.withUnsafeFileSystemRepresentation { linkPath in
                guard let sourcePath, let linkPath else { return Int32(-1) }
                return Darwin.link(sourcePath, linkPath)
            }
        }
        if linkResult == 0 {
            linked = true
        } else {
            let linkErrno = errno
            if linkErrno == EXDEV || linkErrno == ENOTSUP || linkErrno == EOPNOTSUPP || linkErrno == EPERM {
                try FileManager.default.copyItem(at: stored, to: tempAlias)
                linked = true
            } else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(linkErrno))
            }
        }
        guard linked else {
            throw CocoaError(.fileWriteUnknown)
        }
        let renameResult = tempAlias.withUnsafeFileSystemRepresentation { sourcePath in
            alias.withUnsafeFileSystemRepresentation { destinationPath in
                guard let sourcePath, let destinationPath else { return Int32(-1) }
                return Darwin.rename(sourcePath, destinationPath)
            }
        }
        guard renameResult == 0 else {
            let renameErrno = errno
            try? FileManager.default.removeItem(at: tempAlias)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(renameErrno))
        }
        return alias
    }

    private func pruneVideoAliases(_ kept: PrimerKeptFiles) {
        let videoDir = directory.appendingPathComponent("video", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: videoDir.path) else {
            return
        }
        for name in names {
            let entryURL = videoDir.appendingPathComponent(name)
            if name.hasPrefix(".") {
                // `ensureVideoFile` performs link+rename synchronously on this actor,
                // so any `.tmp` entry observed here is an abandoned temp hardlink
                // left behind by a prior crash.
                if name.hasSuffix(".tmp") {
                    try? FileManager.default.removeItem(at: entryURL)
                }
                continue
            }
            let sha256 = name.split(separator: ".", maxSplits: 1).first.map(String.init) ?? name
            guard fetching[sha256] == nil else { continue }
            kept.removeUnlessNamed(sha256, at: entryURL)
        }
    }

    private static func sanitizedVideoExtension(_ raw: String) -> String {
        let normalized = raw.lowercased()
        return ["mp4", "mov", "m4v", "webm"].contains(normalized) ? normalized : "mp4"
    }

    private static func isSameInode(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let lhsAttrs = try? FileManager.default.attributesOfItem(atPath: lhs.path),
              let rhsAttrs = try? FileManager.default.attributesOfItem(atPath: rhs.path),
              let lhsInode = lhsAttrs[.systemFileNumber] as? NSNumber,
              let rhsInode = rhsAttrs[.systemFileNumber] as? NSNumber,
              let lhsDevice = lhsAttrs[.systemNumber] as? NSNumber,
              let rhsDevice = rhsAttrs[.systemNumber] as? NSNumber else {
            return false
        }
        return lhsDevice == rhsDevice && lhsInode == rhsInode
    }

    /// Remove a stored file only when no fetch is currently writing it and the
    /// on-disk bytes no longer match `sha256`, so a manifest `sizeBytes`
    /// mismatch never evicts a valid content-addressed file needed offline by
    /// another publication, while genuine on-disk corruption is cleared so a
    /// subsequent retry can fetch and verify a fresh copy from `base`.
    package func invalidateIfCorrupt(sha256: String, maximumBytes: Int = 64 * 1_024 * 1_024) {
        guard fetching[sha256] == nil else { return }
        let file = place(sha256)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        if let digest = try? BoundedFileIO.inspect(at: file, maximumBytes: maximumBytes),
           digest.sha256 == sha256 {
            return
        }
        try? FileManager.default.removeItem(at: file)
        let videoDir = directory.appendingPathComponent("video", isDirectory: true)
        if let names = try? FileManager.default.contentsOfDirectory(atPath: videoDir.path) {
            let prefix = "\(sha256)."
            for name in names where name.hasPrefix(prefix) {
                try? FileManager.default.removeItem(at: videoDir.appendingPathComponent(name))
            }
        }
    }

    /// Where the file with this SHA-256 is written.
    package func place(_ sha256: String) -> URL {
        directory.appendingPathComponent("sha256", isDirectory: true).appendingPathComponent(sha256)
    }

    /// The stored file with this SHA-256, read now, or none when it is not
    /// stored.
    package nonisolated func stored(_ sha256: String) -> Data? {
        try? Data(contentsOf: directory.appendingPathComponent("sha256", isDirectory: true)
            .appendingPathComponent(sha256))
    }

    /// The address of `key` under `base`: each part of the key appended in
    /// turn, so the address stays under the base.
    package static func resolve(key: String, under base: URL) throws -> URL {
        guard ["https", "http", "file"].contains(base.scheme?.lowercased() ?? "") else {
            throw PrimerFileFault.unsupportedBase(base.absoluteString)
        }
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~/")
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        guard !key.isEmpty, key.allSatisfy(allowed.contains),
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw PrimerFileFault.unsafeKey(key)
        }
        return parts.reduce(base) { $0.appendingPathComponent(String($1)) }
    }
}
