import Foundation

// MARK: - Coordinator Errors & Configuration

package enum SyncCoordinatorError: LocalizedError, Equatable, Sendable {
    case tombstoned
    case installResetInFlight
    case identityChangedInFlight

    package var errorDescription: String? {
        switch self {
        case .tombstoned:
            return "Sync install is tombstoned (410 Gone); call resetInstall(newDistinctId:) to resume"
        case .installResetInFlight:
            return "Sync operation aborted because the install was reset while in flight"
        case .identityChangedInFlight:
            return "Sync operation aborted because the active identity changed while in flight"
        }
    }
}

package struct SyncCoordinatorConfiguration: Equatable, Sendable {
    package let heartbeatInterval: TimeInterval
    package let initialRetryBackoff: TimeInterval
    package let maxRetryBackoff: TimeInterval
    package let maxSyncBatchSize: Int
    package let maxEdgeBatchSize: Int
    package let maxGapRetries: Int
    package let maxRedirectRetries: Int
    package let maxSyncBatchBytes: Int

    package init(
        heartbeatInterval: TimeInterval = 30,
        initialRetryBackoff: TimeInterval = 1,
        maxRetryBackoff: TimeInterval = 60,
        maxSyncBatchSize: Int = 100,
        maxEdgeBatchSize: Int = 500,
        maxGapRetries: Int = 3,
        maxRedirectRetries: Int = 2,
        maxSyncBatchBytes: Int = 1_900_000
    ) {
        self.heartbeatInterval = heartbeatInterval
        self.initialRetryBackoff = initialRetryBackoff
        self.maxRetryBackoff = maxRetryBackoff
        self.maxSyncBatchSize = maxSyncBatchSize
        self.maxEdgeBatchSize = maxEdgeBatchSize
        self.maxGapRetries = maxGapRetries
        self.maxRedirectRetries = maxRedirectRetries
        self.maxSyncBatchBytes = maxSyncBatchBytes
    }
}

// MARK: - SyncCoordinator Actor

