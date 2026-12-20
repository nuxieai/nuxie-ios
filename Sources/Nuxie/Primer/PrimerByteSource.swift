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
    private let inFlightPromotions: InFlightPromotions

    package init(publication: PrimerPublication, base: URL, files: PrimerFiles,
                 scheduler: PrimerMediaScheduler? = nil,
                 asking: @escaping @MainActor @Sendable (Bool) -> Void) {
        self.publication = publication
        self.base = base
        self.files = files
        self.scheduler = scheduler
        self.asking = asking
        self.inFlightPromotions = InFlightPromotions(scheduler: scheduler)
    }

    package func promote(for path: String, to priority: NuxMachineAssetPriority) -> Bool {
        guard let asset = validatedAsset(for: path) else {
            return false
        }
        let mediaPriority = Self.mediaPriority(for: priority)
        dispatchPromotions([(path: path, sha256: asset.sha256, fetchID: nil, priority: mediaPriority)])
        return true
    }

    package func promoteBatch(_ promotions: [NuxMachineAssetPromotion]) -> Set<UUID> {
        var validItems: [(path: String, sha256: String, fetchID: UUID?, priority: PrimerMediaPriority)] = []
        var promotedIDs = Set<UUID>()
        validItems.reserveCapacity(promotions.count)
        for item in promotions {
            guard let asset = validatedAsset(for: item.path) else { continue }
            validItems.append((
                path: item.path,
                sha256: asset.sha256,
                fetchID: item.fetchID,
                priority: Self.mediaPriority(for: item.priority)
            ))
            promotedIDs.insert(item.fetchID)
        }
        if !validItems.isEmpty {
            dispatchPromotions(validItems)
        }
        return promotedIDs
    }

    package func retireFetch(fetchID: UUID) {
        inFlightPromotions.retireFetch(fetchID: fetchID)
    }

    private func validatedAsset(for path: String) -> PrimerPublication.Asset? {
        guard let asset = publication.assets.first(where: { $0.path == path }) else {
            return nil
        }
        if asset.kind == "video" {
            guard Self.supportedVideoContentTypes.contains(asset.contentType.lowercased()) else {
                return nil
            }
        } else if asset.kind == "shader" {
            guard asset.contentType.lowercased() == Self.supportedShaderContentType else {
                return nil
            }
        }
        return asset
    }

    private func dispatchPromotions(
        _ items: [(path: String, sha256: String, fetchID: UUID?, priority: PrimerMediaPriority)]
    ) {
        let prepared = inFlightPromotions.promoteBatch(items)
        if let scheduler {
            let jobPromotions = prepared.jobPromotions
            let bridgeTokens = prepared.bridgeTokens
            Task {
                defer {
                    for token in bridgeTokens {
                        scheduler.releaseForegroundDemandSync(token: token)
                    }
                }
                if !jobPromotions.isEmpty {
                    await scheduler.promoteJobs(jobPromotions)
                }
            }
        }
        let filePromotions = prepared.filePromotions
        if !filePromotions.isEmpty {
            let files = files
            Task {
                for promotion in filePromotions {
                    await files.promoteTransferPriority(
                        sha256: promotion.sha256,
                        waiterID: promotion.waiterID,
                        to: promotion.taskPriority
                    )
                }
            }
        }
    }

    package func bytes(for path: String) async throws -> Data {
        try await bytes(for: path, priority: .critical)
    }

    package func bytes(for path: String, priority: NuxMachineAssetPriority) async throws -> Data {
        let fetchID = NuxMachineAssetFetchContext.fetchID
        guard let asset = publication.assets.first(where: { $0.path == path }) else {
            if let fetchID { inFlightPromotions.retireFetch(fetchID: fetchID) }
            throw NuxMachineByteSourceFault.noFile(path)
        }
        if asset.kind == "video" {
            let normalizedType = asset.contentType.lowercased()
            guard Self.supportedVideoContentTypes.contains(normalizedType) else {
                if let fetchID { inFlightPromotions.retireFetch(fetchID: fetchID) }
                throw NuxMachineByteSourceFault.unsupportedMediaType(path: path, contentType: asset.contentType)
            }
        }
        let call = inFlightPromotions.beginCall(
            path: path,
            sha256: asset.sha256,
            fetchID: fetchID,
            requestedPriority: Self.mediaPriority(for: priority)
        )
        defer {
            inFlightPromotions.endCall(call)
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
                    let attempt = call.makeAttempt()
                    return try await files.ensure(
                        key: asset.key,
                        sha256: asset.sha256,
                        sizeBytes: asset.sizeBytes,
                        base: base,
                        priorityHandle: attempt.priorityHandle,
                        waiterID: attempt.waiterID
                    )
                }
            } else {
                let attempt = call.makeAttempt()
                file = try await files.ensure(
                    key: asset.key,
                    sha256: asset.sha256,
                    sizeBytes: asset.sizeBytes,
                    base: base,
                    priorityHandle: attempt.priorityHandle,
                    waiterID: attempt.waiterID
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
        let fetchID = NuxMachineAssetFetchContext.fetchID
        guard let asset = publication.assets.first(where: { $0.path == path }) else {
            if let fetchID { inFlightPromotions.retireFetch(fetchID: fetchID) }
            throw NuxMachineByteSourceFault.noFile(path)
        }
        guard asset.kind == "video" else {
            return nil
        }
        let normalizedType = asset.contentType.lowercased()
        guard Self.supportedVideoContentTypes.contains(normalizedType) else {
            if let fetchID { inFlightPromotions.retireFetch(fetchID: fetchID) }
            throw NuxMachineByteSourceFault.unsupportedMediaType(path: path, contentType: asset.contentType)
        }
        let call = inFlightPromotions.beginCall(
            path: path,
            sha256: asset.sha256,
            fetchID: fetchID,
            requestedPriority: Self.mediaPriority(for: priority)
        )
        defer {
            inFlightPromotions.endCall(call)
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
                    let attempt = call.makeAttempt()
                    return try await files.ensureVideoFile(
                        key: asset.key,
                        sha256: asset.sha256,
                        sizeBytes: asset.sizeBytes,
                        base: base,
                        fileExtension: fileExt,
                        priorityHandle: attempt.priorityHandle,
                        waiterID: attempt.waiterID
                    )
                }
            } else {
                let attempt = call.makeAttempt()
                file = try await files.ensureVideoFile(
                    key: asset.key,
                    sha256: asset.sha256,
                    sizeBytes: asset.sizeBytes,
                    base: base,
                    fileExtension: fileExt,
                    priorityHandle: attempt.priorityHandle,
                    waiterID: attempt.waiterID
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
        let fetchID = NuxMachineAssetFetchContext.fetchID
        guard let asset = publication.assets.first(where: { $0.path == path }) else {
            if let fetchID { inFlightPromotions.retireFetch(fetchID: fetchID) }
            throw NuxMachineByteSourceFault.noFile(path)
        }
        guard asset.kind == "shader" else {
            if let fetchID { inFlightPromotions.retireFetch(fetchID: fetchID) }
            throw NuxMachineByteSourceFault.unexpectedAssetKind(
                path: path,
                expected: "shader",
                actual: asset.kind
            )
        }
        guard asset.contentType.lowercased() == Self.supportedShaderContentType else {
            if let fetchID { inFlightPromotions.retireFetch(fetchID: fetchID) }
            throw NuxMachineByteSourceFault.unsupportedMediaType(path: path, contentType: asset.contentType)
        }
        let call = inFlightPromotions.beginCall(
            path: path,
            sha256: asset.sha256,
            fetchID: fetchID,
            requestedPriority: Self.mediaPriority(for: priority)
        )
        defer {
            inFlightPromotions.endCall(call)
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
                    let attempt = call.makeAttempt()
                    return try await files.ensure(
                        key: asset.key,
                        sha256: asset.sha256,
                        sizeBytes: asset.sizeBytes,
                        base: base,
                        repairIfCorrupt: false,
                        priorityHandle: attempt.priorityHandle,
                        waiterID: attempt.waiterID
                    )
                }
            } else {
                let attempt = call.makeAttempt()
                file = try await files.ensure(
                    key: asset.key,
                    sha256: asset.sha256,
                    sizeBytes: asset.sizeBytes,
                    base: base,
                    repairIfCorrupt: false,
                    priorityHandle: attempt.priorityHandle,
                    waiterID: attempt.waiterID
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
        struct FilePromotion: Sendable {
            let sha256: String
            let waiterID: UUID
            let taskPriority: Float
        }

        final class CallState: @unchecked Sendable {
            let id: UUID
            let fetchID: UUID?
            let path: String
            let sha256: String
            let jobHandle: PrimerMediaJobHandle
            private let attemptLock = NSLock()
            private var currentTaskPriority: Float
            private var activeAttemptHandle: BoundedHTTPDownloadPriorityHandle?
            private var activeWaiterID: UUID?
            var syncDemandToken: UUID?

            init(
                id: UUID,
                fetchID: UUID?,
                path: String,
                sha256: String,
                jobHandle: PrimerMediaJobHandle,
                initialTaskPriority: Float,
                syncDemandToken: UUID?
            ) {
                self.id = id
                self.fetchID = fetchID
                self.path = path
                self.sha256 = sha256
                self.jobHandle = jobHandle
                self.currentTaskPriority = initialTaskPriority
                self.syncDemandToken = syncDemandToken
            }

            /// Allocates a fresh per-attempt priority handle and waiter ID seeded
            /// with this call's latest promoted priority so a draining cancelled
            /// retry can never clobber the active retry's attached `URLSessionTask`
            /// and async HTTP boosts remain strictly scoped to this waiter.
            func makeAttempt() -> (priorityHandle: BoundedHTTPDownloadPriorityHandle, waiterID: UUID) {
                attemptLock.withLock {
                    let handle = BoundedHTTPDownloadPriorityHandle(initialPriority: currentTaskPriority)
                    let waiterID = UUID()
                    activeAttemptHandle = handle
                    activeWaiterID = waiterID
                    return (handle, waiterID)
                }
            }

            func promoteTaskPriority(to priority: Float) -> UUID? {
                let snapshot: (handle: BoundedHTTPDownloadPriorityHandle?, waiterID: UUID?) = attemptLock.withLock {
                    if priority > currentTaskPriority {
                        currentTaskPriority = priority
                    }
                    return (activeAttemptHandle, activeWaiterID)
                }
                snapshot.handle?.promote(to: priority)
                return snapshot.waiterID
            }
        }

        private struct PendingFetchPromotion {
            var priority: PrimerMediaPriority
            var syncDemandToken: UUID?
        }

        private let lock = NSLock()
        private weak var scheduler: PrimerMediaScheduler?
        private var activeCallsByPath: [String: [UUID: CallState]] = [:]
        private var activeCallByFetchID: [UUID: CallState] = [:]
        private var pendingPromotionsByFetchID: [UUID: PendingFetchPromotion] = [:]

        init(scheduler: PrimerMediaScheduler?) {
            self.scheduler = scheduler
        }

        deinit {
            let leftoverTokens: [UUID] = lock.withLock {
                let tokens = pendingPromotionsByFetchID.values.compactMap(\.syncDemandToken)
                pendingPromotionsByFetchID.removeAll()
                return tokens
            }
            if let scheduler {
                for token in leftoverTokens {
                    scheduler.releaseForegroundDemandSync(token: token)
                }
            }
        }

        func beginCall(
            path: String,
            sha256: String,
            fetchID: UUID?,
            requestedPriority: PrimerMediaPriority
        ) -> CallState {
            let callId = UUID()
            return lock.withLock {
                let pending = fetchID.flatMap { pendingPromotionsByFetchID.removeValue(forKey: $0) }
                let effective = pending.map { min(requestedPriority, $0.priority) } ?? requestedPriority
                let jobHandle = PrimerMediaJobHandle(initialPriority: effective)
                let token = pending?.syncDemandToken
                    ?? (effective < .prefetch ? scheduler?.registerForegroundDemandSync(key: sha256) : nil)
                let state = CallState(
                    id: callId,
                    fetchID: fetchID,
                    path: path,
                    sha256: sha256,
                    jobHandle: jobHandle,
                    initialTaskPriority: PrimerByteSource.taskPriority(for: effective),
                    syncDemandToken: token
                )
                activeCallsByPath[path, default: [:]][callId] = state
                if let fetchID {
                    activeCallByFetchID[fetchID] = state
                }
                return state
            }
        }

        func endCall(_ state: CallState) {
            let token: UUID? = lock.withLock {
                if var bucket = activeCallsByPath[state.path] {
                    bucket.removeValue(forKey: state.id)
                    if bucket.isEmpty {
                        activeCallsByPath.removeValue(forKey: state.path)
                    } else {
                        activeCallsByPath[state.path] = bucket
                    }
                }
                if let fetchID = state.fetchID, activeCallByFetchID[fetchID] === state {
                    activeCallByFetchID.removeValue(forKey: fetchID)
                }
                let current = state.syncDemandToken
                state.syncDemandToken = nil
                return current
            }
            state.jobHandle.markFinished()
            if let token {
                scheduler?.releaseForegroundDemandSync(token: token)
            }
        }

        func retireFetch(fetchID: UUID) {
            let token: UUID? = lock.withLock {
                pendingPromotionsByFetchID.removeValue(forKey: fetchID)?.syncDemandToken
            }
            if let token {
                scheduler?.releaseForegroundDemandSync(token: token)
            }
        }

        func promoteBatch(
            _ items: [(path: String, sha256: String, fetchID: UUID?, priority: PrimerMediaPriority)]
        ) -> (jobPromotions: [PrimerMediaScheduler.JobPromotion], bridgeTokens: [UUID], filePromotions: [FilePromotion]) {
            var callsToBoost: [(call: CallState, priority: PrimerMediaPriority)] = []
            var jobPromotions: [PrimerMediaScheduler.JobPromotion] = []
            var bridgeTokens: [UUID] = []

            lock.withLock {
                for item in items {
                    if item.priority < .prefetch, let scheduler {
                        bridgeTokens.append(scheduler.registerForegroundDemandSync(key: item.sha256))
                    }
                    if let fetchID = item.fetchID {
                        if let active = activeCallByFetchID[fetchID] {
                            if item.priority < .prefetch, active.syncDemandToken == nil, let scheduler {
                                active.syncDemandToken = scheduler.registerForegroundDemandSync(key: item.sha256)
                            }
                            callsToBoost.append((active, item.priority))
                            jobPromotions.append(
                                PrimerMediaScheduler.JobPromotion(
                                    handleId: active.jobHandle.id,
                                    key: item.sha256,
                                    priority: item.priority
                                )
                            )
                        } else {
                            var pending = pendingPromotionsByFetchID[fetchID]
                                ?? PendingFetchPromotion(priority: item.priority, syncDemandToken: nil)
                            if item.priority < pending.priority {
                                pending.priority = item.priority
                            }
                            if item.priority < .prefetch, pending.syncDemandToken == nil, let scheduler {
                                pending.syncDemandToken = scheduler.registerForegroundDemandSync(key: item.sha256)
                            }
                            pendingPromotionsByFetchID[fetchID] = pending
                        }
                    } else if let bucket = activeCallsByPath[item.path] {
                        for call in bucket.values {
                            if item.priority < .prefetch, call.syncDemandToken == nil, let scheduler {
                                call.syncDemandToken = scheduler.registerForegroundDemandSync(key: item.sha256)
                            }
                            callsToBoost.append((call, item.priority))
                            jobPromotions.append(
                                PrimerMediaScheduler.JobPromotion(
                                    handleId: call.jobHandle.id,
                                    key: item.sha256,
                                    priority: item.priority
                                )
                            )
                        }
                    }
                }
            }

            var filePromotions: [FilePromotion] = []
            filePromotions.reserveCapacity(callsToBoost.count)
            for entry in callsToBoost {
                let taskPriority = PrimerByteSource.taskPriority(for: entry.priority)
                entry.call.jobHandle.promote(to: entry.priority)
                if let waiterID = entry.call.promoteTaskPriority(to: taskPriority) {
                    filePromotions.append(
                        FilePromotion(sha256: entry.call.sha256, waiterID: waiterID, taskPriority: taskPriority)
                    )
                }
            }
            return (jobPromotions, bridgeTokens, filePromotions)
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
