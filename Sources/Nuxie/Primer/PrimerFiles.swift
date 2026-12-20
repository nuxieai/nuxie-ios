import CryptoKit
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
    private struct Waiter {
        let expectedSize: Int
        let continuation: CheckedContinuation<URL, Error>
    }

    private struct Fetch {
        let id: UUID
        let work: Task<Void, Never>
        let priorityHandle: BoundedHTTPDownloadPriorityHandle
        var waiters: [UUID: Waiter]
    }

    /// The fetch of each file under way, by its SHA-256, so one file is
    /// fetched once however many ask for it. A fetch no ask waits for any
    /// longer is stopped and leaves this list; an inline blob arriving via
    /// `/v1/sync` (`ingestVerifiedBlob`) immediately satisfies every waiting
    /// ask and cancels the slower CDN fetch.
    private var fetching: [String: Fetch] = [:]
    /// Cancelled or superseded fetch workers kept tracked until exit so `close()`
    /// drains every in-flight disk/network task before returning.
    private var drainingTasks: [UUID: Task<Void, Never>] = [:]
    private final class InlineEpochCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt64 = 0

        func current() -> UInt64 {
            lock.withLock { value }
        }

        func next() -> UInt64 {
            lock.withLock {
                value &+= 1
                return value
            }
        }
    }

    /// Monotonic inline-ingestion protection epoch (`nonisolated` read via lock)
    /// paired with hashes newly written by `ingestVerifiedBlob` so a stale prune
    /// queued before the host admits the updated catalog never deletes them.
    private let inlineEpochCounter = InlineEpochCounter()
    private var protectedInlineBlobs: [String: UInt64] = [:]
    /// Hashes whose on-disk bytes under `<directory>/sha256/<hex>` have already
    /// passed full length + SHA-256 verification in the current process, bound
    /// to their POSIX `stat(2)` identity + change timestamps (`st_dev`, `st_ino`,
    /// `st_size`, `st_ctimespec`, `st_mtimespec`) so any in-place modification
    /// immediately invalidates the zero-read video fast path.
    private let verifiedHashesInProcess = VerifiedFileRegistry()
    /// Closed: nothing more is fetched ([`close()`]).
    private var closed = false

    private struct VerifiedFileFingerprint: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
        let size: Int64
        let ctimeSec: Int
        let ctimeNsec: Int
        let mtimeSec: Int
        let mtimeNsec: Int

        static func read(at url: URL) -> Self? {
            url.withUnsafeFileSystemRepresentation { (path: UnsafePointer<CChar>?) -> Self? in
                guard let path else { return nil }
                var st = Darwin.stat()
                let rc: Int32 = stat(path, &st)
                guard rc == 0 else { return nil }
                return Self(
                    device: UInt64(bitPattern: Int64(st.st_dev)),
                    inode: UInt64(st.st_ino),
                    size: Int64(st.st_size),
                    ctimeSec: st.st_ctimespec.tv_sec,
                    ctimeNsec: st.st_ctimespec.tv_nsec,
                    mtimeSec: st.st_mtimespec.tv_sec,
                    mtimeNsec: st.st_mtimespec.tv_nsec
                )
            }
        }
    }

    private final class VerifiedFileRegistry: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: VerifiedFileFingerprint] = [:]

        func record(_ sha256: String, at url: URL) {
            guard let fp = VerifiedFileFingerprint.read(at: url) else { return }
            lock.withLock { entries[sha256] = fp }
        }

        /// Refreshes `ctime` after creating a hardlink alias to an already-verified
        /// canonical file without ever endorsing an unrelated inode or content write.
        func refreshAfterHardlink(_ sha256: String, at url: URL) {
            guard let updated = VerifiedFileFingerprint.read(at: url) else { return }
            lock.withLock {
                guard let existing = entries[sha256],
                      existing.device == updated.device,
                      existing.inode == updated.inode,
                      existing.size == updated.size,
                      existing.mtimeSec == updated.mtimeSec,
                      existing.mtimeNsec == updated.mtimeNsec else {
                    return
                }
                entries[sha256] = updated
            }
        }

        func remove(_ sha256: String) {
            lock.withLock { _ = entries.removeValue(forKey: sha256) }
        }

        func matches(_ sha256: String, fingerprint: VerifiedFileFingerprint) -> Bool {
            lock.withLock { entries[sha256] == fingerprint }
        }
    }

    /// The files under `directory`, fetched with `session`.
    package init(directory: URL, session: URLSession) {
        self.directory = directory
        self.session = session
    }

    /// Current monotonic inline-ingestion epoch, snapshotted by the host when
    /// naming its kept files so `keep(_:inlineEpoch:)` can tell which inline
    /// writes arrived after the catalog being pruned.
    package nonisolated func currentInlineProtectionEpoch() -> UInt64 {
        inlineEpochCounter.current()
    }

    /// Where the file with these bytes is on this device, fetched from `key`
    /// under `base` and checked first if it is not there yet. A fetch that
    /// could not reach the server throws the transport's own error (a
    /// `URLError` when the device has no connection). Once the files are
    /// closed, a file not yet there is not fetched: `CancellationError`.
    /// An ask whose task is cancelled no longer keeps the fetch going; once
    /// no ask does, the fetch is stopped, and the next ask fetches afresh.
    package func ensure(
        key: String,
        sha256: String,
        sizeBytes: Int,
        base: URL,
        repairIfCorrupt: Bool = true,
        priorityHandle: BoundedHTTPDownloadPriorityHandle? = nil,
        waiterID: UUID? = nil
    ) async throws -> URL {
        try Task.checkCancellation()
        let destination = place(sha256)
        if FileManager.default.fileExists(atPath: destination.path) {
            if !repairIfCorrupt {
                return destination
            }
            let inspectLimit = max(64 * 1_024 * 1_024, sizeBytes)
            do {
                let digest = try BoundedFileIO.inspect(at: destination, maximumBytes: sizeBytes)
                if digest.byteCount == sizeBytes && digest.sha256 == sha256 {
                    verifiedHashesInProcess.record(sha256, at: destination)
                    return destination
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Corrupt, unreadable, or oversized relative to `sizeBytes`; inspect
                // up to `inspectLimit` below to distinguish corruption from a valid
                // content-addressed file whose manifest declared a smaller size.
            }
            try Task.checkCancellation()
            invalidateIfCorrupt(sha256: sha256, maximumBytes: inspectLimit)
            try Task.checkCancellation()
            if FileManager.default.fileExists(atPath: destination.path) {
                let actualSize: Int
                do {
                    actualSize = try BoundedFileIO.inspect(at: destination, maximumBytes: inspectLimit).byteCount
                } catch is CancellationError {
                    throw CancellationError()
                } catch BoundedFileIOError.valueExceedsLimit(let actual, _) {
                    actualSize = actual
                } catch {
                    actualSize = -1
                }
                throw BoundedFileVerificationError.sizeMismatch(expected: sizeBytes, actual: actualSize)
            }
        }
        if closed { throw CancellationError() }
        try Task.checkCancellation()
        let ask = waiterID ?? UUID()
        let fetchId: UUID
        if let running = fetching[sha256] {
            if let priorityHandle {
                running.priorityHandle.promote(to: priorityHandle.priority)
            }
            fetchId = running.id
        } else {
            let source = try Self.resolve(key: key, under: base)
            let newId = UUID()
            let effectiveHandle = priorityHandle ?? BoundedHTTPDownloadPriorityHandle()
            let work = startFetchTask(
                fetchId: newId,
                source: source,
                destination: destination,
                sha256: sha256,
                sizeBytes: sizeBytes,
                priorityHandle: effectiveHandle
            )
            fetching[sha256] = Fetch(id: newId, work: work, priorityHandle: effectiveHandle, waiters: [:])
            fetchId = newId
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    cancelWaiter(sha256: sha256, fetchId: fetchId, ask: ask)
                    return
                }
                if hasValidStoredFile(sha256: sha256, expectedSize: sizeBytes) {
                    continuation.resume(returning: destination)
                    cancelWaiter(sha256: sha256, fetchId: fetchId, ask: ask)
                    return
                }
                guard var running = fetching[sha256], running.id == fetchId else {
                    if hasValidStoredFile(sha256: sha256, expectedSize: sizeBytes) {
                        continuation.resume(returning: destination)
                    } else {
                        continuation.resume(throwing: CancellationError())
                    }
                    return
                }
                running.waiters[ask] = Waiter(expectedSize: sizeBytes, continuation: continuation)
                fetching[sha256] = running
            }
        } onCancel: {
            Task { await self.cancelWaiter(sha256: sha256, fetchId: fetchId, ask: ask) }
        }
    }

    private func cancelWaiter(sha256: String, fetchId: UUID, ask: UUID) {
        guard var running = fetching[sha256], running.id == fetchId else { return }
        if let waiter = running.waiters.removeValue(forKey: ask) {
            waiter.continuation.resume(throwing: CancellationError())
        }
        if running.waiters.isEmpty {
            fetching[sha256] = nil
            drainingTasks[running.id] = running.work
            running.work.cancel()
        } else {
            fetching[sha256] = running
        }
    }

    private func isFetchActive(sha256: String, fetchId: UUID) -> Bool {
        fetching[sha256]?.id == fetchId && !closed
    }

    private func completeFetch(
        sha256: String,
        fetchId: UUID,
        result: Result<(url: URL, actualSize: Int), Error>
    ) {
        drainingTasks.removeValue(forKey: fetchId)
        guard let running = fetching[sha256], running.id == fetchId else { return }
        fetching[sha256] = nil
        for waiter in running.waiters.values {
            switch result {
            case .success(let fetched):
                if waiter.expectedSize == fetched.actualSize {
                    waiter.continuation.resume(returning: fetched.url)
                } else {
                    waiter.continuation.resume(
                        throwing: BoundedFileVerificationError.sizeMismatch(
                            expected: waiter.expectedSize,
                            actual: fetched.actualSize
                        )
                    )
                }
            case .failure(let error):
                waiter.continuation.resume(throwing: error)
            }
        }
    }

    /// Promotes the underlying HTTP transfer priority for an in-flight fetch of
    /// `sha256` without cancelling or restarting the transfer, scoped to
    /// `waiterID` when provided so a delayed promotion from a retired fetch can
    /// never elevate a subsequent unrelated transfer for the same SHA-256.
    package func promoteTransferPriority(sha256: String, waiterID: UUID? = nil, to taskPriority: Float) {
        guard let running = fetching[sha256] else { return }
        if let waiterID, running.waiters[waiterID] == nil {
            return
        }
        running.priorityHandle.promote(to: taskPriority)
    }

    /// Fetch the file at `source`, check it, and write it to `destination`.
    private func startFetchTask(
        fetchId: UUID,
        source: URL,
        destination: URL,
        sha256: String,
        sizeBytes: Int,
        priorityHandle: BoundedHTTPDownloadPriorityHandle
    ) -> Task<Void, Never> {
        Task.detached { [self, directory, session] in
            let result: Result<(url: URL, actualSize: Int), Error>
            do {
                try Task.checkCancellation()
                try FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                let incoming = directory.appendingPathComponent("incoming", isDirectory: true)
                try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
                let verifiedSize: Int
                if source.isFileURL {
                    // Stage local copies outside `sha256/` so concurrent `keep(_:)`
                    // pruning can never delete an in-progress temporary file.
                    let staged = incoming.appendingPathComponent(".\(sha256).\(UUID().uuidString).tmp")
                    defer { try? FileManager.default.removeItem(at: staged) }
                    let digest = try BoundedFileIO.copyVerified(
                        from: source, to: staged, expectedSize: sizeBytes,
                        expectedSHA256: sha256, maximumBytes: sizeBytes)
                    try Task.checkCancellation()
                    guard await self.isFetchActive(sha256: sha256, fetchId: fetchId) else {
                        throw CancellationError()
                    }
                    let promoted = try BoundedFileIO.promotePreverified(
                        from: staged,
                        to: destination,
                        digest: digest,
                        expectedSize: sizeBytes,
                        expectedSHA256: sha256
                    )
                    verifiedSize = promoted.byteCount
                } else {
                    let download: BoundedHTTPDownload
                    do {
                        download = try await BoundedHTTPAcquisition.download(
                            from: source,
                            using: session,
                            maximumBytes: sizeBytes,
                            temporaryDirectory: incoming,
                            priorityHandle: priorityHandle
                        )
                    } catch let failed as BoundedHTTPTransportError {
                        // The transport's own error, so a page's recovery can
                        // tell no connection from anything else.
                        throw failed.underlyingError
                    }
                    defer { try? FileManager.default.removeItem(at: download.temporaryURL) }
                    try Task.checkCancellation()
                    guard await self.isFetchActive(sha256: sha256, fetchId: fetchId) else {
                        throw CancellationError()
                    }
                    let digest = try BoundedFileIO.promotePreverified(
                        from: download.temporaryURL,
                        to: destination,
                        digest: BoundedFileDigest(byteCount: download.byteCount, sha256: download.sha256),
                        expectedSize: sizeBytes,
                        expectedSHA256: sha256
                    )
                    verifiedSize = digest.byteCount
                }
                result = .success((url: destination, actualSize: verifiedSize))
                self.verifiedHashesInProcess.record(sha256, at: destination)
            } catch {
                result = .failure(error)
            }
            await self.completeFetch(sha256: sha256, fetchId: fetchId, result: result)
        }
    }

    /// Stop every fetch under way and fetch nothing more: returns once each
    /// has stopped. What is stored stays.
    package func close() async {
        closed = true
        let running = Array(fetching.values)
        fetching.removeAll()
        for fetch in running {
            drainingTasks[fetch.id] = fetch.work
            fetch.work.cancel()
            for waiter in fetch.waiters.values {
                waiter.continuation.resume(throwing: CancellationError())
            }
        }
        while !drainingTasks.isEmpty {
            let pending = Array(drainingTasks.values)
            for task in pending {
                await task.value
            }
        }
    }

    /// Remove every stored file whose SHA-256 `kept` does not name as the
    /// prune reaches that file, not when the prune was asked for or began:
    /// a file named since stays. A file still being fetched or newly ingested
    /// after `inlineEpoch` is left until a newer catalog admission names or
    /// drops it.
    package func keep(_ kept: PrimerKeptFiles, inlineEpoch: UInt64? = nil) {
        let effectiveEpoch = inlineEpoch ?? currentInlineProtectionEpoch()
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
            if name.hasPrefix(".") {
                let embeddedHash = name.dropFirst().split(separator: ".", maxSplits: 1).first.map(String.init)
                if let embeddedHash, fetching[embeddedHash] != nil {
                    continue
                }
                if !drainingTasks.isEmpty {
                    continue
                }
            }
            if let blobEpoch = protectedInlineBlobs[name], blobEpoch > effectiveEpoch {
                continue
            }
            let placeURL = stored.appendingPathComponent(name)
            kept.removeUnlessNamed(name, at: placeURL)
            if !FileManager.default.fileExists(atPath: placeURL.path) {
                verifiedHashesInProcess.remove(name)
            }
        }
        pruneVideoAliases(kept, inlineEpoch: effectiveEpoch)
        protectedInlineBlobs = protectedInlineBlobs.filter { $0.value > effectiveEpoch }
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
        fileExtension: String,
        priorityHandle: BoundedHTTPDownloadPriorityHandle? = nil,
        waiterID: UUID? = nil
    ) async throws -> URL {
        let stored = try await ensure(
            key: key,
            sha256: sha256,
            sizeBytes: sizeBytes,
            base: base,
            priorityHandle: priorityHandle,
            waiterID: waiterID
        )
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
        if Self.isSameInode(stored, alias) {
            verifiedHashesInProcess.refreshAfterHardlink(sha256, at: stored)
        }
        return alias
    }

    private func pruneVideoAliases(_ kept: PrimerKeptFiles, inlineEpoch: UInt64) {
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
            if let blobEpoch = protectedInlineBlobs[sha256], blobEpoch > inlineEpoch {
                continue
            }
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
        guard !Task.isCancelled, fetching[sha256] == nil else { return }
        let file = place(sha256)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let digest = try BoundedFileIO.inspect(at: file, maximumBytes: maximumBytes)
            if digest.sha256 == sha256 {
                return
            }
        } catch is CancellationError {
            // Never treat a cancelled task's read abort as on-disk corruption.
            return
        } catch BoundedFileIOError.valueExceedsLimit {
            // Never evict a potentially valid shared asset above the inspection ceiling.
            return
        } catch {
            // Unreadable or truncated: evict below.
        }
        guard !Task.isCancelled else { return }
        verifiedHashesInProcess.remove(sha256)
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

    /// Lists valid lowercase 64-hex SHA-256 filenames currently cached under
    /// `<directory>/sha256/` without opening or reading file contents, sorted
    /// ascending and capped at `limit`.
    package nonisolated func cachedSha256Hashes(
        limit: Int = SyncBootstrapRequest.maxHaveBlobs
    ) -> [String] {
        guard limit > 0 else { return [] }
        let storedDir = directory.appendingPathComponent("sha256", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: storedDir.path) else {
            return []
        }
        var hashes: [String] = []
        hashes.reserveCapacity(min(names.count, limit))
        for name in names where PrimerPublicationValidation.isValidSHA256(name) {
            hashes.append(name)
        }
        hashes.sort()
        if hashes.count > limit {
            hashes.removeSubrange(limit..<hashes.count)
        }
        return hashes
    }

    /// Returns `true` when `<directory>/sha256/<sha256>` exists and passes both
    /// byte-length and SHA-256 verification.
    package func hasValidStoredFile(sha256: String, expectedSize: Int) -> Bool {
        guard PrimerPublicationValidation.isValidSHA256(sha256), expectedSize >= 0 else {
            return false
        }
        let destination = place(sha256)
        guard FileManager.default.fileExists(atPath: destination.path),
              let digest = try? BoundedFileIO.inspect(at: destination, maximumBytes: expectedSize) else {
            return false
        }
        return digest.byteCount == expectedSize && digest.sha256 == sha256
    }

    /// Returns `true` when `<directory>/sha256/<sha256>` exists and passes both
    /// byte-length and SHA-256 verification, advancing `protectedInlineBlobs` so
    /// a stale queued catalog prune cannot remove the cached hit.
    package func protectVerifiedStoredFile(sha256: String, expectedSize: Int) -> Bool {
        guard hasValidStoredFile(sha256: sha256, expectedSize: expectedSize) else {
            return false
        }
        let nextEpoch = inlineEpochCounter.next()
        protectedInlineBlobs[sha256] = nextEpoch
        verifiedHashesInProcess.record(sha256, at: place(sha256))
        return true
    }

    /// Lightweight synchronous existence check under `<directory>/sha256/`
    /// without opening or reading file bytes.
    package nonisolated func hasStoredFileSync(sha256: String) -> Bool {
        guard PrimerPublicationValidation.isValidSHA256(sha256) else { return false }
        let file = directory.appendingPathComponent("sha256", isDirectory: true)
            .appendingPathComponent(sha256)
        return FileManager.default.fileExists(atPath: file.path)
    }

    /// Atomically persists an inline-delivered blob whose bytes match `expectedSize`
    /// and `sha256` directly into `<directory>/sha256/<sha256>`, protecting it
    /// from any stale queued prune and immediately satisfying any in-flight
    /// `ensure(...)` fetch for the same hash.
    @discardableResult
    package func ingestVerifiedBlob(
        sha256: String,
        bytes: Data,
        expectedSize: Int
    ) throws -> URL {
        guard !closed else { throw CancellationError() }
        guard PrimerPublicationValidation.isValidSHA256(sha256), expectedSize >= 0 else {
            throw BoundedFileVerificationError.sha256Mismatch(expected: sha256, actual: "")
        }
        guard bytes.count == expectedSize else {
            throw BoundedFileVerificationError.sizeMismatch(expected: expectedSize, actual: bytes.count)
        }
        let actualSha256 = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard actualSha256 == sha256 else {
            throw BoundedFileVerificationError.sha256Mismatch(expected: sha256, actual: actualSha256)
        }
        let destination = place(sha256)
        let alreadyValid = FileManager.default.fileExists(atPath: destination.path)
            && (try? BoundedFileIO.inspect(at: destination, maximumBytes: expectedSize))
                .map { $0.byteCount == expectedSize && $0.sha256 == sha256 } == true
        if !alreadyValid {
            let shaDir = destination.deletingLastPathComponent()
            let incomingDir = directory.appendingPathComponent("incoming", isDirectory: true)
            try FileManager.default.createDirectory(at: shaDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: incomingDir, withIntermediateDirectories: true)
            let temporaryURL = incomingDir.appendingPathComponent(".\(sha256).\(UUID().uuidString).tmp")
            defer { try? FileManager.default.removeItem(at: temporaryURL) }
            try bytes.write(to: temporaryURL, options: [])
            _ = try BoundedFileIO.promotePreverified(
                from: temporaryURL,
                to: destination,
                digest: BoundedFileDigest(byteCount: bytes.count, sha256: actualSha256),
                expectedSize: expectedSize,
                expectedSHA256: sha256
            )
        }
        let nextEpoch = inlineEpochCounter.next()
        protectedInlineBlobs[sha256] = nextEpoch
        verifiedHashesInProcess.record(sha256, at: destination)
        if let running = fetching.removeValue(forKey: sha256) {
            drainingTasks[running.id] = running.work
            running.work.cancel()
            for waiter in running.waiters.values {
                if waiter.expectedSize == expectedSize {
                    waiter.continuation.resume(returning: destination)
                } else {
                    waiter.continuation.resume(
                        throwing: BoundedFileVerificationError.sizeMismatch(
                            expected: waiter.expectedSize,
                            actual: expectedSize
                        )
                    )
                }
            }
        }
        return destination
    }

    /// Synchronously reads and verifies `<directory>/sha256/<sha256>` against
    /// `expectedSize` and `sha256`, returning `nil` on cache miss or mismatch.
    package nonisolated func storedVerifiedSync(sha256: String, expectedSize: Int) -> Data? {
        storedVerifiedSyncWithCost(sha256: sha256, expectedSize: expectedSize).data
    }

    /// Synchronously reads and verifies `<directory>/sha256/<sha256>` against
    /// `expectedSize` and `sha256`, also returning the exact byte count read
    /// from disk so callers can charge failed verifications against their
    /// synchronous turn budget.
    package nonisolated func storedVerifiedSyncWithCost(
        sha256: String,
        expectedSize: Int
    ) -> (data: Data?, bytesRead: Int) {
        guard PrimerPublicationValidation.isValidSHA256(sha256), expectedSize >= 0 else {
            return (nil, 0)
        }
        let file = directory.appendingPathComponent("sha256", isDirectory: true)
            .appendingPathComponent(sha256)
        guard FileManager.default.fileExists(atPath: file.path) else {
            return (nil, 0)
        }
        do {
            let result = try BoundedFileIO.read(at: file, maximumBytes: expectedSize)
            guard result.digest.byteCount == expectedSize,
                  result.digest.sha256 == sha256 else {
                return (nil, result.digest.byteCount)
            }
            verifiedHashesInProcess.record(sha256, at: file)
            return (result.data, result.digest.byteCount)
        } catch BoundedFileIOError.valueExceedsLimit {
            return (nil, expectedSize)
        } catch {
            let actualSize = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? 0
            return (nil, min(max(0, actualSize), expectedSize))
        }
    }

    /// Zero-read synchronous lookup for an already-hardlinked video alias under
    /// `<directory>/video/<sha256>.<ext>` whose `stat(2)` identity, size, and
    /// `ctime`/`mtime` timestamps match the canonical file that passed full
    /// SHA-256 verification in this process. Any in-place modification
    /// invalidates the fingerprint and falls back to async verification.
    package nonisolated func cachedVideoAliasURLSync(
        sha256: String,
        expectedSize: Int,
        fileExtension: String
    ) -> URL? {
        guard PrimerPublicationValidation.isValidSHA256(sha256), expectedSize > 0 else {
            return nil
        }
        let stored = directory.appendingPathComponent("sha256", isDirectory: true)
            .appendingPathComponent(sha256)
        let ext = Self.sanitizedVideoExtension(fileExtension)
        let alias = directory.appendingPathComponent("video", isDirectory: true)
            .appendingPathComponent("\(sha256).\(ext)", isDirectory: false)
        guard let storedFP = VerifiedFileFingerprint.read(at: stored),
              let aliasFP = VerifiedFileFingerprint.read(at: alias),
              storedFP == aliasFP,
              storedFP.size == Int64(expectedSize),
              verifiedHashesInProcess.matches(sha256, fingerprint: storedFP) else {
            return nil
        }
        return alias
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
