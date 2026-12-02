#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import Nuxie

/// The bytes of the pictures and fonts one publication's views draw: each
/// path the views name is the publication's asset of that path, whose file
/// [`NuxFiles`] fetches and checks once and keeps on the device. A path the
/// publication lists no asset for has no bytes, and a file that cannot be
/// fetched or does not match fails the path; a page that draws it shows the
/// recovery screen. Once a file is on the device, `fetched` hears its
/// SHA-256, so the files' owner can let it go if nothing names it by then.
package struct NuxByteSource: NuxieMachineByteSource {
    private let publication: NuxPublication
    private let base: URL
    private let files: NuxFiles
    private let fetched: @MainActor @Sendable (String) -> Void

    package init(publication: NuxPublication, base: URL, files: NuxFiles,
                 fetched: @escaping @MainActor @Sendable (String) -> Void) {
        self.publication = publication
        self.base = base
        self.files = files
        self.fetched = fetched
    }

    package func bytes(for path: String) async throws -> Data {
        guard let asset = publication.assets.first(where: { $0.path == path }) else {
            throw NuxieMachineByteSourceFault.noFile(path)
        }
        let file = try await files.ensure(key: asset.key, sha256: asset.sha256, sizeBytes: asset.sizeBytes,
                                          base: base)
        await fetched(asset.sha256)
        return try Data(contentsOf: file)
    }
}
#endif
