#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation

/// Where the edge gets the bytes of a file of the Experience's folder that
/// a view shows, as a store is where it performs a call: a host seam the
/// edge asks, and that answers later. The edge asks by the file's path in
/// the folder, the path the views name for it, once at the start for each
/// file the views draw, and again for a file that
/// failed when the person tries again. It opens no page until every one has
/// answered with bytes. It builds no address and holds no connection: where
/// the bytes come from is the source's.
package protocol PrimerMachineByteSource: Sendable {
    /// The bytes of the file at `path` in the Experience's folder
    /// (`assets/hero.png`). A source that has none for it throws: the path
    /// is failed, and a page that draws it shows the recovery screen. A
    /// `URLError` that says the device is offline reads as offline there;
    /// anything else reads as unavailable.
    func bytes(for path: String) async throws -> Data
}

/// Why a byte source gave no bytes.
package enum PrimerMachineByteSourceFault: Error, Equatable, Sendable {
    /// No file of the folder is at this path.
    case noFile(String)
    /// The path names no file inside the folder: a part of it is empty,
    /// `.` or `..`.
    case outsideFolder(String)
    /// The publication listed a media type this host does not accept for the
    /// asset kind (for example, a `video` asset with a non-video media type).
    case unsupportedMediaType(path: String, contentType: String)
}

#endif
