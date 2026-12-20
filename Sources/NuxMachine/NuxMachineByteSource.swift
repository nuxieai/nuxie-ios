#if os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import Foundation

/// Task-local context binding a single `NuxMachineEdge` asset fetch task to a
/// unique generation ID so cooperative in-place promotions never leak across
/// distinct fetches for the same path.
package enum NuxMachineAssetFetchContext {
    @TaskLocal package static var fetchID: UUID?
}

/// One in-flight fetch promotion target passed to
/// [`NuxMachineByteSource.promoteBatch(_:)`].
package struct NuxMachineAssetPromotion: Sendable {
    package let path: String
    package let fetchID: UUID
    package let priority: NuxMachineAssetPriority

    package init(path: String, fetchID: UUID, priority: NuxMachineAssetPriority) {
        self.path = path
        self.fetchID = fetchID
        self.priority = priority
    }
}

/// Acquisition priority requested by `NuxMachineEdge` for an uncached asset.
package enum NuxMachineAssetPriority: Int, Comparable, Sendable {
    /// Structural blocking assets (`P0`): fonts, scripts, shaders, `.glb` models,
    /// startup audio, and unknown-dimension images required by an active page.
    case critical = 0
    /// Visible progressive assets (`P1`): sized placeholder images and active
    /// video required by an active page.
    case visible = 1
    /// Deferred off-screen assets (`P2`): assets belonging only to separate-page
    /// screens not yet mounted, prefetched strictly behind `P0` and `P1`.
    case prefetch = 2

    package static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Where the edge gets the bytes of a file of the Experience's folder that
/// a view shows, as a store is where it performs a call: a host seam the
/// edge asks, and that answers later. The edge asks by the file's path in
/// the folder, the path the views name for it, once at the start for each
/// file the views draw, and again for a file that
/// failed when the person tries again. It opens no page until every one has
/// answered with bytes. It builds no address and holds no connection: where
/// the bytes come from is the source's.
package protocol NuxMachineByteSource: Sendable {
    /// The bytes of the file at `path` in the Experience's folder
    /// (`assets/hero.png`). A source that has none for it throws: the path
    /// is failed, and a page that draws it shows the recovery screen. A
    /// `URLError` that says the device is offline reads as offline there;
    /// anything else reads as unavailable.
    func bytes(for path: String) async throws -> Data

    /// Priority-aware variant of [`bytes(for:)`]. Defaults to [`bytes(for:)`].
    func bytes(for path: String, priority: NuxMachineAssetPriority) async throws -> Data

    /// The bytes of a compiled shader asset at `path` in the Experience's
    /// folder (`shaders/hero.wgsl`). Production sources override this to
    /// enforce publication shader provenance (asset kind, media type, length,
    /// and SHA-256) before returning bytes; `NuxMachineEdge` keeps
    /// `trustsNativeShaders` fail-closed (`false`) by default for untrusted
    /// sources.
    func shaderBytes(for path: String) async throws -> Data

    /// Priority-aware variant of [`shaderBytes(for:)`]. Defaults to [`shaderBytes(for:)`].
    func shaderBytes(for path: String, priority: NuxMachineAssetPriority) async throws -> Data

    /// Optional direct local file URL for disk-backed media assets (such as
    /// videos) so `AVURLAsset` can read straight from the verified cache file
    /// without loading multi-MB media into RAM and rewriting a temporary copy.
    /// Returns `nil` when this source only provides in-memory bytes via
    /// [`bytes(for:)`].
    func fileURL(for path: String) async throws -> URL?

    /// Priority-aware variant of [`fileURL(for:)`]. Defaults to [`fileURL(for:)`].
    func fileURL(for path: String, priority: NuxMachineAssetPriority) async throws -> URL?

    /// Optional bounded synchronous cache lookup for an already-verified file
    /// on disk (`<= maxBytes`). Returns `nil` on cache miss, oversized asset,
    /// video asset, or verification mismatch so the caller falls back to async
    /// [`bytes(for:priority:)`].
    func cachedBytesSync(for path: String, maxBytes: Int) -> Data?

    /// Like [`cachedBytesSync(for:maxBytes:)`], also returning the exact byte
    /// count read from disk during verification so failed verifications count
    /// against the caller's synchronous turn budget.
    func cachedBytesSyncWithCost(for path: String, maxBytes: Int) -> (data: Data?, bytesRead: Int)

    /// Optional bounded synchronous cache lookup for a verified shader asset
    /// (`<= maxBytes`). Production sources must enforce shader provenance
    /// (kind, media type, length, and SHA-256) before returning bytes.
    func cachedShaderBytesSync(for path: String, maxBytes: Int) -> Data?

    /// Like [`cachedShaderBytesSync(for:maxBytes:)`], also returning the exact
    /// byte count read from disk during verification.
    func cachedShaderBytesSyncWithCost(for path: String, maxBytes: Int) -> (data: Data?, bytesRead: Int)

    /// Optional zero-read synchronous lookup for an already-hardlinked local
    /// media file URL (e.g. `<dir>/video/<sha256>.<ext>`), without reading or
    /// hashing multi-MB video bytes synchronously.
    func cachedFileURLSync(for path: String) -> URL?

    /// Cooperatively promotes an already in-flight fetch for `path` to
    /// `priority` without cancelling an active transfer.
    ///
    /// Returns `true` when this source handles in-place priority promotion on
    /// the existing request (for example `PrimerByteSource` promoting via
    /// `PrimerMediaScheduler` and `PrimerFiles` while keeping the active HTTP
    /// transfer alive). Returns `false` by default for sources without in-place
    /// promotion, instructing the caller to restart at `priority`.
    func promote(for path: String, to priority: NuxMachineAssetPriority) -> Bool

    /// Cooperatively promotes a batch of already in-flight fetches atomically so
    /// every promoted asset in an arriving screen is protected from foreground
    /// preemption before any scheduler preemption pass runs, and each promotion
    /// is scoped to its specific `fetchID`.
    ///
    /// Returns the set of `fetchID`s handled in place; any omitted fetch falls
    /// back to caller-side restart.
    func promoteBatch(_ promotions: [NuxMachineAssetPromotion]) -> Set<UUID>

    /// Retires any unconsumed pending promotion state associated with `fetchID`
    /// once the fetch completes, cancels, or is superseded.
    func retireFetch(fetchID: UUID)
}

package extension NuxMachineByteSource {
    func bytes(for path: String, priority: NuxMachineAssetPriority) async throws -> Data {
        try await bytes(for: path)
    }

    func shaderBytes(for path: String) async throws -> Data {
        try await bytes(for: path)
    }

    func shaderBytes(for path: String, priority: NuxMachineAssetPriority) async throws -> Data {
        try await shaderBytes(for: path)
    }

    func fileURL(for path: String) async throws -> URL? {
        nil
    }

    func fileURL(for path: String, priority: NuxMachineAssetPriority) async throws -> URL? {
        try await fileURL(for: path)
    }

    func cachedBytesSync(for path: String, maxBytes: Int) -> Data? {
        nil
    }

    func cachedBytesSyncWithCost(for path: String, maxBytes: Int) -> (data: Data?, bytesRead: Int) {
        let data = cachedBytesSync(for: path, maxBytes: maxBytes)
        return (data, data?.count ?? 0)
    }

    func cachedShaderBytesSync(for path: String, maxBytes: Int) -> Data? {
        nil
    }

    func cachedShaderBytesSyncWithCost(for path: String, maxBytes: Int) -> (data: Data?, bytesRead: Int) {
        let data = cachedShaderBytesSync(for: path, maxBytes: maxBytes)
        return (data, data?.count ?? 0)
    }

    func cachedFileURLSync(for path: String) -> URL? {
        nil
    }

    func promote(for path: String, to priority: NuxMachineAssetPriority) -> Bool {
        false
    }

    func promoteBatch(_ promotions: [NuxMachineAssetPromotion]) -> Set<UUID> {
        var promoted = Set<UUID>()
        for item in promotions where promote(for: item.path, to: item.priority) {
            promoted.insert(item.fetchID)
        }
        return promoted
    }

    func retireFetch(fetchID: UUID) {}
}

/// Why a byte source gave no bytes.
package enum NuxMachineByteSourceFault: Error, Equatable, Sendable {
    /// No file of the folder is at this path.
    case noFile(String)
    /// The path names no file inside the folder: a part of it is empty,
    /// `.` or `..`.
    case outsideFolder(String)
    /// The publication listed a media type this host does not accept for the
    /// asset kind (for example, a `video` asset with a non-video media type).
    case unsupportedMediaType(path: String, contentType: String)
    /// The publication listed an asset kind other than the one this load
    /// requires (for example, loading a shader from an `image` or `script`
    /// asset).
    case unexpectedAssetKind(path: String, expected: String, actual: String)
    /// The bytes read from storage did not match the publication's declared
    /// length or SHA-256 digest.
    case integrityMismatch(path: String)
}

#endif
