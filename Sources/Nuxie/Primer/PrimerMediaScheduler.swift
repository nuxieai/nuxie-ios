import Foundation

/// Three-tier acquisition priority for experience binaries and media assets.
///
/// - `critical` (`P0`, max 4): un-inlined `plan.bin`, fonts, scripts, shaders,
///   visible `.glb` models, startup audio, and unknown-dimension blocking misses.
/// - `visible` (`P1`, max 4, preempts `P2`): Screen-1 pictures with positive
///   intrinsic dimensions (upgrading sized placeholders live) and active video.
/// - `prefetch` (`P2`, max 2, strictly paused AND actively preempted while any
///   `P0` or `P1` work is queued or running): background catalog experiences' media.
package enum PrimerMediaPriority: Int, Comparable, Sendable {
    case critical = 0
    case visible = 1
    case prefetch = 2

    package static func < (lhs: PrimerMediaPriority, rhs: PrimerMediaPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Thread-safe handle bound to a single `PrimerMediaScheduler.run(...)`
/// invocation, allowing callers (such as `PrimerByteSource`) to promote a job's
/// priority synchronously across actor boundaries without sticky key-level
/// state or races between job launch and `promote(key:to:)`.
package final class PrimerMediaJobHandle: @unchecked Sendable {
    package let id = UUID()
    private let lock = NSLock()
    private var currentPriority: PrimerMediaPriority
    private var finished = false

    package init(initialPriority: PrimerMediaPriority) {
        self.currentPriority = initialPriority
    }

    /// Monotonically boosts this job's priority if `priority` is strictly higher
    /// (`priority < currentPriority`) and the job has not finished.
    @discardableResult
    package func promote(to priority: PrimerMediaPriority) -> Bool {
        lock.withLock {
            guard !finished, priority < currentPriority else { return false }
            currentPriority = priority
            return true
        }
    }

    package var priority: PrimerMediaPriority {
        lock.withLock { currentPriority }
    }

    package func markFinished() {
        lock.withLock { finished = true }
    }
}

/// Three-tier priority media scheduler eliminating head-of-line blocking
/// between background catalog prefetches and active experience rendering.
package actor PrimerMediaScheduler {
    package static let defaultMaxCritical = 4
    package static let defaultMaxVisible = 4
    package static let defaultMaxPrefetch = 2

    /// Targeted per-job promotion item for [`promoteJobs(_:)`].
    package struct JobPromotion: Sendable {
        package let handleId: UUID
        package let key: String
        package let priority: PrimerMediaPriority

        package init(handleId: UUID, key: String, priority: PrimerMediaPriority) {
            self.handleId = handleId
            self.key = key
            self.priority = priority
        }
    }

    private struct Acquisition: Sendable {
        let tier: PrimerMediaPriority
        let handoffId: UUID?
    }

    private struct Waiter {
        let id: UUID
        let key: String
        let handleId: UUID?
        var priority: PrimerMediaPriority
        let continuation: CheckedContinuation<Acquisition, Error>
    }

    private struct StartingHandoff {
        let key: String
        let handleId: UUID?
        /// Permit tier granted by `pump()` until `run()` resumes and enforces
        /// destination tier concurrency limits.
        let accountedTier: PrimerMediaPriority
        var desiredTier: PrimerMediaPriority
    }

    private struct ActiveForegroundJob {
        let key: String
        let handleId: UUID?
        /// Permit tier currently accounted in `activeCritical`/`activeVisible`.
        var tier: PrimerMediaPriority
        /// Highest requested priority (may be `.critical` while `tier == .visible`
        /// if `maxCritical` was saturated on promotion; reconciled in `pump()` as
        /// soon as critical capacity becomes available).
        var effectivePriority: PrimerMediaPriority
    }

    private struct ActivePrefetch {
        let key: String
        let handleId: UUID?
        /// Permit tier currently accounted in `activeCritical`/`activeVisible`/`activePrefetch`.
        var tier: PrimerMediaPriority
        /// Highest promoted priority (may exceed `tier` when the destination tier
        /// is at capacity so the active transfer stays immune from preemption
        /// without exceeding configured concurrency caps).
        var effectivePriority: PrimerMediaPriority
        let cancel: @Sendable () -> Void
    }

    private struct PreemptedPrefetch {
        let key: String
        let handleId: UUID?
        var retryPriority: PrimerMediaPriority
    }

    private struct PrefetchCompletion {
        let wasPreempted: Bool
        let releaseTier: PrimerMediaPriority
        let retryPriority: PrimerMediaPriority
        let wasPromotedToForeground: Bool
    }

    private final class SyncDemandRegistry: @unchecked Sendable {
        private let lock = NSLock()
        private var demands: [UUID: String] = [:]

        func register(key: String) -> UUID {
            let token = UUID()
            lock.withLock { demands[token] = key }
            return token
        }

        @discardableResult
        func release(token: UUID) -> Bool {
            lock.withLock { demands.removeValue(forKey: token) != nil }
        }

        func contains(key: String) -> Bool {
            lock.withLock { demands.values.contains(key) }
        }

        func removeAll() {
            lock.withLock { demands.removeAll() }
        }
    }

    private let maxCritical: Int
    private let maxVisible: Int
    private let maxPrefetch: Int

    private var activeCritical = 0
    private var activeVisible = 0
    private var activePrefetch = 0

    private var pendingCritical: [Waiter] = []
    private var pendingVisible: [Waiter] = []
    private var pendingPrefetch: [Waiter] = []

    /// Visible and prefetch waiters popped by `pump()` whose `run()`
    /// continuation has not yet resumed on this actor, preserving in-transit
    /// `promote(key:to:)`, `promoteJobs(_:)`, and `cancelAll()` tier transitions
    /// even for callers that do not separately mutate a `jobHandle`.
    private var startingHandoffs: [UUID: StartingHandoff] = [:]
    /// Active foreground (`P0`/`P1`) jobs tracked so promoting a running `P1`
    /// job to `P0` frees its `P1` permit immediately and releases its final
    /// accounted tier cleanly on completion or `cancelAll()`.
    private var activeForegroundJobs: [UUID: ActiveForegroundJob] = [:]
    /// Active `P2` prefetch child tasks (including entries promoted in place to
    /// `P0`/`P1`); unrelated `.prefetch` jobs are cancelled immediately when
    /// foreground `P0` or `P1` media arrives so they yield HTTP connections,
    /// while promoted entries or active prefetches matching a foreground-requested
    /// key stay alive so the transfer finishes seamlessly without restarting.
    private var activePrefetchEntries: [UUID: ActivePrefetch] = [:]
    /// Preempted `P2` child tasks currently unwinding, tracking any promotion
    /// that arrives before re-queue so the retry uses the promoted priority.
    private var preemptedPrefetches: [UUID: PreemptedPrefetch] = [:]
    /// Tier snapshot preserved across `cancelAll()` so draining child tasks
    /// always decrement the exact active tier counter they were accounted under.
    private var cancelledActiveTiers: [UUID: PrimerMediaPriority] = [:]
    /// Active foreground (`P0`/`P1`) demand keys keyed by caller token so active
    /// `P2` transfers for the same asset key are never cancelled and restarted.
    private var foregroundDemands: [UUID: String] = [:]
    /// Synchronous foreground demand tokens closing the actor-hop window
    /// between cooperative promotion and sibling foreground `run(...)` calls.
    private let syncDemands = SyncDemandRegistry()

    private var cancelled = false

    package init(
        maxCritical: Int = PrimerMediaScheduler.defaultMaxCritical,
        maxVisible: Int = PrimerMediaScheduler.defaultMaxVisible,
        maxPrefetch: Int = PrimerMediaScheduler.defaultMaxPrefetch
    ) {
        self.maxCritical = max(1, maxCritical)
        self.maxVisible = max(1, maxVisible)
        self.maxPrefetch = max(1, maxPrefetch)
    }

    /// Synchronously marks `key` as foreground-demanded before an async
    /// `promote(key:to:)` hop executes on this actor, ensuring a concurrent
    /// sibling `P0`/`P1` acquisition cannot preempt an active `P2` transfer for
    /// `key`. Every returned token MUST be released via
    /// [`releaseForegroundDemandSync(token:)`].
    package nonisolated func registerForegroundDemandSync(key: String) -> UUID {
        syncDemands.register(key: key)
    }

    /// Releases a synchronous foreground demand token returned by
    /// [`registerForegroundDemandSync(key:)`].
    package nonisolated func releaseForegroundDemandSync(token: UUID) {
        if syncDemands.release(token: token) {
            Task { await self.reconcilePreemptionAfterDemandRelease() }
        }
    }

    /// Runs `operation` once a permit for `priority` (or a higher tier if
    /// promoted via [`promote(key:to:)`] or `jobHandle`) becomes available.
    ///
    /// Active `.prefetch` (`P2`) jobs are cooperatively preempted (cancelled
    /// and re-queued) when unrelated foreground `.critical` (`P0`) or
    /// `.visible` (`P1`) work arrives, resuming automatically once all `P0`
    /// and `P1` work finishes. If promoted in place via [`promote(key:to:)`],
    /// an active `P2` transfer continues uninterrupted as a foreground job.
    package func run<T: Sendable>(
        key: String,
        priority: PrimerMediaPriority,
        jobHandle: PrimerMediaJobHandle? = nil,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let effectiveInitial = min(priority, jobHandle?.priority ?? priority)
        var demandId: UUID? = effectiveInitial < .prefetch ? UUID() : nil
        if let demandId {
            foregroundDemands[demandId] = key
        }
        defer {
            jobHandle?.markFinished()
            if let demandId {
                foregroundDemands.removeValue(forKey: demandId)
                // If other foreground work is still active or pending and this
                // was the last foreground demand exempting an active P2 transfer,
                // preempt that now-unrelated background transfer immediately.
                if activeCritical > 0 || activeVisible > 0 || !pendingCritical.isEmpty || !pendingVisible.isEmpty {
                    preemptActivePrefetches()
                }
            }
        }
        var currentPriority = effectiveInitial
        var pendingReleaseTier: PrimerMediaPriority? = nil
        while true {
            let acquired = try await acquire(
                key: key,
                priority: currentPriority,
                jobHandle: jobHandle,
                releasingTier: pendingReleaseTier
            )
            pendingReleaseTier = nil
            let accountedTier = acquired.tier
            var inTransitDesiredTier = accountedTier
            if let handoffId = acquired.handoffId {
                if let handoff = startingHandoffs.removeValue(forKey: handoffId) {
                    inTransitDesiredTier = min(inTransitDesiredTier, handoff.desiredTier)
                } else {
                    _ = cancelledActiveTiers.removeValue(forKey: handoffId)
                }
            }

            if Task.isCancelled || cancelled {
                release(accountedTier)
                throw CancellationError()
            }

            let desiredTier = min(inTransitDesiredTier, jobHandle?.priority ?? inTransitDesiredTier)
            var executionTier = accountedTier
            if desiredTier < accountedTier {
                // Operation has not started yet; strictly enforce destination
                // concurrency limits before reclassifying. If saturated, defer
                // releasing `accountedTier` until `acquire` atomically enqueues
                // at `desiredTier` so lower-priority work cannot pump ahead.
                if canStartImmediately(desiredTier) {
                    decrementActive(accountedTier)
                    incrementActive(desiredTier)
                    executionTier = desiredTier
                    if executionTier < .prefetch {
                        preemptActivePrefetches(excludingKeys: [key])
                    }
                    pump()
                } else {
                    pendingReleaseTier = accountedTier
                    currentPriority = desiredTier
                    if currentPriority < .prefetch, demandId == nil {
                        let promotedId = UUID()
                        demandId = promotedId
                        foregroundDemands[promotedId] = key
                    }
                    continue
                }
            }

            if executionTier != .prefetch {
                if demandId == nil {
                    let promotedId = UUID()
                    demandId = promotedId
                    foregroundDemands[promotedId] = key
                }
                let fgJobId = UUID()
                activeForegroundJobs[fgJobId] = ActiveForegroundJob(
                    key: key,
                    handleId: jobHandle?.id,
                    tier: executionTier,
                    effectivePriority: executionTier
                )
                defer {
                    let finalTier = activeForegroundJobs.removeValue(forKey: fgJobId)?.tier
                        ?? cancelledActiveTiers.removeValue(forKey: fgJobId)
                        ?? executionTier
                    release(finalTier)
                }
                return try await operation()
            }

            // If unrelated foreground work arrived while this P2 waiter was in
            // transit, re-queue immediately without spawning a detached child.
            if (activeCritical > 0 || activeVisible > 0 || !pendingCritical.isEmpty || !pendingVisible.isEmpty),
               !isDemandedByForeground(key) {
                release(.prefetch)
                currentPriority = min(.prefetch, jobHandle?.priority ?? .prefetch)
                if currentPriority < .prefetch, demandId == nil {
                    let promotedId = UUID()
                    demandId = promotedId
                    foregroundDemands[promotedId] = key
                }
                continue
            }

            let jobId = UUID()
            let child = Task.detached(priority: .utility) {
                try await operation()
            }
            activePrefetchEntries[jobId] = ActivePrefetch(
                key: key,
                handleId: jobHandle?.id,
                tier: .prefetch,
                effectivePriority: .prefetch,
                cancel: { child.cancel() }
            )

            let result: Result<T, Error>
            do {
                let value = try await withTaskCancellationHandler {
                    try await child.value
                } onCancel: {
                    child.cancel()
                }
                result = .success(value)
            } catch {
                result = .failure(error)
            }

            let completion = finishActivePrefetch(id: jobId, jobHandle: jobHandle)

            switch result {
            case .success(let value):
                release(completion.releaseTier)
                if completion.wasPromotedToForeground {
                    reconcilePreemptionAfterDemandRelease()
                }
                return value
            case .failure(let error):
                if completion.wasPreempted, !Task.isCancelled, !cancelled {
                    // Foreground P0/P1 work preempted this P2 prefetch; re-queue
                    // at `.prefetch` (or its promoted tier if promoted while
                    // unwinding). When promoted, defer releasing `.prefetch`
                    // until `acquire` atomically enqueues the foreground retry
                    // so `pump()` cannot admit unrelated P2 work ahead of it.
                    currentPriority = completion.retryPriority
                    if currentPriority < .prefetch {
                        if demandId == nil {
                            let promotedId = UUID()
                            demandId = promotedId
                            foregroundDemands[promotedId] = key
                        }
                        pendingReleaseTier = completion.releaseTier
                    } else {
                        release(completion.releaseTier)
                    }
                    continue
                }
                release(completion.releaseTier)
                if completion.wasPromotedToForeground {
                    reconcilePreemptionAfterDemandRelease()
                }
                throw error
            }
        }
    }

    /// Promotes specific job handles atomically in a single O(queue + batch)
    /// pass: protects all promoted keys in the batch before preempting
    /// unrelated active `P2` jobs and never elevates independent background
    /// catalog jobs that happen to share the same SHA-256 key.
    package func promoteJobs(_ promotions: [JobPromotion]) {
        guard !cancelled, !promotions.isEmpty else { return }
        var batchForegroundKeys = Set<String>()
        var targetByHandleId: [UUID: PrimerMediaPriority] = [:]
        targetByHandleId.reserveCapacity(promotions.count)
        for item in promotions {
            if item.priority < .prefetch {
                batchForegroundKeys.insert(item.key)
            }
            if let existing = targetByHandleId[item.handleId] {
                if item.priority < existing {
                    targetByHandleId[item.handleId] = item.priority
                }
            } else {
                targetByHandleId[item.handleId] = item.priority
            }
        }
        let outcome = applyPromotions(
            targetForWaiter: { waiter in waiter.handleId.flatMap { targetByHandleId[$0] } },
            targetForStarting: { entry in entry.handleId.flatMap { targetByHandleId[$0] } },
            targetForActiveForeground: { entry in entry.handleId.flatMap { targetByHandleId[$0] } },
            targetForActivePrefetch: { entry in entry.handleId.flatMap { targetByHandleId[$0] } },
            targetForPreempted: { entry in entry.handleId.flatMap { targetByHandleId[$0] } }
        )
        if outcome.anyPromoted {
            if outcome.anyForeground {
                preemptActivePrefetches(excludingKeys: batchForegroundKeys)
            }
            pump()
        }
    }

    /// Promotes any queued, starting, active, or unwinding work for `key` sitting
    /// in a lower priority tier up to `priority`, reclassifying active jobs in
    /// place without cancelling them, preempting unrelated active `P2` jobs if
    /// needed, and pumping higher-priority queues.
    package func promote(key: String, to priority: PrimerMediaPriority) {
        guard !cancelled else { return }
        let outcome = applyPromotions(
            targetForWaiter: { $0.key == key ? priority : nil },
            targetForStarting: { $0.key == key ? priority : nil },
            targetForActiveForeground: { $0.key == key ? priority : nil },
            targetForActivePrefetch: { $0.key == key ? priority : nil },
            targetForPreempted: { $0.key == key ? priority : nil }
        )
        if outcome.anyPromoted {
            if outcome.anyForeground {
                preemptActivePrefetches(excludingKeys: [key])
            }
            pump()
        }
    }

    private func applyPromotions(
        targetForWaiter: (Waiter) -> PrimerMediaPriority?,
        targetForStarting: (StartingHandoff) -> PrimerMediaPriority?,
        targetForActiveForeground: (ActiveForegroundJob) -> PrimerMediaPriority?,
        targetForActivePrefetch: (ActivePrefetch) -> PrimerMediaPriority?,
        targetForPreempted: (PreemptedPrefetch) -> PrimerMediaPriority?
    ) -> (anyPromoted: Bool, anyForeground: Bool) {
        var anyPromoted = false
        var anyForeground = false

        if !pendingPrefetch.isEmpty {
            var remainingPrefetch: [Waiter] = []
            remainingPrefetch.reserveCapacity(pendingPrefetch.count)
            for var waiter in pendingPrefetch {
                if let target = targetForWaiter(waiter), target < .prefetch {
                    waiter.priority = target
                    appendPending(waiter)
                    anyPromoted = true
                    anyForeground = true
                } else {
                    remainingPrefetch.append(waiter)
                }
            }
            pendingPrefetch = remainingPrefetch
        }

        if !pendingVisible.isEmpty {
            var remainingVisible: [Waiter] = []
            remainingVisible.reserveCapacity(pendingVisible.count)
            for var waiter in pendingVisible {
                if let target = targetForWaiter(waiter), target < .visible {
                    waiter.priority = target
                    appendPending(waiter)
                    anyPromoted = true
                    anyForeground = true
                } else {
                    remainingVisible.append(waiter)
                }
            }
            pendingVisible = remainingVisible
        }

        for id in Array(startingHandoffs.keys) {
            guard var entry = startingHandoffs[id],
                  let target = targetForStarting(entry),
                  target < entry.desiredTier else {
                continue
            }
            entry.desiredTier = target
            startingHandoffs[id] = entry
            anyPromoted = true
            if target < .prefetch { anyForeground = true }
        }

        for id in Array(activeForegroundJobs.keys) {
            guard var entry = activeForegroundJobs[id],
                  let target = targetForActiveForeground(entry),
                  target < entry.effectivePriority else {
                continue
            }
            // Retain the requested priority even when the destination tier is
            // currently saturated so `pump()` transfers the permit as soon as
            // critical capacity frees up without ever exceeding configured caps.
            entry.effectivePriority = target
            if target < entry.tier, hasCapacity(for: target) {
                decrementActive(entry.tier)
                incrementActive(target)
                entry.tier = target
            }
            activeForegroundJobs[id] = entry
            anyPromoted = true
            if target < .prefetch { anyForeground = true }
        }

        for id in Array(activePrefetchEntries.keys) {
            guard var entry = activePrefetchEntries[id],
                  let target = targetForActivePrefetch(entry),
                  target < entry.effectivePriority else {
                continue
            }
            entry.effectivePriority = target
            if target < entry.tier, hasCapacity(for: target) {
                decrementActive(entry.tier)
                incrementActive(target)
                entry.tier = target
            }
            activePrefetchEntries[id] = entry
            anyPromoted = true
            if target < .prefetch { anyForeground = true }
        }

        for id in Array(preemptedPrefetches.keys) {
            guard var entry = preemptedPrefetches[id],
                  let target = targetForPreempted(entry),
                  target < entry.retryPriority else {
                continue
            }
            entry.retryPriority = target
            preemptedPrefetches[id] = entry
            anyPromoted = true
            if target < .prefetch { anyForeground = true }
        }

        return (anyPromoted, anyForeground)
    }

    /// Cancels all queued waiters and active prefetches and rejects future
    /// acquisitions cleanly.
    package func cancelAll() {
        cancelled = true
        let all = pendingCritical + pendingVisible + pendingPrefetch
        pendingCritical.removeAll()
        pendingVisible.removeAll()
        pendingPrefetch.removeAll()
        for (id, entry) in startingHandoffs {
            cancelledActiveTiers[id] = entry.accountedTier
        }
        startingHandoffs.removeAll()
        for (id, entry) in activeForegroundJobs {
            cancelledActiveTiers[id] = entry.tier
        }
        activeForegroundJobs.removeAll()
        let cancellers = activePrefetchEntries.values.map(\.cancel)
        for (id, entry) in activePrefetchEntries {
            cancelledActiveTiers[id] = entry.tier
        }
        activePrefetchEntries.removeAll()
        for id in preemptedPrefetches.keys {
            cancelledActiveTiers[id] = .prefetch
        }
        preemptedPrefetches.removeAll()
        foregroundDemands.removeAll()
        syncDemands.removeAll()
        for cancel in cancellers {
            cancel()
        }
        for waiter in all {
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    /// Current snapshot of active/queued counts for diagnostics and tests.
    package func stats() -> (activeP0: Int, activeP1: Int, activeP2: Int, pendingP0: Int, pendingP1: Int, pendingP2: Int) {
        (
            activeCritical,
            activeVisible,
            activePrefetch,
            pendingCritical.count,
            pendingVisible.count,
            pendingPrefetch.count
        )
    }

    // MARK: - Private Permit Queue & Preemption

    private func reconcilePreemptionAfterDemandRelease() {
        guard !cancelled else { return }
        if activeCritical > 0 || activeVisible > 0 || hasPromotedPendingWork || !pendingCritical.isEmpty || !pendingVisible.isEmpty {
            preemptActivePrefetches()
        }
    }

    private var hasPromotedPendingWork: Bool {
        activePrefetchEntries.values.contains { $0.effectivePriority < .prefetch }
            || startingHandoffs.values.contains { $0.desiredTier < .prefetch }
            || preemptedPrefetches.values.contains { $0.retryPriority < .prefetch }
    }

    private func hasCapacity(for tier: PrimerMediaPriority) -> Bool {
        switch tier {
        case .critical: return activeCritical < maxCritical
        case .visible: return activeVisible < maxVisible
        case .prefetch: return activePrefetch < maxPrefetch
        }
    }

    private func isDemandedByForeground(_ key: String) -> Bool {
        foregroundDemands.values.contains(key)
            || syncDemands.contains(key: key)
            || startingHandoffs.values.contains(where: { $0.key == key && $0.desiredTier < .prefetch })
            || activeForegroundJobs.values.contains(where: { $0.key == key })
            || activePrefetchEntries.values.contains(where: { $0.key == key && $0.effectivePriority < .prefetch })
            || preemptedPrefetches.values.contains(where: { $0.key == key && $0.retryPriority < .prefetch })
            || pendingCritical.contains(where: { $0.key == key })
            || pendingVisible.contains(where: { $0.key == key })
    }

    private func finishActivePrefetch(id: UUID, jobHandle: PrimerMediaJobHandle?) -> PrefetchCompletion {
        if let entry = activePrefetchEntries.removeValue(forKey: id) {
            return PrefetchCompletion(
                wasPreempted: false,
                releaseTier: entry.tier,
                retryPriority: entry.tier,
                wasPromotedToForeground: entry.effectivePriority < .prefetch
            )
        }
        if let preempted = preemptedPrefetches.removeValue(forKey: id) {
            let retry = min(preempted.retryPriority, jobHandle?.priority ?? preempted.retryPriority)
            return PrefetchCompletion(
                wasPreempted: true,
                releaseTier: .prefetch,
                retryPriority: retry,
                wasPromotedToForeground: retry < .prefetch
            )
        }
        if let cancelledTier = cancelledActiveTiers.removeValue(forKey: id) {
            return PrefetchCompletion(
                wasPreempted: false,
                releaseTier: cancelledTier,
                retryPriority: cancelledTier,
                wasPromotedToForeground: cancelledTier < .prefetch
            )
        }
        return PrefetchCompletion(
            wasPreempted: false,
            releaseTier: .prefetch,
            retryPriority: .prefetch,
            wasPromotedToForeground: false
        )
    }

    private func preemptActivePrefetches(excludingKeys: Set<String> = []) {
        guard !activePrefetchEntries.isEmpty else { return }
        var kept: [UUID: ActivePrefetch] = [:]
        var toCancel: [(UUID, ActivePrefetch)] = []
        for (id, entry) in activePrefetchEntries {
            if entry.effectivePriority < .prefetch || excludingKeys.contains(entry.key) || isDemandedByForeground(entry.key) {
                kept[id] = entry
            } else {
                toCancel.append((id, entry))
            }
        }
        activePrefetchEntries = kept
        for (id, entry) in toCancel {
            preemptedPrefetches[id] = PreemptedPrefetch(key: entry.key, handleId: entry.handleId, retryPriority: .prefetch)
            entry.cancel()
        }
    }

    private func acquire(
        key: String,
        priority: PrimerMediaPriority,
        jobHandle: PrimerMediaJobHandle?,
        releasingTier: PrimerMediaPriority? = nil
    ) async throws -> Acquisition {
        if Task.isCancelled || cancelled {
            if let releasingTier {
                release(releasingTier)
            }
            throw CancellationError()
        }
        let initialPriority = min(priority, jobHandle?.priority ?? priority)
        if initialPriority < .prefetch {
            preemptActivePrefetches(excludingKeys: [key])
        }
        if canStartImmediately(initialPriority) {
            if let releasingTier {
                decrementActive(releasingTier)
            }
            incrementActive(initialPriority)
            if releasingTier != nil {
                pump()
            }
            return Acquisition(tier: initialPriority, handoffId: nil)
        }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled || cancelled {
                    if let releasingTier {
                        release(releasingTier)
                    }
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let effectivePriority = min(initialPriority, jobHandle?.priority ?? initialPriority)
                if effectivePriority < .prefetch {
                    preemptActivePrefetches(excludingKeys: [key])
                }
                if canStartImmediately(effectivePriority) {
                    if let releasingTier {
                        decrementActive(releasingTier)
                    }
                    incrementActive(effectivePriority)
                    if releasingTier != nil {
                        pump()
                    }
                    continuation.resume(returning: Acquisition(tier: effectivePriority, handoffId: nil))
                    return
                }
                let waiter = Waiter(
                    id: id,
                    key: key,
                    handleId: jobHandle?.id,
                    priority: effectivePriority,
                    continuation: continuation
                )
                appendPending(waiter)
                // Release the superseded permit ONLY AFTER enqueueing at
                // `effectivePriority` so `pump()` sees the newly queued
                // higher-priority waiter and never dispatches lower-priority
                // work ahead of it.
                if let releasingTier {
                    release(releasingTier)
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    private func canStartImmediately(_ priority: PrimerMediaPriority) -> Bool {
        switch priority {
        case .critical:
            return activeCritical < maxCritical && pendingCritical.isEmpty
        case .visible:
            return pendingCritical.isEmpty && activeVisible < maxVisible && pendingVisible.isEmpty
        case .prefetch:
            return activeCritical == 0
                && activeVisible == 0
                && !hasPromotedPendingWork
                && pendingCritical.isEmpty
                && pendingVisible.isEmpty
                && activePrefetch < maxPrefetch
                && pendingPrefetch.isEmpty
        }
    }

    private func appendPending(_ waiter: Waiter) {
        switch waiter.priority {
        case .critical:
            pendingCritical.append(waiter)
        case .visible:
            pendingVisible.append(waiter)
        case .prefetch:
            pendingPrefetch.append(waiter)
        }
    }

    private func incrementActive(_ tier: PrimerMediaPriority) {
        switch tier {
        case .critical: activeCritical += 1
        case .visible: activeVisible += 1
        case .prefetch: activePrefetch += 1
        }
    }

    private func decrementActive(_ tier: PrimerMediaPriority) {
        switch tier {
        case .critical: activeCritical = max(0, activeCritical - 1)
        case .visible: activeVisible = max(0, activeVisible - 1)
        case .prefetch: activePrefetch = max(0, activePrefetch - 1)
        }
    }

    private func release(_ tier: PrimerMediaPriority) {
        decrementActive(tier)
        pump()
    }

    private func cancelWaiter(id: UUID) {
        if let index = pendingCritical.firstIndex(where: { $0.id == id }) {
            let removed = pendingCritical.remove(at: index)
            removed.continuation.resume(throwing: CancellationError())
            reconcilePreemptionAfterDemandRelease()
            pump()
            return
        }
        if let index = pendingVisible.firstIndex(where: { $0.id == id }) {
            let removed = pendingVisible.remove(at: index)
            removed.continuation.resume(throwing: CancellationError())
            reconcilePreemptionAfterDemandRelease()
            pump()
            return
        }
        if let index = pendingPrefetch.firstIndex(where: { $0.id == id }) {
            let removed = pendingPrefetch.remove(at: index)
            removed.continuation.resume(throwing: CancellationError())
            pump()
        }
    }

    /// Transfers active jobs whose promotion was deferred while the destination
    /// tier was saturated once capacity frees up, freeing their original lower
    /// permits so queued waiters can dispatch promptly.
    private func reconcileDeferredActivePromotions() {
        for id in Array(activeForegroundJobs.keys) {
            guard var entry = activeForegroundJobs[id],
                  entry.effectivePriority < entry.tier,
                  hasCapacity(for: entry.effectivePriority) else {
                continue
            }
            decrementActive(entry.tier)
            incrementActive(entry.effectivePriority)
            entry.tier = entry.effectivePriority
            activeForegroundJobs[id] = entry
        }
        for id in Array(activePrefetchEntries.keys) {
            guard var entry = activePrefetchEntries[id],
                  entry.effectivePriority < entry.tier,
                  entry.effectivePriority == .critical || pendingCritical.isEmpty,
                  hasCapacity(for: entry.effectivePriority) else {
                continue
            }
            decrementActive(entry.tier)
            incrementActive(entry.effectivePriority)
            entry.tier = entry.effectivePriority
            activePrefetchEntries[id] = entry
        }
    }

    private func pump() {
        guard !cancelled else { return }
        while activeCritical < maxCritical, !pendingCritical.isEmpty {
            let next = pendingCritical.removeFirst()
            activeCritical += 1
            next.continuation.resume(returning: Acquisition(tier: .critical, handoffId: nil))
        }
        reconcileDeferredActivePromotions()
        while pendingCritical.isEmpty, activeVisible < maxVisible, !pendingVisible.isEmpty {
            let next = pendingVisible.removeFirst()
            activeVisible += 1
            startingHandoffs[next.id] = StartingHandoff(
                key: next.key,
                handleId: next.handleId,
                accountedTier: .visible,
                desiredTier: .visible
            )
            next.continuation.resume(returning: Acquisition(tier: .visible, handoffId: next.id))
        }
        while activeCritical == 0,
              activeVisible == 0,
              !hasPromotedPendingWork,
              pendingCritical.isEmpty,
              pendingVisible.isEmpty,
              activePrefetch < maxPrefetch,
              !pendingPrefetch.isEmpty
        {
            let next = pendingPrefetch.removeFirst()
            activePrefetch += 1
            startingHandoffs[next.id] = StartingHandoff(
                key: next.key,
                handleId: next.handleId,
                accountedTier: .prefetch,
                desiredTier: .prefetch
            )
            next.continuation.resume(returning: Acquisition(tier: .prefetch, handoffId: next.id))
        }
    }
}
