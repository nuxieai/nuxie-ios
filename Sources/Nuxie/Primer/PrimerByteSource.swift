#if PRIMER_MACHINE_ENABLED && canImport(PrimerMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || PRIMER_MACHINE_SIM_X86_64)
import CryptoKit
import Foundation
import PrimerMachine

/// The bytes of the pictures, fonts, shaders and videos one publication's views draw:
/// each path the views name is the publication's asset of that path, whose
/// file [`PrimerFiles`] fetches and checks once and keeps on the device. A path
/// the publication lists no asset for has no bytes, and a file that cannot be
/// fetched or does not match fails the path; a page that draws a missing
/// picture or font shows the recovery screen, and a missing or unreadable
/// video falls back to its poster. `asking` hears true as a file is asked for
/// and false once that ask is over and its bytes are read, so the record
/// whose page asked owns the fetch until then.
package struct PrimerByteSource: PrimerMachineByteSource {
    package static let supportedVideoContentTypes: Set<String> = [
        "video/mp4",
        "video/quicktime",
        "video/webm",
    ]
    package static let supportedShaderContentType = "application/octet-stream"

    private let publication: PrimerPublication
    private let base: URL
    private let files: PrimerFiles
    private let asking: @MainActor @Sendable (Bool) -> Void

    package init(publication: PrimerPublication, base: URL, files: PrimerFiles,
                 asking: @escaping @MainActor @Sendable (Bool) -> Void) {
        self.publication = publication
        self.base = base
        self.files = files
        self.asking = asking
    }

    package func bytes(for path: String) async throws -> Data {
        guard let asset = publication.assets.first(where: { $0.path == path }) else {
            throw PrimerMachineByteSourceFault.noFile(path)
        }
        if asset.kind == "video" {
            let normalizedType = asset.contentType.lowercased()
            guard Self.supportedVideoContentTypes.contains(normalizedType) else {
                throw PrimerMachineByteSourceFault.unsupportedMediaType(path: path, contentType: asset.contentType)
            }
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

    package func shaderBytes(for path: String) async throws -> Data {
        guard let asset = publication.assets.first(where: { $0.path == path }) else {
            throw PrimerMachineByteSourceFault.noFile(path)
        }
        guard asset.kind == "shader" else {
            throw PrimerMachineByteSourceFault.unexpectedAssetKind(
                path: path,
                expected: "shader",
                actual: asset.kind
            )
        }
        guard asset.contentType.lowercased() == Self.supportedShaderContentType else {
            throw PrimerMachineByteSourceFault.unsupportedMediaType(path: path, contentType: asset.contentType)
        }
        await asking(true)
        do {
            let file = try await files.ensure(
                key: asset.key,
                sha256: asset.sha256,
                sizeBytes: asset.sizeBytes,
                base: base
            )
            let (bytes, digest): (Data, BoundedFileDigest)
            let inspectLimit = max(64 * 1_024 * 1_024, asset.sizeBytes)
            do {
                (bytes, digest) = try BoundedFileIO.read(at: file, maximumBytes: asset.sizeBytes)
            } catch is BoundedFileIOError {
                await files.invalidateIfCorrupt(sha256: asset.sha256, maximumBytes: inspectLimit)
                throw PrimerMachineByteSourceFault.integrityMismatch(path: path)
            }
            // Defense-in-depth re-verification against on-disk tampering of `<dir>/sha256/<hex>`.
            let verifiedDigest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard bytes.count == asset.sizeBytes,
                  digest.byteCount == asset.sizeBytes,
                  digest.sha256 == asset.sha256,
                  verifiedDigest == asset.sha256 else {
                await files.invalidateIfCorrupt(sha256: asset.sha256, maximumBytes: inspectLimit)
                throw PrimerMachineByteSourceFault.integrityMismatch(path: path)
            }
            await asking(false)
            return bytes
        } catch {
            await asking(false)
            throw error
        }
    }
}
#endif
