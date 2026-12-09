import Foundation

// MARK: - Coordinator Errors & Configuration

package enum DeviceSyncError: LocalizedError, Equatable, Sendable {
    case tombstoned
    case installResetInFlight
    case identityChangedInFlight

    package var errorDescription: String? {
        switch self {
        case .tombstoned:
            return "Device install is tombstoned (410 Gone); call resetInstall(newDistinctId:) before syncing again"
        case .installResetInFlight:
            return "Device install was reset while a request was in flight"
        case .identityChangedInFlight:
            return "Device identity changed while a stateful request was in flight"
        }
    }
}

package struct DeviceSyncCoordinatorConfiguration: Sendable {
    package var heartbeatInterval: TimeInterval
    package var waitReconnectBaseDelay: TimeInterval
    package var waitReconnectMaxDelay: TimeInterval
    package var maxGapRetries: Int
    package var maxRedirectRetries: Int
    package var maxEventsBatchSize: Int
    package var maxEventsBatchBytes: Int
    package var maxSyncBatchSize: Int
    package var maxSyncBatchBytes: Int

    package init(
        heartbeatInterval: TimeInterval = 30,
        waitReconnectBaseDelay: TimeInterval = 1,
        waitReconnectMaxDelay: TimeInterval = 30,
        maxGapRetries: Int = 2,
        maxRedirectRetries: Int = 1,
        maxEventsBatchSize: Int = 500,
        maxEventsBatchBytes: Int = 1_500_000,
        maxSyncBatchSize: Int = 200,
        maxSyncBatchBytes: Int = 1_500_000
    ) {
        self.heartbeatInterval = heartbeatInterval
        self.waitReconnectBaseDelay = waitReconnectBaseDelay
        self.waitReconnectMaxDelay = waitReconnectMaxDelay
        self.maxGapRetries = maxGapRetries
        self.maxRedirectRetries = maxRedirectRetries
        self.maxEventsBatchSize = maxEventsBatchSize
        self.maxEventsBatchBytes = maxEventsBatchBytes
        self.maxSyncBatchSize = maxSyncBatchSize
        self.maxSyncBatchBytes = maxSyncBatchBytes
    }
}

// MARK: - DeviceSyncCoordinator Actor