/// Single-owner serialized sync engine for `apps/nuxie-device` and `apps/nuxie-device-edge`.
///
/// Design invariants:
/// - **Serialized network/mutation lane**: `sync`, `flushEvents`, `submitPurchase`, `spend`,
///   `call`, `fetchPublished`, and `resetInstall` execute one at a time via a FIFO serial lane
///   so identity switches, stateful actions, edge drains, and resets never race on the wire.
/// - **Single unified SQLite store (`SyncStore`)**: every sync response + outbox ack, `410 Gone`,
///   and `resetInstall` commits atomically in one transaction.
/// - **Identity-boundary batching**: each `/v1/sync` batch targets one person, keeping `open`/`have`
///   evaluation straightforward.
/// - **Foreground presence**: `GET /v1/wait` runs outside the mutation lane so long-polling never
///   blocks purchases, spends, calls, or explicit syncs; wakes trigger a serialized open sync.
package actor SyncCoordinator {
    package typealias HaveProvider = @Sendable () async -> [HeldCopy]
    package typealias ScopedHaveProvider = @Sendable () async -> HeldCopies
    package typealias BootstrapProvider = @Sendable () async -> SyncBootstrapRequest?
    package typealias InlineBlobHandler = @Sendable ([String: SyncInlineBlob], SyncStateSnapshot) async -> Void
    package typealias InlineProtectionEpochProvider = @Sendable () -> UInt64

    private let api: any NuxieSyncApiProtocol
    private let store: SyncStore
    private let config: SyncCoordinatorConfiguration
    private let startupMetrics: PrimerStartupMetrics?
    private let isPreviewSession: Bool
    private let identityProofProvider: (@Sendable (String) -> String?)?
    private let sessionProofProvider: (@Sendable (UInt64, String) -> String?)?
    private let onReleaseSessionProof: (@Sendable (UInt64) -> Void)?
    private let onPublishedCustomDataChanged: (@Sendable (SdkPublicCustomData?) -> Void)?
    private let onPreviewCommandMetadata: (@Sendable (PreviewCommandMetadata) async -> Void)?
    private let onPreviewSessionEnded: (@Sendable (PreviewSessionEndedReason) async -> Void)?
    private let onPlatformRuntimeIdentifier: (@Sendable (String?) async -> Void)?
    private let onMigrationDirective: (@Sendable (NuxieMigrationState?, String?) -> Void)?

    private struct PendingIdentifyProof: Sendable {
        let distinctId: String
        let sessionId: UInt64?
        var staticProof: String?
        var wireN: Int64?
    }

    /// In-memory ONLY transient proof bindings keyed by outbox `seq` for pending `.identify` items.
    /// Never persisted to SQLite, `UserDefaults`, or disk. Cleared on acknowledgement, gap ack,
    /// `resetInstall`, `410 Gone`, or `shutdown`.
    private var pendingIdentifyProofs: [Int64: PendingIdentifyProof] = [:]

    /// Default environment for `PrimerPublication` manifests that omit `environment`.
    package nonisolated var defaultPublicationEnvironment: String {
        api.apiKey.hasPrefix("pk_test_") ? "test" : "live"
    }

    /// Session-scoped sticky flag set once `POST /v1/events` returns `404` and all pending
    /// edge events have been promoted into `/v1/sync`.
    private(set) package var eventsEndpointUnsupported: Bool = false

    // Monotonic versions & lifecycle fences
    private var installGeneration: UInt64 = 0
    private var outboxVersion: UInt64 = 0
    private var activeResetCount: Int = 0
    private var locallyTombstoned: Bool = false
    private var pendingTombstoneInstallId: UUID?
    private var previewSessionEndedReason: PreviewSessionEndedReason?

    // Held-copy, bootstrap, and inline blob handlers owned by the host / core
    private var defaultScopedHaveProvider: ScopedHaveProvider?
    private var defaultHaveProviderOwner: UUID?
    private var bootstrapProvider: BootstrapProvider?
    private var inlineBlobHandler: InlineBlobHandler?
    private var inlineProtectionEpochProvider: InlineProtectionEpochProvider?
    private var needsBootstrapInventory: Bool = true
    private var inlineBlobIngestionInFlight: Bool = false
    private var inlineBlobIngestionWaiters: [CheckedContinuation<Void, Never>] = []
    private var originOutageFallbackTask: Task<Void, Never>?
    private var originOutageFallbackTaskId: UUID?
    private var answersPendingReconciliation: Bool = false
    private var lastAnswersForegroundGeneration: UInt64?
    private var isShutDown: Bool = false

    // Serial FIFO lane state
    private var laneBusy: Bool = false
    private var laneWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    private var activeLaneCancel: (@Sendable () -> Void)?
    /// Preview command metadata accumulated during an active `runSerialized` operation and
    /// delivered immediately after the serial lane is released so preview presentation cannot
    /// deadlock on follow-up sync/dismissed-copy requests.
    private var pendingSerializedPreviewCommandMetadata: PreviewCommandMetadata?

    // Single-flight sync coalescing
    private var inFlightSyncTask: Task<SyncRunResult, Error>?
    private var inFlightSyncVersion: UInt64 = 0
    private var inFlightSyncOpen: Bool = false
    private var inFlightSyncForceFull: Bool = false
    private var inFlightSyncExplicitHave: Bool = false
    private var inFlightSyncForegroundGeneration: UInt64?

    // Foreground loops
    private var isForeground: Bool = false
    private var foregroundGeneration: UInt64 = 0
    private var waitTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var syncRetryNotBefore: Date?

    // Subscribers
    private var subscribers: [UUID: AsyncStream<SyncStateSnapshot>.Continuation] = [:]
    private var lastPublishedStateSequence: UInt64 = 0
    private var lastPublishedStoreVersion: UInt64 = 0
    private var lastPublishedSnapshot: SyncStateSnapshot?

    package init(
        api: any NuxieSyncApiProtocol,
        store: SyncStore,
        configuration: SyncCoordinatorConfiguration = SyncCoordinatorConfiguration(),
        haveProvider: HaveProvider? = nil,
        scopedHaveProvider: ScopedHaveProvider? = nil,
        bootstrapProvider: BootstrapProvider? = nil,
        inlineBlobHandler: InlineBlobHandler? = nil,
        inlineProtectionEpochProvider: InlineProtectionEpochProvider? = nil,
        startupMetrics: PrimerStartupMetrics? = nil,
        isPreviewSession: Bool = false,
        identityProofProvider: (@Sendable (String) -> String?)? = nil,
        sessionProofProvider: (@Sendable (UInt64, String) -> String?)? = nil,
        onReleaseSessionProof: (@Sendable (UInt64) -> Void)? = nil,
        onPublishedCustomDataChanged: (@Sendable (SdkPublicCustomData?) -> Void)? = nil,
        onPreviewCommandMetadata: (@Sendable (PreviewCommandMetadata) async -> Void)? = nil,
        onPreviewSessionEnded: (@Sendable (PreviewSessionEndedReason) async -> Void)? = nil,
        onPlatformRuntimeIdentifier: (@Sendable (String?) async -> Void)? = nil,
        onMigrationDirective: (@Sendable (NuxieMigrationState?, String?) -> Void)? = nil
    ) {
        self.api = api
        self.store = store
        self.config = configuration
        self.bootstrapProvider = bootstrapProvider
        self.inlineBlobHandler = inlineBlobHandler
        self.inlineProtectionEpochProvider = inlineProtectionEpochProvider
        self.startupMetrics = startupMetrics
        self.isPreviewSession = isPreviewSession
        self.identityProofProvider = identityProofProvider
        self.sessionProofProvider = sessionProofProvider
        self.onReleaseSessionProof = onReleaseSessionProof
        self.onPublishedCustomDataChanged = onPublishedCustomDataChanged
        self.onPreviewCommandMetadata = onPreviewCommandMetadata
        self.onPreviewSessionEnded = onPreviewSessionEnded
        self.onPlatformRuntimeIdentifier = onPlatformRuntimeIdentifier
        self.onMigrationDirective = onMigrationDirective
        if let scopedHaveProvider {
            self.defaultScopedHaveProvider = scopedHaveProvider
        } else if let haveProvider {
            self.defaultScopedHaveProvider = { @Sendable in
                HeldCopies.unscoped(await haveProvider())
            }
        }
    }

    deinit {
        waitTask?.cancel()
        heartbeatTask?.cancel()
        originOutageFallbackTask?.cancel()
        activeLaneCancel?()
        for continuation in subscribers.values {
            continuation.finish()
        }
    }

    // MARK: - State & Observation

    package func currentState() async -> SyncStateSnapshot {
        while inlineBlobIngestionInFlight {
            await withCheckedContinuation { continuation in
                inlineBlobIngestionWaiters.append(continuation)
            }
        }
        // Return the last published stamped snapshot directly whenever available and
        // matching tombstone state so an in-progress store write ahead of `publish(_:)`
        // can never be stamped with the previous publication's sequence.
        if let published = lastPublishedSnapshot, published.isTombstoned == locallyTombstoned {
            return stampRuntimeFlags(published)
        }
        while true {
            let seqBefore = lastPublishedStateSequence
            var snap: SyncStateSnapshot
            if locallyTombstoned {
                await reconcilePendingTombstoneIfNeeded()
                let installId: UUID
                if let pending = pendingTombstoneInstallId {
                    installId = pending
                } else {
                    installId = await store.installState().installId
                }
                snap = SyncStateSnapshot(installId: installId, isTombstoned: true)
            } else {
                snap = await store.snapshot()
            }
            if lastPublishedStateSequence == seqBefore {
                if snap.storeCommitVersion.value > lastPublishedStoreVersion {
                    lastPublishedStoreVersion = snap.storeCommitVersion.value
                }
                snap.stateSequence = seqBefore
                return stampRuntimeFlags(snap)
            }
            if let published = lastPublishedSnapshot, published.isTombstoned == locallyTombstoned {
                return stampRuntimeFlags(published)
            }
        }
    }

    package func installState() async -> SyncInstallState {
        let state = await store.installState()
        if locallyTombstoned && !state.isTombstoned {
            await reconcilePendingTombstoneIfNeeded()
            return SyncInstallState(
                installId: pendingTombstoneInstallId ?? state.installId,
                nextSequenceNumber: state.nextSequenceNumber,
                lastTaken: state.lastTaken,
                initialDistinctId: state.initialDistinctId,
                currentDistinctId: state.currentDistinctId,
                isTombstoned: true
            )
        }
        return state
    }

    package func setHaveProvider(_ provider: HaveProvider?, owner: UUID? = nil) {
        if let provider {
            setScopedHaveProvider({ @Sendable in
                HeldCopies.unscoped(await provider())
            }, owner: owner)
        } else {
            setScopedHaveProvider(nil, owner: owner)
        }
    }

    package func setScopedHaveProvider(_ provider: ScopedHaveProvider?, owner: UUID? = nil) {
        if provider == nil,
           let owner,
           let currentOwner = defaultHaveProviderOwner,
           currentOwner != owner
        {
            return
        }
        defaultScopedHaveProvider = provider
        defaultHaveProviderOwner = provider == nil ? nil : owner
    }

    package func setBootstrapProvider(_ provider: BootstrapProvider?) {
        bootstrapProvider = provider
    }

    package func setInlineBlobHandler(_ handler: InlineBlobHandler?) {
        inlineBlobHandler = handler
    }

    private func finishInlineBlobIngestionFence() {
        inlineBlobIngestionInFlight = false
        let waiters = inlineBlobIngestionWaiters
        inlineBlobIngestionWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    package func stateUpdates(replayCurrent: Bool = true) async -> AsyncStream<SyncStateSnapshot> {
        let id = UUID()
        let initial = replayCurrent ? await currentState() : nil
        return AsyncStream { continuation in
            self.subscribers[id] = continuation
            if let initial {
                continuation.yield(initial)
            }
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id) }
            }
        }
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    private func stampRuntimeFlags(_ snapshot: SyncStateSnapshot) -> SyncStateSnapshot {
        var copy = snapshot
        let reusableForeground = lastAnswersForegroundGeneration != nil
            && lastAnswersForegroundGeneration == foregroundGeneration
        copy.hasPendingReconciledSync = .init(answersPendingReconciliation)
        copy.answersReusableInCurrentForeground = .init(reusableForeground && !answersPendingReconciliation)
        return copy
    }

    @discardableResult
    private func publish(_ snapshot: SyncStateSnapshot) -> SyncStateSnapshot {
        let storeVersion = snapshot.storeCommitVersion.value
        if storeVersion > 0, storeVersion < lastPublishedStoreVersion {
            return stampRuntimeFlags(lastPublishedSnapshot ?? snapshot)
        }
        if storeVersion > lastPublishedStoreVersion {
            lastPublishedStoreVersion = storeVersion
        }
        lastPublishedStateSequence &+= 1
        var stamped = snapshot
        stamped.stateSequence = lastPublishedStateSequence
        stamped.inlineProtectionEpoch = .init(inlineProtectionEpochProvider?() ?? 0)
        stamped = stampRuntimeFlags(stamped)
        lastPublishedSnapshot = stamped
        onPublishedCustomDataChanged?(stamped.isTombstoned ? nil : stamped.published?.sdkCustomData)
        if !isPreviewSession {
            onMigrationDirective?(
                stamped.isTombstoned ? nil : stamped.migration,
                stamped.isTombstoned ? nil : stamped.migrationDistinctId
            )
        }
        for continuation in subscribers.values {
            continuation.yield(stamped)
        }
        return stamped
    }

    private func identityProofHeader(
        for distinctId: String?,
        override overrideProof: String? = nil
    ) -> IdentityProofHeader {
        if let overrideProof = IdentityService.normalizeIdentityProof(overrideProof) {
            return .proof(overrideProof)
        }
        guard let identityProofProvider else {
            return .automatic
        }
        guard let distinctId,
              let active = IdentityService.normalizeIdentityProof(identityProofProvider(distinctId)) else {
            return .none
        }
        return .proof(active)
    }

    package var pendingIdentifyProofCountForTesting: Int {
        pendingIdentifyProofs.count
    }

    private func resolveIdentifyItemProof(
        for distinctId: String,
        outboxSeq: Int64?,
        existing: String?,
        proofOverride: (distinctId: String, proof: String)?
    ) -> String? {
        if let existing = IdentityService.normalizeIdentityProof(existing) {
            return existing
        }
        if let proofOverride,
           IdentityService.utf8Equal(proofOverride.distinctId, distinctId) {
            return proofOverride.proof
        }
        // Always prefer a live matching proof for the exact byte-for-byte customer when available
        // so returning customers never send an expired historical proof on an earlier queued row.
        if let activeProof = identityProofProvider.flatMap({ IdentityService.normalizeIdentityProof($0(distinctId)) }) {
            return activeProof
        }
        guard let outboxSeq,
              let entry = pendingIdentifyProofs[outboxSeq],
              IdentityService.utf8Equal(entry.distinctId, distinctId) else {
            return nil
        }
        if let sessionId = entry.sessionId, let sessionProofProvider {
            return IdentityService.normalizeIdentityProof(sessionProofProvider(sessionId, distinctId))
        }
        return entry.staticProof
    }

    private func prunePendingIdentifyProofs(
        takenThrough taken: Int64,
        batchOutboxSequences: [Int64: Int64] = [:]
    ) {
        guard !pendingIdentifyProofs.isEmpty else { return }
        var ackedOutboxSeqs = Set<Int64>()
        for (wireN, seq) in batchOutboxSequences where wireN <= taken {
            ackedOutboxSeqs.insert(seq)
        }
        var releasedSessions: [UInt64] = []
        pendingIdentifyProofs = pendingIdentifyProofs.filter { seq, entry in
            let acknowledgedByBatch = ackedOutboxSeqs.contains(seq)
            let acknowledgedByWireN = entry.wireN.map { $0 <= taken } ?? false
            if acknowledgedByBatch || acknowledgedByWireN {
                if let sessionId = entry.sessionId {
                    releasedSessions.append(sessionId)
                }
                return false
            }
            return true
        }
        for sessionId in releasedSessions {
            onReleaseSessionProof?(sessionId)
        }
    }

    private func clearAllPendingIdentifyProofs() {
        let releasedSessions = pendingIdentifyProofs.values.compactMap(\.sessionId)
        pendingIdentifyProofs.removeAll()
        for sessionId in releasedSessions {
            onReleaseSessionProof?(sessionId)
        }
    }

    // MARK: - Enqueueing (Events, Properties, Identity, Nux Reports)

    @discardableResult
    package func trackEvent(
        id: String = UUID.v7().uuidString.lowercased(),
        name: String,
        at: Date = Date(),
        properties: [String: AnyCodable] = [:],
        value: Double? = nil,
        entityId: String? = nil,
        expectedDistinctId: String? = nil
    ) async throws -> Int64 {
        try await ensureOperationAllowed()
        let seq = try await mapStoreError {
            try await store.enqueueTrackedEvent(
                id: id,
                name: name,
                at: at,
                properties: properties,
                value: value,
                entityId: entityId,
                ifDistinctIds: expectedDistinctId.map { [$0] },
                singleLaneFallback: eventsEndpointUnsupported,
                maxBytes: config.maxSyncBatchBytes
            )
        }
        outboxVersion &+= 1
        if (try? await store.hasPendingSyncItems()) == true {
            answersPendingReconciliation = true
        }
        return seq
    }

    package func trackNuxEvent(
        trackId: String,
        name: String,
        at: Date,
        properties: [String: AnyCodable] = [:],
        expectedDistinctId: String? = nil
    ) async throws -> Bool {
        try await ensureOperationAllowed()
        let inserted = try await mapStoreError {
            try await store.enqueueNuxTrackedEvent(
                trackId: trackId,
                name: name,
                at: at,
                properties: properties,
                ifDistinctIds: expectedDistinctId.map { [$0] },
                singleLaneFallback: eventsEndpointUnsupported,
                maxBytes: config.maxSyncBatchBytes
            )
        }
        if inserted {
            outboxVersion &+= 1
            if (try? await store.hasPendingSyncItems()) == true {
                answersPendingReconciliation = true
            }
        }
        return inserted
    }

    @discardableResult
    package func setProperties(
        set: [String: AnyCodable] = [:],
        setOnce: [String: AnyCodable] = [:],
        expectedDistinctId: String? = nil
    ) async throws -> Int64 {
        try await ensureOperationAllowed()
        let seq = try await mapStoreError {
            try await store.enqueueSyncItem(
                .set(set: set, setOnce: setOnce),
                ifDistinctIds: expectedDistinctId.map { [$0] },
                maxBytes: config.maxSyncBatchBytes
            )
        }
        outboxVersion &+= 1
        answersPendingReconciliation = true
        return seq
    }

    @discardableResult
    package func identify(
        distinctId: String,
        proof: String? = nil,
        sessionId: UInt64? = nil,
        captureActiveProofIfNil: Bool = true
    ) async throws -> Int64 {
        try await ensureOperationAllowed()
        let generation = installGeneration
        let capturedProof: String?
        if sessionId != nil {
            capturedProof = nil
        } else if let explicitProof = IdentityService.normalizeIdentityProof(proof) {
            capturedProof = explicitProof
        } else if captureActiveProofIfNil, let identityProofProvider {
            capturedProof = IdentityService.normalizeIdentityProof(identityProofProvider(distinctId))
        } else {
            capturedProof = nil
        }
        let seq = try await mapStoreError {
            try await store.enqueueSyncItem(
                .identify(id: distinctId),
                maxBytes: config.maxSyncBatchBytes
            )
        }
        if generation == installGeneration, !locallyTombstoned, !isShutDown {
            if let sessionId {
                // If any older static (non-session-backed) entry exists for the same byte-exact
                // customer, bind it to this live session too so refreshed proofs/revocations apply uniformly.
                let liveSessionProof = sessionProofProvider.flatMap {
                    IdentityService.normalizeIdentityProof($0(sessionId, distinctId))
                }
                for (existingSeq, entry) in pendingIdentifyProofs
                where entry.sessionId == nil && IdentityService.utf8Equal(entry.distinctId, distinctId) {
                    if let liveSessionProof {
                        pendingIdentifyProofs[existingSeq]?.staticProof = liveSessionProof
                    }
                }
                pendingIdentifyProofs[seq] = PendingIdentifyProof(
                    distinctId: distinctId,
                    sessionId: sessionId,
                    staticProof: nil,
                    wireN: nil
                )
            } else if let capturedProof {
                // Refresh any older unacked static entries for the same byte-exact customer too.
                for (existingSeq, entry) in pendingIdentifyProofs
                where entry.sessionId == nil && IdentityService.utf8Equal(entry.distinctId, distinctId) {
                    pendingIdentifyProofs[existingSeq]?.staticProof = capturedProof
                }
                pendingIdentifyProofs[seq] = PendingIdentifyProof(
                    distinctId: distinctId,
                    sessionId: nil,
                    staticProof: capturedProof,
                    wireN: nil
                )
            }
        } else if let sessionId {
            onReleaseSessionProof?(sessionId)
        }
        outboxVersion &+= 1
        answersPendingReconciliation = true
        return seq
    }

    /// Updates or clears transient in-memory proof associations for pending `.identify` rows
    /// matching `distinctId` byte-for-byte. When `sessionId` is supplied alongside a live
    /// `sessionProofProvider`, restored post-relaunch rows are bound directly to that session
    /// so synchronous revocations and returning-customer refreshes apply uniformly.
    package func updatePendingIdentifyProof(
        for distinctId: String,
        proof: String?,
        sessionId: UInt64? = nil
    ) async {
        guard !isShutDown, !locallyTombstoned, activeResetCount == 0 else {
            if let sessionId, !pendingIdentifyProofs.values.contains(where: { $0.sessionId == sessionId }) {
                onReleaseSessionProof?(sessionId)
            }
            return
        }
        let generation = installGeneration
        let normalized = IdentityService.normalizeIdentityProof(proof)
        let latestPending = try? await store.latestPendingIdentifySequence(for: distinctId)
        guard generation == installGeneration, !isShutDown, !locallyTombstoned, activeResetCount == 0 else {
            if let sessionId, !pendingIdentifyProofs.values.contains(where: { $0.sessionId == sessionId }) {
                onReleaseSessionProof?(sessionId)
            }
            return
        }

        // Update or clear any static (non-session-backed) pending entries for this exact customer.
        for (seq, entry) in pendingIdentifyProofs
        where entry.sessionId == nil && IdentityService.utf8Equal(entry.distinctId, distinctId) {
            if let normalized {
                pendingIdentifyProofs[seq]?.staticProof = normalized
            } else {
                pendingIdentifyProofs.removeValue(forKey: seq)
            }
        }

        guard let latestPending else {
            if let sessionId, !pendingIdentifyProofs.values.contains(where: { $0.sessionId == sessionId }) {
                onReleaseSessionProof?(sessionId)
            }
            return
        }

        if let sessionId, sessionProofProvider != nil {
            let existing = pendingIdentifyProofs[latestPending.seq]
            let resolvedWireN = existing?.wireN ?? latestPending.wireN
            let previousSessionId = existing?.sessionId
            // Keep existing session binding if already session-backed (IdentityService already
            // updated all matching sessions synchronously); otherwise bind restored row to `sessionId`.
            if let previousSessionId {
                pendingIdentifyProofs[latestPending.seq] = PendingIdentifyProof(
                    distinctId: distinctId,
                    sessionId: previousSessionId,
                    staticProof: nil,
                    wireN: resolvedWireN
                )
                if previousSessionId != sessionId,
                   !pendingIdentifyProofs.values.contains(where: { $0.sessionId == sessionId }) {
                    onReleaseSessionProof?(sessionId)
                }
            } else {
                pendingIdentifyProofs[latestPending.seq] = PendingIdentifyProof(
                    distinctId: distinctId,
                    sessionId: sessionId,
                    staticProof: nil,
                    wireN: resolvedWireN
                )
            }
            return
        }

        if var existing = pendingIdentifyProofs[latestPending.seq] {
            if existing.wireN == nil, let wireN = latestPending.wireN {
                existing.wireN = wireN
                pendingIdentifyProofs[latestPending.seq] = existing
            }
            if existing.sessionId == nil {
                if let normalized {
                    pendingIdentifyProofs[latestPending.seq]?.staticProof = normalized
                } else {
                    pendingIdentifyProofs.removeValue(forKey: latestPending.seq)
                }
            }
        } else if let normalized {
            pendingIdentifyProofs[latestPending.seq] = PendingIdentifyProof(
                distinctId: distinctId,
                sessionId: nil,
                staticProof: normalized,
                wireN: latestPending.wireN
            )
        }
    }

    @discardableResult
    package func resetIdentity(newAnonymousId: String) async throws -> Int64 {
        try await ensureOperationAllowed()
        let seq = try await mapStoreError {
            try await store.enqueueSyncItem(
                .reset(id: newAnonymousId),
                maxBytes: config.maxSyncBatchBytes
            )
        }
        outboxVersion &+= 1
        answersPendingReconciliation = true
        return seq
    }

    @discardableResult
    package func enqueueNuxReport(
        sessionId: String,
        experience: String,
        plan: String,
        reportNumber: UInt64,
        kind: SyncPrimerSaidKind,
        saidExperience: String?,
        saidPlan: String?,
        said: Data,
        ifInstallId expectedInstallId: UUID,
        ifDistinctIds expectedDistinctIds: [String]
    ) async throws -> EnqueuedNuxReport {
        try await ensureOperationAllowed()
        let result = try await mapStoreError {
            try await store.enqueueNuxReport(
                sessionId: sessionId,
                experience: experience,
                plan: plan,
                reportNumber: reportNumber,
                kind: kind,
                saidExperience: saidExperience,
                saidPlan: saidPlan,
                said: said,
                ifInstallId: expectedInstallId,
                ifDistinctIds: expectedDistinctIds,
                maxBytes: config.maxSyncBatchBytes
            )
        }
        if result.didInsert {
            outboxVersion &+= 1
            answersPendingReconciliation = true
        }
        return result
    }

    package func areNuxReportsTaken(
        sessionId: String,
        experience: String,
        plan: String,
        through maxReportNumber: UInt64,
        expectAnySyncItem: Bool,
        ifInstallId expectedInstallId: UUID
    ) async throws -> Bool {
        try await store.areNuxReportsTaken(
            sessionId: sessionId,
            experience: experience,
            plan: plan,
            through: maxReportNumber,
            expectAnySyncItem: expectAnySyncItem,
            ifInstallId: expectedInstallId
        )
    }

    package func pruneNuxReportDedup(
        sessionId: String,
        experience: String,
        plan: String,
        through maxReportNumber: UInt64,
        ifInstallId expectedInstallId: UUID
    ) async throws {
        try await store.pruneNuxReportDedup(
            sessionId: sessionId,
            experience: experience,
            plan: plan,
            through: maxReportNumber,
            ifInstallId: expectedInstallId
        )
    }

    // MARK: - Sync (`POST /v1/sync`)

    @discardableResult
    package func sync(
        open: Bool? = nil,
        haveProvider: HaveProvider? = nil,
        forceFullSync: Bool = false
    ) async throws -> SyncStateSnapshot {
        try await syncInternal(
            open: open,
            haveProvider: haveProvider,
            forceFullSync: forceFullSync
        ).snapshot
    }

    private func syncInternal(
        open: Bool? = nil,
        haveProvider: HaveProvider? = nil,
        forceFullSync: Bool = false,
        allowCoalescing: Bool = true
    ) async throws -> SyncRunResult {
        try await ensureOperationAllowed()
        let effectiveOpen = open ?? isForeground
        let requestedVersion = outboxVersion
        let entryGeneration = installGeneration
        let entryForegroundGen: UInt64? = effectiveOpen ? foregroundGeneration : nil

        // Single-flight coalescing when an equivalent, non-cancelled sync from the same
        // foreground session is already running.
        if allowCoalescing,
           !forceFullSync,
           haveProvider == nil,
           let existing = inFlightSyncTask,
           !existing.isCancelled,
           !inFlightSyncForceFull,
           !inFlightSyncExplicitHave,
           inFlightSyncVersion >= requestedVersion,
           (!effectiveOpen || (inFlightSyncOpen && inFlightSyncForegroundGeneration == foregroundGeneration))
        {
            return try await existing.value
        }

        let explicitProvider: ScopedHaveProvider? = haveProvider.map { provider in
            { @Sendable in HeldCopies.unscoped(await provider()) }
        }

        return try await runSerialized(entryGeneration: entryGeneration) { coordinator in
            try await coordinator.ensureOperationAllowed()
            if let expectedFg = entryForegroundGen, expectedFg != coordinator.foregroundGeneration {
                throw CancellationError()
            }
            let versionAtStart = coordinator.outboxVersion
            let task = Task {
                try await coordinator.runSyncLocked(
                    open: effectiveOpen,
                    explicitHaveProvider: explicitProvider,
                    forceFullSync: forceFullSync,
                    emptyBootstrapOnly: false,
                    generation: entryGeneration,
                    expectedForegroundGeneration: entryForegroundGen
                )
            }
            coordinator.inFlightSyncTask = task
            coordinator.inFlightSyncVersion = versionAtStart
            coordinator.inFlightSyncOpen = effectiveOpen
            coordinator.inFlightSyncForceFull = forceFullSync
            coordinator.inFlightSyncExplicitHave = (explicitProvider != nil)
            coordinator.inFlightSyncForegroundGeneration = entryForegroundGen
            defer {
                coordinator.inFlightSyncTask = nil
                coordinator.inFlightSyncForceFull = false
                coordinator.inFlightSyncExplicitHave = false
                coordinator.inFlightSyncForegroundGeneration = nil
            }
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        }
    }

    private struct SyncRunResult: Sendable {
        let snapshot: SyncStateSnapshot
        let wasDeferred: Bool
        let acknowledgedEventCount: Int
        let previewCommandMetadata: PreviewCommandMetadata?
    }

    private func runSyncLocked(
        open: Bool,
        explicitHaveProvider: ScopedHaveProvider?,
        forceFullSync: Bool,
        emptyBootstrapOnly: Bool,
        generation: UInt64,
        expectedForegroundGeneration: UInt64? = nil,
        proofOverride: (distinctId: String, proof: String)? = nil
    ) async throws -> SyncRunResult {
        var gapRetries = 0
        var redirectRetries = 0
        var batchLimit = max(1, config.maxSyncBatchSize)
        var attemptedBootstrapPublished = false
        var skippedEdgeDrainForOutage = false
        var omitHaveOnce = false
        var omitHaveNeedsOpenFollowUp = false
        var omitBootstrapOnce = false
        var totalAcknowledgedEvents = 0
        var previewCommandMetadata: PreviewCommandMetadata? = nil

        while true {
            try Task.checkCancellation()
            try checkGeneration(generation)
            if let expectedFg = expectedForegroundGeneration, expectedFg != foregroundGeneration {
                throw CancellationError()
            }
            if locallyTombstoned {
                await reconcilePendingTombstoneIfNeeded()
                throw SyncCoordinatorError.tombstoned
            }
            let install = await store.installState()
            guard !install.isTombstoned else {
                throw SyncCoordinatorError.tombstoned
            }

            // Reconcile any unclassified edge events if `published` is already cached.
            let preReconciled = try await store.reconcileEdgeEventsWithPublished()
            if preReconciled > 0 {
                answersPendingReconciliation = true
            }

            // 1. If unclassified edge events exist before the first `published` has arrived,
            //    run one empty sync first so newly classified counted events keep capture order.
            let stateBefore = await store.snapshot()
            let hasUnclassified: Bool
            if !emptyBootstrapOnly && !attemptedBootstrapPublished && stateBefore.published == nil {
                hasUnclassified = try await store.hasUnclassifiedEdgeEvents()
            } else {
                hasUnclassified = false
            }
            let isBootstrapEmptySync = hasUnclassified

            // 2. Peek next batch (without assigning wire_n) to handle pre-sync edge drain,
            //    then collect held copies and atomically prepare/defer/recheck inside SyncStore.
            if !emptyBootstrapOnly && !isBootstrapEmptySync {
                let storeSingleLane = await store.isSingleLaneFallbackActive()
                let singleLaneActive = eventsEndpointUnsupported || storeSingleLane
                let requireEdgeDrain = !singleLaneActive && !skippedEdgeDrainForOutage
                let peek = try await store.peekNextSyncBatch(
                    limit: batchLimit,
                    requireEmptyEdgeBeforeDrainSensitive: requireEdgeDrain
                )
                if peek.needsPreSyncEdgeDrain {
                    if try await attemptPreSyncEdgeDrainLocked(generation: generation) == false {
                        skippedEdgeDrainForOutage = true
                    }
                    continue
                }

                // Collect held copies BEFORE assigning wire_n so an out-of-scope foreground Nux
                // report or newly arrived drain-sensitive item can be checked atomically inside
                // `prepareSyncBatch`. Collection is cancellation-aware so `resetInstall` and
                // `stopForeground` never stall behind a blocked host callback.
                let activeProvider = explicitHaveProvider ?? defaultScopedHaveProvider
                let scopedHave: HeldCopies
                if omitHaveOnce {
                    scopedHave = .unscoped([])
                } else if let activeProvider {
                    scopedHave = try await Self.collectHeldCopiesCancellably(activeProvider)
                } else {
                    scopedHave = .unscoped([])
                }
                try Task.checkCancellation()
                try checkGeneration(generation)
                if let expectedFg = expectedForegroundGeneration, expectedFg != foregroundGeneration {
                    throw CancellationError()
                }

                let prepareResult = try await store.prepareSyncBatch(
                    limit: batchLimit,
                    maxBytes: config.maxSyncBatchBytes,
                    scopedHave: omitHaveOnce ? nil : scopedHave,
                    deferForegroundNuxIfOutOfScope: open && !omitHaveOnce,
                    requireEmptyEdgeBeforeDrainSensitive: requireEdgeDrain
                )
                let batch: PreparedSyncBatch
                switch prepareResult {
                case .ready(let prepared):
                    batch = prepared
                case .needsPreSyncEdgeDrain:
                    if try await attemptPreSyncEdgeDrainLocked(generation: generation) == false {
                        skippedEdgeDrainForOutage = true
                    }
                    continue
                case .deferredOutOfScopeNux:
                    if forceFullSync {
                        throw NuxieSyncApiError.transportError(
                            "Foreground Nux report deferred while held-copy provider is out of scope"
                        )
                    }
                    return SyncRunResult(
                        snapshot: await currentState(),
                        wasDeferred: true,
                        acknowledgedEventCount: totalAcknowledgedEvents,
                        previewCommandMetadata: previewCommandMetadata
                    )
                }

                let outcome = try await executeSyncWireRound(
                    batch: batch,
                    open: open,
                    scopedHave: scopedHave,
                    hasHaveProvider: activeProvider != nil,
                    omitHave: omitHaveOnce,
                    forceFullSync: forceFullSync,
                    isEmptyBootstrapOnly: false,
                    isBootstrapEmptySync: false,
                    generation: generation,
                    proofOverride: proofOverride,
                    gapRetries: &gapRetries,
                    redirectRetries: &redirectRetries,
                    batchLimit: &batchLimit,
                    omitHaveOnce: &omitHaveOnce,
                    omitHaveNeedsOpenFollowUp: &omitHaveNeedsOpenFollowUp,
                    omitBootstrapOnce: &omitBootstrapOnce,
                    attemptedBootstrapPublished: &attemptedBootstrapPublished,
                    totalAcknowledgedEvents: &totalAcknowledgedEvents,
                    previewCommandMetadata: &previewCommandMetadata
                )
                switch outcome {
                case .done(let snapshot):
                    return SyncRunResult(
                        snapshot: snapshot,
                        wasDeferred: false,
                        acknowledgedEventCount: totalAcknowledgedEvents,
                        previewCommandMetadata: previewCommandMetadata
                    )
                case .continueLoop:
                    continue
                }
            } else {
                // Empty sync (either initial publication bootstrap or sync-first empty bootstrap).
                if isBootstrapEmptySync {
                    attemptedBootstrapPublished = true
                }
                let activeProvider = emptyBootstrapOnly ? nil : (explicitHaveProvider ?? defaultScopedHaveProvider)
                let scopedHave: HeldCopies
                if emptyBootstrapOnly || omitHaveOnce {
                    scopedHave = .unscoped([])
                } else if let activeProvider {
                    scopedHave = try await Self.collectHeldCopiesCancellably(activeProvider)
                } else {
                    scopedHave = .unscoped([])
                }
                try Task.checkCancellation()
                try checkGeneration(generation)
                if let expectedFg = expectedForegroundGeneration, expectedFg != foregroundGeneration {
                    throw CancellationError()
                }

                let targetDistinctId = stateBefore.distinctId ?? install.initialDistinctId
                let syntheticBatch = PreparedSyncBatch(
                    install: install,
                    state: stateBefore,
                    items: [],
                    targetDistinctId: targetDistinctId,
                    containsIdentityChange: false,
                    containsNux: false,
                    hasIdentityChangeAfterBatch: false
                )
                let outcome = try await executeSyncWireRound(
                    batch: syntheticBatch,
                    open: emptyBootstrapOnly ? false : open,
                    scopedHave: scopedHave,
                    hasHaveProvider: activeProvider != nil,
                    omitHave: emptyBootstrapOnly || omitHaveOnce,
                    forceFullSync: forceFullSync && !emptyBootstrapOnly && !isBootstrapEmptySync,
                    isEmptyBootstrapOnly: emptyBootstrapOnly,
                    isBootstrapEmptySync: isBootstrapEmptySync,
                    generation: generation,
                    proofOverride: proofOverride,
                    gapRetries: &gapRetries,
                    redirectRetries: &redirectRetries,
                    batchLimit: &batchLimit,
                    omitHaveOnce: &omitHaveOnce,
                    omitHaveNeedsOpenFollowUp: &omitHaveNeedsOpenFollowUp,
                    omitBootstrapOnce: &omitBootstrapOnce,
                    attemptedBootstrapPublished: &attemptedBootstrapPublished,
                    totalAcknowledgedEvents: &totalAcknowledgedEvents,
                    previewCommandMetadata: &previewCommandMetadata
                )
                switch outcome {
                case .done(let snapshot):
                    return SyncRunResult(
                        snapshot: snapshot,
                        wasDeferred: false,
                        acknowledgedEventCount: totalAcknowledgedEvents,
                        previewCommandMetadata: previewCommandMetadata
                    )
                case .continueLoop:
                    continue
                }
            }
        }
    }

    private enum WireRoundOutcome {
        case done(SyncStateSnapshot)
        case continueLoop
    }

    private func executeSyncWireRound(
        batch: PreparedSyncBatch,
        open: Bool,
        scopedHave: HeldCopies,
        hasHaveProvider: Bool,
        omitHave: Bool,
        forceFullSync: Bool,
        isEmptyBootstrapOnly: Bool,
        isBootstrapEmptySync: Bool,
        generation: UInt64,
        proofOverride: (distinctId: String, proof: String)?,
        gapRetries: inout Int,
        redirectRetries: inout Int,
        batchLimit: inout Int,
        omitHaveOnce: inout Bool,
        omitHaveNeedsOpenFollowUp: inout Bool,
        omitBootstrapOnce: inout Bool,
        attemptedBootstrapPublished: inout Bool,
        totalAcknowledgedEvents: inout Int,
        previewCommandMetadata: inout PreviewCommandMetadata?
    ) async throws -> WireRoundOutcome {
        let roundForegroundGen = foregroundGeneration
        let dedupHave = Self.deduplicateHeldCopies(scopedHave.copies)
        let haveInScope = !omitHave && scopedHave.matches(
            installId: batch.install.installId,
            distinctId: batch.targetDistinctId
        )
        let wireHave = haveInScope ? dedupHave : []
        let wireOmittedHave = !haveInScope
        let effectiveOpen = open && haveInScope

        var haveMap: [String: HeldCopy] = [:]
        for copy in wireHave { haveMap[copy.experience] = copy }
        let nuxActive = hasHaveProvider || !wireHave.isEmpty
        let needsForegroundAnswerRefresh = effectiveOpen
            && nuxActive
            && lastAnswersForegroundGeneration != roundForegroundGen
        let needsAnswersRefresh = !wireOmittedHave && (
            batch.state.answersOmittedHave
                || haveMap != batch.state.answersHave
                || (nuxActive && batch.state.answersSyncSequence == 0)
                || ((nuxActive || effectiveOpen) && batch.state.publishedTag != nil && batch.state.answersPublishedTag != batch.state.publishedTag)
                || (effectiveOpen && !batch.state.answersWereOpen)
                || needsForegroundAnswerRefresh
        )

        let shouldAttachBootstrap = !isEmptyBootstrapOnly
            && !omitBootstrapOnce
            && (needsBootstrapInventory || forceFullSync || batch.state.publishedTag == nil)
        let bootstrapPayload: SyncBootstrapRequest?
        if shouldAttachBootstrap, let bootstrapProvider {
            bootstrapPayload = await bootstrapProvider()
            try Task.checkCancellation()
            try checkGeneration(generation)
        } else {
            bootstrapPayload = nil
        }

        let wireItems: [SyncItem] = batch.items.map { item in
            if case .identify(let id, let existingProof) = item.payload {
                let outboxSeq = batch.itemOutboxSequences[item.n]
                if let outboxSeq, pendingIdentifyProofs[outboxSeq] != nil {
                    pendingIdentifyProofs[outboxSeq]?.wireN = item.n
                }
                let proof = resolveIdentifyItemProof(
                    for: id,
                    outboxSeq: outboxSeq,
                    existing: existingProof,
                    proofOverride: proofOverride
                )
                return SyncItem(n: item.n, payload: .identify(id: id, proof: proof))
            }
            return item
        }
        let scopedHeaderOverride: String? = proofOverride.flatMap { override in
            IdentityService.utf8Equal(override.distinctId, batch.targetDistinctId) ? override.proof : nil
        }
        let wireIdentityProof = identityProofHeader(
            for: batch.targetDistinctId,
            override: scopedHeaderOverride
        )

        let request = SyncRequest(
            key: api.apiKey,
            install: batch.install.installId,
            personId: batch.install.initialDistinctId,
            items: wireItems,
            open: effectiveOpen,
            have: wireHave,
            published: batch.state.publishedTag,
            facts: batch.containsIdentityChange ? nil : batch.state.requestFactsRevision,
            revision: (forceFullSync || needsAnswersRefresh || batch.containsIdentityChange) ? nil : batch.state.revision,
            bootstrap: bootstrapPayload
        )

        do {
            let response = try await recordSyncRoundTrip {
                try await api.sync(
                    request,
                    baseURL: batch.state.home,
                    identityProof: wireIdentityProof
                )
            }
            try checkGeneration(generation)
            syncRetryNotBefore = nil

            let blobsToIngest: ([String: SyncInlineBlob], InlineBlobHandler)?
            if let blobs = response.blobs, !blobs.isEmpty, let handler = inlineBlobHandler {
                blobsToIngest = (blobs, handler)
                inlineBlobIngestionInFlight = true
            } else {
                blobsToIngest = nil
            }
            defer {
                if blobsToIngest != nil {
                    finishInlineBlobIngestionFence()
                }
            }

            let (updated, ackedEvents) = try await store.applySyncResponseAndAcknowledge(
                response,
                installId: batch.install.installId,
                sentHave: wireHave,
                omittedHave: wireOmittedHave,
                sentPublishedTag: request.published,
                wasOpen: effectiveOpen
            )
            prunePendingIdentifyProofs(
                takenThrough: response.taken,
                batchOutboxSequences: batch.itemOutboxSequences
            )
            totalAcknowledgedEvents += ackedEvents
            let reconciled = try await store.reconcileEdgeEventsWithPublished()
            if let (blobs, handler) = blobsToIngest {
                try checkGeneration(generation)
                await handler(blobs, updated)
                try checkGeneration(generation)
            }
            if !isEmptyBootstrapOnly && !omitBootstrapOnce && updated.publishedTag != nil {
                needsBootstrapInventory = false
            }

            let remaining = isEmptyBootstrapOnly ? 0 : try await store.pendingSyncItemCount()
            let madeProgress = batch.items.last.map { response.taken >= $0.n } ?? false
            let shouldFollowUpOpen = !isEmptyBootstrapOnly && omitHaveNeedsOpenFollowUp && open && remaining == 0
            let arrivedWhileIdle = batch.items.isEmpty && remaining > 0
            let willContinuePending = !isEmptyBootstrapOnly
                && remaining > 0
                && (madeProgress || isBootstrapEmptySync || reconciled > 0 || arrivedWhileIdle)

            if !isEmptyBootstrapOnly {
                answersPendingReconciliation = remaining > 0 || shouldFollowUpOpen
                let receivedFreshAnswers = updated.answersSyncSequence > batch.state.answersSyncSequence
                if receivedFreshAnswers && !wireOmittedHave && roundForegroundGen == foregroundGeneration {
                    lastAnswersForegroundGeneration = roundForegroundGen
                } else if roundForegroundGen != foregroundGeneration {
                    lastAnswersForegroundGeneration = nil
                }
            }

            let publishedSnapshot = publish(updated)
            if !isPreviewSession {
                let rawRuntimeId = response.platformRuntimeIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
                let normalizedRuntimeId = (rawRuntimeId?.isEmpty == false) ? rawRuntimeId : nil
                await onPlatformRuntimeIdentifier?(normalizedRuntimeId)
            }
            if let metadata = response.previewCommandMetadata {
                previewCommandMetadata = PreviewCommandMetadata.merge(previewCommandMetadata, metadata)
                pendingSerializedPreviewCommandMetadata = PreviewCommandMetadata.merge(
                    pendingSerializedPreviewCommandMetadata,
                    metadata
                )
            }

            if isEmptyBootstrapOnly {
                return .done(publishedSnapshot)
            }

            // Reset one-shot 413 `omitHave`/`omitBootstrap` flags now that this round succeeded.
            omitHaveOnce = false
            omitHaveNeedsOpenFollowUp = false
            omitBootstrapOnce = false

            if willContinuePending {
                gapRetries = 0
                return .continueLoop
            }
            if shouldFollowUpOpen {
                gapRetries = 0
                return .continueLoop
            }
            return .done(publishedSnapshot)
        } catch let error as NuxieSyncApiError {
            try checkGeneration(generation)
            recordRetryAfter(from: error)
            switch error {
            case .syncGap(let taken, _):
                let isContiguous = try await store.acknowledgeGap(
                    through: taken,
                    installId: batch.install.installId
                )
                prunePendingIdentifyProofs(
                    takenThrough: taken,
                    batchOutboxSequences: batch.itemOutboxSequences
                )
                if isContiguous && gapRetries < config.maxGapRetries {
                    gapRetries += 1
                    return .continueLoop
                }
                throw error

            case .payloadTooLarge:
                if batch.items.count > 1 {
                    batchLimit = max(1, batch.items.count / 2)
                    return .continueLoop
                }
                if bootstrapPayload != nil && !omitBootstrapOnce {
                    omitBootstrapOnce = true
                    if isBootstrapEmptySync {
                        attemptedBootstrapPublished = false
                    }
                    return .continueLoop
                }
                if !wireHave.isEmpty && (!effectiveOpen || !batch.containsNux) {
                    omitHaveOnce = true
                    omitHaveNeedsOpenFollowUp = effectiveOpen && !batch.items.isEmpty
                    return .continueLoop
                }
                throw error

            case .moved(_, let home, _):
                let (updated, changed) = try await store.setHome(home, installId: batch.install.installId)
                if changed {
                    publish(updated)
                }
                if redirectRetries < config.maxRedirectRetries {
                    redirectRetries += 1
                    return .continueLoop
                }
                throw error

            case .gone:
                await handleGoneLocked(installId: batch.install.installId)
                throw error

            case .previewSessionEnded(let reason, _):
                await handlePreviewSessionEndedLocked(reason: reason)
                throw error

            case .serviceUnavailable, .timeout, .transportError:
                if !isEmptyBootstrapOnly {
                    scheduleOriginOutagePublishedFallbackIfNeeded(
                        batch: batch,
                        generation: generation
                    )
                }
                throw error

            case .httpError(let statusCode, _, _) where (500...599).contains(statusCode):
                if !isEmptyBootstrapOnly {
                    scheduleOriginOutagePublishedFallbackIfNeeded(
                        batch: batch,
                        generation: generation
                    )
                }
                throw error

            default:
                throw error
            }
        }
    }

    /// Degraded fallback: when `/v1/sync` fails due to a `503` / origin `5xx`
    /// outage and no usable publication catalog is cached yet, schedule Edge
    /// `GET /v1/published` recovery OFF the serialized mutation lane (single-flight,
    /// install/generation-fenced) so purchases, calls, flushes, and retries are
    /// never blocked behind a slow Edge GET.
    private func scheduleOriginOutagePublishedFallbackIfNeeded(
        batch: PreparedSyncBatch,
        generation: UInt64
    ) {
        guard !isShutDown, !locallyTombstoned, previewSessionEndedReason == nil, activeResetCount == 0 else { return }
        guard batch.state.published?.hasUsableCatalog != true else { return }
        guard originOutageFallbackTask == nil else { return }
        let taskId = UUID()
        originOutageFallbackTaskId = taskId
        originOutageFallbackTask = Task { [weak self] in
            guard let self else { return }
            _ = try? await self.fetchPublished(onlyIfEmpty: true)
            await self.clearOriginOutageFallbackTask(id: taskId)
        }
    }

    private func clearOriginOutageFallbackTask(id: UUID) {
        guard originOutageFallbackTaskId == id else { return }
        originOutageFallbackTask = nil
        originOutageFallbackTaskId = nil
    }

    private func markBootstrapInventoryNeeded() {
        needsBootstrapInventory = true
    }

    // MARK: - Dual-Lane Edge Events (`POST /v1/events` + `404` Fallback)

    @discardableResult
    package func flushEvents() async throws -> Int {
        try await ensureOperationAllowed()
        let generation = installGeneration
        return try await runSerialized(entryGeneration: generation) { coordinator in
            try await coordinator.ensureOperationAllowed()
            let outcome = try await coordinator.drainEdgeEventsLocked(generation: generation)
            var syncedEvents = 0
            if outcome.needsSync {
                do {
                    let syncResult = try await coordinator.runSyncLocked(
                        open: coordinator.isForeground,
                        explicitHaveProvider: nil,
                        forceFullSync: false,
                        emptyBootstrapOnly: false,
                        generation: generation
                    )
                    syncedEvents = syncResult.acknowledgedEventCount
                } catch {
                    let isFatal: Bool
                    if error is CancellationError {
                        isFatal = true
                    } else if let coordErr = error as? SyncCoordinatorError,
                              coordErr == .tombstoned || coordErr == .installResetInFlight
                    {
                        isFatal = true
                    } else if let apiErr = error as? NuxieSyncApiError, case .gone = apiErr {
                        isFatal = true
                    } else if let apiErr = error as? NuxieSyncApiError, case .previewSessionEnded = apiErr {
                        isFatal = true
                    } else {
                        isFatal = false
                    }
                    if outcome.accepted > 0 && !isFatal {
                        LogDebug("Edge flush accepted \(outcome.accepted) event(s); follow-up /v1/sync deferred after transient error: \(error)")
                        return outcome.accepted
                    }
                    throw error
                }
            }
            return outcome.accepted + syncedEvents
        }
    }

    private struct EdgeDrainOutcome {
        let accepted: Int
        let needsSync: Bool
    }

    private func drainEdgeEventsLocked(generation: UInt64) async throws -> EdgeDrainOutcome {
        try checkGeneration(generation)
        if locallyTombstoned {
            await reconcilePendingTombstoneIfNeeded()
            throw SyncCoordinatorError.tombstoned
        }
        let install = await store.installState()
        guard !install.isTombstoned else {
            throw SyncCoordinatorError.tombstoned
        }

        let storeSingleLane = await store.isSingleLaneFallbackActive()
        if eventsEndpointUnsupported || storeSingleLane {
            let promoted = try await store.promoteAllEdgeEventsToSync(installId: install.installId)
            eventsEndpointUnsupported = true
            let pendingSync = try await store.pendingSyncItemCount()
            return EdgeDrainOutcome(accepted: 0, needsSync: promoted > 0 || pendingSync > 0)
        }

        // Always reconcile pending Edge rows against any cached publication BEFORE draining Edge,
        // so rows from a prior launch whose publication was already saved are never deleted on ack.
        _ = try await store.reconcileEdgeEventsWithPublished()

        // Before acknowledging Edge delivery on a fresh install, ensure `published` has arrived
        // so `counted_events` are classified and retained for `/v1/sync` instead of deleted on ack.
        let initialSnapshot = await store.snapshot()
        if initialSnapshot.published == nil, try await store.hasUnclassifiedEdgeEvents() {
            var classifiedViaEdge = false
            do {
                let fetched = try await recordSyncRoundTrip(cacheable: true) {
                    try await api.fetchPublished(ifNoneMatch: nil)
                }
                try checkGeneration(generation)
                if case .modified(let published, let etag) = fetched {
                    let applied = try await store.applyPublishedIfEmpty(
                        published,
                        etag: etag,
                        installId: install.installId
                    )
                    if applied.didApply {
                        publish(applied.snapshot)
                    }
                    if applied.snapshot.published != nil {
                        _ = try await store.reconcileEdgeEventsWithPublished()
                        classifiedViaEdge = true
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as NuxieSyncApiError {
                if case .previewSessionEnded(let reason, _) = error {
                    await handlePreviewSessionEndedLocked(reason: reason)
                    throw error
                }
                // `GET /v1/published` is not install-scoped; never tombstone on its errors.
                // Fall through to the install-scoped empty bootstrap `/v1/sync`.
                try checkGeneration(generation)
            } catch {
                // `GET /v1/published` is not install-scoped; never tombstone on its errors.
                // Fall through to the install-scoped empty bootstrap `/v1/sync`.
                try checkGeneration(generation)
            }

            let postFetchPublished = await store.snapshot().published
            if !classifiedViaEdge && postFetchPublished == nil {
                _ = try await runSyncLocked(
                    open: false,
                    explicitHaveProvider: nil,
                    forceFullSync: false,
                    emptyBootstrapOnly: true,
                    generation: generation
                )
                _ = try await store.reconcileEdgeEventsWithPublished()
            }
        }

        var totalAccepted = 0
        var batchLimit = max(1, config.maxEdgeBatchSize)

        while true {
            try Task.checkCancellation()
            try checkGeneration(generation)
            let pending = try await store.pendingEdgeEvents(
                limit: batchLimit,
                maxBytes: config.maxSyncBatchBytes
            )
            guard !pending.isEmpty else {
                let pendingSync = try await store.pendingSyncItemCount()
                return EdgeDrainOutcome(accepted: totalAccepted, needsSync: pendingSync > 0)
            }

            let request = SyncEventsBatchRequest(
                key: api.apiKey,
                install: install.installId,
                events: pending.map(\.event)
            )
            do {
                let response = try await api.sendEvents(request)
                try checkGeneration(generation)
                let ackCount = min(max(0, response.accepted), pending.count)
                if ackCount > 0 {
                    try await store.acknowledgeEdgeEvents(
                        sequences: pending.prefix(ackCount).map(\.sequence),
                        installId: install.installId
                    )
                    totalAccepted += ackCount
                } else {
                    throw NuxieSyncApiError.transportError("Edge /v1/events accepted 0 of \(pending.count) events")
                }
            } catch let error as NuxieSyncApiError {
                try checkGeneration(generation)
                switch error {
                case .notFound:
                    LogInfo("POST /v1/events returned 404; falling back to single-lane POST /v1/sync")
                    _ = try await store.promoteAllEdgeEventsToSync(installId: install.installId)
                    eventsEndpointUnsupported = true
                    outboxVersion &+= 1
                    return EdgeDrainOutcome(accepted: totalAccepted, needsSync: true)

                case .payloadTooLarge:
                    if pending.count > 1 {
                        batchLimit = max(1, pending.count / 2)
                        continue
                    }
                    // Drop unsendable oversized singleton edge event so it does not block the queue.
                    try await store.acknowledgeEdgeEvents(
                        sequences: [pending[0].sequence],
                        installId: install.installId
                    )
                    LogWarning("Dropped oversized edge event \(pending[0].event.id) after HTTP 413")
                    continue

                case .gone:
                    await handleGoneLocked(installId: install.installId)
                    throw error

                case .previewSessionEnded(let reason, _):
                    await handlePreviewSessionEndedLocked(reason: reason)
                    throw error

                default:
                    throw error
                }
            }
        }
    }

    // MARK: - Stateful Routes (`/v1/purchase`, `/v1/spend`, `/v1/call`, `/v1/published`)

    package func submitPurchase(
        transactionJwt: String,
        reason: SyncPurchaseReason,
        expectedDistinctId: String? = nil
    ) async throws -> SyncPurchaseResponse {
        try await ensureOperationAllowed()
        let generation = installGeneration
        let currentInstall = await store.installState()
        if let expectedDistinctId, !IdentityService.utf8Equal(currentInstall.currentDistinctId, expectedDistinctId) {
            throw SyncCoordinatorError.identityChangedInFlight
        }
        let pinnedDistinctId = expectedDistinctId ?? currentInstall.currentDistinctId
        return try await runSerialized(entryGeneration: generation) { coordinator in
            try await coordinator.ensureOperationAllowed()
            return try await coordinator.runStatefulActionLocked(
                generation: generation,
                pinnedDistinctId: pinnedDistinctId,
                expectedInstallId: nil,
                expectedDistinctIds: expectedDistinctId.map { [$0] }
            ) { install, state in
                let request = SyncPurchaseRequest(
                    key: coordinator.api.apiKey,
                    install: install.installId,
                    transactionJwt: transactionJwt,
                    reason: reason,
                    facts: state.requestFactsRevision
                )
                let response = try await coordinator.api.purchase(request, baseURL: state.home)
                try coordinator.checkGeneration(generation)
                let (updated, didUpdate) = try await coordinator.store.applyFacts(
                    response.facts,
                    serverNow: response.now,
                    installId: install.installId
                )
                if didUpdate {
                    coordinator.publish(updated)
                }
                return response
            }
        }
    }

    package func submitTestStorePurchase(
        productId: String,
        transactionId: String,
        expectedInstallId: UUID? = nil,
        expectedDistinctId: String? = nil
    ) async throws -> SyncPurchaseResponse {
        try await ensureOperationAllowed()
        let generation = installGeneration
        let currentInstall = await store.installState()
        if let expectedInstallId, currentInstall.installId != expectedInstallId {
            throw SyncCoordinatorError.installResetInFlight
        }
        if let expectedDistinctId, !IdentityService.utf8Equal(currentInstall.currentDistinctId, expectedDistinctId) {
            throw SyncCoordinatorError.identityChangedInFlight
        }
        let pinnedDistinctId = expectedDistinctId ?? currentInstall.currentDistinctId
        return try await runSerialized(entryGeneration: generation) { coordinator in
            try await coordinator.ensureOperationAllowed()
            return try await coordinator.runStatefulActionLocked(
                generation: generation,
                pinnedDistinctId: pinnedDistinctId,
                expectedInstallId: expectedInstallId,
                expectedDistinctIds: expectedDistinctId.map { [$0] }
            ) { install, state in
                let request = SyncTestStorePurchaseRequest(
                    key: coordinator.api.apiKey,
                    install: install.installId,
                    productId: productId,
                    transactionId: transactionId,
                    facts: state.requestFactsRevision
                )
                let response = try await coordinator.api.testStorePurchase(request, baseURL: state.home)
                try coordinator.checkGeneration(generation)
                let (updated, didUpdate) = try await coordinator.store.applyFacts(
                    response.facts,
                    serverNow: response.now,
                    installId: install.installId
                )
                if didUpdate {
                    coordinator.publish(updated)
                }
                return response
            }
        }
    }

    package func spend(
        feature: String,
        amount: Int64,
        operation: String,
        expectedInstallId: UUID? = nil,
        expectedDistinctId: String? = nil
    ) async throws -> SyncSpendResponse {
        try await ensureOperationAllowed()
        let generation = installGeneration
        let currentInstall = await store.installState()
        if let expectedInstallId, currentInstall.installId != expectedInstallId {
            throw SyncCoordinatorError.installResetInFlight
        }
        if let expectedDistinctId, !IdentityService.utf8Equal(currentInstall.currentDistinctId, expectedDistinctId) {
            throw SyncCoordinatorError.identityChangedInFlight
        }
        let pinnedDistinctId = expectedDistinctId ?? currentInstall.currentDistinctId
        return try await runSerialized(entryGeneration: generation) { coordinator in
            try await coordinator.ensureOperationAllowed()
            return try await coordinator.runStatefulActionLocked(
                generation: generation,
                pinnedDistinctId: pinnedDistinctId,
                expectedInstallId: expectedInstallId,
                expectedDistinctIds: expectedDistinctId.map { [$0] }
            ) { install, state in
                let request = SyncSpendRequest(
                    key: coordinator.api.apiKey,
                    install: install.installId,
                    feature: feature,
                    amount: amount,
                    operation: operation,
                    facts: state.requestFactsRevision
                )
                let response = try await coordinator.api.spend(
                    request,
                    baseURL: state.home,
                    identityProof: coordinator.identityProofHeader(for: pinnedDistinctId)
                )
                try coordinator.checkGeneration(generation)
                let (updated, didUpdate) = try await coordinator.store.applyFacts(
                    response.facts,
                    serverNow: response.now,
                    installId: install.installId
                )
                if didUpdate {
                    coordinator.publish(updated)
                }
                return response
            }
        }
    }

    package func call(
        experience: String,
        callId: SyncCallId,
        send: String,
        arguments: [String: AnyCodable] = [:],
        ifInstallId expectedInstallId: UUID? = nil,
        ifDistinctIds expectedDistinctIds: [String]? = nil
    ) async throws -> SyncCallResponse {
        try await ensureOperationAllowed()
        let generation = installGeneration
        let pinnedDistinctId = await store.installState().currentDistinctId
        return try await runSerialized(entryGeneration: generation) { coordinator in
            try await coordinator.ensureOperationAllowed()
            return try await coordinator.runStatefulActionLocked(
                generation: generation,
                pinnedDistinctId: pinnedDistinctId,
                expectedInstallId: expectedInstallId,
                expectedDistinctIds: expectedDistinctIds
            ) { install, state in
                let request = SyncCallRequest(
                    key: coordinator.api.apiKey,
                    install: install.installId,
                    experience: experience,
                    call: callId,
                    send: send,
                    arguments: arguments
                )
                let response = try await coordinator.api.call(
                    request,
                    baseURL: state.home,
                    identityProof: coordinator.identityProofHeader(for: pinnedDistinctId)
                )
                try coordinator.checkGeneration(generation)
                return response
            }
        }
    }

    private func runStatefulActionLocked<T: Sendable>(
        generation: UInt64,
        pinnedDistinctId: String,
        expectedInstallId: UUID?,
        expectedDistinctIds: [String]?,
        perform: (SyncInstallState, SyncStateSnapshot) async throws -> T
    ) async throws -> T {
        var syncedFirst = false
        var redirected = false

        if locallyTombstoned {
            await reconcilePendingTombstoneIfNeeded()
            throw SyncCoordinatorError.tombstoned
        }

        // Verify the active identity still matches the one pinned before entering the FIFO lane.
        let initialInstall = await store.installState()
        let initialState = await store.snapshot()
        try verifyScopedInstallAndIdentity(
            install: initialInstall,
            expectedInstallId: expectedInstallId,
            expectedDistinctIds: expectedDistinctIds
        )
        guard IdentityService.utf8Equal(initialInstall.currentDistinctId, pinnedDistinctId) else {
            throw SyncCoordinatorError.identityChangedInFlight
        }
        let hasIdentityDesync = initialState.distinctId.map { !IdentityService.utf8Equal($0, pinnedDistinctId) } ?? false
        let hasPendingIdentity = try await store.hasPendingIdentityMutation()
        if hasPendingIdentity || hasIdentityDesync {
            _ = try await runSyncLocked(
                open: isForeground,
                explicitHaveProvider: nil,
                forceFullSync: false,
                emptyBootstrapOnly: false,
                generation: generation
            )
            syncedFirst = true
        }

        while true {
            try Task.checkCancellation()
            try checkGeneration(generation)
            if locallyTombstoned {
                await reconcilePendingTombstoneIfNeeded()
                throw SyncCoordinatorError.tombstoned
            }
            let install = await store.installState()
            let state = await store.snapshot()
            try verifyScopedInstallAndIdentity(
                install: install,
                expectedInstallId: expectedInstallId,
                expectedDistinctIds: expectedDistinctIds
            )
            guard IdentityService.utf8Equal(install.currentDistinctId, pinnedDistinctId) else {
                throw SyncCoordinatorError.identityChangedInFlight
            }
            if try await store.hasPendingIdentityMutation() {
                throw SyncCoordinatorError.identityChangedInFlight
            }
            if let syncedDistinctId = state.distinctId, !IdentityService.utf8Equal(syncedDistinctId, pinnedDistinctId) {
                throw SyncCoordinatorError.identityChangedInFlight
            }
            if syncedFirst && !IdentityService.utf8Equal(state.distinctId, pinnedDistinctId) {
                throw SyncCoordinatorError.identityChangedInFlight
            }

            do {
                return try await perform(install, state)
            } catch let error as NuxieSyncApiError {
                try checkGeneration(generation)
                switch error {
                case .syncFirstRequired where !syncedFirst:
                    syncedFirst = true
                    let syncResult = try await runSyncLocked(
                        open: isForeground,
                        explicitHaveProvider: nil,
                        forceFullSync: false,
                        emptyBootstrapOnly: false,
                        generation: generation
                    )
                    if syncResult.wasDeferred {
                        _ = try await runSyncLocked(
                            open: false,
                            explicitHaveProvider: nil,
                            forceFullSync: false,
                            emptyBootstrapOnly: true,
                            generation: generation
                        )
                    }
                    continue

                case .moved(_, let home, _) where !redirected:
                    redirected = true
                    let (updated, changed) = try await store.setHome(home, installId: install.installId)
                    if changed {
                        publish(updated)
                    }
                    continue

                case .gone:
                    await handleGoneLocked(installId: install.installId)
                    throw error

                case .previewSessionEnded(let reason, _):
                    await handlePreviewSessionEndedLocked(reason: reason)
                    throw error

                default:
                    throw error
                }
            }
        }
    }

    /// Executes `POST /v1/preview/simulate-purchase` inside an active `PreviewSession` (`ps:*`),
    /// automatically handling `409 sync first`, committing returned `facts` directly into preview
    /// `SyncStore`, and failing closed on `410 preview_session_ended`.
    package func submitSimulatedPreviewPurchase(
        productId: String,
        transactionId: String? = nil,
        expectedInstallId: UUID? = nil,
        expectedDistinctId: String? = nil
    ) async throws -> PreviewSimulatePurchaseResponse {
        try await ensureOperationAllowed()
        let generation = installGeneration
        let currentInstall = await store.installState()
        if let expectedInstallId, currentInstall.installId != expectedInstallId {
            throw SyncCoordinatorError.installResetInFlight
        }
        if let expectedDistinctId, !IdentityService.utf8Equal(currentInstall.currentDistinctId, expectedDistinctId) {
            throw SyncCoordinatorError.identityChangedInFlight
        }
        let pinnedDistinctId = expectedDistinctId ?? currentInstall.currentDistinctId
        return try await runSerialized(entryGeneration: generation) { coordinator in
            try await coordinator.ensureOperationAllowed()
            return try await coordinator.runStatefulActionLocked(
                generation: generation,
                pinnedDistinctId: pinnedDistinctId,
                expectedInstallId: expectedInstallId,
                expectedDistinctIds: expectedDistinctId.map { [$0] }
            ) { install, state in
                let request = PreviewSimulatePurchaseRequest(
                    install: install.installId,
                    productId: productId,
                    transactionId: transactionId,
                    facts: state.requestFactsRevision
                )
                let response = try await coordinator.api.simulatePreviewPurchase(request, baseURL: state.home)
                try coordinator.checkGeneration(generation)
                let (updated, didUpdate) = try await coordinator.store.applyFacts(
                    response.facts,
                    serverNow: response.now,
                    installId: install.installId
                )
                if didUpdate {
                    coordinator.publish(updated)
                }
                return response
            }
        }
    }

    /// Fetches authenticated customer-scoped custom data (`sdk_customer_read` ONLY) live
    /// from `GET /v1/custom-data` without local caching.
    ///
    /// - Flushes any pending `identify`/`reset` outbox mutation before calling `/v1/custom-data`.
    /// - Runs the HTTP `GET` off the serialized mutation lane so a concurrent `reset()` or
    ///   `identify(otherUser)` never deadlocks, and rejects the response fail-closed with
    ///   `SdkCustomDataError.identityChangedInFlight` if the install or active identity changed.
    package func fetchCustomData(
        filter: SdkCustomDataFilter? = nil,
        proof: String? = nil,
        expectedDistinctId: String? = nil
    ) async throws -> SdkCustomerCustomData {
        try filter?.validateForServerRequest()

        do {
            try await ensureOperationAllowed()
        } catch let apiError as NuxieSyncApiError {
            if case .previewSessionEnded(let reason, _) = apiError {
                throw PreviewSessionError.sessionEnded(reason)
            }
            throw SdkCustomDataError.from(apiError)
        } catch {
            throw SdkCustomDataError.from(error)
        }

        let entryGeneration = installGeneration
        let initialInstall = await store.installState()
        guard !initialInstall.isTombstoned else {
            throw SdkCustomDataError.installDeleted
        }
        if let expectedDistinctId, !IdentityService.utf8Equal(initialInstall.currentDistinctId, expectedDistinctId) {
            throw SdkCustomDataError.identityChangedInFlight
        }
        let pinnedDistinctId = expectedDistinctId ?? initialInstall.currentDistinctId
        let pinnedInstallId = initialInstall.installId
        let normalizedOverrideProof = IdentityService.normalizeIdentityProof(proof)
        let syncProofOverride: (distinctId: String, proof: String)? = normalizedOverrideProof.map {
            (pinnedDistinctId, $0)
        }

        let initialState = await store.snapshot()
        let hasPendingIdentity = (try? await store.hasPendingIdentityMutation()) ?? false
        let hasIdentityDesync = initialState.distinctId.map { !IdentityService.utf8Equal($0, pinnedDistinctId) } ?? false
        if hasPendingIdentity || hasIdentityDesync {
            do {
                _ = try await runSerialized(entryGeneration: entryGeneration) { coordinator in
                    try await coordinator.ensureOperationAllowed()
                    return try await coordinator.runSyncLocked(
                        open: coordinator.isForeground,
                        explicitHaveProvider: nil,
                        forceFullSync: false,
                        emptyBootstrapOnly: false,
                        generation: entryGeneration,
                        proofOverride: syncProofOverride
                    )
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let apiError as NuxieSyncApiError {
                if case .previewSessionEnded(let reason, _) = apiError {
                    throw PreviewSessionError.sessionEnded(reason)
                }
                throw SdkCustomDataError.from(apiError)
            } catch {
                throw SdkCustomDataError.from(error)
            }
        }

        try await verifyCustomDataContextUnchanged(
            expectedGeneration: entryGeneration,
            expectedInstallId: pinnedInstallId,
            expectedDistinctId: pinnedDistinctId
        )

        let proofHeader = identityProofHeader(
            for: pinnedDistinctId,
            override: normalizedOverrideProof
        )
        var currentBaseURL = (await store.snapshot()).home
        var redirected = false

        while true {
            try Task.checkCancellation()
            try await verifyCustomDataContextUnchanged(
                expectedGeneration: entryGeneration,
                expectedInstallId: pinnedInstallId,
                expectedDistinctId: pinnedDistinctId
            )

            do {
                let data = try await api.fetchCustomData(
                    install: pinnedInstallId,
                    filter: filter,
                    identityProof: proofHeader,
                    baseURL: currentBaseURL
                )
                try await verifyCustomDataContextUnchanged(
                    expectedGeneration: entryGeneration,
                    expectedInstallId: pinnedInstallId,
                    expectedDistinctId: pinnedDistinctId
                )
                return data
            } catch is CancellationError {
                throw CancellationError()
            } catch let apiError as NuxieSyncApiError {
                // If identity or install already moved on while this GET was in flight,
                // fail closed without mutating the new install's state.
                if (try? await verifyCustomDataContextUnchanged(
                    expectedGeneration: entryGeneration,
                    expectedInstallId: pinnedInstallId,
                    expectedDistinctId: pinnedDistinctId
                )) == nil {
                    throw SdkCustomDataError.identityChangedInFlight
                }
                switch apiError {
                case .gone:
                    _ = try? await runSerialized(entryGeneration: entryGeneration) { coordinator in
                        await coordinator.handleGoneLocked(installId: pinnedInstallId)
                    }
                    throw SdkCustomDataError.installDeleted
                case .previewSessionEnded(let reason, _):
                    await handlePreviewSessionEndedLocked(reason: reason)
                    throw PreviewSessionError.sessionEnded(reason)
                case .moved(let region, let home, _):
                    let activeOrigin = currentBaseURL ?? api.baseURL
                    _ = try? await runSerialized(entryGeneration: entryGeneration) { coordinator in
                        let currentInstall = await coordinator.store.installState()
                        guard currentInstall.installId == pinnedInstallId,
                              IdentityService.utf8Equal(currentInstall.currentDistinctId, pinnedDistinctId) else {
                            return
                        }
                        let (updated, changed) = try await coordinator.store.setHome(home, installId: pinnedInstallId)
                        if changed {
                            coordinator.publish(updated)
                        }
                    }
                    if !redirected && home != activeOrigin {
                        redirected = true
                        currentBaseURL = home
                        continue
                    }
                    throw SdkCustomDataError.regionMoved(region: region, home: home)
                default:
                    throw SdkCustomDataError.from(apiError)
                }
            } catch {
                if (try? await verifyCustomDataContextUnchanged(
                    expectedGeneration: entryGeneration,
                    expectedInstallId: pinnedInstallId,
                    expectedDistinctId: pinnedDistinctId
                )) == nil {
                    throw SdkCustomDataError.identityChangedInFlight
                }
                throw SdkCustomDataError.from(error)
            }
        }
    }

    private func verifyCustomDataContextUnchanged(
        expectedGeneration: UInt64,
        expectedInstallId: UUID,
        expectedDistinctId: String
    ) async throws {
        if let endedReason = previewSessionEndedReason {
            throw PreviewSessionError.sessionEnded(endedReason)
        }
        guard !isShutDown,
              activeResetCount == 0,
              expectedGeneration == installGeneration else {
            throw SdkCustomDataError.identityChangedInFlight
        }
        guard !locallyTombstoned else {
            throw SdkCustomDataError.installDeleted
        }
        let currentInstall = await store.installState()
        guard !currentInstall.isTombstoned else {
            throw SdkCustomDataError.installDeleted
        }
        guard currentInstall.installId == expectedInstallId,
              IdentityService.utf8Equal(currentInstall.currentDistinctId, expectedDistinctId) else {
            throw SdkCustomDataError.identityChangedInFlight
        }
        if (try? await store.hasPendingIdentityMutation()) == true {
            throw SdkCustomDataError.identityChangedInFlight
        }
    }

    /// Executes `GET /v1/preview/heartbeat`, forwarding authoritative W25 push command metadata
    /// and failing closed on `410 preview_session_ended`.
    package func checkPreviewHeartbeat() async throws -> PreviewHeartbeatResponse {
        try await ensureOperationAllowed()
        do {
            let response = try await api.previewHeartbeat()
            await onPreviewCommandMetadata?(response.commandMetadata)
            return response
        } catch let error as NuxieSyncApiError {
            if case .previewSessionEnded(let reason, _) = error {
                await handlePreviewSessionEndedLocked(reason: reason)
            }
            throw error
        }
    }

    private func deliverPreviewCommandMetadata(_ metadata: PreviewCommandMetadata) async {
        await onPreviewCommandMetadata?(metadata)
    }

    package func fetchPublished(onlyIfEmpty: Bool = false) async throws -> SyncPublished? {
        try await ensureOperationAllowed()
        let generation = installGeneration
        if onlyIfEmpty {
            let install = await store.installState()
            guard !install.isTombstoned else {
                throw SyncCoordinatorError.tombstoned
            }
            let initialState = await store.snapshot()
            if initialState.published?.hasUsableCatalog == true {
                return initialState.published
            }
            let ifNoneMatch = initialState.publishedETag ?? initialState.publishedTag
            // Keep startup Edge requests and provisional admission off the serialized
            // sync lane so neither a stalled Edge GET nor a slow origin `/v1/sync`
            // delays the other. `SyncStore.applyPublishedIfEmpty` fences admission
            // atomically against `installId` and `hasUsableCatalog`, while
            // `storeCommitVersion` prevents out-of-order `publish` rollbacks.
            let result: SyncPublishedFetchResult
            do {
                result = try await recordSyncRoundTrip(cacheable: true) {
                    try await api.fetchPublished(ifNoneMatch: ifNoneMatch)
                }
            } catch let error as NuxieSyncApiError {
                if case .previewSessionEnded(let reason, _) = error {
                    await handlePreviewSessionEndedLocked(reason: reason)
                }
                throw error
            }
            try Task.checkCancellation()
            try checkGeneration(generation)
            switch result {
            case .modified(let published, let etag):
                let applied: (snapshot: SyncStateSnapshot, didApply: Bool)
                do {
                    applied = try await store.applyPublishedIfEmpty(
                        published,
                        etag: etag,
                        installId: install.installId
                    )
                } catch SyncStoreError.installMismatch {
                    try checkGeneration(generation)
                    throw SyncCoordinatorError.installResetInFlight
                } catch SyncStoreError.tombstoned {
                    throw SyncCoordinatorError.tombstoned
                }
                try Task.checkCancellation()
                try checkGeneration(generation)
                if applied.didApply {
                    // `applyPublishedIfEmpty` already promotes counted events inside its
                    // transaction; inspect pending sync items directly before publishing.
                    _ = try? await store.reconcileEdgeEventsWithPublished()
                    if (try? await store.hasPendingSyncItems()) == true {
                        answersPendingReconciliation = true
                    }
                    publish(applied.snapshot)
                }
                return applied.snapshot.published
            case .notModified:
                return await store.snapshot().published
            }
        }
        return try await runSerialized(entryGeneration: generation) { coordinator in
            try await coordinator.ensureOperationAllowed()
            let install = await coordinator.store.installState()
            guard !install.isTombstoned else {
                throw SyncCoordinatorError.tombstoned
            }
            let state = await coordinator.store.snapshot()
            let ifNoneMatch = state.publishedETag ?? state.publishedTag
            let result: SyncPublishedFetchResult
            do {
                result = try await coordinator.recordSyncRoundTrip(cacheable: true) {
                    try await coordinator.api.fetchPublished(ifNoneMatch: ifNoneMatch)
                }
            } catch let error as NuxieSyncApiError {
                if case .previewSessionEnded(let reason, _) = error {
                    await coordinator.handlePreviewSessionEndedLocked(reason: reason)
                }
                throw error
            }
            try coordinator.checkGeneration(generation)
            switch result {
            case .modified(let published, let etag):
                let updated = try await coordinator.store.applyPublished(
                    published,
                    etag: etag,
                    installId: install.installId
                )
                _ = try await coordinator.store.reconcileEdgeEventsWithPublished()
                if (try? await coordinator.store.hasPendingSyncItems()) == true {
                    coordinator.answersPendingReconciliation = true
                }
                coordinator.publish(updated)
                return updated.published
            case .notModified:
                return state.published
            }
        }
    }

    private func recordSyncRoundTrip<T>(
        cacheable: Bool = false,
        _ operation: () async throws -> T
    ) async throws -> T {
        guard let startupMetrics else {
            return try await operation()
        }
        let startedAtNanos = startupMetrics.currentUptimeNanos()
        if !cacheable {
            startupMetrics.recordSyncStarted(atUptimeNanos: startedAtNanos)
        }
        let probe = SyncRoundTripProbe { [startupMetrics] networkTransactionCount in
            if cacheable {
                startupMetrics.recordSyncStarted(atUptimeNanos: startedAtNanos)
            }
            startupMetrics.recordSyncFinished(count: networkTransactionCount)
        }
        return try await SyncRoundTripProbe.$current.withValue(probe) {
            do {
                let value = try await operation()
                if !probe.didObserveTransport {
                    if cacheable {
                        startupMetrics.recordSyncStarted(atUptimeNanos: startedAtNanos)
                    }
                    startupMetrics.recordSyncFinished()
                }
                return value
            } catch let error as NuxieSyncApiError {
                if !probe.didObserveTransport, error.receivedHTTPResponse {
                    if cacheable {
                        startupMetrics.recordSyncStarted(atUptimeNanos: startedAtNanos)
                    }
                    startupMetrics.recordSyncFinished()
                }
                throw error
            }
        }
    }

    // MARK: - Foreground Presence (`GET /v1/wait` + 30s `still_open` Heartbeat)

    package func startForeground() {
        guard !isShutDown, !isForeground, !locallyTombstoned, previewSessionEndedReason == nil, activeResetCount == 0 else { return }
        isForeground = true
        foregroundGeneration &+= 1
        let fgGen = foregroundGeneration
        let instGen = installGeneration
        let interval = max(0.05, config.heartbeatInterval)
        let initialBackoff = max(0.01, config.initialRetryBackoff)
        let maxBackoff = max(initialBackoff, config.maxRetryBackoff)

        waitTask?.cancel()
        heartbeatTask?.cancel()

        waitTask = Task.detached { [weak self] in
            await Self.driveWaitLoop(
                coordinator: { [weak self] in self },
                foregroundGen: fgGen,
                installGen: instGen,
                initialBackoff: initialBackoff,
                maxBackoff: maxBackoff
            )
        }
        heartbeatTask = Task.detached { [weak self] in
            await Self.driveHeartbeatLoop(
                coordinator: { [weak self] in self },
                foregroundGen: fgGen,
                installGen: instGen,
                interval: interval
            )
        }
    }

    package func stopForeground() {
        isForeground = false
        foregroundGeneration &+= 1
        waitTask?.cancel()
        waitTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
    }

    /// Cancels foreground presence loops and drains any in-flight off-lane origin
    /// outage recovery task so `SyncStore.close()` never races with background work.
    package func shutdown() async {
        isShutDown = true
        pendingSerializedPreviewCommandMetadata = nil
        clearAllPendingIdentifyProofs()
        stopForeground()
        let fallback = originOutageFallbackTask
        originOutageFallbackTask = nil
        originOutageFallbackTaskId = nil
        fallback?.cancel()
        activeLaneCancel?()
        await fallback?.value
    }

    private enum WaitDirective: Sendable {
        case stop
        case sync
        case sleep(TimeInterval)
        case poll(
            api: any NuxieSyncApiProtocol,
            install: UUID,
            revision: Int64,
            distinctId: String?,
            baseURL: URL?,
            identityProof: IdentityProofHeader
        )
    }

    private func prepareWaitStep(foregroundGen: UInt64, installGen: UInt64, needsOpenSync: Bool) async -> WaitDirective {
        guard !Task.isCancelled && isForeground && foregroundGen == foregroundGeneration && installGen == installGeneration else {
            return .stop
        }
        guard !locallyTombstoned && previewSessionEndedReason == nil && activeResetCount == 0 else { return .stop }
        let install = await store.installState()
        guard !install.isTombstoned else { return .stop }
        if let delay = remainingRetryDelay() {
            return .sleep(delay)
        }
        let state = await store.snapshot()
        guard !needsOpenSync, let revision = state.revision else {
            return .sync
        }
        return .poll(
            api: api,
            install: install.installId,
            revision: revision,
            distinctId: state.distinctId,
            baseURL: state.home,
            identityProof: identityProofHeader(for: state.distinctId)
        )
    }

    private func handleWaitError(
        _ error: NuxieSyncApiError,
        installId: UUID,
        generation: UInt64,
        pollDistinctId: String?,
        pollHome: URL?
    ) async -> (needsSync: Bool, delay: TimeInterval?) {
        recordRetryAfter(from: error)
        switch error {
        case .gone:
            _ = try? await runSerialized(entryGeneration: generation) { coordinator in
                await coordinator.handleGoneLocked(installId: installId)
            }
            return (false, nil)
        case .previewSessionEnded(let reason, _):
            await handlePreviewSessionEndedLocked(reason: reason)
            return (false, nil)
        case .moved(_, let home, _):
            _ = try? await runSerialized(entryGeneration: generation) { coordinator in
                let currentState = await coordinator.store.snapshot()
                guard IdentityService.utf8Equal(currentState.distinctId, pollDistinctId) && currentState.home == pollHome else {
                    return
                }
                let (updated, changed) = try await coordinator.store.setHome(home, installId: installId)
                if changed { coordinator.publish(updated) }
            }
            return (true, nil)
        case .syncFirstRequired:
            return (true, nil)
        default:
            return (false, remainingRetryDelay())
        }
    }

    private static func driveWaitLoop(
        coordinator getCoordinator: @Sendable () -> SyncCoordinator?,
        foregroundGen: UInt64,
        installGen: UInt64,
        initialBackoff: TimeInterval,
        maxBackoff: TimeInterval
    ) async {
        var backoff = initialBackoff
        var needsOpenSync = true
        var needsFreshPostWaitSync = false
        var pendingWaitPreviewMetadata: PreviewCommandMetadata? = nil

        while !Task.isCancelled {
            // Do not keep a strong `SyncCoordinator` binding alive across the long-poll await,
            // so releasing the last caller reference lets `deinit` cancel the wait loop immediately.
            let directive: WaitDirective?
            if let coordinator = getCoordinator() {
                directive = await coordinator.prepareWaitStep(
                    foregroundGen: foregroundGen,
                    installGen: installGen,
                    needsOpenSync: needsOpenSync
                )
            } else {
                directive = nil
            }
            guard let directive else { return }
            switch directive {
            case .stop:
                return
            case .sleep(let delay):
                if !(await sleepCancellable(seconds: delay)) { return }
            case .sync:
                do {
                    guard let coordinator = getCoordinator() else { return }
                    let result = try await coordinator.syncInternal(
                        open: true,
                        haveProvider: nil,
                        forceFullSync: false,
                        allowCoalescing: !needsFreshPostWaitSync
                    )
                    if result.wasDeferred {
                        needsOpenSync = true
                        let retryDelay = backoff
                        backoff = min(maxBackoff, backoff * 2)
                        if !(await sleepCancellable(seconds: retryDelay)) { return }
                    } else {
                        needsOpenSync = false
                        needsFreshPostWaitSync = false
                        backoff = initialBackoff
                        if let deferred = pendingWaitPreviewMetadata {
                            pendingWaitPreviewMetadata = nil
                            if !deferred.isCoveredBy(result.previewCommandMetadata) {
                                await coordinator.deliverPreviewCommandMetadata(deferred)
                            }
                        }
                    }
                } catch is CancellationError {
                    return
                } catch let error as SyncCoordinatorError {
                    if error == .tombstoned || error == .installResetInFlight { return }
                } catch let error as NuxieSyncApiError {
                    if case .gone = error { return }
                    if case .previewSessionEnded = error { return }
                    let retryDelay = max(backoff, error.retryAfter ?? 0)
                    backoff = min(maxBackoff, backoff * 2)
                    if !(await sleepCancellable(seconds: retryDelay)) { return }
                } catch {
                    let retryDelay = backoff
                    backoff = min(maxBackoff, backoff * 2)
                    if !(await sleepCancellable(seconds: retryDelay)) { return }
                }
            case .poll(let api, let installId, let revision, let pollDistinctId, let pollHome, let identityProof):
                do {
                    let result = try await api.wait(
                        install: installId,
                        revision: revision,
                        baseURL: pollHome,
                        identityProof: identityProof
                    )
                    backoff = initialBackoff
                    if result.changed {
                        if let metadata = result.previewCommandMetadata {
                            pendingWaitPreviewMetadata = PreviewCommandMetadata.merge(
                                pendingWaitPreviewMetadata,
                                metadata
                            )
                        }
                        if let coordinator = getCoordinator() {
                            await coordinator.markBootstrapInventoryNeeded()
                        }
                        needsOpenSync = true
                        needsFreshPostWaitSync = true
                    } else if let metadata = result.previewCommandMetadata, let coordinator = getCoordinator() {
                        await coordinator.deliverPreviewCommandMetadata(metadata)
                    }
                } catch is CancellationError {
                    return
                } catch let error as NuxieSyncApiError {
                    guard let coordinator = getCoordinator() else { return }
                    let handled = await coordinator.handleWaitError(
                        error,
                        installId: installId,
                        generation: installGen,
                        pollDistinctId: pollDistinctId,
                        pollHome: pollHome
                    )
                    if case .gone = error { return }
                    if case .previewSessionEnded = error { return }
                    if handled.needsSync {
                        needsOpenSync = true
                        backoff = initialBackoff
                    } else {
                        let delay = max(backoff, handled.delay ?? 0)
                        backoff = min(maxBackoff, backoff * 2)
                        if !(await sleepCancellable(seconds: delay)) { return }
                    }
                } catch {
                    let delay = backoff
                    backoff = min(maxBackoff, backoff * 2)
                    if !(await sleepCancellable(seconds: delay)) { return }
                }
            }
        }
    }

    private static func driveHeartbeatLoop(
        coordinator getCoordinator: @Sendable () -> SyncCoordinator?,
        foregroundGen: UInt64,
        installGen: UInt64,
        interval: TimeInterval
    ) async {
        var nextDelay = interval
        while !Task.isCancelled {
            if !(await sleepCancellable(seconds: nextDelay)) { return }
            guard !Task.isCancelled, let coordinator = getCoordinator() else { return }
            let stillActive = await coordinator.isForegroundStillActive(foregroundGen: foregroundGen, installGen: installGen)
            guard stillActive else { return }
            if let sharedDelay = await coordinator.remainingRetryDelay() {
                nextDelay = max(0.01, sharedDelay)
                continue
            }
            do {
                let syncResult = try await coordinator.syncInternal(
                    open: true,
                    haveProvider: nil,
                    forceFullSync: false
                )
                if !syncResult.wasDeferred, coordinator.isPreviewSession {
                    _ = try await coordinator.checkPreviewHeartbeat()
                }
                nextDelay = interval
            } catch is CancellationError {
                return
            } catch let error as SyncCoordinatorError {
                if error == .tombstoned || error == .installResetInFlight { return }
                nextDelay = interval
            } catch let error as NuxieSyncApiError {
                if case .gone = error { return }
                if case .previewSessionEnded = error { return }
                nextDelay = max(interval, error.retryAfter ?? 0)
            } catch {
                nextDelay = interval
            }
        }
    }

    private func isForegroundStillActive(foregroundGen: UInt64, installGen: UInt64) async -> Bool {
        guard isForeground && foregroundGen == foregroundGeneration && installGen == installGeneration else {
            return false
        }
        guard !locallyTombstoned && previewSessionEndedReason == nil && activeResetCount == 0 else {
            return false
        }
        return !(await store.isTombstoned())
    }

    // MARK: - 410 Gone & Install Reset

    private func handlePreviewSessionEndedLocked(reason: PreviewSessionEndedReason) async {
        let alreadyEnded = previewSessionEndedReason != nil
        previewSessionEndedReason = reason
        pendingSerializedPreviewCommandMetadata = nil
        syncRetryNotBefore = nil
        originOutageFallbackTask?.cancel()
        originOutageFallbackTask = nil
        originOutageFallbackTaskId = nil
        stopForeground()
        if !alreadyEnded {
            await onPreviewSessionEnded?(reason)
        }
    }

    private func handleGoneLocked(installId: UUID) async {
        locallyTombstoned = true
        pendingTombstoneInstallId = installId
        installGeneration &+= 1
        syncRetryNotBefore = nil
        pendingSerializedPreviewCommandMetadata = nil
        clearAllPendingIdentifyProofs()
        answersPendingReconciliation = false
        lastAnswersForegroundGeneration = nil
        originOutageFallbackTask?.cancel()
        originOutageFallbackTask = nil
        originOutageFallbackTaskId = nil
        stopForeground()
        if let wiped = try? await store.markTombstoned(ifInstallId: installId) {
            pendingTombstoneInstallId = nil
            publish(wiped)
        } else {
            publish(SyncStateSnapshot(installId: installId, isTombstoned: true))
        }
    }

    private func reconcilePendingTombstoneIfNeeded() async {
        guard let installId = pendingTombstoneInstallId else { return }
        if (try? await store.markTombstoned(ifInstallId: installId)) != nil {
            pendingTombstoneInstallId = nil
        }
    }

    @discardableResult
    package func resetInstall(
        newDistinctId: String,
        newInstallId: UUID = UUID.v7()
    ) async throws -> SyncInstallState {
        // Fence new enqueues and immediately invalidate any in-flight work.
        activeResetCount += 1
        defer { activeResetCount -= 1 }

        installGeneration &+= 1
        let resetGeneration = installGeneration
        syncRetryNotBefore = nil
        pendingSerializedPreviewCommandMetadata = nil
        clearAllPendingIdentifyProofs()
        needsBootstrapInventory = true
        answersPendingReconciliation = false
        lastAnswersForegroundGeneration = nil
        originOutageFallbackTask?.cancel()
        originOutageFallbackTask = nil
        originOutageFallbackTaskId = nil
        stopForeground()
        activeLaneCancel?()

        return try await runSerialized(entryGeneration: resetGeneration) { coordinator in
            let (install, freshState) = try await coordinator.store.resetInstall(
                newDistinctId: newDistinctId,
                newInstallId: newInstallId
            )
            coordinator.locallyTombstoned = false
            coordinator.pendingTombstoneInstallId = nil
            coordinator.outboxVersion &+= 1
            coordinator.publish(freshState)
            return install
        }
    }

    private func ensureOperationAllowed() async throws {
        if activeResetCount > 0 {
            throw SyncCoordinatorError.installResetInFlight
        }
        if let endedReason = previewSessionEndedReason {
            throw NuxieSyncApiError.previewSessionEnded(
                reason: endedReason,
                message: endedReason.displayMessage
            )
        }
        if locallyTombstoned {
            await reconcilePendingTombstoneIfNeeded()
            throw SyncCoordinatorError.tombstoned
        }
    }

    // MARK: - FIFO Serial Lane & Helpers

    private func runSerialized<T: Sendable>(
        entryGeneration: UInt64,
        operation: @escaping @Sendable (isolated SyncCoordinator) async throws -> T
    ) async throws -> T {
        let acquired = await acquireLane()
        guard acquired else {
            throw CancellationError()
        }
        var laneReleased = false
        defer {
            if !laneReleased {
                releaseLane()
            }
        }

        try Task.checkCancellation()
        try checkGeneration(entryGeneration)

        let task = Task { try await operation(self) }
        let cancelClosure: @Sendable () -> Void = { task.cancel() }
        activeLaneCancel = cancelClosure

        let value: T
        do {
            value = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            activeLaneCancel = nil
        } catch {
            activeLaneCancel = nil
            pendingSerializedPreviewCommandMetadata = nil
            throw error
        }

        let deferredPreviewMetadata = takePendingSerializedPreviewMetadataIfActive(generation: entryGeneration)
        laneReleased = true
        releaseLane()

        if let deferredPreviewMetadata {
            await deliverPreviewCommandMetadata(deferredPreviewMetadata)
        }
        return value
    }

    private func takePendingSerializedPreviewMetadataIfActive(
        generation: UInt64
    ) -> PreviewCommandMetadata? {
        let metadata = pendingSerializedPreviewCommandMetadata
        pendingSerializedPreviewCommandMetadata = nil
        guard let metadata,
              generation == installGeneration,
              !locallyTombstoned,
              previewSessionEndedReason == nil,
              !isShutDown else {
            return nil
        }
        return metadata
    }

    private func acquireLane() async -> Bool {
        if Task.isCancelled { return false }
        if !laneBusy {
            laneBusy = true
            return true
        }
        let id = UUID()
        let gotTurn = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else if !laneBusy {
                    laneBusy = true
                    continuation.resume(returning: true)
                } else {
                    laneWaiters.append((id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelLaneWaiter(id: id) }
        }
        return gotTurn
    }

    private func cancelLaneWaiter(id: UUID) {
        if let index = laneWaiters.firstIndex(where: { $0.id == id }) {
            let entry = laneWaiters.remove(at: index)
            entry.continuation.resume(returning: false)
        }
    }

    private func releaseLane() {
        if !laneWaiters.isEmpty {
            let next = laneWaiters.removeFirst()
            next.continuation.resume(returning: true)
        } else {
            laneBusy = false
        }
    }

    private func checkGeneration(_ expected: UInt64) throws {
        guard expected == installGeneration else {
            throw SyncCoordinatorError.installResetInFlight
        }
    }

    private func verifyScopedInstallAndIdentity(
        install: SyncInstallState,
        expectedInstallId: UUID?,
        expectedDistinctIds: [String]?
    ) throws {
        guard !install.isTombstoned else {
            throw SyncCoordinatorError.tombstoned
        }
        if let expectedInstallId, install.installId != expectedInstallId {
            throw SyncCoordinatorError.installResetInFlight
        }
        if let expectedDistinctIds, !IdentityService.utf8Contains(expectedDistinctIds, install.currentDistinctId) {
            throw SyncCoordinatorError.identityChangedInFlight
        }
    }

    private func mapStoreError<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as SyncStoreError {
            switch error {
            case .tombstoned:
                throw SyncCoordinatorError.tombstoned
            case .installMismatch:
                throw SyncCoordinatorError.installResetInFlight
            case .identityMismatch:
                throw SyncCoordinatorError.identityChangedInFlight
            default:
                throw error
            }
        }
    }

    private func recordRetryAfter(from error: NuxieSyncApiError) {
        guard let delay = error.retryAfter, delay > 0 else { return }
        let candidate = Date().addingTimeInterval(delay)
        if let existing = syncRetryNotBefore {
            syncRetryNotBefore = max(existing, candidate)
        } else {
            syncRetryNotBefore = candidate
        }
    }

    private func remainingRetryDelay() -> TimeInterval? {
        guard let notBefore = syncRetryNotBefore else { return nil }
        let remaining = notBefore.timeIntervalSinceNow
        if remaining <= 0 {
            syncRetryNotBefore = nil
            return nil
        }
        return remaining
    }

    private static func deduplicateHeldCopies(_ copies: [HeldCopy]) -> [HeldCopy] {
        var seen: Set<String> = []
        var result: [HeldCopy] = []
        result.reserveCapacity(copies.count)
        for copy in copies where seen.insert(copy.experience).inserted {
            result.append(copy)
        }
        return result
    }

    private func attemptPreSyncEdgeDrainLocked(generation: UInt64) async throws -> Bool {
        do {
            _ = try await drainEdgeEventsLocked(generation: generation)
            return true
        } catch let error as NuxieSyncApiError {
            if case .gone = error { throw error }
            if case .previewSessionEnded = error { throw error }
            let fallbackNow = await store.isSingleLaneFallbackActive()
            if eventsEndpointUnsupported || fallbackNow { throw error }
            LogDebug("Pre-sync Edge drain failed transiently (\(error)); proceeding with /v1/sync")
            return false
        } catch let error as SyncCoordinatorError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let fallbackNow = await store.isSingleLaneFallbackActive()
            if eventsEndpointUnsupported || fallbackNow { throw error }
            LogDebug("Pre-sync Edge drain failed transiently (\(error)); proceeding with /v1/sync")
            return false
        }
    }

    private static func collectHeldCopiesCancellably(
        _ provider: @escaping ScopedHaveProvider
    ) async throws -> HeldCopies {
        try Task.checkCancellation()
        let box = ContinuationOnceBox<HeldCopies>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                box.set(continuation)
                Task {
                    let result = await provider()
                    box.resume(returning: result)
                }
            }
        } onCancel: {
            box.resume(throwing: CancellationError())
        }
    }

    private static func sleepCancellable(seconds: TimeInterval) async -> Bool {
        let clamped = max(0, min(seconds, TimeInterval(UInt64.max / 1_000_000_000)))
        do {
            try await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
            return !Task.isCancelled
        } catch {
            return false
        }
    }
}

private final class ContinuationOnceBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var pendingOutcome: Result<T, Error>?
    private var finished = false

    func set(_ continuation: CheckedContinuation<T, Error>) {
        let early: Result<T, Error>? = lock.withLock {
            if let pending = pendingOutcome {
                finished = true
                pendingOutcome = nil
                return pending
            }
            self.continuation = continuation
            return nil
        }
        if let early {
            continuation.resume(with: early)
        }
    }

    func resume(returning value: T) {
        resume(with: .success(value))
    }

    func resume(throwing error: Error) {
        resume(with: .failure(error))
    }

    private func resume(with result: Result<T, Error>) {
        let target: CheckedContinuation<T, Error>? = lock.withLock {
            guard !finished else { return nil }
            if let continuation {
                finished = true
                self.continuation = nil
                return continuation
            }
            pendingOutcome = result
            return nil
        }
        target?.resume(with: result)
    }
}

extension SyncCoordinator: PreviewPurchaseSimulating {
    package func syncAfterSimulatedRestore() async throws {
        _ = try await sync(open: nil, forceFullSync: true)
    }
}
