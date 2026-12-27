import Foundation

/// Single-source-of-truth feature access and metering engine backed by `SyncCoordinator` + `SyncStore`.
///
/// Key properties:
/// - **Frame-0 hydration**: hydrates `FeatureInfo` synchronously on `setup()` from cached `sync.db` facts.
/// - **0ms local reads**: `hasFeature` returns immediately from cached `facts` unless `refresh == true`,
///   no `facts` have been loaded yet for the active customer, or a metered feature's `staleAt` has passed.
/// - **Live time transitions with zero polling**: schedules a single cancellable timer for the soonest
///   future `ends` or `staleAt` across `facts.access` so expiries lock on time and refills refresh live.
/// - **1-RTT authoritative spends**: `spendFeature` flushes any pending StoreKit purchase first, then
///   posts `POST /v1/spend` on `SyncCoordinator`'s serialized lane and commits the returned `facts`.
actor FeatureService {
    private struct SnapshotVersion: Comparable, Sendable {
        let stateSequence: UInt64
        let storeCommitVersion: UInt64

        init(_ snapshot: SyncStateSnapshot) {
            self.stateSequence = snapshot.stateSequence
            self.storeCommitVersion = snapshot.storeCommitVersion.value
        }

        static func < (lhs: SnapshotVersion, rhs: SnapshotVersion) -> Bool {
            if lhs.stateSequence != rhs.stateSequence {
                return lhs.stateSequence < rhs.stateSequence
            }
            return lhs.storeCommitVersion < rhs.storeCommitVersion
        }
    }

    private let syncCoordinator: SyncCoordinator
    private let featureInfo: FeatureInfo
    private let dateProvider: DateProviderProtocol
    private let flushPendingPurchases: @Sendable () async -> Void

    private var latestSnapshot: SyncStateSnapshot?
    private var latestSnapshotVersion: SnapshotVersion?
    private var latestPublishedVersion: SnapshotVersion?
    private var activeDistinctId: String
    private var identityGeneration: UInt64
    private var isReconcilingPurchases: Bool = false

    private var observationTask: Task<Void, Never>?
    private var deadlineTimerTask: Task<Void, Never>?
    private var activePublishTask: Task<Void, Never>?
    private var publishVersionWaiters: [(version: SnapshotVersion, continuation: CheckedContinuation<Void, Never>)] = []

    init(
        syncCoordinator: SyncCoordinator,
        featureInfo: FeatureInfo,
        initialDistinctId: String,
        initialIdentityGeneration: UInt64 = 1,
        dateProvider: DateProviderProtocol = SystemDateProvider(),
        flushPendingPurchases: @escaping @Sendable () async -> Void = {}
    ) {
        self.syncCoordinator = syncCoordinator
        self.featureInfo = featureInfo
        self.activeDistinctId = initialDistinctId
        self.identityGeneration = initialIdentityGeneration
        self.dateProvider = dateProvider
        self.flushPendingPurchases = flushPendingPurchases
    }

    deinit {
        observationTask?.cancel()
        deadlineTimerTask?.cancel()
        publishVersionWaiters.forEach { $0.continuation.resume() }
    }

    // MARK: - Lifecycle & Observation

    /// Hydrates cached `facts` immediately and begins observing live `SyncCoordinator` state updates.
    func start(initialSnapshot: SyncStateSnapshot? = nil) async {
        // Subscribe with atomic replay FIRST so no concurrent sync or purchase commit
        // can land in the window between initial publish and stream registration.
        observationTask?.cancel()
        let stream = await syncCoordinator.stateUpdates(replayCurrent: true)

        let current = await syncCoordinator.currentState()
        let startupSnapshot: SyncStateSnapshot
        if let initialSnapshot, SnapshotVersion(initialSnapshot) >= SnapshotVersion(current) {
            startupSnapshot = initialSnapshot
        } else {
            startupSnapshot = current
        }
        let applied = await applySnapshot(
            startupSnapshot,
            notifyDelegate: startupSnapshot.stateSequence > 0
        )
        if !applied, deadlineTimerTask == nil, let latestSnapshot {
            rescheduleDeadlineTimer(for: latestSnapshot)
        }

        observationTask = Task { [weak self] in
            for await snapshot in stream {
                guard !Task.isCancelled else { break }
                await self?.applySnapshot(snapshot, notifyDelegate: true)
            }
        }
    }

    func stop() {
        observationTask?.cancel()
        observationTask = nil
        deadlineTimerTask?.cancel()
        deadlineTimerTask = nil
        let pending = publishVersionWaiters
        publishVersionWaiters.removeAll()
        pending.forEach { $0.continuation.resume() }
    }

    /// Marks whether the current customer has unsynced local StoreKit purchases waiting on `POST /v1/purchase`.
    func setReconcilingPurchases(_ reconciling: Bool) async {
        guard isReconcilingPurchases != reconciling else { return }
        isReconcilingPurchases = reconciling
        await publishCurrentProjection(notifyDelegate: true)
    }

    /// Updates the active customer scope immediately on `identify` / `reset`, clearing stale prior-customer facts.
    func handleIdentityChanged(distinctId: String, identityGeneration: UInt64) async {
        self.activeDistinctId = distinctId
        self.identityGeneration = identityGeneration
        self.deadlineTimerTask?.cancel()
        self.deadlineTimerTask = nil
        let snapshotMatchesNewPerson = IdentityService.utf8Equal(latestSnapshot?.distinctId, distinctId)
            && latestSnapshot?.facts != nil
        if !snapshotMatchesNewPerson {
            let info = featureInfo
            let previous = activePublishTask
            let task = Task<Void, Never> {
                if let previous {
                    await previous.value
                }
                await MainActor.run {
                    info.reset(identityGeneration: identityGeneration, notifyDelegate: true)
                }
            }
            activePublishTask = task
            await task.value
            if activePublishTask == task {
                activePublishTask = nil
            }
        } else {
            await publishCurrentProjection(notifyDelegate: true)
        }
    }

    // MARK: - Public Feature APIs

    /// Evaluates access for `featureId` against `requiredBalance`.
    ///
    /// Serves in 0ms from cached `facts` when `!refresh`, `facts` exist for the active customer,
    /// and any metered `staleAt` deadline has not yet passed; otherwise refreshes via `SyncCoordinator.sync()`.
    func hasFeature(
        _ featureId: String,
        requiredBalance: Int = 1,
        refresh: Bool = false
    ) async throws -> FeatureAccess {
        guard requiredBalance >= 1 else {
            throw StoreKitError.apiMisuse(reason: "requiredBalance must be at least 1")
        }

        let startGeneration = identityGeneration
        let startDistinctId = activeDistinctId

        let current = await loadLatestSnapshot()
        let now = adjustedNow(for: current)
        let hasValidFacts = current.facts != nil
            && (current.distinctId == nil || IdentityService.utf8Equal(current.distinctId, startDistinctId))
        let cachedEntry = hasValidFacts ? current.facts?.access[featureId] : nil
        let entryIsStale = cachedEntry?.stale.map { $0 <= now } ?? false

        if !refresh && hasValidFacts && !entryIsStale {
            return FeatureAccess.evaluate(
                featureId: featureId,
                entry: cachedEntry,
                requiredBalance: requiredBalance,
                at: now
            )
        }

        let refreshed = try await syncCoordinator.sync()
        guard identityGeneration == startGeneration,
              refreshed.distinctId == nil || IdentityService.utf8Equal(refreshed.distinctId, startDistinctId)
        else {
            throw CancellationError()
        }
        await applySnapshot(refreshed, notifyDelegate: true)
        let snapshotToEvaluate = latestSnapshotForCustomer(
            distinctId: startDistinctId,
            minimumVersion: SnapshotVersion(refreshed),
            fallback: refreshed
        )
        let refreshedNow = adjustedNow(for: snapshotToEvaluate)
        let entry = snapshotToEvaluate.facts?.access[featureId]
        return FeatureAccess.evaluate(
            featureId: featureId,
            entry: entry,
            requiredBalance: requiredBalance,
            at: refreshedNow
        )
    }

    /// Spends `amount` units of metered `featureId` atomically via `POST /v1/spend`.
    ///
    /// Flushes any pending local StoreKit purchases first so immediate purchase-then-spend works seamlessly.
    func spendFeature(
        _ featureId: String,
        amount: Int = 1,
        operation: String = UUID().uuidString.lowercased()
    ) async throws -> SpendResult {
        guard !featureId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw StoreKitError.apiMisuse(reason: "featureId must not be empty")
        }
        guard amount >= 1 else {
            throw StoreKitError.apiMisuse(reason: "Spend amount must be at least 1")
        }
        guard !operation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw StoreKitError.apiMisuse(reason: "operation must not be empty")
        }

        let startDistinctId = activeDistinctId
        let startGeneration = identityGeneration
        let startInstallId = await syncCoordinator.installState().installId

        if isReconcilingPurchases {
            await flushPendingPurchases()
        }

        guard IdentityService.utf8Equal(activeDistinctId, startDistinctId), identityGeneration == startGeneration else {
            throw CancellationError()
        }

        let response = try await syncCoordinator.spend(
            feature: featureId,
            amount: Int64(amount),
            operation: operation,
            expectedInstallId: startInstallId,
            expectedDistinctId: startDistinctId
        )
        let current = await syncCoordinator.currentState()
        await applySnapshot(current, notifyDelegate: true)
        return SpendResult(response: response)
    }

    /// Forces a fresh sync and returns the evaluated feature dictionary.
    func refreshFeatures(forceFullSync: Bool = false) async throws -> [String: FeatureAccess] {
        let startGeneration = identityGeneration
        let startDistinctId = activeDistinctId
        let refreshed = try await syncCoordinator.sync(forceFullSync: forceFullSync)
        guard identityGeneration == startGeneration,
              refreshed.distinctId == nil || IdentityService.utf8Equal(refreshed.distinctId, startDistinctId)
        else {
            throw CancellationError()
        }
        await applySnapshot(refreshed, notifyDelegate: true)
        let snapshotToEvaluate = latestSnapshotForCustomer(
            distinctId: startDistinctId,
            minimumVersion: SnapshotVersion(refreshed),
            fallback: refreshed
        )
        return evaluateAll(from: snapshotToEvaluate, at: adjustedNow(for: snapshotToEvaluate))
    }

    // MARK: - Projection & Live Deadline Timer

    private func loadLatestSnapshot() async -> SyncStateSnapshot {
        if let latestSnapshot {
            return latestSnapshot
        }
        let current = await syncCoordinator.currentState()
        if let latestSnapshot {
            return latestSnapshot
        }
        latestSnapshot = current
        return current
    }

    private func latestSnapshotForCustomer(
        distinctId: String,
        minimumVersion: SnapshotVersion,
        fallback: SyncStateSnapshot
    ) -> SyncStateSnapshot {
        guard let latestSnapshot,
              latestSnapshot.distinctId == nil || IdentityService.utf8Equal(latestSnapshot.distinctId, distinctId),
              SnapshotVersion(latestSnapshot) >= minimumVersion
        else {
            return fallback
        }
        return latestSnapshot
    }

    @discardableResult
    private func applySnapshot(_ snapshot: SyncStateSnapshot, notifyDelegate: Bool) async -> Bool {
        let version = SnapshotVersion(snapshot)
        if let currentVersion = latestSnapshotVersion, version <= currentVersion {
            await waitForPublished(atLeast: version)
            return false
        }
        let startGeneration = identityGeneration
        latestSnapshot = snapshot
        latestSnapshotVersion = version
        await publishCurrentProjection(requiredVersion: version, notifyDelegate: notifyDelegate)
        if latestSnapshotVersion == version, identityGeneration == startGeneration {
            rescheduleDeadlineTimer(for: snapshot)
        }
        return true
    }

    private func waitForPublished(atLeast version: SnapshotVersion) async {
        if let latestPublishedVersion, latestPublishedVersion >= version {
            return
        }
        await withCheckedContinuation { continuation in
            if let latestPublishedVersion, latestPublishedVersion >= version {
                continuation.resume()
                return
            }
            publishVersionWaiters.append((version: version, continuation: continuation))
        }
    }

    private func markPublishedVersion(_ version: SnapshotVersion) {
        if latestPublishedVersion.map({ version > $0 }) ?? true {
            latestPublishedVersion = version
        }
        let currentPublished = latestPublishedVersion!
        var remaining: [(version: SnapshotVersion, continuation: CheckedContinuation<Void, Never>)] = []
        var ready: [CheckedContinuation<Void, Never>] = []
        for waiter in publishVersionWaiters {
            if currentPublished >= waiter.version {
                ready.append(waiter.continuation)
            } else {
                remaining.append(waiter)
            }
        }
        publishVersionWaiters = remaining
        ready.forEach { $0.resume() }
    }

    private func publishCurrentProjection(
        requiredVersion: SnapshotVersion? = nil,
        notifyDelegate: Bool
    ) async {
        if let requiredVersion,
           let latestPublishedVersion,
           latestPublishedVersion >= requiredVersion {
            return
        }

        let info = featureInfo
        let gen = identityGeneration
        let snapshot = latestSnapshot
        let snapshotVersion = latestSnapshotVersion
        let previous = activePublishTask

        let task: Task<Void, Never>
        if let snapshot,
           !snapshot.isTombstoned,
           let facts = snapshot.facts,
           snapshot.distinctId == nil || IdentityService.utf8Equal(snapshot.distinctId, activeDistinctId) {
            let now = adjustedNow(for: snapshot)
            let evaluated = evaluateAll(from: facts, at: now)
            let state: FeatureInfo.State = isReconcilingPurchases ? .reconciling : .ready
            task = Task<Void, Never> {
                if let previous {
                    await previous.value
                }
                await MainActor.run {
                    info.publish(features: evaluated, state: state, identityGeneration: gen, notifyDelegate: notifyDelegate)
                }
            }
        } else {
            let state: FeatureInfo.State = isReconcilingPurchases ? .reconciling : .unknown
            task = Task<Void, Never> {
                if let previous {
                    await previous.value
                }
                await MainActor.run {
                    info.publish(features: [:], state: state, identityGeneration: gen, notifyDelegate: notifyDelegate)
                }
            }
        }

        activePublishTask = task
        await task.value
        if activePublishTask == task {
            activePublishTask = nil
        }
        if let snapshotVersion {
            markPublishedVersion(snapshotVersion)
        }
    }

    private func adjustedNow(for snapshot: SyncStateSnapshot) -> Date {
        snapshot.adjustedNow(localNow: dateProvider.now())
    }

    private func evaluateAll(from snapshot: SyncStateSnapshot, at now: Date) -> [String: FeatureAccess] {
        guard let facts = snapshot.facts else { return [:] }
        return evaluateAll(from: facts, at: now)
    }

    private func evaluateAll(from facts: SyncFacts, at now: Date) -> [String: FeatureAccess] {
        var result: [String: FeatureAccess] = [:]
        result.reserveCapacity(facts.access.count)
        for (key, entry) in facts.access {
            result[key] = FeatureAccess.evaluate(featureId: key, entry: entry, requiredBalance: 1, at: now)
        }
        return result
    }

    /// Schedules one single cancellable timer for the soonest future `ends` or `staleAt` across `facts.access`.
    /// When it fires, immediately re-evaluates local access (so expired entitlements lock on time) and
    /// triggers a background sync (so renewals or monthly credit refills appear automatically).
    private func rescheduleDeadlineTimer(for snapshot: SyncStateSnapshot) {
        deadlineTimerTask?.cancel()
        deadlineTimerTask = nil

        guard !snapshot.isTombstoned,
              let facts = snapshot.facts,
              snapshot.distinctId == nil || IdentityService.utf8Equal(snapshot.distinctId, activeDistinctId)
        else {
            return
        }

        let now = adjustedNow(for: snapshot)
        var soonest: Date?
        for entry in facts.access.values {
            if let ends = entry.ends, ends > now {
                soonest = soonest.map { min($0, ends) } ?? ends
            }
            if let stale = entry.stale, stale > now {
                soonest = soonest.map { min($0, stale) } ?? stale
            }
        }

        guard let deadline = soonest else { return }
        let remaining = max(0.05, deadline.timeIntervalSince(now))
        // Sleep in bounded 1-hour chunks so multi-day deadlines stay armed offline without UInt64 overflow.
        let chunkSeconds = min(remaining, 3_600.0)

        deadlineTimerTask = Task { [weak self] in
            let nanos = UInt64(chunkSeconds * 1_000_000_000)
            do {
                try await Task.sleep(nanoseconds: nanos)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.handleDeadlineWake(targetDeadline: deadline)
        }
    }

    private func handleDeadlineWake(targetDeadline: Date) async {
        guard let current = latestSnapshot else { return }
        // Compare actual adjusted time against targetDeadline so waking late after app suspension
        // always republishes expired access immediately rather than dropping a past deadline.
        if adjustedNow(for: current) < targetDeadline {
            rescheduleDeadlineTimer(for: current)
            return
        }
        // 1. Immediately re-evaluate local state so expired subscriptions reflect locally at once.
        await publishCurrentProjection(notifyDelegate: true)
        // 2. Refresh in background to pick up Apple auto-renewals or server-side monthly credit refills.
        if let refreshed = try? await syncCoordinator.sync() {
            let applied = await applySnapshot(refreshed, notifyDelegate: true)
            if !applied, deadlineTimerTask == nil, let latest = latestSnapshot {
                rescheduleDeadlineTimer(for: latest)
            }
        } else if let latest = latestSnapshot {
            rescheduleDeadlineTimer(for: latest)
        }
    }
}
