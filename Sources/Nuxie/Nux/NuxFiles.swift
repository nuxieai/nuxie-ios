import Foundation

/// Why a Nux Experience's file is not on this device.
package enum NuxFileFault: Error, Equatable, Sendable {
    /// The key names no file under the base: it is empty, absolute, has an
    /// empty, `.` or `..` part, or holds a character other than ASCII
    /// letters, digits, `-`, `_`, `.`, `~` and `/`.
    case unsafeKey(String)
    /// The base is neither `https:`, `http:` nor `file:`.
    case unsupportedBase(String)
}

/// The SHA-256 of every stored file the runner still names, as it last
/// said ([`NuxFiles.keep(_:)`] asks it of each file as the prune reaches
/// it).
package final class NuxKeptFiles: @unchecked Sendable {
    private let lock = NSLock()
    private var named: Set<String> = []

    package init() {}

    /// The runner names `hashes`, and no other. Once this returns, no
    /// prune removes a file it names.
    package func name(_ hashes: Set<String>) {
        lock.lock()
        named = hashes
        lock.unlock()
    }

    /// Whether the runner names `sha256` now.
    package func names(_ sha256: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return named.contains(sha256)
    }

    /// Remove the file at `place` unless the runner names `sha256` now:
    /// the check and the removal are one step, so a file named while a
    /// prune runs stays.
    fileprivate func removeUnlessNamed(_ sha256: String, at place: URL) {
        lock.lock()
        defer { lock.unlock() }
        guard !named.contains(sha256) else { return }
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
package actor NuxFiles {
    private let directory: URL
    private let session: URLSession
    /// A fetch under way and the asks that wait for it.
    private struct Fetch {
        let work: Task<URL, Error>
        var asks: Set<UUID>
    }

    /// The fetch of each file under way, by its SHA-256, so one file is
    /// fetched once however many ask for it. A fetch no ask waits for any
    /// longer is stopped and leaves this list.
    private var fetching: [String: Fetch] = [:]
    /// Fetches stopped because no ask waits for them, until they have
    /// stopped: [`close()`] waits for them too.
    private var stopping: Set<Task<URL, Error>> = []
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
    /// An ask whose task is cancelled stops waiting; once no ask waits, the
    /// fetch is stopped, and the next ask fetches afresh.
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
        guard stopping else { return }
        work.cancel()
        self.stopping.insert(work)
        Task {
            _ = await work.result
            self.stopped(work)
        }
    }

    private func stopped(_ work: Task<URL, Error>) {
        stopping.remove(work)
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
                _ = try BoundedFileIO.promoteVerified(
                    from: download.temporaryURL, to: destination, expectedSize: sizeBytes,
                    expectedSHA256: sha256, maximumBytes: sizeBytes)
            }
            return destination
        }
    }

    /// Stop every fetch under way and fetch nothing more: returns once each
    /// has stopped, so none runs or writes after it. What is stored stays.
    package func close() async {
        closed = true
        let running = fetching.values.map(\.work) + stopping
        running.forEach { $0.cancel() }
        for fetch in running { _ = await fetch.result }
    }

    /// Remove every stored file whose SHA-256 `kept` does not name as the
    /// prune reaches that file, not when the prune was asked for or began:
    /// a file named since stays. A file still being fetched is left: the
    /// one that asked for it keeps again once it is in, if what named it is
    /// no longer listed.
    package func keep(_ kept: NuxKeptFiles) {
        let stored = directory.appendingPathComponent("sha256", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: stored.path) else { return }
        for name in names where fetching[name] == nil {
            kept.removeUnlessNamed(name, at: stored.appendingPathComponent(name))
        }
    }

    /// Where the file with this SHA-256 is written.
    package func place(_ sha256: String) -> URL {
        directory.appendingPathComponent("sha256", isDirectory: true).appendingPathComponent(sha256)
    }

    /// The address of `key` under `base`: each part of the key appended in
    /// turn, so the address stays under the base.
    package static func resolve(key: String, under base: URL) throws -> URL {
        guard ["https", "http", "file"].contains(base.scheme?.lowercased() ?? "") else {
            throw NuxFileFault.unsupportedBase(base.absoluteString)
        }
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~/")
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        guard !key.isEmpty, key.allSatisfy(allowed.contains),
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw NuxFileFault.unsafeKey(key)
        }
        return parts.reduce(base) { $0.appendingPathComponent(String($1)) }
    }
}
