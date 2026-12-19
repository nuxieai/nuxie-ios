#if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import Foundation
import NuxMachine

/// The bytes of the pictures, fonts, shaders and videos one publication's views draw:
/// each path the views name is the publication's asset of that path, whose
/// file [`PrimerFiles`] fetches and checks once and keeps on the device. A path
/// the publication lists no asset for has no bytes, and a file that cannot be
/// fetched or does not match fails the path; a page that draws a missing
/// picture or font shows the recovery screen, and a missing or unreadable
/// video falls back to its poster. `asking` hears true as a file is asked for
/// and false once that ask is over and its bytes are read, so the record
/// whose page asked owns the fetch until then.
package struct PrimerByteSource: NuxMachineByteSource {
    package static let supportedVideoContentTypes: Set<String> = [
        "video/mp4",
        "video/quicktime",
        "video/webm",
    ]
    package static let supportedShaderContentType = "application/octet-stream"

    private let publication: PrimerPublication
    private let base: URL
    private let files: PrimerFiles
    private let scheduler: PrimerMediaScheduler?
    private let asking: @MainActor @Sendable (Bool) -> Void

    package init(publication: PrimerPublication, base: URL, files: PrimerFiles,
                 scheduler: PrimerMediaScheduler? = nil,
                 asking: @escaping @MainActor @Sendable (Bool) -> Void) {
        self.publication = publication
        self.base = base
        self.files = files
        self.scheduler = scheduler
        self.asking = asking
    }

    package func bytes(for path: String) async throws -> Data {
        try await bytes(for: path, priority: .critical)
    }

    package func bytes(for path: String, priority: NuxMachineAssetPriority) async throws -> Data {
        guard let asset = publication.assets.first(where: { $0.path == path }) else {
            throw NuxMachineByteSourceFault.noFile(path)
        }
        if asset.kind == "video" {
            let normalizedType = asset.contentType.lowercased()
            guard Self.supportedVideoContentTypes.contains(normalizedType) else {
                throw NuxMachineByteSourceFault.unsupportedMediaType(path: path, contentType: asset.contentType)
            }
        }
        await asking(true)
        do {
            let mediaPriority = Self.mediaPriority(for: priority)
            let files = files
            let base = base
            let file: URL
            if let scheduler {
                file = try await scheduler.run(key: asset.sha256, priority: mediaPriority) {
                    try await files.ensure(
                        key: asset.key,
                        sha256: asset.sha256,
                        sizeBytes: asset.sizeBytes,
                        base: base
                    )
                }
            } else {
                file = try await files.ensure(
                    key: asset.key,
                    sha256: asset.sha256,
                    sizeBytes: asset.sizeBytes,
                    base: base
                )
            }
            let bytes = try Data(contentsOf: file)
            await asking(false)
            return bytes
        } catch {
            await asking(false)
            throw error
        }
    }

    package func fileURL(for path: String) async throws -> URL? {
        try await fileURL(for: path, priority: .visible)
    }

    package func fileURL(for path: String, priority: NuxMachineAssetPriority) async throws -> URL? {
        guard let asset = publication.assets.first(where: { $0.path == path }) else {
            throw NuxMachineByteSourceFault.noFile(path)
        }
        guard asset.kind == "video" else {
            return nil
        }
        let normalizedType = asset.contentType.lowercased()
        guard Self.supportedVideoContentTypes.contains(normalizedType) else {
            throw NuxMachineByteSourceFault.unsupportedMediaType(path: path, contentType: asset.contentType)
        }
        await asking(true)
        do {
            let mediaPriority = Self.mediaPriority(for: priority)
            let files = files
            let base = base
            let fileExt = Self.videoFileExtension(path: path, contentType: asset.contentType)
            let file: URL
            if let scheduler {
                file = try await scheduler.run(key: asset.sha256, priority: mediaPriority) {
                    try await files.ensureVideoFile(
                        key: asset.key,
                        sha256: asset.sha256,
                        sizeBytes: asset.sizeBytes,
                        base: base,
                        fileExtension: fileExt
                    )
                }
            } else {
                file = try await files.ensureVideoFile(
                    key: asset.key,
                    sha256: asset.sha256,
                    sizeBytes: asset.sizeBytes,
                    base: base,
                    fileExtension: fileExt
                )
            }
            await asking(false)
            return file
        } catch {
            await asking(false)
            throw error
        }
    }

    package func shaderBytes(for path: String) async throws -> Data {
        try await shaderBytes(for: path, priority: .critical)
    }

    package func shaderBytes(for path: String, priority: NuxMachineAssetPriority) async throws -> Data {
        guard let asset = publication.assets.first(where: { $0.path == path }) else {
            throw NuxMachineByteSourceFault.noFile(path)
        }
        guard asset.kind == "shader" else {
            throw NuxMachineByteSourceFault.unexpectedAssetKind(
                path: path,
                expected: "shader",
                actual: asset.kind
            )
        }
        guard asset.contentType.lowercased() == Self.supportedShaderContentType else {
            throw NuxMachineByteSourceFault.unsupportedMediaType(path: path, contentType: asset.contentType)
        }
        await asking(true)
        do {
            let mediaPriority = Self.mediaPriority(for: priority)
            let files = files
            let base = base
            let file: URL
            if let scheduler {
                file = try await scheduler.run(key: asset.sha256, priority: mediaPriority) {
                    try await files.ensure(
                        key: asset.key,
                        sha256: asset.sha256,
                        sizeBytes: asset.sizeBytes,
                        base: base,
                        repairIfCorrupt: false
                    )
                }
            } else {
                file = try await files.ensure(
                    key: asset.key,
                    sha256: asset.sha256,
                    sizeBytes: asset.sizeBytes,
                    base: base,
                    repairIfCorrupt: false
                )
            }
            let (bytes, digest): (Data, BoundedFileDigest)
            let inspectLimit = max(64 * 1_024 * 1_024, asset.sizeBytes)
            do {
                (bytes, digest) = try BoundedFileIO.read(at: file, maximumBytes: asset.sizeBytes)
            } catch is BoundedFileIOError {
                await files.invalidateIfCorrupt(sha256: asset.sha256, maximumBytes: inspectLimit)
                throw NuxMachineByteSourceFault.integrityMismatch(path: path)
            }
            // Single-pass verification against on-disk tampering of `<dir>/sha256/<hex>`:
            // `BoundedFileIO.read` hashes the exact chunks appended into `bytes` on one open handle.
            guard bytes.count == asset.sizeBytes,
                  digest.byteCount == asset.sizeBytes,
                  digest.sha256 == asset.sha256 else {
                await files.invalidateIfCorrupt(sha256: asset.sha256, maximumBytes: inspectLimit)
                throw NuxMachineByteSourceFault.integrityMismatch(path: path)
            }
            await asking(false)
            return bytes
        } catch {
            await asking(false)
            throw error
        }
    }

    package func cachedBytesSync(for path: String, maxBytes: Int) -> Data? {
        cachedBytesSyncWithCost(for: path, maxBytes: maxBytes).data
    }

    package func cachedBytesSyncWithCost(for path: String, maxBytes: Int) -> (data: Data?, bytesRead: Int) {
        guard maxBytes > 0,
              let asset = publication.assets.first(where: { $0.path == path }),
              asset.kind != "video",
              asset.sizeBytes > 0,
              asset.sizeBytes <= maxBytes else {
            return (nil, 0)
        }
        return files.storedVerifiedSyncWithCost(sha256: asset.sha256, expectedSize: asset.sizeBytes)
    }

    package func cachedShaderBytesSync(for path: String, maxBytes: Int) -> Data? {
        cachedShaderBytesSyncWithCost(for: path, maxBytes: maxBytes).data
    }

    package func cachedShaderBytesSyncWithCost(for path: String, maxBytes: Int) -> (data: Data?, bytesRead: Int) {
        guard maxBytes > 0,
              let asset = publication.assets.first(where: { $0.path == path }),
              asset.kind == "shader",
              asset.contentType.lowercased() == Self.supportedShaderContentType,
              asset.sizeBytes > 0,
              asset.sizeBytes <= maxBytes else {
            return (nil, 0)
        }
        return files.storedVerifiedSyncWithCost(sha256: asset.sha256, expectedSize: asset.sizeBytes)
    }

    package func cachedFileURLSync(for path: String) -> URL? {
        guard let asset = publication.assets.first(where: { $0.path == path }),
              asset.kind == "video",
              Self.supportedVideoContentTypes.contains(asset.contentType.lowercased()) else {
            return nil
        }
        return files.cachedVideoAliasURLSync(
            sha256: asset.sha256,
            expectedSize: asset.sizeBytes,
            fileExtension: Self.videoFileExtension(path: path, contentType: asset.contentType)
        )
    }

    private static func mediaPriority(for priority: NuxMachineAssetPriority) -> PrimerMediaPriority {
        switch priority {
        case .critical: .critical
        case .visible: .visible
        case .prefetch: .prefetch
        }
    }

    private static func videoFileExtension(path: String, contentType: String) -> String {
        let pathExt = URL(fileURLWithPath: path).pathExtension.lowercased()
        if ["mp4", "mov", "m4v", "webm"].contains(pathExt) {
            return pathExt
        }
        switch contentType.lowercased() {
        case "video/quicktime": return "mov"
        case "video/webm": return "webm"
        default: return "mp4"
        }
    }
}
#endif
