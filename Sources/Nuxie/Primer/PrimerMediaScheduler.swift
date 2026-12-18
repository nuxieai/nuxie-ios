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

/// Three-tier priority media scheduler eliminating head-of-line blocking
/// between background catalog prefetches and active experience rendering.
package actor PrimerMediaScheduler {
    package static let defaultMaxCritical = 4
    package static let defaultMaxVisible = 4
    package static let defaultMaxPrefetch = 2

    private struct Waiter {
        let id: UUID
        let key: String
        var priority: PrimerMediaPriority
        let continuation: CheckedContinuation<PrimerMediaPriority, Error>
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

    private struct ActivePrefetch {
        let key: String
        let cancel: @Sendable () -> Void
    }

    /// Active `P2` prefetch child tasks; unrelated background jobs are cancelled
    /// immediately when foreground `P0` or `P1` media arrives so they yield HTTP
    /// connections, while an active prefetch matching a foreground-requested key
    /// stays alive so the foreground caller joins the in-flight transfer.
    private var activePrefetchEntries: [UUID: ActivePrefetch] = [:]
    private var preemptedPrefetchIds: Set<UUID> = []
    /// Active foreground (`P0`/`P1`) demand keys keyed by caller token so active
    /// `P2` transfers for the same asset key are never cancelled and restarted.
    private var foregroundDemands: [UUID: String] = [:]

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

    /// Runs `operation` once a permit for `priority` (or a higher tier if
    /// promoted via [`promote(key:to:)`]) becomes available.
    ///
    /// Active `.prefetch` (`P2`) jobs are cooperatively preempted (cancelled
    /// and re-queued) when foreground `.critical` (`P0`) or `.visible` (`P1`)
    /// work arrives, resuming automatically once all `P0` and `P1` work finishes.
    package func run<T: Sendable>(
        key: String,
        priority: PrimerMediaPriority,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        var demandId: UUID? = priority < .prefetch ? UUID() : nil
        if let demandId {
            foregroundDemands[demandId] = key
        }
        defer {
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
        var currentPriority = priority
        while true {
            let grantedTier = try await acquire(key: key, priority: currentPriority)
            if grantedTier != .prefetch {
                if demandId == nil {
                    let promotedId = UUID()
                    demandId = promotedId
                    foregroundDemands[promotedId] = key
                }
                defer { release(grantedTier) }
                try Task.checkCancellation()
                return try await operation()
            }

            let jobId = UUID()
            let child = Task.detached(priority: .utility) {
                try await operation()
            }
            let preemptedImmediately = registerActivePrefetch(id: jobId, key: key, cancel: { child.cancel() })
            if preemptedImmediately {
                child.cancel()
            }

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

            let wasPreempted = finishActivePrefetch(id: jobId)
            release(.prefetch)

            switch result {
            case .success(let value):
                return value
            case .failure(let error):
                if wasPreempted, !Task.isCancelled, !cancelled {
                    // Foreground P0/P1 work preempted this P2 prefetch; re-queue
                    // quietly at P2 to resume once foreground work drains.
                    currentPriority = .prefetch
                    continue
                }
                throw error
            }
        }
    }

    /// Promotes any queued work for `key` sitting in a lower priority tier
    /// up to `priority`, immediately preempting active `P2` jobs if needed and
    /// pumping higher-priority queues.
    package func promote(key: String, to priority: PrimerMediaPriority) {
        guard !cancelled else { return }
        var moved = false
        if priority < .prefetch {
            let matching = pendingPrefetch.filter { $0.key == key }
            if !matching.isEmpty {
                pendingPrefetch.removeAll { $0.key == key }
                for var waiter in matching {
                    waiter.priority = priority
                    appendPending(waiter)
                }
                moved = true
            }
        }
        if priority < .visible {
            let matching = pendingVisible.filter { $0.key == key }
            if !matching.isEmpty {
                pendingVisible.removeAll { $0.key == key }
                for var waiter in matching {
                    waiter.priority = priority
                    appendPending(waiter)
                }
                moved = true
            }
        }
        if moved {
            if priority < .prefetch {
                preemptActivePrefetches(excludingKey: key)
            }
            pump()
        }
    }

    /// Cancels all queued waiters and active prefetches and rejects future
    /// acquisitions cleanly.
    package func cancelAll() {
        cancelled = true
        let all = pendingCritical + pendingVisible + pendingPrefetch
        pendingCritical.removeAll()
        pendingVisible.removeAll()
        pendingPrefetch.removeAll()
        let cancellers = activePrefetchEntries.values.map(\.cancel)
        activePrefetchEntries.removeAll()
        preemptedPrefetchIds.removeAll()
        foregroundDemands.removeAll()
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

    private func isDemandedByForeground(_ key: String) -> Bool {
        foregroundDemands.values.contains(key)
            || pendingCritical.contains(where: { $0.key == key })
            || pendingVisible.contains(where: { $0.key == key })
    }

    private func registerActivePrefetch(id: UUID, key: String, cancel: @escaping @Sendable () -> Void) -> Bool {
        if cancelled {
            return true
        }
        if (activeCritical > 0 || activeVisible > 0 || !pendingCritical.isEmpty || !pendingVisible.isEmpty),
           !isDemandedByForeground(key) {
            preemptedPrefetchIds.insert(id)
            return true
        }
        activePrefetchEntries[id] = ActivePrefetch(key: key, cancel: cancel)
        return false
    }

    private func finishActivePrefetch(id: UUID) -> Bool {
        activePrefetchEntries.removeValue(forKey: id)
        return preemptedPrefetchIds.remove(id) != nil
    }

    private func preemptActivePrefetches(excludingKey: String? = nil) {
        guard !activePrefetchEntries.isEmpty else { return }
        var kept: [UUID: ActivePrefetch] = [:]
        var toCancel: [(UUID, @Sendable () -> Void)] = []
        for (id, entry) in activePrefetchEntries {
            if entry.key == excludingKey || isDemandedByForeground(entry.key) {
                kept[id] = entry
            } else {
                toCancel.append((id, entry.cancel))
            }
        }
        activePrefetchEntries = kept
        for (id, cancel) in toCancel {
            preemptedPrefetchIds.insert(id)
            cancel()
        }
    }

    private func acquire(key: String, priority: PrimerMediaPriority) async throws -> PrimerMediaPriority {
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        if priority < .prefetch {
            preemptActivePrefetches(excludingKey: key)
        }
        if canStartImmediately(priority) {
            incrementActive(priority)
            return priority
        }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled || cancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if priority < .prefetch {
                    preemptActivePrefetches(excludingKey: key)
                }
                if canStartImmediately(priority) {
                    incrementActive(priority)
                    continuation.resume(returning: priority)
                    return
                }
                let waiter = Waiter(id: id, key: key, priority: priority, continuation: continuation)
                appendPending(waiter)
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

    private func release(_ tier: PrimerMediaPriority) {
        switch tier {
        case .critical: activeCritical = max(0, activeCritical - 1)
        case .visible: activeVisible = max(0, activeVisible - 1)
        case .prefetch: activePrefetch = max(0, activePrefetch - 1)
        }
        pump()
    }

    private func cancelWaiter(id: UUID) {
        if let index = pendingCritical.firstIndex(where: { $0.id == id }) {
            let removed = pendingCritical.remove(at: index)
            removed.continuation.resume(throwing: CancellationError())
            pump()
            return
        }
        if let index = pendingVisible.firstIndex(where: { $0.id == id }) {
            let removed = pendingVisible.remove(at: index)
            removed.continuation.resume(throwing: CancellationError())
            pump()
            return
        }
        if let index = pendingPrefetch.firstIndex(where: { $0.id == id }) {
            let removed = pendingPrefetch.remove(at: index)
            removed.continuation.resume(throwing: CancellationError())
            pump()
        }
    }

    private func pump() {
        guard !cancelled else { return }
        while activeCritical < maxCritical, !pendingCritical.isEmpty {
            let next = pendingCritical.removeFirst()
            activeCritical += 1
            next.continuation.resume(returning: .critical)
        }
        while pendingCritical.isEmpty, activeVisible < maxVisible, !pendingVisible.isEmpty {
            let next = pendingVisible.removeFirst()
            activeVisible += 1
            next.continuation.resume(returning: .visible)
        }
        while activeCritical == 0,
              activeVisible == 0,
              pendingCritical.isEmpty,
              pendingVisible.isEmpty,
              activePrefetch < maxPrefetch,
              !pendingPrefetch.isEmpty
        {
            let next = pendingPrefetch.removeFirst()
            activePrefetch += 1
            next.continuation.resume(returning: .prefetch)
        }
    }
}
