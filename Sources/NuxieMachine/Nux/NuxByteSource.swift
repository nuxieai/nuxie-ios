#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import Nuxie

/// The bytes of the pictures and fonts one publication's views draw: each
/// path the views name is the publication's asset of that path, whose file
/// [`NuxFiles`] fetches and checks once and keeps on the device. A path the
/// publication lists no asset for has no bytes, and a file that cannot be
/// fetched or does not match fails the path; a page that draws it shows the
/// recovery screen. `asking` hears true as a file is asked for and false
/// once that ask is over and its bytes are read, so the record whose page
/// asked owns the fetch until then.
package struct NuxByteSource: NuxieMachineByteSource {
    private let publication: NuxPublication
    private let base: URL
    private let files: NuxFiles
    private let asking: @MainActor @Sendable (Bool) -> Void

    package init(publication: NuxPublication, base: URL, files: NuxFiles,
                 asking: @escaping @MainActor @Sendable (Bool) -> Void) {
        self.publication = publication
        self.base = base
        self.files = files
        self.asking = asking
    }

    package func bytes(for path: String) async throws -> Data {
        guard let asset = publication.assets.first(where: { $0.path == path }) else {
            throw NuxieMachineByteSourceFault.noFile(path)
        }
        await asking(true)
        do {
            let file = try await files.ensure(key: asset.key, sha256: asset.sha256, sizeBytes: asset.sizeBytes,
                                              base: base)
            let bytes = try Data(contentsOf: file)
            await asking(false)
            return bytes
        } catch {
            await asking(false)
            throw error
        }
    }
}
#endif
