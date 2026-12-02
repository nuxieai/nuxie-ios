#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import Nuxie

/// The bytes of the pictures and fonts one publication's views draw: each
/// path the views name is the publication's asset of that path, whose file
/// [`NuxFiles`] fetches and checks once and keeps on the device. A path the
/// publication lists no asset for has no bytes, and a file that cannot be
/// fetched or does not match fails the path; a page that draws it shows the
/// recovery screen.
package struct NuxByteSource: NuxieMachineByteSource {
    private let publication: NuxPublication
    private let base: URL
    private let files: NuxFiles

    package init(publication: NuxPublication, base: URL, files: NuxFiles) {
        self.publication = publication
        self.base = base
        self.files = files
    }

    package func bytes(for path: String) async throws -> Data {
        guard let asset = publication.assets.first(where: { $0.path == path }) else {
            throw NuxieMachineByteSourceFault.noFile(path)
        }
        let file = try await files.ensure(key: asset.key, sha256: asset.sha256, sizeBytes: asset.sizeBytes,
                                          base: base)
        return try Data(contentsOf: file)
    }
}
#endif