/// Orchestrates `POST /v1/sync`, dual-lane `POST /v1/events` (with automatic `404` fallback),
/// `POST /v1/purchase`, `POST /v1/spend`, `POST /v1/call`, `GET /v1/published`, and foreground
/// presence (`GET /v1/wait` long-poll + 30s `still_open` heartbeat).
package actor DeviceSyncCoordinator {
    package typealias HaveProvider = @Sendable () async -> [DeviceHeldCopy]

    private let api: any DeviceApiProtocol
    private let outbox: DeviceOutboxStore
    private let stateStore: DeviceStateStore
    private let config: DeviceSyncCoordinatorConfiguration
    private var defaultHaveProvider: HaveProvider?

    /// Set to `true` for the session if `POST /v1/events` returns `404` (e.g. direct `apps/nuxie-device`).
    private(set) package var eventsEndpointUnsupported: Bool = false

    /// In-memory tombstone latch set immediately on `410 Gone` so traffic stays blocked
    /// even if SQLite persistence fails, cleared only on explicit `resetInstall(...)`.
    private var locallyTombstoned: Bool = false
    /// Non-nil if one or both durable tombstone writes failed during `handleGone` (e.g. disk full),
    /// so subsequent checks retry durable persistence once storage recovers.
    private var pendingTombstoneInstallId: UUID?

    // Single-flight sync coordination
    private var outboxVersion: UInt64 = 0
    private var installGeneration: UInt64 = 0
    /// Number of in-flight `resetInstall` calls; prevents concurrent enqueues/syncs from
    /// observing half-reset outbox/state stores while `resetInstall` is suspended on disk I/O.
    private var activeResetCount: Int = 0
    /// Monotonic counter incremented whenever the install's customer identity changes
    /// (`identify`, `resetIdentity`, server-side distinctId transition, `handleGone`, or `resetInstall`),
    /// used to prevent stateful retries (`purchase`/`spend`/`call`) from executing under a new user.
    private var identityGeneration: UInt64 = 0
    /// Monotonic counter incremented ONLY on local identity mutations (`identify`, `resetIdentity`,
    /// `handleGone`, `resetInstall`), allowing stateful actions to fence against a concurrent
    /// identity switch during their prerequisite sync without false-triggering when that sync
    /// transitions `stateStore.distinctId` to the already-enqueued intended user.
    private var localIdentityGeneration: UInt64 = 0
    /// Number of in-flight stateful action HTTP requests (`/v1/purchase`, `/v1/spend`, `/v1/call`).
    /// Identity-changing `POST /v1/sync` requests wait for active stateful calls to finish so the
    /// server cannot switch `device_installs.distinct_id` underneath an in-flight charge/claim/call.
    private var activeStatefulRequestCount: Int = 0
    private var statefulIdleWaiters: [CheckedContinuation<Void, Never>] = []
    /// Last `DeviceStateSnapshot.publishedVersion` against which pending `edge_events` were
    /// reconciled, so expanding `published.counted_events` reconsiders still-unsent events.
    private var lastReconciledPublishedVersion: UInt64?
    private var inFlightSyncTask: Task<DeviceStateSnapshot, Error>?
    private var inFlightSyncTaskId: UUID?
    private var inFlightSyncVersion: UInt64 = 0
    private var inFlightSyncOpen: Bool = false
    /// Non-nil when `inFlightSyncTask` was launched solely for foreground presence (`startForeground`/
    /// `wait`/`heartbeat`) with no explicit non-foreground caller joined, so `stopForeground()` can
    /// fence and cancel it without affecting explicit caller syncs.
    private var inFlightSyncOwnerForegroundGen: UInt64?
    /// Monotonic `DeviceStateStore` mutation sequence last emitted to `subscribers`, preventing
    /// delayed sync/action completions from publishing an older snapshot over a newer one.
    private var lastPublishedStateSequence: UInt64 = 0
    private let byteEstimateEncoder = DeviceJSONCodec.makeEncoder()

    // Serialized edge-events draining (never calls sync() recursively)
    private struct EdgeDrainOutcome: Sendable {
        let acceptedCount: Int
        let promotedCount: Int
        let needsSync: Bool
        let reconciledCounted: Bool
    }
    private var inFlightEdgeDrainTask: Task<EdgeDrainOutcome, Error>?
    private var inFlightEdgeDrainTaskId: UUID?

    // Foreground presence loops
    private var isForeground: Bool = false
    private var foregroundGeneration: UInt64 = 0
    private var waitTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    /// Shared earliest time the background loops (wait + heartbeat) should attempt another
    /// `POST /v1/sync` after receiving a server `Retry-After` header.
    private var syncRetryNotBefore: Date?

    // State observers
    private var subscribers: [UUID: AsyncStream<DeviceStateSnapshot>.Continuation] = [:]

    package init(
        api: any DeviceApiProtocol,
        outbox: DeviceOutboxStore,
        stateStore: DeviceStateStore,
        configuration: DeviceSyncCoordinatorConfiguration = DeviceSyncCoordinatorConfiguration(),
        haveProvider: HaveProvider? = nil
    ) {
        self.api = api
        self.outbox = outbox
        self.stateStore = stateStore
        self.config = configuration
        self.defaultHaveProvider = haveProvider
    }

    deinit {
        waitTask?.cancel()
        heartbeatTask?.cancel()
        inFlightSyncTask?.cancel()
        inFlightEdgeDrainTask?.cancel()
        for continuation in subscribers.values {
            continuation.finish()
        }
    }

    // MARK: - State & Observation

    package func currentState() async -> DeviceStateSnapshot {
        let generation = installGeneration
        let install = try? await outbox.installState()
        guard generation == installGeneration else {
            return await stateStore.snapshot()
        }
        let initialSnapshot = await stateStore.snapshot()
        guard generation == installGeneration else {
            return await stateStore.snapshot()
        }
        if let install, await stateStore.needsInstallReconciliation(for: install.installId) {
            guard generation == installGeneration else {
                return await stateStore.snapshot()
            }
            do {
                let result = try await stateStore.reconcileInstallIfNeeded(
                    for: install.installId,
                    expectedCachedInstallId: initialSnapshot.installId,
                    expectedRegionGeneration: initialSnapshot.regionGeneration
                )
                guard generation == installGeneration else {
                    return await stateStore.snapshot()
                }
                if result.didReset {
                    if !install.isTombstoned {
                        locallyTombstoned = false
                        pendingTombstoneInstallId = nil
                    }
                    _ = await publishLatestState(expectedGeneration: generation)
                }
                if !install.isTombstoned {
                    return result.snapshot
                }
            } catch {
                guard generation == installGeneration else {
                    return await stateStore.snapshot()
                }
                return DeviceStateSnapshot(
                    installId: install.installId,
                    isTombstoned: install.isTombstoned
                )
            }
        }

        let snapshot = await stateStore.snapshot()
        guard generation == installGeneration else {
            return snapshot
        }
        let isTombstoned = locallyTombstoned || (install?.isTombstoned == true) || snapshot.isTombstoned
        if isTombstoned {
            locallyTombstoned = true
            await retryPendingTombstonePersistenceIfNeeded(generation: generation)
            guard generation == installGeneration else {
                return await stateStore.snapshot()
            }
            if let install, !install.isTombstoned {
                _ = try? await outbox.markTombstoned(ifInstallId: install.installId)
            }
            guard generation == installGeneration else {
                return await stateStore.snapshot()
            }
            if !snapshot.isTombstoned {
                let targetInstallId = install?.installId ?? snapshot.installId
                if let wiped = try? await stateStore.wipeForGone(
                    installId: targetInstallId,
                    onlyIfInstallId: targetInstallId
                ) {
                    if generation == installGeneration {
                        _ = await publishLatestState(expectedGeneration: generation)
                    }
                    return wiped
                }
                return DeviceStateSnapshot(installId: targetInstallId, isTombstoned: true)
            }
        }
        return snapshot
    }

    package func installState() async throws -> DeviceInstallState {
        try await outbox.installState()
    }

    package func setDefaultHaveProvider(_ provider: HaveProvider?) {
        self.defaultHaveProvider = provider
    }

    /// Returns a stream of `DeviceStateSnapshot` updates whenever sync, purchase, spend,
    /// published fetch, redirect, tombstone, or reset updates state.
    package func stateUpdates(replayCurrent: Bool = false) async -> AsyncStream<DeviceStateSnapshot> {
        let id = UUID()
        let initial: DeviceStateSnapshot? = replayCurrent ? await currentState() : nil
        return AsyncStream { continuation in
            if let initial {
                continuation.yield(initial)
            }
            self.subscribers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id: id) }
            }
        }
    }

    private func removeSubscriber(id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    private func publishState(_ snapshot: DeviceStateSnapshot) {
        for continuation in subscribers.values {
            continuation.yield(snapshot)
        }
    }

    /// Publishes the latest state snapshot from `stateStore` ONLY if its monotonic
    /// `stateSequence` strictly exceeds `lastPublishedStateSequence`, guaranteeing
    /// subscribers never observe regressed facts/state across overlapping operations.
    @discardableResult
    private func publishLatestState(expectedGeneration: UInt64? = nil) async -> DeviceStateSnapshot {
        let (latest, seq) = await stateStore.snapshotWithSequence()
        if let expectedGeneration, expectedGeneration != installGeneration {
            return latest
        }
        guard seq > lastPublishedStateSequence else {
            return latest
        }
        lastPublishedStateSequence = seq
        publishState(latest)
        return latest
    }

    // MARK: - Enqueueing Events, Properties, Identity, & Nux Items

    @discardableResult
    package func trackEvent(
        id: String = UUID.v7().uuidString.lowercased(),
        name: String,
        at: Date = Date(),
        properties: [String: AnyCodable] = [:],
        value: Double? = nil,
        entityId: String? = nil
    ) async throws -> DualLaneEnqueueResult {
        let generation = installGeneration
        let targetInstallId = try await requireActiveInstall(expectedGeneration: generation)
        let state = await stateStore.snapshot()
        guard activeResetCount == 0 && generation == installGeneration else {
            throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
        }
        guard !locallyTombstoned else {
            throw DeviceSyncError.tombstoned
        }
        let classifiedVersion = state.publishedVersion
        let isCounted = state.countedEvents.contains(name)
        let result: DualLaneEnqueueResult
        do {
            result = try await outbox.enqueueDualLaneEvent(
                id: id,
                name: name,
                distinctId: nil,
                at: at,
                properties: properties,
                value: value,
                entityId: entityId,
                isCounted: isCounted,
                classifiedWithPublished: state.published != nil,
                routeDirectlyToSync: eventsEndpointUnsupported,
                ifInstallId: targetInstallId,
                maxBytes: min(config.maxSyncBatchBytes, config.maxEventsBatchBytes)
            )
        } catch {
            throw mapFencedOutboxError(error)
        }
        guard activeResetCount == 0 && generation == installGeneration else {
            throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
        }
        if result.syncItem != nil {
            outboxVersion &+= 1
        }
        // If `published` advanced concurrently while `trackEvent` was suspended on `outbox`,
        // invalidate `lastReconciledPublishedVersion` and immediately re-run reconciliation so
        // an event newly added to `counted_events` (even one that already emitted a `.set` item)
        // is never left without a linked counted sync item.
        if let edgeEvent = result.edgeEvent,
           edgeEvent.syncItemN == nil,
           !eventsEndpointUnsupported,
           generation == installGeneration,
           activeResetCount == 0,
           !locallyTombstoned
        {
            let latestState = await stateStore.snapshot()
            if generation == installGeneration,
               activeResetCount == 0,
               !locallyTombstoned,
               latestState.publishedVersion != classifiedVersion,
               latestState.published != nil
            {
                lastReconciledPublishedVersion = nil
                _ = try? await reconcileUnclassifiedEdgeEventsIfPublishedAvailable(
                    expectedGeneration: generation,
                    expectedInstallId: targetInstallId
                )
            }
        }
        return result
    }

    @discardableResult
    package func setProperties(
        set: [String: AnyCodable] = [:],
        setOnce: [String: AnyCodable] = [:]
    ) async throws -> DeviceSyncItem {
        let generation = installGeneration
        let targetInstallId = try await requireActiveInstall(expectedGeneration: generation)
        let item: DeviceSyncItem
        do {
            item = try await outbox.enqueueSyncItem(
                .set(set: set, setOnce: setOnce),
                ifInstallId: targetInstallId,
                maxBytes: config.maxSyncBatchBytes
            )
        } catch {
            throw mapFencedOutboxError(error)
        }
        guard activeResetCount == 0 && generation == installGeneration else {
            throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
        }
        outboxVersion &+= 1
        return item
    }

    @discardableResult
    package func identify(distinctId: String) async throws -> DeviceSyncItem {
        let generation = installGeneration
        let targetInstallId = try await requireActiveInstall(expectedGeneration: generation)
        let item: DeviceSyncItem
        do {
            item = try await outbox.enqueueSyncItem(
                .identify(id: distinctId),
                ifInstallId: targetInstallId,
                maxBytes: config.maxSyncBatchBytes
            )
        } catch {
            throw mapFencedOutboxError(error)
        }
        guard activeResetCount == 0 && generation == installGeneration else {
            throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
        }
        identityGeneration &+= 1
        localIdentityGeneration &+= 1
        outboxVersion &+= 1
        return item
    }

    @discardableResult
    package func resetIdentity(newAnonymousId: String) async throws -> DeviceSyncItem {
        let generation = installGeneration
        let targetInstallId = try await requireActiveInstall(expectedGeneration: generation)
        let item: DeviceSyncItem
        do {
            item = try await outbox.enqueueSyncItem(
                .reset(id: newAnonymousId),
                ifInstallId: targetInstallId,
                maxBytes: config.maxSyncBatchBytes
            )
        } catch {
            throw mapFencedOutboxError(error)
        }
        guard activeResetCount == 0 && generation == installGeneration else {
            throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
        }
        identityGeneration &+= 1
        localIdentityGeneration &+= 1
        outboxVersion &+= 1
        return item
    }

    @discardableResult
    package func enqueueNuxItem(
        kind: DeviceNuxSaidKind,
        experience: String?,
        plan: String? = nil,
        said: Data
    ) async throws -> DeviceSyncItem {
        let generation = installGeneration
        let targetInstallId = try await requireActiveInstall(expectedGeneration: generation)
        let item: DeviceSyncItem
        do {
            item = try await outbox.enqueueSyncItem(
                .nux(kind: kind, experience: experience, plan: plan, said: said),
                ifInstallId: targetInstallId,
                maxBytes: config.maxSyncBatchBytes
            )
        } catch {
            throw mapFencedOutboxError(error)
        }
        guard activeResetCount == 0 && generation == installGeneration else {
            throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
        }
        outboxVersion &+= 1
        return item
    }

    // MARK: - Single-Flight Sync (`POST /v1/sync`)

    /// Performs a serialized, single-flight `POST /v1/sync`.
    ///
    /// - If another sync is already in flight with no newer queued items and compatible `open`
    ///   status, joins the in-flight sync.
    /// - If newer items were enqueued or `open` escalated from `false` to `true`, awaits the
    ///   in-flight sync and then runs the next sync.
    /// - Handles `409` gap resends from `taken + 1`, `421` regional redirects with sticky `home`,
    ///   and `410 Gone` wipe + pause.
    @discardableResult
    package func sync(
        open: Bool? = nil,
        haveProvider: HaveProvider? = nil
    ) async throws -> DeviceStateSnapshot {
        try await Self.runSingleFlightSync(
            coordinator: { [weak self] in self },
            open: open,
            haveProvider: haveProvider,
            requiredForegroundGen: nil
        )
    }

    private enum SyncAcquisition: Sendable {
        case join(Task<DeviceStateSnapshot, Error>, taskId: UUID, isOwner: Bool)
        case waitBeforeRetry(Task<DeviceStateSnapshot, Error>)
    }

    private struct SyncWireContext: Sendable {
        let api: any DeviceApiProtocol
        let request: DeviceSyncRequest
        let baseURL: URL?
        let installId: UUID
        let items: [DeviceSyncItem]
        let isBootstrapEmptySync: Bool
        let requestRegionGeneration: UInt64
        let requestPublishedVersion: UInt64
        let previousDistinctId: String?
    }

    private enum SyncLoopAction: Sendable {
        case send(SyncWireContext)
        case drainEdgeEvents
        case waitForStatefulIdle
    }

    private enum SyncFinishAction: Sendable {
        case done(DeviceStateSnapshot)
        case continueLoop(
            nextGapRetries: Int,
            nextRedirectRetries: Int,
            nextBatchLimit: Int,
            omitHave: Bool = false
        )
    }

    private func captureSyncEntryContext(
        open: Bool?
    ) -> (effectiveOpen: Bool, requestedVersion: UInt64, entryGeneration: UInt64) {
        (open ?? isForeground, outboxVersion, installGeneration)
    }

    private func clearInFlightSyncTaskIfMatching(_ taskId: UUID) {
        guard inFlightSyncTaskId == taskId else { return }
        inFlightSyncTask = nil
        inFlightSyncTaskId = nil
        inFlightSyncOwnerForegroundGen = nil
    }

    private func acquireSyncStep(
        effectiveOpen: Bool,
        requestedVersion: UInt64,
        entryGeneration: UInt64,
        haveProvider: HaveProvider?,
        requiredForegroundGen: UInt64?
    ) async throws -> SyncAcquisition {
        guard entryGeneration == installGeneration else {
            throw DeviceSyncError.installResetInFlight
        }
        if let requiredForegroundGen {
            guard isForeground && foregroundGeneration == requiredForegroundGen else {
                throw CancellationError()
            }
        }
        _ = try await requireActiveInstall(expectedGeneration: entryGeneration)
        if let requiredForegroundGen {
            guard isForeground && foregroundGeneration == requiredForegroundGen else {
                throw CancellationError()
            }
        }

        if let existing = inFlightSyncTask, let existingId = inFlightSyncTaskId {
            let foregroundCompatible: Bool
            if let ownerFgGen = inFlightSyncOwnerForegroundGen {
                // Never join an obsolete/cancelled foreground sync from a previous session.
                foregroundCompatible = isForeground && ownerFgGen == foregroundGeneration
                    && (requiredForegroundGen == nil || requiredForegroundGen == ownerFgGen)
            } else {
                foregroundCompatible = true
            }
            let canJoin = foregroundCompatible
                && (inFlightSyncVersion >= requestedVersion)
                && (!effectiveOpen || inFlightSyncOpen)
                && haveProvider == nil
            if canJoin {
                if requiredForegroundGen == nil {
                    // An explicit non-foreground caller joined; do not cancel on stopForeground().
                    inFlightSyncOwnerForegroundGen = nil
                }
                return .join(existing, taskId: existingId, isOwner: false)
            }
            return .waitBeforeRetry(existing)
        }

        let startVersion = outboxVersion
        let generation = entryGeneration
        let provider = haveProvider ?? defaultHaveProvider
        let maxSyncBatchSize = max(1, config.maxSyncBatchSize)
        let taskId = UUID()

        inFlightSyncVersion = startVersion
        inFlightSyncOpen = effectiveOpen
        inFlightSyncOwnerForegroundGen = requiredForegroundGen
        inFlightSyncTaskId = taskId

        // Use `Task.detached` so the in-flight sync never retains `self` across `haveProvider()`
        // or network awaits; `deinit` cancels `inFlightSyncTask` immediately when the last owner
        // releases the coordinator.
        let task: Task<DeviceStateSnapshot, Error> = Task.detached { [weak self] in
            defer {
                Task.detached { [weak self] in
                    await self?.clearInFlightSyncTaskIfMatching(taskId)
                }
            }
            return try await Self.runSyncAttempt(
                coordinator: { [weak self] in self },
                open: effectiveOpen,
                haveProvider: provider,
                generation: generation,
                requiredForegroundGen: requiredForegroundGen,
                initialBatchLimit: maxSyncBatchSize
            )
        }
        inFlightSyncTask = task
        return .join(task, taskId: taskId, isOwner: true)
    }

    private static func runSingleFlightSync(
        coordinator getCoordinator: @Sendable () -> DeviceSyncCoordinator?,
        open: Bool?,
        haveProvider: HaveProvider?,
        requiredForegroundGen: UInt64?
    ) async throws -> DeviceStateSnapshot {
        let context: (effectiveOpen: Bool, requestedVersion: UInt64, entryGeneration: UInt64)
        do {
            guard let coordinator = getCoordinator() else { throw CancellationError() }
            context = await coordinator.captureSyncEntryContext(open: open)
        }

        while true {
            let acquisition: SyncAcquisition
            do {
                guard let coordinator = getCoordinator() else { throw CancellationError() }
                acquisition = try await coordinator.acquireSyncStep(
                    effectiveOpen: context.effectiveOpen,
                    requestedVersion: context.requestedVersion,
                    entryGeneration: context.entryGeneration,
                    haveProvider: haveProvider,
                    requiredForegroundGen: requiredForegroundGen
                )
            }

            switch acquisition {
            case .join(let task, let taskId, let isOwner):
                do {
                    let result = try await task.value
                    if isOwner, let coordinator = getCoordinator() {
                        await coordinator.clearInFlightSyncTaskIfMatching(taskId)
                    }
                    return result
                } catch {
                    if isOwner, let coordinator = getCoordinator() {
                        await coordinator.clearInFlightSyncTaskIfMatching(taskId)
                    }
                    throw error
                }
            case .waitBeforeRetry(let existing):
                _ = try? await existing.value
            }
        }
    }

    private func checkForegroundSyncOwnership(_ requiredForegroundGen: UInt64?) throws {
        guard let required = requiredForegroundGen else { return }
        // If an explicit non-foreground caller joined the in-flight task, let it finish.
        guard inFlightSyncOwnerForegroundGen == required else { return }
        guard isForeground && foregroundGeneration == required else {
            throw CancellationError()
        }
    }

    private func validateSyncIterationPreHave(
        generation: UInt64,
        requiredForegroundGen: UInt64?
    ) async throws {
        guard generation == installGeneration else {
            throw DeviceSyncError.installResetInFlight
        }
        try checkForegroundSyncOwnership(requiredForegroundGen)
        _ = try await requireActiveInstall(expectedGeneration: generation)
    }

    private func prepareSyncWireStep(
        open: Bool,
        have: [DeviceHeldCopy],
        generation: UInt64,
        requiredForegroundGen: UInt64?,
        batchLimit: Int,
        attemptedBootstrapPublished: Bool,
        skippedPreSyncEdgeDrainForOutage: Bool
    ) async throws -> (action: SyncLoopAction, attemptedBootstrapPublished: Bool) {
        var attemptedBootstrap = attemptedBootstrapPublished
        guard generation == installGeneration else {
            throw DeviceSyncError.installResetInFlight
        }
        try checkForegroundSyncOwnership(requiredForegroundGen)
        let targetInstallId = try await requireActiveInstall(expectedGeneration: generation)

        // If an identity mutation (`identify`/`reset`) is pending while a stateful action
        // (`/v1/purchase`, `/v1/spend`, `/v1/call`) is actively in flight for the previous
        // user, wait for that request to finish before switching the install's server-side
        // identity so the server cannot charge or claim under the new customer.
        if activeStatefulRequestCount > 0, try await outbox.hasPendingIdentityMutation() {
            return (.waitForStatefulIdle, attemptedBootstrap)
        }

        // Reconcile any unclassified edge_events left over from a prior crash/failure
        // if a cached `published` list is already available.
        _ = try await reconcileUnclassifiedEdgeEventsIfPublishedAvailable(
            expectedGeneration: generation,
            expectedInstallId: targetInstallId
        )
        guard generation == installGeneration else {
            throw DeviceSyncError.installResetInFlight
        }
        guard !locallyTombstoned else {
            throw DeviceSyncError.tombstoned
        }

        let install: DeviceInstallState
        let state: DeviceStateSnapshot
        let items: [DeviceSyncItem]
        var isBootstrapEmptySync = false

        // If unclassified edge_events exist before the first `published` list has arrived,
        // run one empty bootstrap sync (`items: []`) BEFORE freezing ANY later state-mutating
        // sync items (`.set`, `.nux`, `.identify`, `.reset`) so newly classified counted events
        // can splice at their exact earlier capture positions.
        let preState = await stateStore.snapshot()
        if !attemptedBootstrap,
           !eventsEndpointUnsupported,
           preState.published == nil,
           try await outbox.hasUnclassifiedEdgeEvents()
        {
            attemptedBootstrap = true
            isBootstrapEmptySync = true
            install = try await outbox.installState()
            state = await stateStore.snapshot()
            items = []
        } else {
            let selection: (install: DeviceInstallState, items: [DeviceSyncItem], needsPreSyncEdgeDrain: Bool)
            do {
                selection = try await outbox.selectAndFreezeSyncBatch(
                    limit: batchLimit,
                    maxBytes: config.maxSyncBatchBytes,
                    requireEmptyEdgeBeforeDrainSensitive: !skippedPreSyncEdgeDrainForOutage,
                    requireEmptyEdgeBeforeAnySync: eventsEndpointUnsupported,
                    ifInstallId: targetInstallId
                )
            } catch {
                throw mapFencedOutboxError(error)
            }

            guard generation == installGeneration else {
                throw DeviceSyncError.installResetInFlight
            }
            guard !locallyTombstoned else {
                throw DeviceSyncError.tombstoned
            }

            if selection.needsPreSyncEdgeDrain {
                return (.drainEdgeEvents, attemptedBootstrap)
            }

            install = selection.install
            state = await stateStore.snapshot()
            items = selection.items
        }
        let requestRegionGeneration = state.regionGeneration
        let requestPublishedVersion = state.publishedVersion
        let previousDistinctId = state.distinctId ?? install.currentDistinctId

        guard generation == installGeneration else {
            throw DeviceSyncError.installResetInFlight
        }
        guard !locallyTombstoned else {
            throw DeviceSyncError.tombstoned
        }

        let containsIdentityChange = items.contains { item in
            switch item.payload {
            case .identify, .reset:
                return true
            default:
                return false
            }
        }

        // Final synchronous barrier check immediately before returning the wire request so an
        // identity-changing sync can never start on the wire while a stateful request
        // (`/v1/purchase`, `/v1/spend`, `/v1/call`) for the previous user is in flight.
        if containsIdentityChange && activeStatefulRequestCount > 0 {
            return (.waitForStatefulIdle, attemptedBootstrap)
        }
        try checkForegroundSyncOwnership(requiredForegroundGen)

        let request = DeviceSyncRequest(
            key: api.apiKey,
            install: install.installId,
            personId: install.initialDistinctId,
            items: items,
            open: open,
            have: have,
            published: state.publishedTag,
            facts: containsIdentityChange ? nil : state.requestFactsRevision,
            revision: state.revision
        )
        return (
            .send(
                SyncWireContext(
                    api: api,
                    request: request,
                    baseURL: state.home,
                    installId: install.installId,
                    items: items,
                    isBootstrapEmptySync: isBootstrapEmptySync,
                    requestRegionGeneration: requestRegionGeneration,
                    requestPublishedVersion: requestPublishedVersion,
                    previousDistinctId: previousDistinctId
                )
            ),
            attemptedBootstrap
        )
    }

    private func isEventsEndpointUnsupported() -> Bool {
        eventsEndpointUnsupported
    }

    private func finishSyncWireSuccess(
        response: DeviceSyncResponse,
        context: SyncWireContext,
        generation: UInt64,
        redirectRetries: Int,
        batchLimit: Int
    ) async throws -> SyncFinishAction {
        guard generation == installGeneration else {
            throw DeviceSyncError.installResetInFlight
        }
        guard !locallyTombstoned else {
            throw DeviceSyncError.tombstoned
        }
        syncRetryNotBefore = nil
        // Persist cached state BEFORE acknowledging/retiring identity items in outbox so a
        // transient state-store write failure never leaves outbox on the new person without
        // a pending identify/reset while cached state remains on the old person.
        let updated = try await stateStore.applySyncResponse(
            response,
            installId: context.installId,
            expectedRegionGeneration: context.requestRegionGeneration,
            expectedPublishedVersion: context.requestPublishedVersion
        )
        guard generation == installGeneration else {
            throw DeviceSyncError.installResetInFlight
        }
        guard !locallyTombstoned else {
            throw DeviceSyncError.tombstoned
        }
        try await outbox.acknowledgeSync(
            through: response.taken,
            serverDistinctId: response.id,
            ifInstallId: context.installId
        )
        guard generation == installGeneration else {
            throw DeviceSyncError.installResetInFlight
        }
        guard !locallyTombstoned else {
            throw DeviceSyncError.tombstoned
        }
        if let previousDistinctId = context.previousDistinctId,
           updated.distinctId != previousDistinctId
        {
            identityGeneration &+= 1
        }
        let latestPublishedSnapshot = await publishLatestState(expectedGeneration: generation)

        let reconciledCount = try await reconcileUnclassifiedEdgeEventsIfPublishedAvailable(
            expectedGeneration: generation,
            expectedInstallId: context.installId
        )
        guard generation == installGeneration else {
            throw DeviceSyncError.installResetInFlight
        }
        guard !locallyTombstoned else {
            throw DeviceSyncError.tombstoned
        }
        let reconciledCounted = reconciledCount > 0

        // Keep draining if we sent a bounded prefix and made progress, held items back
        // for a bootstrap `published` fetch, or newly reconciled counted edge events.
        let remainingCount = try await outbox.pendingSyncItemCount()
        guard generation == installGeneration else {
            throw DeviceSyncError.installResetInFlight
        }
        guard !locallyTombstoned else {
            throw DeviceSyncError.tombstoned
        }
        let madeProgress = context.items.last.map { response.taken >= $0.n } ?? false
        if remainingCount > 0 && (madeProgress || context.isBootstrapEmptySync || reconciledCounted) {
            return .continueLoop(
                nextGapRetries: 0,
                nextRedirectRetries: redirectRetries,
                nextBatchLimit: batchLimit
            )
        }
        return .done(latestPublishedSnapshot)
    }

    private func finishSyncWireFailure(
        error: DeviceApiError,
        context: SyncWireContext,
        generation: UInt64,
        gapRetries: Int,
        redirectRetries: Int,
        batchLimit: Int
    ) async throws -> SyncFinishAction {
        guard generation == installGeneration else {
            throw DeviceSyncError.installResetInFlight
        }
        recordSyncRetryAfterIfPresent(from: error)
        switch error {
        case .syncGap(let taken, _):
            try await outbox.acknowledgeSync(
                through: taken,
                serverDistinctId: nil,
                ifInstallId: context.installId
            )
            guard generation == installGeneration else {
                throw DeviceSyncError.installResetInFlight
            }
            let remaining = try await outbox.pendingSyncItems(after: taken, limit: 1)
            let isContiguous = remaining.isEmpty || remaining.first?.n == taken + 1
            if isContiguous, gapRetries < config.maxGapRetries {
                return .continueLoop(
                    nextGapRetries: gapRetries + 1,
                    nextRedirectRetries: redirectRetries,
                    nextBatchLimit: batchLimit
                )
            }
            throw error

        case .payloadTooLarge:
            if context.items.count > 1 {
                return .continueLoop(
                    nextGapRetries: gapRetries,
                    nextRedirectRetries: redirectRetries,
                    nextBatchLimit: max(1, context.items.count / 2)
                )
            }
            if !(context.request.have ?? []).isEmpty {
                // Shed `have` entries once to recover when held-copy metadata pushed a singleton
                // sync request over the server's body-size limit.
                return .continueLoop(
                    nextGapRetries: gapRetries,
                    nextRedirectRetries: redirectRetries,
                    nextBatchLimit: batchLimit,
                    omitHave: true
                )
            }
            throw error

        case .moved(_, let home, _):
            let homeResult = try await stateStore.setHome(
                home,
                installId: context.installId,
                expectedRegionGeneration: context.requestRegionGeneration
            )
            guard generation == installGeneration else {
                throw DeviceSyncError.installResetInFlight
            }
            guard !locallyTombstoned else {
                throw DeviceSyncError.tombstoned
            }
            if homeResult.didUpdate {
                _ = await publishLatestState(expectedGeneration: generation)
                if redirectRetries < config.maxRedirectRetries {
                    return .continueLoop(
                        nextGapRetries: gapRetries,
                        nextRedirectRetries: redirectRetries + 1,
                        nextBatchLimit: batchLimit
                    )
                }
                throw error
            } else if redirectRetries <= config.maxRedirectRetries {
                // Redirect was from a superseded region; retry once against the newer home.
                return .continueLoop(
                    nextGapRetries: gapRetries,
                    nextRedirectRetries: redirectRetries + 1,
                    nextBatchLimit: batchLimit
                )
            }
            throw error

        case .gone:
            await handleGone(generation: generation, installId: context.installId)
            throw error

        default:
            throw error
        }
    }

    private static func runSyncAttempt(
        coordinator getCoordinator: @Sendable () -> DeviceSyncCoordinator?,
        open: Bool,
        haveProvider: HaveProvider?,
        generation: UInt64,
        requiredForegroundGen: UInt64?,
        initialBatchLimit: Int
    ) async throws -> DeviceStateSnapshot {
        var gapRetries = 0
        var redirectRetries = 0
        var batchLimit = max(1, initialBatchLimit)
        var attemptedBootstrapPublished = false
        var skippedPreSyncEdgeDrainForOutage = false
        var omitHaveOnNextAttempt = false

        while true {
            try Task.checkCancellation()
            do {
                guard let coordinator = getCoordinator() else { throw CancellationError() }
                try await coordinator.validateSyncIterationPreHave(
                    generation: generation,
                    requiredForegroundGen: requiredForegroundGen
                )
            }

            // Evaluate async `haveProvider` WITHOUT retaining `coordinator` so releasing the
            // last owner cancels foreground syncs immediately even if `haveProvider` suspends.
            let have: [DeviceHeldCopy]
            if omitHaveOnNextAttempt {
                have = []
                omitHaveOnNextAttempt = false
            } else if let haveProvider {
                have = await haveProvider()
            } else {
                have = []
            }
            try Task.checkCancellation()

            let step: (action: SyncLoopAction, attemptedBootstrapPublished: Bool)
            do {
                guard let coordinator = getCoordinator() else { throw CancellationError() }
                step = try await coordinator.prepareSyncWireStep(
                    open: open,
                    have: have,
                    generation: generation,
                    requiredForegroundGen: requiredForegroundGen,
                    batchLimit: batchLimit,
                    attemptedBootstrapPublished: attemptedBootstrapPublished,
                    skippedPreSyncEdgeDrainForOutage: skippedPreSyncEdgeDrainForOutage
                )
            }
            attemptedBootstrapPublished = step.attemptedBootstrapPublished

            switch step.action {
            case .waitForStatefulIdle:
                guard let coordinator = getCoordinator() else { throw CancellationError() }
                await coordinator.waitForActiveStatefulRequestsToFinish()
                continue

            case .drainEdgeEvents:
                do {
                    _ = try await Self.runSingleFlightEdgeDrain(
                        coordinator: getCoordinator,
                        generation: generation
                    )
                    continue
                } catch let error as DeviceApiError {
                    if case .gone = error { throw error }
                    guard let coordinator = getCoordinator() else { throw CancellationError() }
                    if await coordinator.isEventsEndpointUnsupported() { throw error }
                    // A transient `/v1/events` outage (timeout, 429, 503, offline) must NOT
                    // block identity syncs or dependent purchases/spends/calls. Queued
                    // `edge_events` already carry their capture-time `distinct_id` and remain
                    // durably persisted in SQLite until `/v1/events` recovers.
                    LogDebug("Pre-sync Edge drain failed transiently (\(error)); proceeding with /v1/sync")
                    skippedPreSyncEdgeDrainForOutage = true
                    continue
                } catch let error as DeviceSyncError {
                    throw error
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    guard let coordinator = getCoordinator() else { throw CancellationError() }
                    if await coordinator.isEventsEndpointUnsupported() { throw error }
                    LogDebug("Pre-sync Edge drain failed transiently (\(error)); proceeding with /v1/sync")
                    skippedPreSyncEdgeDrainForOutage = true
                    continue
                }

            case .send(let context):
                let wireResult: Result<DeviceSyncResponse, Error>
                do {
                    wireResult = .success(try await context.api.sync(context.request, baseURL: context.baseURL))
                } catch {
                    wireResult = .failure(error)
                }

                let finish: SyncFinishAction
                switch wireResult {
                case .success(let response):
                    guard let coordinator = getCoordinator() else { throw CancellationError() }
                    finish = try await coordinator.finishSyncWireSuccess(
                        response: response,
                        context: context,
                        generation: generation,
                        redirectRetries: redirectRetries,
                        batchLimit: batchLimit
                    )
                case .failure(let error as DeviceApiError):
                    guard let coordinator = getCoordinator() else { throw CancellationError() }
                    finish = try await coordinator.finishSyncWireFailure(
                        error: error,
                        context: context,
                        generation: generation,
                        gapRetries: gapRetries,
                        redirectRetries: redirectRetries,
                        batchLimit: batchLimit
                    )
                case .failure(let error):
                    throw error
                }

                switch finish {
                case .done(let snapshot):
                    return snapshot
                case .continueLoop(let nextGap, let nextRedirect, let nextLimit, let omitHave):
                    gapRetries = nextGap
                    redirectRetries = nextRedirect
                    batchLimit = nextLimit
                    omitHaveOnNextAttempt = omitHave
                }
            }
        }
    }

    private func trimEdgeBatchToByteLimit(
        _ events: [PendingDeviceEdgeEvent],
        maxBytes: Int
    ) -> [PendingDeviceEdgeEvent] {
        guard events.count > 1, maxBytes > 0 else { return events }
        var totalBytes = 0
        var prefix: [PendingDeviceEdgeEvent] = []
        prefix.reserveCapacity(events.count)
        for entry in events {
            let itemBytes = (try? byteEstimateEncoder.encode(entry.event).count) ?? 256
            if !prefix.isEmpty && totalBytes + itemBytes + 2 > maxBytes {
                break
            }
            prefix.append(entry)
            totalBytes += itemBytes + 2
        }
        return prefix
    }

    // MARK: - Dual-Lane Events Flush (`POST /v1/events` + `404` Fallback)

    /// Flushes pending analytics events to `POST /v1/events` (gzipped).
    ///
    /// - If `POST /v1/events` returns `404`, marks `eventsEndpointUnsupported = true` for the
    ///   session, atomically splices all unsent Edge events into `sync_items` (`edge_sent: false`)
    ///   at their capture-time positions, and triggers an immediate `sync()` so zero events are lost.
    /// - After switching to single-lane fallback, flushes any queued `sync_items` via `sync()`
    ///   even when no new promotion occurred in this call.
    @discardableResult
    package func flushEvents() async throws -> Int {
        let generation = installGeneration
        let targetInstallId = try await requireActiveInstall(expectedGeneration: generation)

        // Reconcile any unclassified edge_events against an already-cached `published` list
        // (e.g. after a crash or prior reconciliation error) before draining `edge_events`.
        let preReconciled = try await reconcileUnclassifiedEdgeEventsIfPublishedAvailable(
            expectedGeneration: generation,
            expectedInstallId: targetInstallId
        )
        guard generation == installGeneration else {
            throw DeviceSyncError.installResetInFlight
        }
        guard !locallyTombstoned else {
            throw DeviceSyncError.tombstoned
        }

        // If events were captured before the first `published` list ever arrived, prefer Edge
        // `GET /v1/published` so analytics delivery succeeds even when origin-backed `POST /v1/sync`
        // is degraded; fall back to bootstrap `sync()` when `/v1/published` is unavailable (e.g.
        // direct `apps/nuxie-device` returning 404).
        var bootstrapFlushed = 0
        if !eventsEndpointUnsupported,
           (await stateStore.snapshot()).published == nil,
           try await outbox.hasUnclassifiedEdgeEvents()
        {
            var classifiedViaEdge = false
            do {
                if (try await fetchPublished()) != nil {
                    classifiedViaEdge = true
                }
            } catch let error as DeviceApiError {
                if case .gone = error { throw error }
                LogDebug("Edge /v1/published bootstrap unavailable (\(error)); falling back to /v1/sync")
            } catch let error as DeviceSyncError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                LogDebug("Edge /v1/published bootstrap unavailable (\(error)); falling back to /v1/sync")
            }

            guard generation == installGeneration else {
                throw DeviceSyncError.installResetInFlight
            }
            guard !locallyTombstoned else {
                throw DeviceSyncError.tombstoned
            }

            if !classifiedViaEdge {
                let edgeBefore = try await outbox.pendingEdgeEventCount()
                let syncEventsBefore = try await outbox.pendingSyncEventCount()
                _ = try await sync(open: isForeground)
                guard generation == installGeneration else {
                    throw DeviceSyncError.installResetInFlight
                }
                guard !locallyTombstoned else {
                    throw DeviceSyncError.tombstoned
                }
                let edgeAfter = try await outbox.pendingEdgeEventCount()
                if eventsEndpointUnsupported {
                    let syncEventsAfter = try await outbox.pendingSyncEventCount()
                    bootstrapFlushed = max(0, (edgeBefore + syncEventsBefore) - (edgeAfter + syncEventsAfter))
                } else {
                    bootstrapFlushed = max(0, edgeBefore - edgeAfter)
                }
            }
        }

        let drain = try await drainEdgeEventsOnly(generation: generation)
        guard generation == installGeneration else {
            throw DeviceSyncError.installResetInFlight
        }

        if eventsEndpointUnsupported || drain.needsSync {
            let pendingEventsBefore = try await outbox.pendingSyncEventCount()
            let pendingItemsBefore = try await outbox.pendingSyncItemCount()
            if pendingItemsBefore > 0 {
                _ = try await sync(open: isForeground)
                let pendingEventsAfter = try await outbox.pendingSyncEventCount()
                let syncedEvents = max(0, pendingEventsBefore - pendingEventsAfter)
                return bootstrapFlushed + drain.acceptedCount + syncedEvents
            }
            return bootstrapFlushed + drain.acceptedCount
        }
        let shouldSyncEventWork: Bool
        if preReconciled > 0 || drain.reconciledCounted {
            shouldSyncEventWork = true
        } else {
            shouldSyncEventWork = try await outbox.hasPendingEventSyncWork()
        }
        if shouldSyncEventWork {
            do {
                _ = try await sync(open: isForeground)
            } catch let error as DeviceApiError {
                if case .gone = error { throw error }
                if bootstrapFlushed + drain.acceptedCount == 0 { throw error }
                LogDebug("Follow-up sync for event work failed after Edge flush (\(error)); items remain durable")
            } catch let error as DeviceSyncError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if bootstrapFlushed + drain.acceptedCount == 0 { throw error }
                LogDebug("Follow-up sync for event work failed after Edge flush (\(error)); items remain durable")
            }
        }
        return bootstrapFlushed + drain.acceptedCount
    }

    /// Drains `edge_events` via `POST /v1/events` (or promotes on `404`), never calling `sync()`
    /// so `runSyncAttempt` can safely await it without cyclic recursion.
    private func drainEdgeEventsOnly(generation: UInt64) async throws -> EdgeDrainOutcome {
        try await Self.runSingleFlightEdgeDrain(
            coordinator: { [weak self] in self },
            generation: generation
        )
    }

    private struct EdgeDrainWireContext: Sendable {
        let api: any DeviceApiProtocol
        let request: DeviceEventsBatchRequest
        let installId: UUID
        let sequences: [Int64]
        let batchCount: Int
    }

    private enum EdgeDrainStep: Sendable {
        case done(EdgeDrainOutcome)
        case send(EdgeDrainWireContext, reconciledAny: Bool)
    }

    private enum EdgeDrainFinish: Sendable {
        case done(EdgeDrainOutcome)
        case continueLoop(totalAccepted: Int, nextBatchLimit: Int)
    }

    private func clearInFlightEdgeDrainTaskIfMatching(_ taskId: UUID) {
        guard inFlightEdgeDrainTaskId == taskId else { return }
        inFlightEdgeDrainTask = nil
        inFlightEdgeDrainTaskId = nil
    }

    private func acquireEdgeDrainTask(
        generation: UInt64
    ) throws -> (task: Task<EdgeDrainOutcome, Error>, taskId: UUID, isOwner: Bool) {
        guard activeResetCount == 0 && generation == installGeneration else {
            throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
        }
        if let existing = inFlightEdgeDrainTask, let existingId = inFlightEdgeDrainTaskId {
            return (existing, existingId, false)
        }
        let taskId = UUID()
        let initialBatchLimit = max(1, config.maxEventsBatchSize)
        inFlightEdgeDrainTaskId = taskId
        let task: Task<EdgeDrainOutcome, Error> = Task.detached { [weak self] in
            defer {
                Task.detached { [weak self] in
                    await self?.clearInFlightEdgeDrainTaskIfMatching(taskId)
                }
            }
            return try await Self.runEdgeDrainAttempt(
                coordinator: { [weak self] in self },
                generation: generation,
                initialBatchLimit: initialBatchLimit
            )
        }
        inFlightEdgeDrainTask = task
        return (task, taskId, true)
    }

    private static func runSingleFlightEdgeDrain(
        coordinator getCoordinator: @Sendable () -> DeviceSyncCoordinator?,
        generation: UInt64
    ) async throws -> EdgeDrainOutcome {
        let acquired: (task: Task<EdgeDrainOutcome, Error>, taskId: UUID, isOwner: Bool)
        do {
            guard let coordinator = getCoordinator() else { throw CancellationError() }
            acquired = try await coordinator.acquireEdgeDrainTask(generation: generation)
        }
        do {
            let outcome = try await acquired.task.value
            if acquired.isOwner, let coordinator = getCoordinator() {
                await coordinator.clearInFlightEdgeDrainTaskIfMatching(acquired.taskId)
            }
            return outcome
        } catch {
            if acquired.isOwner, let coordinator = getCoordinator() {
                await coordinator.clearInFlightEdgeDrainTaskIfMatching(acquired.taskId)
            }
            throw error
        }
    }

    private func prepareEdgeDrainStep(
        generation: UInt64,
        batchLimit: Int,
        totalAccepted: Int,
        reconciledAny: Bool
    ) async throws -> EdgeDrainStep {
        if eventsEndpointUnsupported {
            let targetInstallId = try await requireActiveInstall(expectedGeneration: generation)
            let promoted: [DeviceSyncItem]
            do {
                promoted = try await outbox.promoteAllEdgeEventsToSync(ifInstallId: targetInstallId)
            } catch {
                throw mapFencedOutboxError(error)
            }
            guard activeResetCount == 0 && generation == installGeneration else {
                throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
            }
            if !promoted.isEmpty {
                outboxVersion &+= 1
            }
            return .done(
                EdgeDrainOutcome(
                    acceptedCount: totalAccepted,
                    promotedCount: promoted.count,
                    needsSync: !promoted.isEmpty,
                    reconciledCounted: reconciledAny
                )
            )
        }

        let targetInstallId = try await requireActiveInstall(expectedGeneration: generation)
        var didReconcile = reconciledAny
        // Never send and delete unclassified edge_events while a cached `published` list exists.
        if try await reconcileUnclassifiedEdgeEventsIfPublishedAvailable(
            expectedGeneration: generation,
            expectedInstallId: targetInstallId
        ) > 0 {
            didReconcile = true
        }
        guard generation == installGeneration else {
            throw DeviceSyncError.installResetInFlight
        }
        guard !locallyTombstoned else {
            throw DeviceSyncError.tombstoned
        }

        let rawBatch = try await outbox.pendingEdgeEvents(limit: batchLimit)
        if rawBatch.isEmpty {
            return .done(
                EdgeDrainOutcome(
                    acceptedCount: totalAccepted,
                    promotedCount: 0,
                    needsSync: false,
                    reconciledCounted: didReconcile
                )
            )
        }
        let batch = trimEdgeBatchToByteLimit(rawBatch, maxBytes: config.maxEventsBatchBytes)

        let install = try await outbox.installState()
        guard generation == installGeneration else {
            throw DeviceSyncError.installResetInFlight
        }
        guard !locallyTombstoned else {
            throw DeviceSyncError.tombstoned
        }

        let request = DeviceEventsBatchRequest(
            key: api.apiKey,
            install: install.installId,
            events: batch.map(\.event)
        )
        return .send(
            EdgeDrainWireContext(
                api: api,
                request: request,
                installId: install.installId,
                sequences: batch.map(\.sequence),
                batchCount: batch.count
            ),
            reconciledAny: didReconcile
        )
    }

    private func finishEdgeDrainSuccess(
        response: DeviceEventsBatchResponse,
        context: EdgeDrainWireContext,
        generation: UInt64,
        totalAccepted: Int,
        batchLimit: Int
    ) async throws -> EdgeDrainFinish {
        guard generation == installGeneration else {
            throw DeviceSyncError.installResetInFlight
        }
        guard !locallyTombstoned else {
            throw DeviceSyncError.tombstoned
        }
        try await outbox.acknowledgeEdgeEvents(
            sequences: context.sequences,
            ifInstallId: context.installId
        )
        guard generation == installGeneration else {
            throw DeviceSyncError.installResetInFlight
        }
        return .continueLoop(
            totalAccepted: totalAccepted + response.accepted,
            nextBatchLimit: batchLimit
        )
    }

    private func finishEdgeDrainFailure(
        error: DeviceApiError,
        context: EdgeDrainWireContext,
        generation: UInt64,
        totalAccepted: Int,
        reconciledAny: Bool
    ) async throws -> EdgeDrainFinish {
        guard generation == installGeneration else {
            throw DeviceSyncError.installResetInFlight
        }
        switch error {
        case .payloadTooLarge:
            if context.batchCount > 1 {
                return .continueLoop(
                    totalAccepted: totalAccepted,
                    nextBatchLimit: max(1, context.batchCount / 2)
                )
            }
            // A singleton edge event has no server sequence number; drop it so one oversized
            // analytics event cannot permanently stall subsequent edge events.
            LogWarning("Dropping singleton oversized /v1/events item after 413 Payload Too Large")
            try await outbox.acknowledgeEdgeEvents(
                sequences: context.sequences,
                ifInstallId: context.installId
            )
            guard generation == installGeneration else {
                throw DeviceSyncError.installResetInFlight
            }
            return .continueLoop(
                totalAccepted: totalAccepted,
                nextBatchLimit: 1
            )

        case .notFound:
            LogInfo("POST /v1/events returned 404; falling back to single-lane POST /v1/sync")
            // Only switch the session to single-lane mode AFTER durable promotion succeeds,
            // so a transient SQLite failure never lets subsequent syncs bypass the edge barrier.
            let promoted: [DeviceSyncItem]
            do {
                promoted = try await outbox.promoteAllEdgeEventsToSync(ifInstallId: context.installId)
            } catch {
                throw mapFencedOutboxError(error)
            }
            guard activeResetCount == 0 && generation == installGeneration else {
                throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
            }
            eventsEndpointUnsupported = true
            if !promoted.isEmpty {
                outboxVersion &+= 1
            }
            return .done(
                EdgeDrainOutcome(
                    acceptedCount: totalAccepted,
                    promotedCount: promoted.count,
                    needsSync: true,
                    reconciledCounted: reconciledAny
                )
            )

        case .gone:
            await handleGone(generation: generation, installId: context.installId)
            throw error

        default:
            throw error
        }
    }

    private static func runEdgeDrainAttempt(
        coordinator getCoordinator: @Sendable () -> DeviceSyncCoordinator?,
        generation: UInt64,
        initialBatchLimit: Int
    ) async throws -> EdgeDrainOutcome {
        var totalAccepted = 0
        var reconciledAny = false
        var batchLimit = max(1, initialBatchLimit)

        while true {
            try Task.checkCancellation()
            let step: EdgeDrainStep
            do {
                guard let coordinator = getCoordinator() else { throw CancellationError() }
                step = try await coordinator.prepareEdgeDrainStep(
                    generation: generation,
                    batchLimit: batchLimit,
                    totalAccepted: totalAccepted,
                    reconciledAny: reconciledAny
                )
            }

            switch step {
            case .done(let outcome):
                return outcome

            case .send(let context, let updatedReconciled):
                reconciledAny = updatedReconciled
                let wireResult: Result<DeviceEventsBatchResponse, Error>
                do {
                    wireResult = .success(try await context.api.sendEvents(context.request))
                } catch {
                    wireResult = .failure(error)
                }

                let finish: EdgeDrainFinish
                switch wireResult {
                case .success(let response):
                    guard let coordinator = getCoordinator() else { throw CancellationError() }
                    finish = try await coordinator.finishEdgeDrainSuccess(
                        response: response,
                        context: context,
                        generation: generation,
                        totalAccepted: totalAccepted,
                        batchLimit: batchLimit
                    )
                case .failure(let error as DeviceApiError):
                    guard let coordinator = getCoordinator() else { throw CancellationError() }
                    finish = try await coordinator.finishEdgeDrainFailure(
                        error: error,
                        context: context,
                        generation: generation,
                        totalAccepted: totalAccepted,
                        reconciledAny: reconciledAny
                    )
                case .failure(let error):
                    throw error
                }

                switch finish {
                case .done(let outcome):
                    return outcome
                case .continueLoop(let updatedAccepted, let nextLimit):
                    totalAccepted = updatedAccepted
                    batchLimit = nextLimit
                }
            }
        }
    }

    // MARK: - Stateful Action Routes (`/v1/purchase`, `/v1/spend`, `/v1/call`, `/v1/published`)

    private func prepareStatefulActionIdentity(
        generation: UInt64,
        entryLocalIdentityGeneration: UInt64
    ) async throws -> (pinnedIdentityGeneration: UInt64, pinnedDistinctId: String) {
        _ = try await requireActiveInstall(expectedGeneration: generation)
        let preInstall = try await outbox.installState()
        let preState = await stateStore.snapshot()
        guard activeResetCount == 0 && generation == installGeneration else {
            throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
        }
        guard localIdentityGeneration == entryLocalIdentityGeneration else {
            throw DeviceSyncError.identityChangedInFlight
        }
        let intendedDistinctId = preInstall.currentDistinctId
        let hasIdentityDesync = preState.distinctId != nil && preState.distinctId != intendedDistinctId
        if (try await outbox.hasPendingIdentityMutation()) || hasIdentityDesync {
            guard activeResetCount == 0 && generation == installGeneration else {
                throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
            }
            guard localIdentityGeneration == entryLocalIdentityGeneration else {
                throw DeviceSyncError.identityChangedInFlight
            }
            _ = try await sync(open: isForeground)
            guard activeResetCount == 0 && generation == installGeneration else {
                throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
            }
            guard !locallyTombstoned else {
                throw DeviceSyncError.tombstoned
            }
            guard localIdentityGeneration == entryLocalIdentityGeneration else {
                throw DeviceSyncError.identityChangedInFlight
            }
        }
        let pinnedIdentityGeneration = identityGeneration
        let initialInstall = try await outbox.installState()
        let initialState = await stateStore.snapshot()
        guard activeResetCount == 0 && generation == installGeneration else {
            throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
        }
        guard localIdentityGeneration == entryLocalIdentityGeneration else {
            throw DeviceSyncError.identityChangedInFlight
        }
        let pinnedDistinctId = initialState.distinctId ?? initialInstall.currentDistinctId
        guard initialInstall.currentDistinctId == intendedDistinctId,
              pinnedDistinctId == intendedDistinctId else {
            throw DeviceSyncError.identityChangedInFlight
        }
        return (pinnedIdentityGeneration, pinnedDistinctId)
    }

    private func verifyPinnedStatefulIdentity(
        generation: UInt64,
        pinnedIdentityGeneration: UInt64,
        entryLocalIdentityGeneration: UInt64,
        pinnedDistinctId: String
    ) async throws {
        guard activeResetCount == 0 && generation == installGeneration else {
            throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
        }
        guard !locallyTombstoned else {
            throw DeviceSyncError.tombstoned
        }
        guard identityGeneration == pinnedIdentityGeneration,
              localIdentityGeneration == entryLocalIdentityGeneration else {
            throw DeviceSyncError.identityChangedInFlight
        }
        let latestInstall = try await outbox.installState()
        let latestState = await stateStore.snapshot()
        guard activeResetCount == 0 && generation == installGeneration else {
            throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
        }
        guard !locallyTombstoned else {
            throw DeviceSyncError.tombstoned
        }
        let latestDistinctId = latestState.distinctId ?? latestInstall.currentDistinctId
        guard identityGeneration == pinnedIdentityGeneration,
              localIdentityGeneration == entryLocalIdentityGeneration,
              latestDistinctId == pinnedDistinctId else {
            throw DeviceSyncError.identityChangedInFlight
        }
    }

    package func submitPurchase(
        transactionJwt: String,
        reason: DevicePurchaseReason
    ) async throws -> DevicePurchaseResponse {
        let generation = installGeneration
        let entryLocalIdentityGeneration = localIdentityGeneration
        var syncedFirst = false
        var redirected = false
        var staleRegionRetries = 0

        let (pinnedIdentityGeneration, pinnedDistinctId) = try await prepareStatefulActionIdentity(
            generation: generation,
            entryLocalIdentityGeneration: entryLocalIdentityGeneration
        )

        while true {
            guard generation == installGeneration else {
                throw DeviceSyncError.installResetInFlight
            }
            guard identityGeneration == pinnedIdentityGeneration,
                  localIdentityGeneration == entryLocalIdentityGeneration else {
                throw DeviceSyncError.identityChangedInFlight
            }
            _ = try await requireActiveInstall(expectedGeneration: generation)
            guard !(try await outbox.hasPendingIdentityMutation()) else {
                throw DeviceSyncError.identityChangedInFlight
            }

            let install = try await outbox.installState()
            let state = await stateStore.snapshot()
            guard generation == installGeneration else {
                throw DeviceSyncError.installResetInFlight
            }
            guard !locallyTombstoned else {
                throw DeviceSyncError.tombstoned
            }
            let currentDistinctId = state.distinctId ?? install.currentDistinctId
            guard identityGeneration == pinnedIdentityGeneration,
                  localIdentityGeneration == entryLocalIdentityGeneration,
                  currentDistinctId == pinnedDistinctId else {
                throw DeviceSyncError.identityChangedInFlight
            }
            let request = DevicePurchaseRequest(
                key: api.apiKey,
                install: install.installId,
                transactionJwt: transactionJwt,
                reason: reason,
                facts: state.requestFactsRevision
            )
            let expectedDistinctId = pinnedDistinctId
            let expectedRegionGeneration = state.regionGeneration

            do {
                let response = try await runTrackedStatefulRequest {
                    try await api.purchase(request, baseURL: state.home)
                }
                guard generation == installGeneration else {
                    throw DeviceSyncError.installResetInFlight
                }
                guard !locallyTombstoned else {
                    throw DeviceSyncError.tombstoned
                }
                let applied = try await stateStore.applyFacts(
                    response.facts,
                    serverNow: response.now,
                    installId: install.installId,
                    expectedDistinctId: expectedDistinctId,
                    expectedRegionGeneration: expectedRegionGeneration
                )
                guard generation == installGeneration else {
                    throw DeviceSyncError.installResetInFlight
                }
                guard !locallyTombstoned else {
                    throw DeviceSyncError.tombstoned
                }
                if applied.didUpdateFacts {
                    _ = await publishLatestState(expectedGeneration: generation)
                }
                return response
            } catch let error as DeviceApiError {
                guard generation == installGeneration else {
                    throw DeviceSyncError.installResetInFlight
                }
                switch error {
                case .syncFirstRequired where !syncedFirst:
                    guard identityGeneration == pinnedIdentityGeneration else {
                        throw DeviceSyncError.identityChangedInFlight
                    }
                    syncedFirst = true
                    _ = try await sync(open: isForeground)
                    continue
                case .moved(_, let home, _):
                    try await verifyPinnedStatefulIdentity(
                        generation: generation,
                        pinnedIdentityGeneration: pinnedIdentityGeneration,
                        entryLocalIdentityGeneration: entryLocalIdentityGeneration,
                        pinnedDistinctId: pinnedDistinctId
                    )
                    let homeResult = try await stateStore.setHome(
                        home,
                        installId: install.installId,
                        expectedRegionGeneration: expectedRegionGeneration
                    )
                    guard generation == installGeneration else {
                        throw DeviceSyncError.installResetInFlight
                    }
                    guard !locallyTombstoned else {
                        throw DeviceSyncError.tombstoned
                    }
                    guard identityGeneration == pinnedIdentityGeneration,
                          localIdentityGeneration == entryLocalIdentityGeneration else {
                        throw DeviceSyncError.identityChangedInFlight
                    }
                    if homeResult.didUpdate {
                        guard !redirected else { throw error }
                        redirected = true
                        _ = await publishLatestState(expectedGeneration: generation)
                        continue
                    } else if staleRegionRetries < 2 {
                        staleRegionRetries += 1
                        continue
                    }
                    throw error
                case .gone:
                    await handleGone(generation: generation, installId: install.installId)
                    throw error
                default:
                    throw error
                }
            }
        }
    }

    package func spend(
        feature: String,
        amount: Int64,
        operation: String
    ) async throws -> DeviceSpendResponse {
        let generation = installGeneration
        let entryLocalIdentityGeneration = localIdentityGeneration
        var syncedFirst = false
        var redirected = false
        var staleRegionRetries = 0

        let (pinnedIdentityGeneration, pinnedDistinctId) = try await prepareStatefulActionIdentity(
            generation: generation,
            entryLocalIdentityGeneration: entryLocalIdentityGeneration
        )

        while true {
            guard generation == installGeneration else {
                throw DeviceSyncError.installResetInFlight
            }
            guard identityGeneration == pinnedIdentityGeneration,
                  localIdentityGeneration == entryLocalIdentityGeneration else {
                throw DeviceSyncError.identityChangedInFlight
            }
            _ = try await requireActiveInstall(expectedGeneration: generation)
            guard !(try await outbox.hasPendingIdentityMutation()) else {
                throw DeviceSyncError.identityChangedInFlight
            }

            let install = try await outbox.installState()
            let state = await stateStore.snapshot()
            guard generation == installGeneration else {
                throw DeviceSyncError.installResetInFlight
            }
            guard !locallyTombstoned else {
                throw DeviceSyncError.tombstoned
            }
            let currentDistinctId = state.distinctId ?? install.currentDistinctId
            guard identityGeneration == pinnedIdentityGeneration,
                  localIdentityGeneration == entryLocalIdentityGeneration,
                  currentDistinctId == pinnedDistinctId else {
                throw DeviceSyncError.identityChangedInFlight
            }
            let request = DeviceSpendRequest(
                key: api.apiKey,
                install: install.installId,
                feature: feature,
                amount: amount,
                operation: operation,
                facts: state.requestFactsRevision
            )
            let expectedDistinctId = pinnedDistinctId
            let expectedRegionGeneration = state.regionGeneration

            do {
                let response = try await runTrackedStatefulRequest {
                    try await api.spend(request, baseURL: state.home)
                }
                guard generation == installGeneration else {
                    throw DeviceSyncError.installResetInFlight
                }
                guard !locallyTombstoned else {
                    throw DeviceSyncError.tombstoned
                }
                let applied = try await stateStore.applyFacts(
                    response.facts,
                    serverNow: response.now,
                    installId: install.installId,
                    expectedDistinctId: expectedDistinctId,
                    expectedRegionGeneration: expectedRegionGeneration
                )
                guard generation == installGeneration else {
                    throw DeviceSyncError.installResetInFlight
                }
                guard !locallyTombstoned else {
                    throw DeviceSyncError.tombstoned
                }
                if applied.didUpdateFacts {
                    _ = await publishLatestState(expectedGeneration: generation)
                }
                return response
            } catch let error as DeviceApiError {
                guard generation == installGeneration else {
                    throw DeviceSyncError.installResetInFlight
                }
                switch error {
                case .syncFirstRequired where !syncedFirst:
                    guard identityGeneration == pinnedIdentityGeneration else {
                        throw DeviceSyncError.identityChangedInFlight
                    }
                    syncedFirst = true
                    _ = try await sync(open: isForeground)
                    continue
                case .moved(_, let home, _):
                    try await verifyPinnedStatefulIdentity(
                        generation: generation,
                        pinnedIdentityGeneration: pinnedIdentityGeneration,
                        entryLocalIdentityGeneration: entryLocalIdentityGeneration,
                        pinnedDistinctId: pinnedDistinctId
                    )
                    let homeResult = try await stateStore.setHome(
                        home,
                        installId: install.installId,
                        expectedRegionGeneration: expectedRegionGeneration
                    )
                    guard generation == installGeneration else {
                        throw DeviceSyncError.installResetInFlight
                    }
                    guard !locallyTombstoned else {
                        throw DeviceSyncError.tombstoned
                    }
                    guard identityGeneration == pinnedIdentityGeneration,
                          localIdentityGeneration == entryLocalIdentityGeneration else {
                        throw DeviceSyncError.identityChangedInFlight
                    }
                    if homeResult.didUpdate {
                        guard !redirected else { throw error }
                        redirected = true
                        _ = await publishLatestState(expectedGeneration: generation)
                        continue
                    } else if staleRegionRetries < 2 {
                        staleRegionRetries += 1
                        continue
                    }
                    throw error
                case .gone:
                    await handleGone(generation: generation, installId: install.installId)
                    throw error
                default:
                    throw error
                }
            }
        }
    }

    package func call(
        experience: String,
        callId: DeviceCallId,
        send: String,
        arguments: [String: AnyCodable] = [:]
    ) async throws -> DeviceCallResponse {
        let generation = installGeneration
        let entryLocalIdentityGeneration = localIdentityGeneration
        var syncedFirst = false
        var redirected = false
        var staleRegionRetries = 0

        let (pinnedIdentityGeneration, pinnedDistinctId) = try await prepareStatefulActionIdentity(
            generation: generation,
            entryLocalIdentityGeneration: entryLocalIdentityGeneration
        )

        while true {
            guard generation == installGeneration else {
                throw DeviceSyncError.installResetInFlight
            }
            guard identityGeneration == pinnedIdentityGeneration,
                  localIdentityGeneration == entryLocalIdentityGeneration else {
                throw DeviceSyncError.identityChangedInFlight
            }
            _ = try await requireActiveInstall(expectedGeneration: generation)
            guard !(try await outbox.hasPendingIdentityMutation()) else {
                throw DeviceSyncError.identityChangedInFlight
            }

            let install = try await outbox.installState()
            let state = await stateStore.snapshot()
            guard generation == installGeneration else {
                throw DeviceSyncError.installResetInFlight
            }
            guard !locallyTombstoned else {
                throw DeviceSyncError.tombstoned
            }
            let currentDistinctId = state.distinctId ?? install.currentDistinctId
            guard identityGeneration == pinnedIdentityGeneration,
                  localIdentityGeneration == entryLocalIdentityGeneration,
                  currentDistinctId == pinnedDistinctId else {
                throw DeviceSyncError.identityChangedInFlight
            }
            let expectedRegionGeneration = state.regionGeneration
            let request = DeviceCallRequest(
                key: api.apiKey,
                install: install.installId,
                experience: experience,
                call: callId,
                send: send,
                arguments: arguments
            )

            do {
                let response = try await runTrackedStatefulRequest {
                    try await api.call(request, baseURL: state.home)
                }
                guard generation == installGeneration else {
                    throw DeviceSyncError.installResetInFlight
                }
                guard !locallyTombstoned else {
                    throw DeviceSyncError.tombstoned
                }
                return response
            } catch let error as DeviceApiError {
                guard generation == installGeneration else {
                    throw DeviceSyncError.installResetInFlight
                }
                switch error {
                case .syncFirstRequired where !syncedFirst:
                    guard identityGeneration == pinnedIdentityGeneration else {
                        throw DeviceSyncError.identityChangedInFlight
                    }
                    syncedFirst = true
                    _ = try await sync(open: isForeground)
                    continue
                case .moved(_, let home, _):
                    try await verifyPinnedStatefulIdentity(
                        generation: generation,
                        pinnedIdentityGeneration: pinnedIdentityGeneration,
                        entryLocalIdentityGeneration: entryLocalIdentityGeneration,
                        pinnedDistinctId: pinnedDistinctId
                    )
                    let homeResult = try await stateStore.setHome(
                        home,
                        installId: install.installId,
                        expectedRegionGeneration: expectedRegionGeneration
                    )
                    guard generation == installGeneration else {
                        throw DeviceSyncError.installResetInFlight
                    }
                    guard !locallyTombstoned else {
                        throw DeviceSyncError.tombstoned
                    }
                    guard identityGeneration == pinnedIdentityGeneration,
                          localIdentityGeneration == entryLocalIdentityGeneration else {
                        throw DeviceSyncError.identityChangedInFlight
                    }
                    if homeResult.didUpdate {
                        guard !redirected else { throw error }
                        redirected = true
                        _ = await publishLatestState(expectedGeneration: generation)
                        continue
                    } else if staleRegionRetries < 2 {
                        staleRegionRetries += 1
                        continue
                    }
                    throw error
                case .gone:
                    await handleGone(generation: generation, installId: install.installId)
                    throw error
                default:
                    throw error
                }
            }
        }
    }

    package func fetchPublished() async throws -> DevicePublished? {
        let generation = installGeneration
        let targetInstallId = try await requireActiveInstall(expectedGeneration: generation)
        let state = await stateStore.snapshot()
        let expectedPublishedVersion = state.publishedVersion
        guard activeResetCount == 0 && generation == installGeneration else {
            throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
        }
        guard !locallyTombstoned else {
            throw DeviceSyncError.tombstoned
        }
        let ifNoneMatch = state.publishedETag ?? state.publishedTag
        let result = try await api.fetchPublished(ifNoneMatch: ifNoneMatch)
        guard activeResetCount == 0 && generation == installGeneration else {
            throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
        }
        guard !locallyTombstoned else {
            throw DeviceSyncError.tombstoned
        }
        switch result {
        case .modified(let published, let etag):
            let applied = try await stateStore.applyPublished(
                published,
                etag: etag,
                installId: targetInstallId,
                expectedPublishedVersion: expectedPublishedVersion
            )
            guard activeResetCount == 0 && generation == installGeneration else {
                throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
            }
            guard !locallyTombstoned else {
                throw DeviceSyncError.tombstoned
            }
            if applied.didUpdate {
                _ = await publishLatestState(expectedGeneration: generation)
                _ = try await reconcileUnclassifiedEdgeEventsIfPublishedAvailable(
                    expectedGeneration: generation,
                    expectedInstallId: targetInstallId
                )
                guard activeResetCount == 0 && generation == installGeneration else {
                    throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
                }
                return published
            }
            return applied.snapshot.published
        case .notModified:
            let latest = await stateStore.snapshot()
            guard activeResetCount == 0 && generation == installGeneration else {
                throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
            }
            return latest.published
        }
    }

    // MARK: - Foreground Presence (`GET /v1/wait` + 30s `still_open` Heartbeat)

    private enum WaitLoopStep: Sendable {
        case stop
        case sync
        case sleep(TimeInterval)
        case poll(
            api: any DeviceApiProtocol,
            install: UUID,
            revision: Int64,
            baseURL: URL?,
            identityGen: UInt64,
            regionGen: UInt64
        )
    }

    private enum ForegroundSyncOutcome: Sendable {
        case succeeded
        case stop
        case sleep(TimeInterval)
    }

    private static func runForegroundSync(
        coordinator getCoordinator: @Sendable () -> DeviceSyncCoordinator?,
        foregroundGen: UInt64,
        currentBackoff: TimeInterval,
        minimumRetryDelay: TimeInterval?
    ) async -> ForegroundSyncOutcome {
        do {
            _ = try await Self.runSingleFlightSync(
                coordinator: getCoordinator,
                open: true,
                haveProvider: nil,
                requiredForegroundGen: foregroundGen
            )
            return .succeeded
        } catch DeviceApiError.gone, DeviceSyncError.tombstoned, DeviceSyncError.installResetInFlight {
            return .stop
        } catch is CancellationError {
            return .stop
        } catch let syncError as DeviceApiError {
            guard let coordinator = getCoordinator() else { return .stop }
            let sharedDelay = await coordinator.remainingSyncRetryDelay() ?? 0
            if let minimumRetryDelay {
                LogDebug("Device heartbeat sync failed: \(syncError)")
                let retryDelay = max(syncError.retryAfter ?? 0, sharedDelay)
                return .sleep(max(minimumRetryDelay, retryDelay))
            }
            let errorDelay = syncError.retryAfter.map { max($0, 0.01) } ?? currentBackoff
            return .sleep(max(errorDelay, sharedDelay))
        } catch {
            guard let coordinator = getCoordinator() else { return .stop }
            let sharedDelay = await coordinator.remainingSyncRetryDelay() ?? 0
            if let minimumRetryDelay {
                LogDebug("Device heartbeat sync failed: \(error)")
                return .sleep(max(minimumRetryDelay, sharedDelay))
            }
            return .sleep(max(currentBackoff, sharedDelay))
        }
    }

    package func startForeground() async {
        guard activeResetCount == 0 else { return }
        foregroundGeneration &+= 1
        let fgGen = foregroundGeneration
        let instGen = installGeneration
        let isTombstoned = (try? await checkAndReconcileTombstone()) ?? true
        guard !isTombstoned,
              activeResetCount == 0,
              fgGen == foregroundGeneration,
              instGen == installGeneration else {
            return
        }

        isForeground = true
        let heartbeatInterval = max(0.01, config.heartbeatInterval)
        let baseBackoff = max(0.01, config.waitReconnectBaseDelay)
        let maxBackoff = max(baseBackoff, config.waitReconnectMaxDelay)

        waitTask?.cancel()
        heartbeatTask?.cancel()

        // Use `Task.detached` (never actor-isolated `Task`, which implicitly retains `self` for
        // isolation) and scope each `weak` upgrade strictly to its brief actor call so `self` is
        // never retained across sleeps or long-poll network requests and `deinit` runs immediately
        // if the caller releases the coordinator without calling `stopForeground()`.
        waitTask = Task.detached { [weak self] in
            await Self.driveWaitLoop(
                coordinator: { [weak self] in self },
                foregroundGen: fgGen,
                installGen: instGen,
                baseBackoff: baseBackoff,
                maxBackoff: maxBackoff
            )
        }
        heartbeatTask = Task.detached { [weak self] in
            await Self.driveHeartbeatLoop(
                coordinator: { [weak self] in self },
                foregroundGen: fgGen,
                installGen: instGen,
                interval: heartbeatInterval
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
        if inFlightSyncOwnerForegroundGen != nil {
            inFlightSyncTask?.cancel()
        }
    }

    private static func driveWaitLoop(
        coordinator getCoordinator: @Sendable () -> DeviceSyncCoordinator?,
        foregroundGen: UInt64,
        installGen: UInt64,
        baseBackoff: TimeInterval,
        maxBackoff: TimeInterval
    ) async {
        var backoff = baseBackoff
        var needsInitialOpenSync = true

        while !Task.isCancelled {
            let step: WaitLoopStep
            do {
                guard let coordinator = getCoordinator() else { return }
                step = await coordinator.prepareNextWaitStep(
                    foregroundGen: foregroundGen,
                    installGen: installGen,
                    currentBackoff: backoff,
                    needsInitialOpenSync: needsInitialOpenSync
                )
            }

            switch step {
            case .stop:
                return
            case .sync:
                let outcome = await Self.runForegroundSync(
                    coordinator: getCoordinator,
                    foregroundGen: foregroundGen,
                    currentBackoff: backoff,
                    minimumRetryDelay: nil
                )
                switch outcome {
                case .succeeded:
                    needsInitialOpenSync = false
                    backoff = baseBackoff
                case .stop:
                    return
                case .sleep(let delay):
                    backoff = min(backoff * 2, maxBackoff)
                    if !(await Self.sleepStaticWithCancellation(seconds: delay)) { return }
                }
            case .sleep(let delay):
                backoff = min(backoff * 2, maxBackoff)
                if !(await Self.sleepStaticWithCancellation(seconds: delay)) { return }
            case .poll(let api, let install, let revision, let baseURL, let identityGen, let regionGen):
                needsInitialOpenSync = false
                let result: Result<DeviceWaitResponse, Error>
                do {
                    result = .success(try await api.wait(install: install, revision: revision, baseURL: baseURL))
                } catch is CancellationError {
                    return
                } catch {
                    result = .failure(error)
                }

                let nextDelay: WaitResultDirective
                do {
                    guard !Task.isCancelled, let coordinator = getCoordinator() else { return }
                    nextDelay = await coordinator.handleWaitStepResult(
                        result,
                        installId: install,
                        identityGen: identityGen,
                        regionGen: regionGen,
                        foregroundGen: foregroundGen,
                        installGen: installGen,
                        baseBackoff: baseBackoff,
                        currentBackoff: backoff,
                        maxBackoff: maxBackoff
                    )
                }
                switch nextDelay {
                case .stop:
                    return
                case .continueImmediately:
                    backoff = baseBackoff
                case .sync:
                    let outcome = await Self.runForegroundSync(
                        coordinator: getCoordinator,
                        foregroundGen: foregroundGen,
                        currentBackoff: backoff,
                        minimumRetryDelay: nil
                    )
                    switch outcome {
                    case .succeeded:
                        backoff = baseBackoff
                    case .stop:
                        return
                    case .sleep(let delay):
                        backoff = min(backoff * 2, maxBackoff)
                        if !(await Self.sleepStaticWithCancellation(seconds: delay)) { return }
                    }
                case .sleep(let delay, let resetBackoff):
                    backoff = resetBackoff ? baseBackoff : min(backoff * 2, maxBackoff)
                    if !(await Self.sleepStaticWithCancellation(seconds: delay)) { return }
                }
            }
        }
    }

    private enum WaitResultDirective: Sendable {
        case stop
        case continueImmediately
        case sync
        case sleep(TimeInterval, resetBackoff: Bool)
    }

    private func prepareNextWaitStep(
        foregroundGen: UInt64,
        installGen: UInt64,
        currentBackoff: TimeInterval,
        needsInitialOpenSync: Bool
    ) async -> WaitLoopStep {
        guard !Task.isCancelled && isForeground && !locallyTombstoned
                && foregroundGen == foregroundGeneration && installGen == installGeneration else {
            return .stop
        }
        let tombstoned = (try? await checkAndReconcileTombstone()) ?? true
        if tombstoned { return .stop }

        let state = await stateStore.snapshot()
        if needsInitialOpenSync || state.revision == nil {
            if let sharedDelay = remainingSyncRetryDelay() {
                return .sleep(sharedDelay)
            }
            return .sync
        }

        guard !Task.isCancelled && isForeground && !locallyTombstoned
                && foregroundGen == foregroundGeneration && installGen == installGeneration else {
            return .stop
        }
        guard let revision = state.revision,
              let install = try? await outbox.installState() else {
            return .sleep(currentBackoff)
        }
        guard !Task.isCancelled && isForeground && !locallyTombstoned
                && foregroundGen == foregroundGeneration && installGen == installGeneration else {
            return .stop
        }
        return .poll(
            api: api,
            install: install.installId,
            revision: revision,
            baseURL: state.home,
            identityGen: identityGeneration,
            regionGen: state.regionGeneration
        )
    }

    private func handleWaitStepResult(
        _ result: Result<DeviceWaitResponse, Error>,
        installId: UUID,
        identityGen: UInt64,
        regionGen: UInt64,
        foregroundGen: UInt64,
        installGen: UInt64,
        baseBackoff: TimeInterval,
        currentBackoff: TimeInterval,
        maxBackoff: TimeInterval
    ) async -> WaitResultDirective {
        guard !Task.isCancelled && isForeground && !locallyTombstoned
                && foregroundGen == foregroundGeneration && installGen == installGeneration else {
            return .stop
        }

        switch result {
        case .success(let waitResponse):
            if waitResponse.changed {
                if let sharedDelay = remainingSyncRetryDelay() {
                    return .sleep(sharedDelay, resetBackoff: false)
                }
                return .sync
            }
            return .continueImmediately

        case .failure(let error as DeviceApiError):
            switch error {
            case .gone:
                await handleGone(generation: installGen, installId: installId)
                return .stop
            case .moved(_, let home, _):
                let currentRegionGen = await stateStore.snapshot().regionGeneration
                let hasPendingIdentity = (try? await outbox.hasPendingIdentityMutation()) ?? true
                guard identityGen == identityGeneration,
                      regionGen == currentRegionGen,
                      !hasPendingIdentity else {
                    return .continueImmediately
                }
                if let homeResult = try? await stateStore.setHome(
                    home,
                    installId: installId,
                    expectedRegionGeneration: regionGen
                ), homeResult.didUpdate {
                    guard installGen == installGeneration, !locallyTombstoned else {
                        return .stop
                    }
                    _ = await publishLatestState(expectedGeneration: installGen)
                }
                return .continueImmediately
            case .syncFirstRequired:
                if let sharedDelay = remainingSyncRetryDelay() {
                    return .sleep(sharedDelay, resetBackoff: false)
                }
                return .sync
            default:
                let delay = error.retryAfter.map { max($0, 0.01) } ?? currentBackoff
                return .sleep(delay, resetBackoff: false)
            }

        case .failure:
            return .sleep(currentBackoff, resetBackoff: false)
        }
    }

    private enum HeartbeatDirective: Sendable {
        case stop
        case sync
        case sleep(TimeInterval)
    }

    private static func driveHeartbeatLoop(
        coordinator getCoordinator: @Sendable () -> DeviceSyncCoordinator?,
        foregroundGen: UInt64,
        installGen: UInt64,
        interval: TimeInterval
    ) async {
        var nextDelay = interval
        while !Task.isCancelled {
            if !(await Self.sleepStaticWithCancellation(seconds: nextDelay)) { return }
            let directive: HeartbeatDirective
            do {
                guard !Task.isCancelled, let coordinator = getCoordinator() else { return }
                directive = await coordinator.prepareHeartbeatStep(
                    foregroundGen: foregroundGen,
                    installGen: installGen
                )
            }
            switch directive {
            case .stop:
                return
            case .sleep(let delay):
                nextDelay = max(0.01, delay)
            case .sync:
                let outcome = await Self.runForegroundSync(
                    coordinator: getCoordinator,
                    foregroundGen: foregroundGen,
                    currentBackoff: 0,
                    minimumRetryDelay: interval
                )
                switch outcome {
                case .succeeded:
                    nextDelay = max(0.01, interval)
                case .stop:
                    return
                case .sleep(let delay):
                    nextDelay = max(0.01, delay)
                }
            }
        }
    }

    private func prepareHeartbeatStep(
        foregroundGen: UInt64,
        installGen: UInt64
    ) async -> HeartbeatDirective {
        guard !Task.isCancelled && isForeground && !locallyTombstoned
                && foregroundGen == foregroundGeneration && installGen == installGeneration else {
            return .stop
        }
        let tombstoned = (try? await checkAndReconcileTombstone()) ?? true
        if tombstoned { return .stop }

        if let sharedDelay = remainingSyncRetryDelay() {
            return .sleep(sharedDelay)
        }
        return .sync
    }

    // MARK: - 410 Gone Handling & Install Reset

    private func handleGone(generation: UInt64, installId: UUID) async {
        guard generation == installGeneration else { return }
        // Latch in-memory tombstone and invalidate all concurrent in-flight requests immediately,
        // so traffic remains blocked and late responses cannot repopulate wiped state even if
        // SQLite persistence fails.
        locallyTombstoned = true
        pendingTombstoneInstallId = installId
        lastReconciledPublishedVersion = nil
        syncRetryNotBefore = nil
        installGeneration &+= 1
        identityGeneration &+= 1
        localIdentityGeneration &+= 1
        let goneGeneration = installGeneration
        stopForeground()
        resumeStatefulIdleWaiters()
        inFlightSyncTask?.cancel()
        inFlightSyncTask = nil
        inFlightSyncTaskId = nil
        inFlightSyncOwnerForegroundGen = nil
        inFlightEdgeDrainTask?.cancel()
        inFlightEdgeDrainTask = nil
        inFlightEdgeDrainTaskId = nil
        var outboxPersisted = false
        do {
            _ = try await outbox.markTombstoned(ifInstallId: installId)
            outboxPersisted = true
        } catch {
            LogError("Failed to persist tombstoned outbox state: \(error)")
        }
        guard goneGeneration == installGeneration else { return }
        var statePersisted = false
        do {
            if (try await stateStore.wipeForGone(
                installId: installId,
                onlyIfInstallId: installId
            )) != nil {
                statePersisted = true
                guard goneGeneration == installGeneration else { return }
                _ = await publishLatestState(expectedGeneration: goneGeneration)
            } else {
                statePersisted = true
            }
        } catch {
            LogError("Failed to wipe device state store on 410 Gone: \(error)")
            guard goneGeneration == installGeneration else { return }
            _ = await publishLatestState(expectedGeneration: goneGeneration)
        }
        if goneGeneration == installGeneration && outboxPersisted && statePersisted {
            pendingTombstoneInstallId = nil
        }
    }

    /// Resets the install after `410 Gone` (or full local logout/wipe), minting a brand-new
    /// `install` UUID, resetting `n = 1`, clearing `tombstoned`, and allowing syncing to resume.
    @discardableResult
    package func resetInstall(
        newDistinctId: String,
        newInstallId: UUID = UUID.v7()
    ) async throws -> DeviceInstallState {
        activeResetCount += 1
        defer { activeResetCount = max(0, activeResetCount - 1) }

        stopForeground()
        pendingTombstoneInstallId = nil
        lastReconciledPublishedVersion = nil
        syncRetryNotBefore = nil
        installGeneration &+= 1
        identityGeneration &+= 1
        localIdentityGeneration &+= 1
        let resetGeneration = installGeneration
        resumeStatefulIdleWaiters()
        inFlightSyncTask?.cancel()
        inFlightSyncTask = nil
        inFlightSyncTaskId = nil
        inFlightSyncOwnerForegroundGen = nil
        inFlightEdgeDrainTask?.cancel()
        inFlightEdgeDrainTask = nil
        inFlightEdgeDrainTaskId = nil

        let install = try await outbox.resetInstall(
            newDistinctId: newDistinctId,
            newInstallId: newInstallId
        )
        guard resetGeneration == installGeneration else {
            throw DeviceSyncError.installResetInFlight
        }
        _ = try await stateStore.resetForNewInstall(installId: install.installId)
        guard resetGeneration == installGeneration else {
            throw DeviceSyncError.installResetInFlight
        }
        locallyTombstoned = false
        outboxVersion &+= 1
        _ = await publishLatestState(expectedGeneration: resetGeneration)
        return install
    }

    // MARK: - Helpers

    private func runTrackedStatefulRequest<T: Sendable>(
        _ operation: () async throws -> T
    ) async throws -> T {
        activeStatefulRequestCount += 1
        defer {
            activeStatefulRequestCount = max(0, activeStatefulRequestCount - 1)
            if activeStatefulRequestCount == 0 {
                resumeStatefulIdleWaiters()
            }
        }
        return try await operation()
    }

    private func waitForActiveStatefulRequestsToFinish() async {
        guard activeStatefulRequestCount > 0 else { return }
        await withCheckedContinuation { continuation in
            statefulIdleWaiters.append(continuation)
        }
    }

    private func resumeStatefulIdleWaiters() {
        let waiters = statefulIdleWaiters
        statefulIdleWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    /// Retries persisting tombstoned state to both SQLite stores when a previous `handleGone`
    /// encountered a transient storage failure (e.g. disk full), while keeping traffic blocked.
    private func retryPendingTombstonePersistenceIfNeeded(generation: UInt64) async {
        guard let targetInstallId = pendingTombstoneInstallId else { return }
        var outboxOK = false
        var stateOK = false
        if (try? await outbox.markTombstoned(ifInstallId: targetInstallId)) != nil {
            outboxOK = true
        }
        guard generation == installGeneration else { return }
        do {
            if (try await stateStore.wipeForGone(
                installId: targetInstallId,
                onlyIfInstallId: targetInstallId
            )) != nil {
                stateOK = true
                if generation == installGeneration {
                    _ = await publishLatestState(expectedGeneration: generation)
                }
            } else {
                stateOK = true
            }
        } catch {
            // Storage still unavailable; retain `pendingTombstoneInstallId` for next retry.
        }
        if outboxOK && stateOK && generation == installGeneration {
            pendingTombstoneInstallId = nil
        }
    }

    private func recordSyncRetryAfterIfPresent(from error: DeviceApiError) {
        guard let retryAfter = error.retryAfter else { return }
        let deadline = Date().addingTimeInterval(max(retryAfter, 0.01))
        if let existing = syncRetryNotBefore {
            syncRetryNotBefore = max(existing, deadline)
        } else {
            syncRetryNotBefore = deadline
        }
    }

    private func remainingSyncRetryDelay() -> TimeInterval? {
        guard let deadline = syncRetryNotBefore else { return nil }
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0.005 else {
            syncRetryNotBefore = nil
            return nil
        }
        return remaining
    }

    /// Reconciles pending unlinked `edge_events` against the currently cached `published` list
    /// whenever unclassified rows exist OR `publishedVersion` has advanced (so an expanded
    /// `counted_events` catalog promotes still-unsent events before they are drained).
    @discardableResult
    private func reconcileUnclassifiedEdgeEventsIfPublishedAvailable(
        expectedGeneration: UInt64,
        expectedInstallId: UUID
    ) async throws -> Int {
        guard !eventsEndpointUnsupported else { return 0 }
        guard activeResetCount == 0 && expectedGeneration == installGeneration else {
            throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
        }
        let snapshot = await stateStore.snapshot()
        guard activeResetCount == 0 && expectedGeneration == installGeneration else {
            throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
        }
        guard let published = snapshot.published else { return 0 }
        let catalogChanged = lastReconciledPublishedVersion != snapshot.publishedVersion
        let hasUnclassified = try await outbox.hasUnclassifiedEdgeEvents()
        guard activeResetCount == 0 && expectedGeneration == installGeneration else {
            throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
        }
        guard hasUnclassified || catalogChanged else { return 0 }
        let promoted: [DeviceSyncItem]
        do {
            promoted = try await outbox.reconcileEdgeEventsWithCountedNames(
                Set(published.countedEvents),
                ifInstallId: expectedInstallId
            )
        } catch {
            throw mapFencedOutboxError(error)
        }
        guard activeResetCount == 0 && expectedGeneration == installGeneration else {
            throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
        }
        lastReconciledPublishedVersion = snapshot.publishedVersion
        if !promoted.isEmpty {
            outboxVersion &+= 1
        }
        return promoted.count
    }

    /// Ensures `DeviceStateStore` matches the active `DeviceOutboxStore` install UUID (recovering
    /// from any crash or SQLite write failure between `outbox.resetInstall` and
    /// `stateStore.resetForNewInstall`), and checks/reconciles tombstones across both stores.
    private func checkAndReconcileTombstone() async throws -> Bool {
        let generation = installGeneration
        if locallyTombstoned {
            // If a prior `resetInstall` committed a new install in `outbox` while `stateStore`
            // persistence failed, retry aligning `stateStore` (throwing/fencing until both agree).
            if let install = try? await outbox.installState() {
                guard generation == installGeneration else { return false }
                let initialSnapshot = await stateStore.snapshot()
                guard generation == installGeneration else { return false }
                if await stateStore.needsInstallReconciliation(for: install.installId) {
                    guard generation == installGeneration else { return false }
                    let result = try await stateStore.reconcileInstallIfNeeded(
                        for: install.installId,
                        expectedCachedInstallId: initialSnapshot.installId,
                        expectedRegionGeneration: initialSnapshot.regionGeneration
                    )
                    guard generation == installGeneration else { return false }
                    if result.didReset {
                        if !install.isTombstoned {
                            locallyTombstoned = false
                            pendingTombstoneInstallId = nil
                        }
                        _ = await publishLatestState(expectedGeneration: generation)
                        return install.isTombstoned
                    }
                }
            }
            // Retry durable tombstone persistence if an earlier `handleGone` failed on transient I/O.
            await retryPendingTombstonePersistenceIfNeeded(generation: generation)
            return true
        }

        let install = try await outbox.installState()
        guard generation == installGeneration else { return false }
        let initialSnapshot = await stateStore.snapshot()
        guard generation == installGeneration else { return false }
        if await stateStore.needsInstallReconciliation(for: install.installId) {
            guard generation == installGeneration else { return false }
            let result = try await stateStore.reconcileInstallIfNeeded(
                for: install.installId,
                expectedCachedInstallId: initialSnapshot.installId,
                expectedRegionGeneration: initialSnapshot.regionGeneration
            )
            if result.didReset, generation == installGeneration {
                _ = await publishLatestState(expectedGeneration: generation)
            }
        }

        let stateTombstoned = await stateStore.snapshot().isTombstoned
        let outboxTombstoned = install.isTombstoned
        if stateTombstoned || outboxTombstoned {
            guard generation == installGeneration else { return false }
            locallyTombstoned = true
            if !outboxTombstoned {
                _ = try? await outbox.markTombstoned(ifInstallId: install.installId)
            }
            if !stateTombstoned {
                if (try? await stateStore.wipeForGone(
                    installId: install.installId,
                    onlyIfInstallId: install.installId
                )) != nil, generation == installGeneration {
                    _ = await publishLatestState(expectedGeneration: generation)
                }
            }
            return true
        }
        return false
    }

    private func requireActiveInstall(expectedGeneration: UInt64) async throws -> UUID {
        guard activeResetCount == 0 else {
            throw DeviceSyncError.installResetInFlight
        }
        guard expectedGeneration == installGeneration else {
            throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
        }
        if try await checkAndReconcileTombstone() {
            throw DeviceSyncError.tombstoned
        }
        guard activeResetCount == 0 else {
            throw DeviceSyncError.installResetInFlight
        }
        guard expectedGeneration == installGeneration else {
            throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
        }
        guard !locallyTombstoned else {
            throw DeviceSyncError.tombstoned
        }
        let install = try await outbox.installState()
        guard activeResetCount == 0 else {
            throw DeviceSyncError.installResetInFlight
        }
        guard expectedGeneration == installGeneration else {
            throw locallyTombstoned ? DeviceSyncError.tombstoned : DeviceSyncError.installResetInFlight
        }
        guard !locallyTombstoned && !install.isTombstoned else {
            throw DeviceSyncError.tombstoned
        }
        return install.installId
    }

    private func mapFencedOutboxError(_ error: Error) -> Error {
        if let outboxError = error as? DeviceOutboxError {
            switch outboxError {
            case .installMismatch:
                return DeviceSyncError.installResetInFlight
            case .tombstoned:
                return DeviceSyncError.tombstoned
            default:
                return outboxError
            }
        }
        return error
    }

    private static func sleepStaticWithCancellation(seconds: TimeInterval) async -> Bool {
        let clamped = max(0, min(seconds, TimeInterval(UInt64.max / 1_000_000_000)))
        let nanos = UInt64(clamped * 1_000_000_000)
        do {
            try await Task.sleep(nanoseconds: nanos)
            return !Task.isCancelled
        } catch {
            return false
        }
    }
}
