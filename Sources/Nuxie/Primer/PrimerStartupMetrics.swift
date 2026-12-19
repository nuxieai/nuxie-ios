import Foundation

/// Lightweight, local-only startup timing telemetry for Nux Experience launches.
///
/// Records monotonic millisecond offsets from `t0_configure` (`NuxieCore.init`)
/// through cache hydration, sync round-trips, Screen-1 open, shimmer visibility,
/// and first visible vblank paint. Emits structured traces through `NuxieLogger`
/// (honoring `logLevel` and `enableConsoleLogging`) containing strictly numeric
/// timings, booleans, and counters — zero PII and zero network overhead.
package final class PrimerStartupMetrics: @unchecked Sendable {
    package struct Snapshot: Equatable, Sendable {
        package let t0ConfigureNanos: UInt64
        package let tCacheHydratedMs: Double?
        package let tGfxReadyMs: Double?
        package let tSyncStartedMs: Double?
        package let tSyncFinishedMs: Double?
        package let tScreen1OpenedMs: Double?
        package let tFirstVblankPaintedMs: Double?
        package let tScreen1MediaCompleteMs: Double?
        package let isWarmCache: Bool
        package let warmCacheShimmerShown: Bool
        package let syncRoundTripsBeforePaint: Int
        package let blockingSyncWaitsBeforePaint: Int
    }

    private static let maxPostScreen1SyncTimestamps = 64

    private let lock = NSLock()
    private let nowUptimeNanos: @Sendable () -> UInt64
    private let logger: NuxieLogger
    private let onTrace: (@Sendable (String) -> Void)?

    private let t0ConfigureNanos: UInt64
    private var cacheHydratedNanos: UInt64?
    private var gfxReadyNanos: UInt64?
    private var syncStartedNanos: UInt64?
    private var syncFinishedNanos: UInt64?
    private var screen1OpenedNanos: UInt64?
    private var firstVblankPaintedNanos: UInt64?
    private var screen1MediaCompleteNanos: UInt64?
    private var isWarmCache = false
    private var warmCacheShimmerShown = false
    private var shimmerShownNanos: UInt64?
    /// Aggregate count of sync completions that finished before Screen-1 opened
    /// (plus any oldest entries folded out of the bounded post-open window).
    /// Keeping an integer counter before Screen-1 opens ensures O(1) memory in
    /// sessions that never present an experience (e.g. macOS or `experiencesEnabled == false`).
    private var syncCompletionsBeforeWindow = 0
    private var postScreen1SyncFinishTimestampsNanos: [UInt64] = []
    private var syncRoundTripsBeforePaint = 0
    private var blockingSyncWaitsBeforeWindow = 0
    private var postScreen1BlockingSyncWaitTimestampsNanos: [UInt64] = []
    private var blockingSyncWaitsBeforePaint = 0

    package init(
        nowUptimeNanos: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        onTrace: (@Sendable (String) -> Void)? = nil
    ) {
        self.nowUptimeNanos = nowUptimeNanos
        self.logger = .shared
        self.onTrace = onTrace
        self.t0ConfigureNanos = nowUptimeNanos()
        emit("t0_configure=0.00ms")
    }

    internal init(
        nowUptimeNanos: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        logger: NuxieLogger,
        onTrace: (@Sendable (String) -> Void)? = nil
    ) {
        self.nowUptimeNanos = nowUptimeNanos
        self.logger = logger
        self.onTrace = onTrace
        self.t0ConfigureNanos = nowUptimeNanos()
        emit("t0_configure=0.00ms")
    }

    package func recordCacheHydrated(isWarmCache: Bool) {
        let now = nowUptimeNanos()
        let recordedMs: Double? = lock.withLock {
            guard cacheHydratedNanos == nil else { return nil }
            cacheHydratedNanos = now
            self.isWarmCache = isWarmCache
            return elapsedMs(now)
        }
        if let recordedMs {
            emit("t_cache_hydrated=\(Self.formatMs(recordedMs))ms warm_cache=\(isWarmCache)")
        }
    }

    package func recordGfxReady() {
        let now = nowUptimeNanos()
        let recordedMs: Double? = lock.withLock {
            guard gfxReadyNanos == nil else { return nil }
            gfxReadyNanos = now
            return elapsedMs(now)
        }
        if let recordedMs {
            emit("t_gfx_ready=\(Self.formatMs(recordedMs))ms")
        }
    }

    package func currentUptimeNanos() -> UInt64 {
        nowUptimeNanos()
    }

    package func recordSyncStarted(atUptimeNanos startedUptimeNanos: UInt64? = nil) {
        let now = nowUptimeNanos()
        let recordedMs: Double? = lock.withLock {
            let effectiveNanos: UInt64
            if let startedUptimeNanos,
               startedUptimeNanos >= t0ConfigureNanos,
               startedUptimeNanos <= now {
                effectiveNanos = startedUptimeNanos
            } else {
                effectiveNanos = now
            }
            if let existing = syncStartedNanos {
                guard effectiveNanos < existing else { return nil }
            }
            syncStartedNanos = effectiveNanos
            return elapsedMs(effectiveNanos)
        }
        if let recordedMs {
            emit("t_sync_started=\(Self.formatMs(recordedMs))ms")
        }
    }

    package func recordSyncFinished(
        atUptimeNanos finishedUptimeNanos: UInt64? = nil,
        count: Int = 1
    ) {
        guard count > 0 else { return }
        let now = nowUptimeNanos()
        let result: (firstMs: Double?, roundTripsBeforePaint: Int) = lock.withLock {
            let effectiveNanos: UInt64
            if let finishedUptimeNanos,
               finishedUptimeNanos >= t0ConfigureNanos,
               finishedUptimeNanos <= now {
                effectiveNanos = finishedUptimeNanos
            } else {
                effectiveNanos = now
            }
            if firstVblankPaintedNanos == nil {
                if screen1OpenedNanos == nil {
                    syncCompletionsBeforeWindow += count
                } else {
                    for _ in 0..<count {
                        postScreen1SyncFinishTimestampsNanos.append(effectiveNanos)
                        if postScreen1SyncFinishTimestampsNanos.count > Self.maxPostScreen1SyncTimestamps {
                            postScreen1SyncFinishTimestampsNanos.removeFirst()
                            syncCompletionsBeforeWindow += 1
                        }
                    }
                }
            }
            let firstMs: Double?
            if let existing = syncFinishedNanos {
                if effectiveNanos < existing {
                    syncFinishedNanos = effectiveNanos
                    firstMs = elapsedMs(effectiveNanos)
                } else {
                    firstMs = nil
                }
            } else {
                syncFinishedNanos = effectiveNanos
                firstMs = elapsedMs(effectiveNanos)
            }
            let currentRoundTrips = firstVblankPaintedNanos == nil
                ? (syncCompletionsBeforeWindow + postScreen1SyncFinishTimestampsNanos.count)
                : syncRoundTripsBeforePaint
            return (firstMs, currentRoundTrips)
        }
        if let firstMs = result.firstMs {
            emit(
                "t_sync_finished=\(Self.formatMs(firstMs))ms "
                    + "sync_round_trips_before_paint=\(result.roundTripsBeforePaint)"
            )
        }
    }

    package func recordScreen1Opened() {
        let now = nowUptimeNanos()
        let recordedMs: Double? = lock.withLock {
            guard screen1OpenedNanos == nil else { return nil }
            screen1OpenedNanos = now
            return elapsedMs(now)
        }
        if let recordedMs {
            emit("t_screen1_opened=\(Self.formatMs(recordedMs))ms")
        }
    }

    package func recordScreen1MediaComplete(atUptimeNanos completedUptimeNanos: UInt64? = nil) {
        let now = nowUptimeNanos()
        let recordedMs: Double? = lock.withLock {
            guard screen1MediaCompleteNanos == nil else { return nil }
            let effectiveNanos: UInt64
            if let completedUptimeNanos,
               completedUptimeNanos >= t0ConfigureNanos,
               completedUptimeNanos <= now {
                effectiveNanos = completedUptimeNanos
            } else {
                effectiveNanos = now
            }
            screen1MediaCompleteNanos = effectiveNanos
            return elapsedMs(effectiveNanos)
        }
        if let recordedMs {
            emit("t_screen1_media_complete=\(Self.formatMs(recordedMs))ms")
        }
    }

    package func recordShimmerShown() {
        let now = nowUptimeNanos()
        let flipped: Bool = lock.withLock {
            guard isWarmCache, firstVblankPaintedNanos == nil, !warmCacheShimmerShown else {
                return false
            }
            warmCacheShimmerShown = true
            shimmerShownNanos = now
            return true
        }
        if flipped {
            emit("warm_cache_shimmer_shown=true")
        }
    }

    package func recordBlockingSyncWait(atUptimeNanos waitUptimeNanos: UInt64? = nil) {
        let now = nowUptimeNanos()
        let updated: Int? = lock.withLock {
            let effectiveNanos: UInt64
            if let waitUptimeNanos,
               waitUptimeNanos >= t0ConfigureNanos,
               waitUptimeNanos <= now {
                effectiveNanos = waitUptimeNanos
            } else {
                effectiveNanos = now
            }
            if let paintedNanos = firstVblankPaintedNanos {
                guard effectiveNanos <= paintedNanos else { return nil }
                blockingSyncWaitsBeforePaint += 1
                return blockingSyncWaitsBeforePaint
            }
            if screen1OpenedNanos == nil {
                blockingSyncWaitsBeforeWindow += 1
            } else {
                postScreen1BlockingSyncWaitTimestampsNanos.append(effectiveNanos)
                if postScreen1BlockingSyncWaitTimestampsNanos.count > Self.maxPostScreen1SyncTimestamps {
                    postScreen1BlockingSyncWaitTimestampsNanos.removeFirst()
                    blockingSyncWaitsBeforeWindow += 1
                }
            }
            return blockingSyncWaitsBeforeWindow + postScreen1BlockingSyncWaitTimestampsNanos.count
        }
        if let updated {
            emit("blocking_sync_waits_before_paint=\(updated)")
        }
    }

    package func recordFirstVblankPainted(atUptimeNanos presentedUptimeNanos: UInt64? = nil) {
        let now = nowUptimeNanos()
        let completedSnapshot: Snapshot? = lock.withLock {
            guard firstVblankPaintedNanos == nil else { return nil }
            let minValidNanos = screen1OpenedNanos ?? t0ConfigureNanos
            let effectiveNanos: UInt64
            if let presentedUptimeNanos,
               presentedUptimeNanos >= minValidNanos,
               presentedUptimeNanos <= now {
                effectiveNanos = presentedUptimeNanos
            } else {
                effectiveNanos = now
            }
            firstVblankPaintedNanos = effectiveNanos
            syncRoundTripsBeforePaint = syncCompletionsBeforeWindow
                + postScreen1SyncFinishTimestampsNanos.filter { $0 <= effectiveNanos }.count
            postScreen1SyncFinishTimestampsNanos.removeAll(keepingCapacity: false)
            blockingSyncWaitsBeforePaint = blockingSyncWaitsBeforeWindow
                + postScreen1BlockingSyncWaitTimestampsNanos.filter { $0 <= effectiveNanos }.count
            postScreen1BlockingSyncWaitTimestampsNanos.removeAll(keepingCapacity: false)
            if let shimmerShownNanos, shimmerShownNanos > effectiveNanos {
                warmCacheShimmerShown = false
            }
            return snapshotLocked()
        }
        if let summary = completedSnapshot {
            emit(
                "t_first_vblank_painted=\(Self.formatOptionalMs(summary.tFirstVblankPaintedMs)) "
                    + "t_cache_hydrated=\(Self.formatOptionalMs(summary.tCacheHydratedMs)) "
                    + "t_gfx_ready=\(Self.formatOptionalMs(summary.tGfxReadyMs)) "
                    + "t_sync_started=\(Self.formatOptionalMs(summary.tSyncStartedMs)) "
                    + "t_sync_finished=\(Self.formatOptionalMs(summary.tSyncFinishedMs)) "
                    + "t_screen1_opened=\(Self.formatOptionalMs(summary.tScreen1OpenedMs)) "
                    + "warm_cache=\(summary.isWarmCache) "
                    + "warm_cache_shimmer_shown=\(summary.warmCacheShimmerShown) "
                    + "sync_round_trips_before_paint=\(summary.syncRoundTripsBeforePaint) "
                    + "blocking_sync_waits_before_paint=\(summary.blockingSyncWaitsBeforePaint)"
            )
        }
    }

    package func snapshot() -> Snapshot {
        lock.withLock { snapshotLocked() }
    }

    internal var retainedSyncTimestampCountForTesting: Int {
        lock.withLock { postScreen1SyncFinishTimestampsNanos.count }
    }

    private func snapshotLocked() -> Snapshot {
        Snapshot(
            t0ConfigureNanos: t0ConfigureNanos,
            tCacheHydratedMs: cacheHydratedNanos.map(elapsedMs),
            tGfxReadyMs: gfxReadyNanos.map(elapsedMs),
            tSyncStartedMs: syncStartedNanos.map(elapsedMs),
            tSyncFinishedMs: syncFinishedNanos.map(elapsedMs),
            tScreen1OpenedMs: screen1OpenedNanos.map(elapsedMs),
            tFirstVblankPaintedMs: firstVblankPaintedNanos.map(elapsedMs),
            tScreen1MediaCompleteMs: screen1MediaCompleteNanos.map(elapsedMs),
            isWarmCache: isWarmCache,
            warmCacheShimmerShown: warmCacheShimmerShown,
            syncRoundTripsBeforePaint: firstVblankPaintedNanos == nil
                ? (syncCompletionsBeforeWindow + postScreen1SyncFinishTimestampsNanos.count)
                : syncRoundTripsBeforePaint,
            blockingSyncWaitsBeforePaint: firstVblankPaintedNanos == nil
                ? (blockingSyncWaitsBeforeWindow + postScreen1BlockingSyncWaitTimestampsNanos.count)
                : blockingSyncWaitsBeforePaint
        )
    }

    private func elapsedMs(_ timestampNanos: UInt64) -> Double {
        guard timestampNanos >= t0ConfigureNanos else { return 0 }
        return Double(timestampNanos - t0ConfigureNanos) / 1_000_000.0
    }

    private func emit(_ line: String) {
        logger.info("StartupMetrics \(line, privacy: .publicValue)")
        onTrace?(line)
    }

    private static func formatMs(_ value: Double) -> String {
        String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private static func formatOptionalMs(_ value: Double?) -> String {
        guard let value else { return "nil" }
        return "\(formatMs(value))ms"
    }
}
