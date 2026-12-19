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
    private let inFlightPromotions = InFlightPromotions()

    package init(publication: PrimerPublication, base: URL, files: PrimerFiles,
                 scheduler: PrimerMediaScheduler? = nil,
                 asking: @escaping @MainActor @Sendable (Bool) -> Void) {
        self.publication = publication
        self.base = base
        self.files = files
        self.scheduler = scheduler
        self.asking = asking
    }

    package func promote(for path: String, to priority: NuxMachineAssetPriority) -> Bool {
        guard let asset = publication.assets.first(where: { $0.path == path }) else {
            return false
        }
        if asset.kind == "video" {
            guard Self.supportedVideoContentTypes.contains(asset.contentType.lowercased()) else {
                return false
            }
        } else if asset.kind == "shader" {
            guard asset.contentType.lowercased() == Self.supportedShaderContentType else {
                return false
            }
        }
        let mediaPriority = Self.mediaPriority(for: priority)
        let taskPriority = Self.taskPriority(for: mediaPriority)
        inFlightPromotions.promote(
            path: path,
            sha256: asset.sha256,
            to: mediaPriority,
            scheduler: scheduler
        )
        if let scheduler {
            let bridgeToken = mediaPriority < .prefetch
                ? scheduler.registerForegroundDemandSync(key: asset.sha256)
                : nil
            let sha256 = asset.sha256
            Task {
                defer {
                    if let bridgeToken {
                        scheduler.releaseForegroundDemandSync(token: bridgeToken)
                    }
                }
                await scheduler.promote(key: sha256, to: mediaPriority)
            }
        }
        let files = files
        let sha256 = asset.sha256
        Task { await files.promoteTransferPriority(sha256: sha256, to: taskPriority) }
        return true
    }

    package func bytes(for path: String) async throws -> Data {
        try await bytes(for: path, priority: .critical)
    }

    package func bytes(for path: String, priority: NuxMachineAssetPriority) async throws -> Data {
        guard let asset = publication.assets.first(where: { $0.path == path }) else {
            inFlightPromotions.discardPending(forPath: path)
            throw NuxMachineByteSourceFault.noFile(path)
        }
        if asset.kind == "video" {
            let normalizedType = asset.contentType.lowercased()
            guard Self.supportedVideoContentTypes.contains(normalizedType) else {
                inFlightPromotions.discardPending(forPath: path)
                throw NuxMachineByteSourceFault.unsupportedMediaType(path: path, contentType: asset.contentType)
            }
        }
        let call = inFlightPromotions.beginCall(
            path: path,
            sha256: asset.sha256,
            requestedPriority: Self.mediaPriority(for: priority),
            scheduler: scheduler
        )
        defer {
            inFlightPromotions.endCall(path: path, id: call.id, scheduler: scheduler)
        }
        try Task.checkCancellation()
        await asking(true)
        do {
            let mediaPriority = call.jobHandle.priority
            let files = files
            let base = base
            let file: URL
            if let scheduler {
                file = try await scheduler.run(key: asset.sha256, priority: mediaPriority, jobHandle: call.jobHandle) {
                    let attemptHandle = call.makeAttemptPriorityHandle()
                    return try await files.ensure(
                        key: asset.key,
                        sha256: asset.sha256,
                        sizeBytes: asset.sizeBytes,
                        base: base,
                        priorityHandle: attemptHandle
                    )
                }
            } else {
                let attemptHandle = call.makeAttemptPriorityHandle()
                file = try await files.ensure(
                    key: asset.key,
                    sha256: asset.sha256,
                    sizeBytes: asset.sizeBytes,
                    base: base,
                    priorityHandle: attemptHandle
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
            inFlightPromotions.discardPending(forPath: path)
            throw NuxMachineByteSourceFault.noFile(path)
        }
        guard asset.kind == "video" else {
            return nil
        }
        let normalizedType = asset.contentType.lowercased()
        guard Self.supportedVideoContentTypes.contains(normalizedType) else {
            inFlightPromotions.discardPending(forPath: path)
            throw NuxMachineByteSourceFault.unsupportedMediaType(path: path, contentType: asset.contentType)
        }
        let call = inFlightPromotions.beginCall(
            path: path,
            sha256: asset.sha256,
            requestedPriority: Self.mediaPriority(for: priority),
            scheduler: scheduler
        )
        defer {
            inFlightPromotions.endCall(path: path, id: call.id, scheduler: scheduler)
        }
        try Task.checkCancellation()
        await asking(true)
        do {
            let mediaPriority = call.jobHandle.priority
            let files = files
            let base = base
            let fileExt = Self.videoFileExtension(path: path, contentType: asset.contentType)
            let file: URL
            if let scheduler {
                file = try await scheduler.run(key: asset.sha256, priority: mediaPriority, jobHandle: call.jobHandle) {
                    let attemptHandle = call.makeAttemptPriorityHandle()
                    return try await files.ensureVideoFile(
                        key: asset.key,
                        sha256: asset.sha256,
                        sizeBytes: asset.sizeBytes,
                        base: base,
                        fileExtension: fileExt,
                        priorityHandle: attemptHandle
                    )
                }
            } else {
                let attemptHandle = call.makeAttemptPriorityHandle()
                file = try await files.ensureVideoFile(
                    key: asset.key,
                    sha256: asset.sha256,
                    sizeBytes: asset.sizeBytes,
                    base: base,
                    fileExtension: fileExt,
                    priorityHandle: attemptHandle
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
            inFlightPromotions.discardPending(forPath: path)
            throw NuxMachineByteSourceFault.noFile(path)
        }
        guard asset.kind == "shader" else {
            inFlightPromotions.discardPending(forPath: path)
            throw NuxMachineByteSourceFault.unexpectedAssetKind(
                path: path,
                expected: "shader",
                actual: asset.kind
            )
        }
        guard asset.contentType.lowercased() == Self.supportedShaderContentType else {
            inFlightPromotions.discardPending(forPath: path)
            throw NuxMachineByteSourceFault.unsupportedMediaType(path: path, contentType: asset.contentType)
        }
        let call = inFlightPromotions.beginCall(
            path: path,
            sha256: asset.sha256,
            requestedPriority: Self.mediaPriority(for: priority),
            scheduler: scheduler
        )
        defer {
            inFlightPromotions.endCall(path: path, id: call.id, scheduler: scheduler)
        }
        try Task.checkCancellation()
        await asking(true)
        do {
            let mediaPriority = call.jobHandle.priority
            let files = files
            let base = base
            let file: URL
            if let scheduler {
                file = try await scheduler.run(key: asset.sha256, priority: mediaPriority, jobHandle: call.jobHandle) {
                    let attemptHandle = call.makeAttemptPriorityHandle()
                    return try await files.ensure(
                        key: asset.key,
                        sha256: asset.sha256,
                        sizeBytes: asset.sizeBytes,
                        base: base,
                        repairIfCorrupt: false,
                        priorityHandle: attemptHandle
                    )
                }
            } else {
                let attemptHandle = call.makeAttemptPriorityHandle()
                file = try await files.ensure(
                    key: asset.key,
                    sha256: asset.sha256,
                    sizeBytes: asset.sizeBytes,
                    base: base,
                    repairIfCorrupt: false,
                    priorityHandle: attemptHandle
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

    fileprivate static func taskPriority(for priority: PrimerMediaPriority) -> Float {
        switch priority {
        case .critical: URLSessionTask.highPriority
        case .visible: URLSessionTask.defaultPriority
        case .prefetch: URLSessionTask.lowPriority
        }
    }

    private final class InFlightPromotions: @unchecked Sendable {
        final class CallState: @unchecked Sendable {
            let id: UUID
            let sha256: String
            let jobHandle: PrimerMediaJobHandle
            private let attemptLock = NSLock()
            private var currentTaskPriority: Float
            private var activeAttemptHandle: BoundedHTTPDownloadPriorityHandle?
            var syncDemandToken: UUID?

            init(
                id: UUID,
                sha256: String,
                jobHandle: PrimerMediaJobHandle,
                initialTaskPriority: Float,
                syncDemandToken: UUID?
            ) {
                self.id = id
                self.sha256 = sha256
                self.jobHandle = jobHandle
                self.currentTaskPriority = initialTaskPriority
                self.syncDemandToken = syncDemandToken
            }

            /// Allocates a fresh per-attempt priority handle seeded with this
            /// call's latest promoted priority so a draining cancelled retry can
            /// never clobber the active retry's attached `URLSessionTask`.
            func makeAttemptPriorityHandle() -> BoundedHTTPDownloadPriorityHandle {
                attemptLock.withLock {
                    let handle = BoundedHTTPDownloadPriorityHandle(initialPriority: currentTaskPriority)
                    activeAttemptHandle = handle
                    return handle
                }
            }

            func promoteTaskPriority(to priority: Float) {
                let activeHandle: BoundedHTTPDownloadPriorityHandle? = attemptLock.withLock {
                    if priority > currentTaskPriority {
                        currentTaskPriority = priority
                    }
                    return activeAttemptHandle
                }
                activeHandle?.promote(to: priority)
            }
        }

        private let lock = NSLock()
        private var activeCallsByPath: [String: [UUID: CallState]] = [:]
        private var pendingPromotionsByPath: [String: PrimerMediaPriority] = [:]

        func beginCall(
            path: String,
            sha256: String,
            requestedPriority: PrimerMediaPriority,
            scheduler: PrimerMediaScheduler?
        ) -> CallState {
            let callId = UUID()
            return lock.withLock {
                let pending = pendingPromotionsByPath.removeValue(forKey: path)
                let effective = pending.map { min(requestedPriority, $0) } ?? requestedPriority
                let jobHandle = PrimerMediaJobHandle(initialPriority: effective)
                let token = (effective < .prefetch)
                    ? scheduler?.registerForegroundDemandSync(key: sha256)
                    : nil
                let state = CallState(
                    id: callId,
                    sha256: sha256,
                    jobHandle: jobHandle,
                    initialTaskPriority: PrimerByteSource.taskPriority(for: effective),
                    syncDemandToken: token
                )
                activeCallsByPath[path, default: [:]][callId] = state
                return state
            }
        }

        func endCall(path: String, id: UUID, scheduler: PrimerMediaScheduler?) {
            let removed: (state: CallState, token: UUID?)? = lock.withLock {
                guard var bucket = activeCallsByPath[path],
                      let state = bucket.removeValue(forKey: id) else {
                    return nil
                }
                if bucket.isEmpty {
                    activeCallsByPath.removeValue(forKey: path)
                } else {
                    activeCallsByPath[path] = bucket
                }
                let token = state.syncDemandToken
                state.syncDemandToken = nil
                return (state, token)
            }
            guard let removed else { return }
            removed.state.jobHandle.markFinished()
            if let token = removed.token {
                scheduler?.releaseForegroundDemandSync(token: token)
            }
        }

        func discardPending(forPath path: String) {
            lock.withLock {
                _ = pendingPromotionsByPath.removeValue(forKey: path)
            }
        }

        func promote(
            path: String,
            sha256: String,
            to priority: PrimerMediaPriority,
            scheduler: PrimerMediaScheduler?
        ) {
            let taskPriority = PrimerByteSource.taskPriority(for: priority)
            let matchingCalls: [CallState] = lock.withLock {
                let hasActiveForPath = !(activeCallsByPath[path]?.isEmpty ?? true)
                if !hasActiveForPath {
                    if let existing = pendingPromotionsByPath[path] {
                        pendingPromotionsByPath[path] = min(existing, priority)
                    } else {
                        pendingPromotionsByPath[path] = priority
                    }
                }
                var calls: [CallState] = []
                for (activePath, bucket) in activeCallsByPath {
                    for call in bucket.values where activePath == path || call.sha256 == sha256 {
                        if priority < .prefetch, call.syncDemandToken == nil, let scheduler {
                            call.syncDemandToken = scheduler.registerForegroundDemandSync(key: sha256)
                        }
                        calls.append(call)
                    }
                }
                return calls
            }
            for call in matchingCalls {
                call.jobHandle.promote(to: priority)
                call.promoteTaskPriority(to: taskPriority)
            }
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
