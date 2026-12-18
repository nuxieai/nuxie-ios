#if os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import Foundation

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

    /// The bytes of a compiled shader asset at `path` in the Experience's
    /// folder (`shaders/hero.wgsl`). Production sources override this to
    /// enforce publication shader provenance (asset kind, media type, length,
    /// and SHA-256) before returning bytes; `NuxMachineEdge` keeps
    /// `trustsNativeShaders` fail-closed (`false`) by default for untrusted
    /// sources.
    func shaderBytes(for path: String) async throws -> Data

    /// Optional direct local file URL for disk-backed media assets (such as
    /// videos) so `AVURLAsset` can read straight from the verified cache file
    /// without loading multi-MB media into RAM and rewriting a temporary copy.
    /// Returns `nil` when this source only provides in-memory bytes via
    /// [`bytes(for:)`].
    func fileURL(for path: String) async throws -> URL?
}

package extension NuxMachineByteSource {
    func shaderBytes(for path: String) async throws -> Data {
        try await bytes(for: path)
    }

    func fileURL(for path: String) async throws -> URL? {
        nil
    }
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
