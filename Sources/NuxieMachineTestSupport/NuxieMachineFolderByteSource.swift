#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import NuxieMachine

/// STAND-IN for a byte source: reads each file from a folder on this
/// device, at its path inside `folder`.
package struct NuxieMachineFolderByteSource: NuxieMachineByteSource {
    package let folder: URL

    package init(folder: URL) {
        self.folder = folder
    }

    package func bytes(for path: String) async throws -> Data {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw NuxieMachineByteSourceFault.outsideFolder(path)
        }
        let file = parts.reduce(folder) { $0.appendingPathComponent($1) }
        do {
            return try Data(contentsOf: file)
        } catch {
            throw NuxieMachineByteSourceFault.noFile(path)
        }
    }
}
#endif
