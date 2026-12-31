import CryptoKit
import Foundation
import SQLite3

private let syncSQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// MARK: - Store Errors & Batch Types

package enum SyncStoreError: LocalizedError, Equatable, Sendable {
    case tombstoned
    case installMismatch
    case identityMismatch
    case payloadTooLarge(bytes: Int, limit: Int)
    case sqliteError(code: Int32, message: String)
    case encodingError(String)
    case decodingError(String)
    case invalidState(String)

    package var errorDescription: String? {
        switch self {
        case .tombstoned:
            return "Sync install is tombstoned (410 Gone); call resetInstall(newDistinctId:) to resume"
        case .installMismatch:
            return "Sync install changed before store mutation could commit"
        case .identityMismatch:
            return "Sync identity changed before store mutation could commit"
        case .payloadTooLarge(let bytes, let limit):
            return "Sync item payload too large (\(bytes) bytes exceeds \(limit) byte limit)"
        case .sqliteError(let code, let message):
            return "Sync store SQLite error (\(code)): \(message)"
        case .encodingError(let message):
            return "Sync store encoding error: \(message)"
        case .decodingError(let message):
            return "Sync store decoding error: \(message)"
        case .invalidState(let message):
            return "Sync store invalid state: \(message)"
        }
    }
}

package struct PendingEdgeEvent: Equatable, Sendable {
    package let sequence: Int64
    package let event: SyncEdgeEvent

    package init(sequence: Int64, event: SyncEdgeEvent) {
        self.sequence = sequence
        self.event = event
    }
}

package struct SyncBatchPeek: Equatable, Sendable {
    package let isEmpty: Bool
    package let containsNux: Bool
    package let containsIdentityChange: Bool
    package let needsPreSyncEdgeDrain: Bool
    package let targetDistinctId: String
    package let hasIdentityChangeAfterBatch: Bool
}

package struct PreparedSyncBatch: Equatable, Sendable {
    package let install: SyncInstallState
    package let state: SyncStateSnapshot
    package let items: [SyncItem]
    /// Maps each item's `wire_n` (`SyncItem.n`) to its durable `outbox_log.seq`.
    package let itemOutboxSequences: [Int64: Int64]
    package let targetDistinctId: String
    package let containsIdentityChange: Bool
    package let containsNux: Bool
    package let hasIdentityChangeAfterBatch: Bool

    package init(
        install: SyncInstallState,
        state: SyncStateSnapshot,
        items: [SyncItem],
        itemOutboxSequences: [Int64: Int64] = [:],
        targetDistinctId: String,
        containsIdentityChange: Bool,
        containsNux: Bool,
        hasIdentityChangeAfterBatch: Bool
    ) {
        self.install = install
        self.state = state
        self.items = items
        self.itemOutboxSequences = itemOutboxSequences
        self.targetDistinctId = targetDistinctId
        self.containsIdentityChange = containsIdentityChange
        self.containsNux = containsNux
        self.hasIdentityChangeAfterBatch = hasIdentityChangeAfterBatch
    }
}

// MARK: - SQLite Handle

private final class SyncSQLiteHandle: @unchecked Sendable {
    var pointer: OpaquePointer?

    init(_ pointer: OpaquePointer) {
        self.pointer = pointer
    }

    func close() {
        if let pointer {
            sqlite3_close_v2(pointer)
            self.pointer = nil
        }
    }

    deinit {
        close()
    }
}

// MARK: - Unified SyncStore Actor

/// Single unified SQLite-backed store holding both the durable outbox log and cached sync state.
///
/// Key invariants:
/// - **Single database, single transaction**: `applySyncResponseAndAcknowledge`, `markTombstoned`,
///   and `resetInstall` each commit outbox and cached state atomically.
/// - **Lazy, immutable wire `n`**: Enqueued items sit in `outbox_log` ordered by `seq AUTOINCREMENT`
///   with `wire_n = NULL`. Wire `n` is assigned monotonically only when items are committed to a
///   `POST /v1/sync` batch, and once assigned is never shifted, renumbered, or rolled back.
/// - **Dual-lane without splicing**: Events carry independent `needs_edge` and `needs_sync` flags
///   on the same chronological `outbox_log` row, so classifying `counted_events` or falling back
///   from `/v1/events` `404` updates flags in place while preserving capture order.
package actor SyncStore {
    private static let schemaVersion: Int32 = 2
    package static let serverMaxRequestBodyBytes: Int = 2 * 1024 * 1024
    package static let defaultMaxItemBytes: Int = 2_000_000
    private static let maxWireTextBytes: Int = 2_048

    private let handle: SyncSQLiteHandle
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    package let maxItemBytes: Int
    private let nowProvider: @Sendable () -> Date
    private static let syncHydrationVerifyLimit = 32
    private static let syncHydrationVerifyMaxTotalBytes = 256 * 1_024

    private let publicationTrustRoots: [PrimerPinnedPublicKey]
    private let defaultPublicationEnvironment: String
    private let trustRootFingerprint: String
    /// Initial durable snapshots captured synchronously during `init` (with
    /// cached publications withheld until verified off the setup path).
    package nonisolated let initialInstallSnapshot: SyncInstallState
    package nonisolated let initialSynchronousState: SyncStateSnapshot
    /// `true` when durable state (cached catalog, facts, or non-zero revision)
    /// was already present in `sync.db` during synchronous startup hydration.
    package nonisolated let hasWarmHydratedCache: Bool

    private var cachedInstall: SyncInstallState
    private var cachedState: SyncStateSnapshot
    private var storeCommitVersion: UInt64 = 0
    private var pendingHydrationReverify: SyncStateSnapshot?
    private var nextAnswersSyncSequence: UInt64 = 0
    private var nextRecordsSyncSequence: UInt64 = 0
    /// Session-scoped sticky fallback flag switched atomically inside `promoteAllEdgeEventsToSync`
    /// so concurrent `enqueueTrackedEvent` calls can never slip an Edge-only row in after promotion.
    private var singleLaneFallbackActive: Bool = false

    package init(
        databaseURL: URL? = nil,
        initialDistinctId: String? = nil,
        installId: UUID? = nil,
        maxItemBytes: Int = SyncStore.defaultMaxItemBytes,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        publicationTrustRoots: [PrimerPinnedPublicKey] = [],
        defaultPublicationEnvironment: String = "live"
    ) throws {
        self.encoder = SyncJSONCodec.makeEncoder()
        self.decoder = SyncJSONCodec.makeDecoder()
        self.maxItemBytes = max(1, maxItemBytes)
        self.nowProvider = nowProvider
        self.publicationTrustRoots = publicationTrustRoots
        self.defaultPublicationEnvironment = defaultPublicationEnvironment
        self.trustRootFingerprint = Self.computeTrustRootFingerprint(publicationTrustRoots)

        let resolvedPath: String
        if let databaseURL {
            if databaseURL.path == ":memory:" {
                resolvedPath = ":memory:"
            } else {
                let parent = databaseURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(
                    at: parent,
                    withIntermediateDirectories: true,
                    attributes: nil
                )
                resolvedPath = databaseURL.path
            }
        } else {
            let appSupport = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first!
            let baseDir = appSupport.appendingPathComponent("nuxie", isDirectory: true)
            try FileManager.default.createDirectory(
                at: baseDir,
                withIntermediateDirectories: true,
                attributes: nil
            )
            resolvedPath = baseDir.appendingPathComponent("sync.db").path
        }

        var rawHandle: OpaquePointer?
        let openRC = sqlite3_open(resolvedPath, &rawHandle)
        guard openRC == SQLITE_OK, let rawHandle else {
            let message = rawHandle.map { String(cString: sqlite3_errmsg($0)) } ?? "Unable to open sync database"
            if let rawHandle { sqlite3_close(rawHandle) }
            throw SyncStoreError.sqliteError(code: openRC, message: message)
        }
        _ = sqlite3_busy_timeout(rawHandle, 5_000)

        let hydrated: (SyncInstallState, SyncStateSnapshot, SyncStateSnapshot?)
        do {
            hydrated = try Self.configureAndHydrate(
                db: rawHandle,
                initialDistinctId: initialDistinctId,
                installId: installId,
                encoder: self.encoder,
                decoder: self.decoder,
                defaultPublicationEnvironment: defaultPublicationEnvironment,
                publicationTrustRoots: publicationTrustRoots,
                trustRootFingerprint: self.trustRootFingerprint
            )
        } catch {
            sqlite3_close(rawHandle)
            throw error
        }

        self.handle = SyncSQLiteHandle(rawHandle)
        self.initialInstallSnapshot = hydrated.0
        self.initialSynchronousState = hydrated.1
        let hasCachedPublished = hydrated.1.published != nil || hydrated.2?.published != nil
        self.hasWarmHydratedCache = hasCachedPublished || hydrated.1.facts != nil || (hydrated.1.revision ?? 0) > 0
        self.cachedInstall = hydrated.0
        self.cachedState = hydrated.1
        self.pendingHydrationReverify = hydrated.2
    }

    package func close() {
        handle.close()
    }

    // MARK: - Queries

    package func installState() -> SyncInstallState {
        cachedInstall
    }

    package func snapshot() -> SyncStateSnapshot {
        ensureHydratedPublishedVerified()
        return cachedState
    }

    package func isTombstoned() -> Bool {
        cachedInstall.isTombstoned
    }

    package func isSingleLaneFallbackActive() -> Bool {
        singleLaneFallbackActive
    }

    package func pendingSyncItemCount() throws -> Int {
        let db = try requireDB()
        return try queryInt(db, sql: "SELECT COUNT(*) FROM outbox_log WHERE needs_sync = 1;")
    }

    package func hasPendingSyncItems() throws -> Bool {
        let db = try requireDB()
        return try queryExists(db, sql: "SELECT 1 FROM outbox_log WHERE needs_sync = 1 LIMIT 1;")
    }

    package func pendingEdgeEventCount() throws -> Int {
        let db = try requireDB()
        return try queryInt(db, sql: "SELECT COUNT(*) FROM outbox_log WHERE needs_edge = 1;")
    }

    package func hasUnclassifiedEdgeEvents() throws -> Bool {
        let db = try requireDB()
        return try queryExists(db, sql: "SELECT 1 FROM outbox_log WHERE needs_edge = 1 AND classified = 0 LIMIT 1;")
    }

    package func hasPendingIdentityMutation() throws -> Bool {
        let db = try requireDB()
        return try queryExists(
            db,
            sql: "SELECT 1 FROM outbox_log WHERE needs_sync = 1 AND kind IN ('identify', 'reset') LIMIT 1;"
        )
    }

    /// Returns `(seq, wireN)` of the latest pending identity mutation ONLY when that
    /// latest mutation is an `.identify` whose `id` matches `distinctId` byte-for-byte.
    package func latestPendingIdentifySequence(for distinctId: String) throws -> (seq: Int64, wireN: Int64?)? {
        let db = try requireDB()
        var stmt: OpaquePointer?
        try prepare(
            db,
            sql: """
                SELECT seq, kind, sync_payload_json, wire_n
                FROM outbox_log
                WHERE needs_sync = 1 AND kind IN ('identify', 'reset')
                ORDER BY seq DESC
                LIMIT 1;
                """,
            stmt: &stmt
        )
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            return nil
        }
        let seq = sqlite3_column_int64(stmt, 0)
        let kind = readText(stmt, column: 1)
        guard kind == "identify" else {
            return nil
        }
        let data = readBlob(stmt, column: 2)
        guard let payload = try? decode(SyncItemPayload.self, from: data),
              case .identify(let id, _) = payload,
              IdentityService.utf8Equal(id, distinctId) else {
            return nil
        }
        let wireN: Int64? = sqlite3_column_type(stmt, 3) == SQLITE_NULL
            ? nil
            : sqlite3_column_int64(stmt, 3)
        return (seq, wireN)
    }

    package func pendingEdgeEvents(
        limit: Int = 500,
        maxBytes: Int = 1_900_000
    ) throws -> [PendingEdgeEvent] {
        let db = try requireDB()
        var stmt: OpaquePointer?
        try prepare(
            db,
            sql: """
                SELECT seq, edge_payload_json
                FROM outbox_log
                WHERE needs_edge = 1
                ORDER BY seq ASC
                LIMIT ?;
                """,
            stmt: &stmt
        )
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(max(1, limit)))

        var events: [PendingEdgeEvent] = []
        var totalBytes = 0
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_ROW {
                let rowBytes = Int(sqlite3_column_bytes(stmt, 1))
                if !events.isEmpty && maxBytes > 0 && totalBytes + rowBytes + 2 > maxBytes {
                    break
                }
                let seq = sqlite3_column_int64(stmt, 0)
                let data = readBlob(stmt, column: 1)
                let event = try decode(SyncEdgeEvent.self, from: data)
                events.append(PendingEdgeEvent(sequence: seq, event: event))
                totalBytes += rowBytes + 2
            } else if step == SQLITE_DONE {
                break
            } else {
                throw sqliteError(db)
            }
        }
        return events
    }

    // MARK: - Enqueueing

    @discardableResult
    package func enqueueSyncItem(
        _ payload: SyncItemPayload,
        ifInstallId expectedInstallId: UUID? = nil,
        ifDistinctIds expectedDistinctIds: [String]? = nil,
        maxBytes: Int? = nil
    ) throws -> Int64 {
        let db = try requireDB()
        let (seq, updatedInstall): (Int64, SyncInstallState?) = try inTransaction(db) {
            try assertActive(expectedInstallId: expectedInstallId, expectedDistinctIds: expectedDistinctIds)
            let persistedPayload = payload.withoutSensitiveProof
            let data = try encodeCheckedSyncPayload(persistedPayload, maxBytes: maxBytes)
            let seq = try insertOutboxRowLocked(
                db: db,
                kind: payload.kindName,
                needsSync: true,
                needsEdge: false,
                eventId: nil,
                eventName: nil,
                distinctId: nil,
                atEpoch: nil,
                syncPayloadJSON: data,
                edgePayloadJSON: nil,
                edgeSent: false,
                propertiesAlreadySynced: false,
                classified: true
            )
            if let nextDistinctId = payload.identityTarget {
                let updated = try updateCurrentDistinctIdLocked(db: db, distinctId: nextDistinctId)
                return (seq, updated)
            }
            return (seq, nil)
        }
        if let updatedInstall {
            cachedInstall = updatedInstall
        }
        return seq
    }

    /// Atomically deduplicates and enqueues a Nux report (`word`, `start`, `opened`, `saved`,
    /// `note`, `send`, `ending`) keyed by `(sessionId, experience, plan, reportNumber)`.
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
        ifInstallId expectedInstallId: UUID? = nil,
        ifDistinctIds expectedDistinctIds: [String]? = nil,
        maxBytes: Int? = nil
    ) throws -> EnqueuedNuxReport {
        try Self.validateNuxReportInput(
            sessionId: sessionId,
            experience: experience,
            plan: plan,
            kind: kind,
            saidExperience: saidExperience,
            saidPlan: saidPlan,
            said: said
        )
        let db = try requireDB()
        return try inTransaction(db) {
            try assertActive(expectedInstallId: expectedInstallId, expectedDistinctIds: expectedDistinctIds)
            let reportNumInt64 = Int64(bitPattern: reportNumber)

            var lookupStmt: OpaquePointer?
            try prepare(
                db,
                sql: """
                    SELECT outbox_seq FROM nux_report_dedup
                    WHERE session_id = ? AND experience = ? AND plan = ? AND report_number = ?;
                    """,
                stmt: &lookupStmt
            )
            defer { sqlite3_finalize(lookupStmt) }
            bindText(lookupStmt, index: 1, value: sessionId)
            bindText(lookupStmt, index: 2, value: experience)
            bindText(lookupStmt, index: 3, value: plan)
            sqlite3_bind_int64(lookupStmt, 4, reportNumInt64)
            let step = sqlite3_step(lookupStmt)
            if step == SQLITE_ROW {
                let existingSeq = sqlite3_column_int64(lookupStmt, 0)
                let stillPending = try isOutboxRowPendingSyncLocked(db: db, seq: existingSeq)
                return EnqueuedNuxReport(outboxSequence: existingSeq, didInsert: false, isPending: stillPending)
            } else if step != SQLITE_DONE {
                throw sqliteError(db)
            }

            let payload = SyncItemPayload.nux(kind: kind, experience: saidExperience, plan: saidPlan, said: said)
            let data = try encodeCheckedSyncPayload(payload, maxBytes: maxBytes)
            let seq = try insertOutboxRowLocked(
                db: db,
                kind: payload.kindName,
                needsSync: true,
                needsEdge: false,
                eventId: nil,
                eventName: nil,
                distinctId: nil,
                atEpoch: nil,
                syncPayloadJSON: data,
                edgePayloadJSON: nil,
                edgeSent: false,
                propertiesAlreadySynced: false,
                classified: true
            )

            var dedupStmt: OpaquePointer?
            try prepare(
                db,
                sql: """
                    INSERT INTO nux_report_dedup (session_id, experience, plan, report_number, outbox_seq)
                    VALUES (?, ?, ?, ?, ?);
                    """,
                stmt: &dedupStmt
            )
            defer { sqlite3_finalize(dedupStmt) }
            bindText(dedupStmt, index: 1, value: sessionId)
            bindText(dedupStmt, index: 2, value: experience)
            bindText(dedupStmt, index: 3, value: plan)
            sqlite3_bind_int64(dedupStmt, 4, reportNumInt64)
            sqlite3_bind_int64(dedupStmt, 5, seq)
            guard sqlite3_step(dedupStmt) == SQLITE_DONE else {
                throw sqliteError(db)
            }
            return EnqueuedNuxReport(outboxSequence: seq, didInsert: true, isPending: true)
        }
    }

    package func areNuxReportsTaken(
        sessionId: String,
        experience: String,
        plan: String,
        through maxReportNumber: UInt64,
        expectAnySyncItem: Bool,
        ifInstallId expectedInstallId: UUID
    ) throws -> Bool {
        guard !cachedInstall.isTombstoned, cachedInstall.installId == expectedInstallId else {
            return false
        }
        let db = try requireDB()
        var stmt: OpaquePointer?
        try prepare(
            db,
            sql: """
                SELECT d.outbox_seq, d.report_number
                FROM nux_report_dedup d
                WHERE d.session_id = ? AND d.experience = ? AND d.plan = ?;
                """,
            stmt: &stmt
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: sessionId)
        bindText(stmt, index: 2, value: experience)
        bindText(stmt, index: 3, value: plan)

        var matchedCount = 0
        var pendingSeqs: [Int64] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_ROW {
                let seq = sqlite3_column_int64(stmt, 0)
                let num = UInt64(bitPattern: sqlite3_column_int64(stmt, 1))
                if num <= maxReportNumber {
                    matchedCount += 1
                    pendingSeqs.append(seq)
                }
            } else if step == SQLITE_DONE {
                break
            } else {
                throw sqliteError(db)
            }
        }
        if expectAnySyncItem && matchedCount == 0 {
            return false
        }
        for seq in pendingSeqs {
            if try isOutboxRowPendingSyncLocked(db: db, seq: seq) {
                return false
            }
        }
        return true
    }

    package func pruneNuxReportDedup(
        sessionId: String,
        experience: String,
        plan: String,
        through maxReportNumber: UInt64,
        ifInstallId expectedInstallId: UUID
    ) throws {
        guard !cachedInstall.isTombstoned, cachedInstall.installId == expectedInstallId else {
            return
        }
        let db = try requireDB()
        try inTransaction(db) {
            var stmt: OpaquePointer?
            try prepare(
                db,
                sql: """
                    SELECT report_number FROM nux_report_dedup
                    WHERE session_id = ? AND experience = ? AND plan = ?;
                    """,
                stmt: &stmt
            )
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: sessionId)
            bindText(stmt, index: 2, value: experience)
            bindText(stmt, index: 3, value: plan)

            var toDelete: [Int64] = []
            while true {
                let step = sqlite3_step(stmt)
                if step == SQLITE_ROW {
                    let raw = sqlite3_column_int64(stmt, 0)
                    if UInt64(bitPattern: raw) <= maxReportNumber {
                        toDelete.append(raw)
                    }
                } else if step == SQLITE_DONE {
                    break
                } else {
                    throw sqliteError(db)
                }
            }
            guard !toDelete.isEmpty else { return }

            var deleteStmt: OpaquePointer?
            try prepare(
                db,
                sql: """
                    DELETE FROM nux_report_dedup
                    WHERE session_id = ? AND experience = ? AND plan = ? AND report_number = ?;
                    """,
                stmt: &deleteStmt
            )
            defer { sqlite3_finalize(deleteStmt) }
            for raw in toDelete {
                sqlite3_reset(deleteStmt)
                sqlite3_clear_bindings(deleteStmt)
                bindText(deleteStmt, index: 1, value: sessionId)
                bindText(deleteStmt, index: 2, value: experience)
                bindText(deleteStmt, index: 3, value: plan)
                sqlite3_bind_int64(deleteStmt, 4, raw)
                guard sqlite3_step(deleteStmt) == SQLITE_DONE else {
                    throw sqliteError(db)
                }
            }
        }
    }

    /// Enqueues a tracked event using either dual-lane routing (`/v1/events` + `counted_events`
    /// & `$set`/`$set_once` on `/v1/sync`) or single-lane fallback (`/v1/sync` with `edge_sent: false`).
    @discardableResult
    package func enqueueTrackedEvent(
        id: String,
        name: String,
        at: Date,
        properties: [String: AnyCodable] = [:],
        value: Double? = nil,
        entityId: String? = nil,
        ifDistinctIds expectedDistinctIds: [String]? = nil,
        singleLaneFallback: Bool = false,
        maxBytes: Int? = nil
    ) throws -> Int64 {
        let db = try requireDB()
        let useSingleLane = singleLaneFallback || singleLaneFallbackActive
        return try inTransaction(db) {
            try assertActive(expectedInstallId: nil, expectedDistinctIds: expectedDistinctIds)
            return try enqueueTrackedEventLocked(
                db: db,
                id: id,
                name: name,
                at: at,
                properties: properties,
                value: value,
                entityId: entityId,
                useSingleLane: useSingleLane,
                maxBytes: maxBytes
            )
        }
    }

    /// Atomically deduplicates a Nux track by `trackId` across outbox drains and single-lane fallback,
    /// enqueuing it on first capture only. Returns `true` when first captured, `false` when already seen.
    package func enqueueNuxTrackedEvent(
        trackId: String,
        name: String,
        at: Date,
        properties: [String: AnyCodable] = [:],
        ifDistinctIds expectedDistinctIds: [String]? = nil,
        singleLaneFallback: Bool = false,
        maxBytes: Int? = nil
    ) throws -> Bool {
        let db = try requireDB()
        let useSingleLane = singleLaneFallback || singleLaneFallbackActive
        return try inTransaction(db) {
            try assertActive(expectedInstallId: nil, expectedDistinctIds: expectedDistinctIds)
            var dedupStmt: OpaquePointer?
            try prepare(
                db,
                sql: "INSERT OR IGNORE INTO nux_captured_tracks (track_id) VALUES (?);",
                stmt: &dedupStmt
            )
            defer { sqlite3_finalize(dedupStmt) }
            bindText(dedupStmt, index: 1, value: trackId)
            guard sqlite3_step(dedupStmt) == SQLITE_DONE else {
                throw sqliteError(db)
            }
            guard sqlite3_changes(db) > 0 else {
                return false
            }
            _ = try enqueueTrackedEventLocked(
                db: db,
                id: trackId,
                name: name,
                at: at,
                properties: properties,
                value: nil,
                entityId: nil,
                useSingleLane: useSingleLane,
                maxBytes: maxBytes
            )
            return true
        }
    }

    private func enqueueTrackedEventLocked(
        db: OpaquePointer,
        id: String,
        name: String,
        at: Date,
        properties: [String: AnyCodable],
        value: Double?,
        entityId: String?,
        useSingleLane: Bool,
        maxBytes: Int?
    ) throws -> Int64 {

            if useSingleLane {
                let mergedProps = Self.mergeFallbackMetadata(into: properties, value: value, entityId: entityId)
                let payload = SyncItemPayload.event(name: name, at: at, properties: mergedProps, edgeSent: false)
                let data = try encodeCheckedSyncPayload(payload, maxBytes: maxBytes)
                return try insertOutboxRowLocked(
                    db: db,
                    kind: payload.kindName,
                    needsSync: true,
                    needsEdge: false,
                    eventId: nil,
                    eventName: name,
                    distinctId: cachedInstall.currentDistinctId,
                    atEpoch: at.timeIntervalSince1970,
                    syncPayloadJSON: data,
                    edgePayloadJSON: nil,
                    edgeSent: false,
                    propertiesAlreadySynced: false,
                    classified: true
                )
            }

            let mutations = Self.extractPropertyMutations(from: properties)
            let hasPropertyMutations = !mutations.set.isEmpty || !mutations.setOnce.isEmpty
            let edgeEvent = SyncEdgeEvent(
                id: id,
                event: name,
                distinctId: cachedInstall.currentDistinctId,
                at: at,
                properties: properties,
                value: value,
                entityId: entityId
            )
            let edgeData = try encodeCheckedEdgeEvent(edgeEvent, maxBytes: maxBytes)

            // Emit `$set`/`$set_once` as a sync item first so property mutations reach `/v1/sync`
            // even for plain events that only go to `/v1/events`.
            if hasPropertyMutations {
                let setPayload = SyncItemPayload.set(set: mutations.set, setOnce: mutations.setOnce)
                let setData = try encodeCheckedSyncPayload(setPayload, maxBytes: maxBytes)
                _ = try insertOutboxRowLocked(
                    db: db,
                    kind: setPayload.kindName,
                    needsSync: true,
                    needsEdge: false,
                    eventId: nil,
                    eventName: nil,
                    distinctId: nil,
                    atEpoch: nil,
                    syncPayloadJSON: setData,
                    edgePayloadJSON: nil,
                    edgeSent: false,
                    propertiesAlreadySynced: false,
                    classified: true
                )
            }

            let hasPublished = cachedState.published != nil
            let isCounted = hasPublished && cachedState.countedEvents.contains(name)
            return try insertOutboxRowLocked(
                db: db,
                kind: "event",
                needsSync: isCounted,
                needsEdge: true,
                eventId: id,
                eventName: name,
                distinctId: cachedInstall.currentDistinctId,
                atEpoch: at.timeIntervalSince1970,
                syncPayloadJSON: nil,
                edgePayloadJSON: edgeData,
                edgeSent: isCounted,
                propertiesAlreadySynced: hasPropertyMutations,
                classified: hasPublished
            )
    }

    // MARK: - Sync Batch Inspection & Preparation (Lazy Immutable `wire_n`)

    /// Inspects the next sync batch WITHOUT assigning `wire_n`, allowing the coordinator to
    /// drain `edge` events or defer an out-of-scope foreground Nux report cleanly before committing.
    package func peekNextSyncBatch(
        limit: Int,
        requireEmptyEdgeBeforeDrainSensitive: Bool
    ) throws -> SyncBatchPeek {
        let db = try requireDB()
        let rows = try selectCandidateSyncRowsLocked(db: db, limit: max(1, limit))
        let batchRows = sliceAtIdentityBoundary(rows)
        let baseDistinctId = cachedState.distinctId ?? cachedInstall.initialDistinctId

        guard let first = batchRows.first else {
            return SyncBatchPeek(
                isEmpty: true,
                containsNux: false,
                containsIdentityChange: false,
                needsPreSyncEdgeDrain: false,
                targetDistinctId: baseDistinctId,
                hasIdentityChangeAfterBatch: false
            )
        }

        let containsIdentity = first.kind == "identify" || first.kind == "reset"
        let targetDistinctId: String
        if containsIdentity, let data = first.syncPayloadJSON {
            let payload = try decode(SyncItemPayload.self, from: data)
            targetDistinctId = payload.identityTarget ?? baseDistinctId
        } else {
            targetDistinctId = baseDistinctId
        }

        let containsNux = batchRows.contains { SyncPrimerSaidKind(rawValue: $0.kind) != nil }
        let needsEdgeDrain: Bool
        if requireEmptyEdgeBeforeDrainSensitive {
            let hasDrainSensitive = containsIdentity || batchRows.contains { $0.kind == "event" && $0.edgeSent }
            if hasDrainSensitive {
                needsEdgeDrain = try queryExists(db, sql: "SELECT 1 FROM outbox_log WHERE needs_edge = 1 LIMIT 1;")
            } else {
                needsEdgeDrain = false
            }
        } else {
            needsEdgeDrain = false
        }

        let hasIdentityAfter = try hasPendingIdentityMutationOutsideLocked(
            db: db,
            excludingSeqs: Set(batchRows.map(\.seq))
        )

        return SyncBatchPeek(
            isEmpty: false,
            containsNux: containsNux,
            containsIdentityChange: containsIdentity,
            needsPreSyncEdgeDrain: needsEdgeDrain,
            targetDistinctId: targetDistinctId,
            hasIdentityChangeAfterBatch: hasIdentityAfter
        )
    }

    /// Outcome of an atomic `prepareSyncBatch` check + wire-number assignment.
    package enum PrepareSyncBatchResult: Sendable {
        case ready(PreparedSyncBatch)
        case deferredOutOfScopeNux
        case needsPreSyncEdgeDrain

        package var batch: PreparedSyncBatch? {
            if case .ready(let batch) = self { return batch }
            return nil
        }
    }

    /// Atomically selects the next single-identity batch of `needs_sync = 1` items (stopping at
    /// any identity boundary and honoring `limit` and `maxBytes`).
    ///
    /// Checks both pre-sync Edge drain sensitivity and foreground Nux out-of-scope deferral
    /// inside the same transaction BEFORE assigning any `wire_n`.
    package func prepareSyncBatch(
        limit: Int,
        maxBytes: Int,
        scopedHave: HeldCopies? = nil,
        deferForegroundNuxIfOutOfScope: Bool = false,
        requireEmptyEdgeBeforeDrainSensitive: Bool = false
    ) throws -> PrepareSyncBatchResult {
        ensureHydratedPublishedVerified()
        let db = try requireDB()
        let result: (PrepareSyncBatchResult, SyncInstallState) = try inTransaction(db) {
            try assertActive(expectedInstallId: nil, expectedDistinctIds: nil)

            let rows = try selectCandidateSyncRowsLocked(db: db, limit: max(1, limit))
            let boundaryRows = sliceAtIdentityBoundary(rows)

            var selectedRows: [RawOutboxRow] = []
            var payloads: [SyncItemPayload] = []
            var totalBytes = 0

            for row in boundaryRows {
                let payload = try resolveSyncPayloadLocked(row: row)
                let encodedSize = (try? encoder.encode(SyncItem(n: row.wireN ?? cachedInstall.nextSequenceNumber, payload: payload)).count) ?? 0
                if !selectedRows.isEmpty && maxBytes > 0 && totalBytes + encodedSize + 2 > maxBytes {
                    break
                }
                selectedRows.append(row)
                payloads.append(payload)
                totalBytes += encodedSize + 2
            }

            let baseDistinctId = cachedState.distinctId ?? cachedInstall.initialDistinctId
            let containsIdentity = payloads.first?.isIdentityMutation ?? false
            let targetDistinctId = payloads.first?.identityTarget ?? baseDistinctId
            var containsNux = payloads.contains { $0.isNuxReport }
            let hasIdentityAfter = try hasPendingIdentityMutationOutsideLocked(
                db: db,
                excludingSeqs: Set(selectedRows.map(\.seq))
            )

            // 1. Atomically check Edge drain requirement BEFORE assigning any `wire_n`, so a
            //    counted event or identity mutation enqueued while `haveProvider()` was awaited
            //    never freezes `edge_sent: true` without first draining Edge.
            if requireEmptyEdgeBeforeDrainSensitive && !singleLaneFallbackActive {
                let hasDrainSensitive = containsIdentity || selectedRows.contains { $0.kind == "event" && $0.edgeSent }
                if hasDrainSensitive {
                    let hasPendingEdge = try queryExists(db, sql: "SELECT 1 FROM outbox_log WHERE needs_edge = 1 LIMIT 1;")
                    if hasPendingEdge {
                        return (.needsPreSyncEdgeDrain, cachedInstall)
                    }
                }
            }

            // 2. Atomically check foreground Nux deferral BEFORE assigning any `wire_n`, so a Nux
            //    report enqueued while `haveProvider()` was awaited can never slip past deferral.
            //    If the batch begins with an identity mutation (e.g. `identify(B)` + B-scoped Nux
            //    report), send the leading non-Nux prefix (including `identify(B)`) so identity
            //    switches and stateful actions never stall waiting on held copies to catch up.
            if deferForegroundNuxIfOutOfScope && containsNux && !hasIdentityAfter {
                let inScope = scopedHave?.matches(
                    installId: cachedInstall.installId,
                    distinctId: targetDistinctId
                ) ?? true
                if !inScope {
                    if let firstNuxIndex = payloads.firstIndex(where: { $0.isNuxReport }),
                       firstNuxIndex > 0,
                       containsIdentity
                    {
                        selectedRows = Array(selectedRows.prefix(firstNuxIndex))
                        payloads = Array(payloads.prefix(firstNuxIndex))
                        containsNux = false
                    } else {
                        return (.deferredOutOfScopeNux, cachedInstall)
                    }
                }
            }

            var nextN = cachedInstall.nextSequenceNumber
            var items: [SyncItem] = []
            items.reserveCapacity(selectedRows.count)
            var itemOutboxSequences: [Int64: Int64] = [:]
            itemOutboxSequences.reserveCapacity(selectedRows.count)

            var assignStmt: OpaquePointer?
            try prepare(
                db,
                sql: "UPDATE outbox_log SET wire_n = ?, sync_payload_json = ? WHERE seq = ?;",
                stmt: &assignStmt
            )
            defer { sqlite3_finalize(assignStmt) }

            for (row, payload) in zip(selectedRows, payloads) {
                let n: Int64
                if let existingN = row.wireN {
                    n = existingN
                } else {
                    n = nextN
                    nextN += 1
                    let frozenData = try encodeJSON(payload.withoutSensitiveProof)
                    sqlite3_reset(assignStmt)
                    sqlite3_clear_bindings(assignStmt)
                    sqlite3_bind_int64(assignStmt, 1, n)
                    bindBlob(assignStmt, index: 2, data: frozenData)
                    sqlite3_bind_int64(assignStmt, 3, row.seq)
                    guard sqlite3_step(assignStmt) == SQLITE_DONE else {
                        throw sqliteError(db)
                    }
                }
                items.append(SyncItem(n: n, payload: payload))
                itemOutboxSequences[n] = row.seq
            }

            var nextInstall = cachedInstall
            if nextN != cachedInstall.nextSequenceNumber {
                var metaStmt: OpaquePointer?
                try prepare(db, sql: "UPDATE install_meta SET next_n = ? WHERE id = 1;", stmt: &metaStmt)
                defer { sqlite3_finalize(metaStmt) }
                sqlite3_bind_int64(metaStmt, 1, nextN)
                guard sqlite3_step(metaStmt) == SQLITE_DONE else {
                    throw sqliteError(db)
                }
                nextInstall = SyncInstallState(
                    installId: cachedInstall.installId,
                    nextSequenceNumber: nextN,
                    lastTaken: cachedInstall.lastTaken,
                    initialDistinctId: cachedInstall.initialDistinctId,
                    currentDistinctId: cachedInstall.currentDistinctId,
                    isTombstoned: cachedInstall.isTombstoned,
                    personGeneration: cachedInstall.personGeneration
                )
            }

            let batch = PreparedSyncBatch(
                install: nextInstall,
                state: cachedState,
                items: items,
                itemOutboxSequences: itemOutboxSequences,
                targetDistinctId: targetDistinctId,
                containsIdentityChange: containsIdentity,
                containsNux: containsNux,
                hasIdentityChangeAfterBatch: hasIdentityAfter
            )
            return (.ready(batch), nextInstall)
        }
        cachedInstall = result.1
        return result.0
    }

    // MARK: - Atomic Response Commit, Acknowledgement, & Fallback Promotion

    /// Atomically commits a `POST /v1/sync` response to cached state AND acknowledges all
    /// `outbox_log` rows with `wire_n <= response.taken` in a single SQLite transaction.
    /// Returns the updated snapshot along with the number of `event` items newly acknowledged.
    @discardableResult
    package func applySyncResponseAndAcknowledge(
        _ response: SyncResponse,
        installId: UUID,
        sentHave: [HeldCopy],
        omittedHave: Bool,
        sentPublishedTag: String?,
        wasOpen: Bool
    ) throws -> (snapshot: SyncStateSnapshot, acknowledgedEventCount: Int) {
        ensureHydratedPublishedVerified()
        let db = try requireDB()
        try assertActive(expectedInstallId: installId, expectedDistinctIds: nil)
        let verifiedPublished = response.published.map {
            Self.filterVerifiedPublished(
                $0,
                defaultEnvironment: defaultPublicationEnvironment,
                trustRoots: publicationTrustRoots
            )
        }
        let (nextInstall, nextState, nextAnswersSeq, nextRecordsSeq, ackedEvents): (SyncInstallState, SyncStateSnapshot, UInt64, UInt64, Int) = try inTransaction(db) {
            try assertActive(expectedInstallId: installId, expectedDistinctIds: nil)

            // 1. Count and acknowledge sync items <= response.taken and delete rows needing neither lane.
            var countEventsStmt: OpaquePointer?
            try prepare(
                db,
                sql: "SELECT COUNT(*) FROM outbox_log WHERE needs_sync = 1 AND kind = 'event' AND wire_n IS NOT NULL AND wire_n <= ?;",
                stmt: &countEventsStmt
            )
            defer { sqlite3_finalize(countEventsStmt) }
            sqlite3_bind_int64(countEventsStmt, 1, response.taken)
            guard sqlite3_step(countEventsStmt) == SQLITE_ROW else {
                throw sqliteError(db)
            }
            let ackedEventCount = Int(sqlite3_column_int64(countEventsStmt, 0))

            var ackStmt: OpaquePointer?
            try prepare(
                db,
                sql: "UPDATE outbox_log SET needs_sync = 0 WHERE wire_n IS NOT NULL AND wire_n <= ?;",
                stmt: &ackStmt
            )
            defer { sqlite3_finalize(ackStmt) }
            sqlite3_bind_int64(ackStmt, 1, response.taken)
            guard sqlite3_step(ackStmt) == SQLITE_DONE else {
                throw sqliteError(db)
            }
            try execute(db, sql: "DELETE FROM outbox_log WHERE needs_sync = 0 AND needs_edge = 0;")

            let updatedLastTaken = max(cachedInstall.lastTaken, response.taken)
            let updatedNextN = max(cachedInstall.nextSequenceNumber, updatedLastTaken + 1)
            let hasPendingIdentity = try queryExists(
                db,
                sql: "SELECT 1 FROM outbox_log WHERE needs_sync = 1 AND kind IN ('identify', 'reset') LIMIT 1;"
            )
            let updatedCurrentDistinctId = (!hasPendingIdentity && !response.id.isEmpty)
                ? response.id
                : cachedInstall.currentDistinctId

            // 2. Build next SyncStateSnapshot.
            var next = cachedState
            next.installId = installId
            let previousDistinct = cachedState.distinctId ?? cachedInstall.initialDistinctId
            let identityChanged = !IdentityService.utf8Equal(previousDistinct, response.id)
            next.distinctId = response.id
            next.revision = response.revision
            next.heard = response.heard
            if next.lastServerNow == nil || response.now >= next.lastServerNow! {
                next.lastServerNow = response.now
                next.lastServerNowLocalAt = nowProvider()
            }

            var updatedRecordsSeq = nextRecordsSyncSequence
            if let records = response.records {
                next.records = records
                updatedRecordsSeq &+= 1
                next.recordsSyncSequence = .init(updatedRecordsSeq)
            } else if identityChanged {
                next.records = []
                updatedRecordsSeq &+= 1
                next.recordsSyncSequence = .init(updatedRecordsSeq)
            }

            var updatedAnswersSeq = nextAnswersSyncSequence
            if let answers = response.answers {
                next.answers = answers
                next.answersOmittedHave = omittedHave
                if omittedHave {
                    next.answersHave = [:]
                    next.answersPublishedTag = nil
                    next.answersWereOpen = false
                    next.answersSyncSequence = 0
                } else {
                    var haveMap: [String: HeldCopy] = [:]
                    haveMap.reserveCapacity(sentHave.count)
                    for copy in sentHave where haveMap[copy.experience] == nil {
                        haveMap[copy.experience] = copy
                    }
                    next.answersHave = haveMap
                    if let verifiedPublished {
                        next.answersPublishedTag = verifiedPublished.hasDroppedEntries ? nil : verifiedPublished.tag
                    } else {
                        next.answersPublishedTag = sentPublishedTag
                    }
                    next.answersWereOpen = wasOpen
                    updatedAnswersSeq &+= 1
                    next.answersSyncSequence = updatedAnswersSeq
                }
            } else if identityChanged {
                next.answers = [:]
                next.answersHave = [:]
                next.answersOmittedHave = false
                next.answersPublishedTag = nil
                next.answersWereOpen = false
                next.answersSyncSequence = 0
            } else if omittedHave {
                // An omitted-have round that returns a newer revision without `answers` still
                // advances `revision`; mark cached answers stale so the next open round refreshes.
                next.answersOmittedHave = true
                next.answersWereOpen = false
            }

            if var mergedPublished = verifiedPublished {
                if mergedPublished.hasDroppedEntries,
                   let existing = cachedState.published,
                   PrimerBundleSignatureVerifier.utf8Equal(existing.tag, mergedPublished.tag),
                   !existing.experiences.isEmpty {
                    // Preserve independently verified rows for the same tag in their
                    // prior publication order if `/v1/sync` dropped entries, while
                    // keeping the catalog incomplete and withholding validators until
                    // a complete catalog arrives.
                    let incomingEntriesById: [String: SyncPublishedExperience] = Dictionary(
                        mergedPublished.experiences.map { ($0.experience, $0) },
                        uniquingKeysWith: { first, _ in first }
                    )
                    let incomingPubsById: [String: PrimerPublication] = Dictionary(
                        (mergedPublished.verifiedCatalog?.publications ?? []).map { ($0.experienceId, $0) },
                        uniquingKeysWith: { first, _ in first }
                    )
                    let existingPubsById: [String: PrimerPublication] = Dictionary(
                        (existing.verifiedCatalog?.publications ?? []).map { ($0.experienceId, $0) },
                        uniquingKeysWith: { first, _ in first }
                    )
                    var emittedIds = Set<String>()
                    var mergedExperiences: [SyncPublishedExperience] = []
                    var mergedPublications: [PrimerPublication]? = mergedPublished.verifiedCatalog != nil ? [] : nil
                    var carriedOverFromExisting = false

                    for existingEntry in existing.experiences {
                        guard emittedIds.insert(existingEntry.experience).inserted else { continue }
                        if let incomingEntry = incomingEntriesById[existingEntry.experience] {
                            mergedExperiences.append(incomingEntry)
                            if var pubs = mergedPublications, let pub = incomingPubsById[incomingEntry.experience] {
                                pubs.append(pub)
                                mergedPublications = pubs
                            }
                        } else {
                            mergedExperiences.append(existingEntry)
                            carriedOverFromExisting = true
                            if var pubs = mergedPublications, let pub = existingPubsById[existingEntry.experience] {
                                pubs.append(pub)
                                mergedPublications = pubs
                            }
                        }
                    }
                    for incomingEntry in mergedPublished.experiences where emittedIds.insert(incomingEntry.experience).inserted {
                        mergedExperiences.append(incomingEntry)
                        if var pubs = mergedPublications, let pub = incomingPubsById[incomingEntry.experience] {
                            pubs.append(pub)
                            mergedPublications = pubs
                        }
                    }
                    let mergedCatalog: VerifiedPublishedCatalog?
                    if let pubs = mergedPublications,
                       let baseCatalog = mergedPublished.verifiedCatalog,
                       pubs.count == mergedExperiences.count {
                        mergedCatalog = VerifiedPublishedCatalog(
                            publications: pubs,
                            defaultEnvironment: baseCatalog.defaultEnvironment,
                            trustRoots: baseCatalog.trustRoots
                        )
                    } else {
                        mergedCatalog = nil
                    }
                    mergedPublished = SyncPublished(
                        tag: mergedPublished.tag,
                        experiences: mergedExperiences,
                        countedEvents: mergedPublished.countedEvents,
                        sdkCustomData: mergedPublished.sdkCustomData,
                        assetBaseUrl: mergedPublished.assetBaseUrl,
                        hasDroppedEntries: true,
                        isProvisional: existing.isProvisional && carriedOverFromExisting,
                        isFromOrigin: true,
                        verifiedCatalog: mergedCatalog
                    )
                } else {
                    mergedPublished = SyncPublished(
                        tag: mergedPublished.tag,
                        experiences: mergedPublished.experiences,
                        countedEvents: mergedPublished.countedEvents,
                        sdkCustomData: mergedPublished.sdkCustomData,
                        assetBaseUrl: mergedPublished.assetBaseUrl,
                        hasDroppedEntries: mergedPublished.hasDroppedEntries,
                        isProvisional: false,
                        isFromOrigin: true,
                        verifiedCatalog: mergedPublished.verifiedCatalog
                    )
                }
                if mergedPublished.hasDroppedEntries || cachedState.published?.tag != mergedPublished.tag {
                    next.publishedETag = nil
                }
                if mergedPublished.hasDroppedEntries, next.answersPublishedTag == mergedPublished.tag {
                    next.answersPublishedTag = nil
                }
                next.published = mergedPublished
                next.publishedSchemaVersion = SyncStateSnapshot.currentPublishedSchemaVersion
                next.verifiedTrustRootFingerprint = trustRootFingerprint
                next.preserveCachedDisksUntilSync = false
            } else if let sentTag = sentPublishedTag,
                      let existing = cachedState.published,
                      !existing.isFromOrigin,
                      PrimerBundleSignatureVerifier.utf8Equal(existing.tag, sentTag) {
                // Origin omitted `published` because our sent Edge tag is still current:
                // mark the cached catalog as origin-confirmed so a delayed Edge response
                // can never overwrite an origin-confirmed empty catalog.
                next.published = SyncPublished(
                    tag: existing.tag,
                    experiences: existing.experiences,
                    countedEvents: existing.countedEvents,
                    sdkCustomData: existing.sdkCustomData,
                    assetBaseUrl: existing.assetBaseUrl,
                    hasDroppedEntries: existing.hasDroppedEntries,
                    isProvisional: false,
                    isFromOrigin: true,
                    verifiedCatalog: existing.verifiedCatalog
                )
                next.verifiedTrustRootFingerprint = trustRootFingerprint
                next.preserveCachedDisksUntilSync = false
            }

            if let incomingFacts = response.facts {
                if identityChanged || next.pendingRegionFactsReset || next.facts == nil
                    || incomingFacts.revision >= next.facts!.revision
                {
                    next.facts = incomingFacts
                    next.pendingRegionFactsReset = false
                }
            } else if identityChanged {
                next.facts = nil
            }

            if let homeURL = response.homeURL {
                next.home = homeURL
            }
            if let assetBaseURL = response.assetBaseURL {
                next.assetBaseUrl = assetBaseURL
            } else if let publishedAssetBase = response.published?.assetBaseUrl.flatMap(SyncEndpoints.validatedOrigin) {
                next.assetBaseUrl = publishedAssetBase
            }
            if let runtimeId = response.platformRuntimeIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
               !runtimeId.isEmpty {
                next.platformRuntimeIdentifier = runtimeId
            } else {
                next.platformRuntimeIdentifier = nil
            }
            next.migration = response.migration
            next.migrationDistinctId = response.migration == nil ? nil : response.id

            // 3. Persist install_meta + state_json in the same transaction.
            let stateData = try encodeJSON(next)
            var metaStmt: OpaquePointer?
            try prepare(
                db,
                sql: """
                    UPDATE install_meta
                    SET last_taken = ?, next_n = ?, current_distinct_id = ?, state_json = ?
                    WHERE id = 1;
                    """,
                stmt: &metaStmt
            )
            defer { sqlite3_finalize(metaStmt) }
            sqlite3_bind_int64(metaStmt, 1, updatedLastTaken)
            sqlite3_bind_int64(metaStmt, 2, updatedNextN)
            bindText(metaStmt, index: 3, value: updatedCurrentDistinctId)
            bindBlob(metaStmt, index: 4, data: stateData)
            guard sqlite3_step(metaStmt) == SQLITE_DONE else {
                throw sqliteError(db)
            }

            let installAfter = SyncInstallState(
                installId: cachedInstall.installId,
                nextSequenceNumber: updatedNextN,
                lastTaken: updatedLastTaken,
                initialDistinctId: cachedInstall.initialDistinctId,
                currentDistinctId: updatedCurrentDistinctId,
                isTombstoned: false,
                personGeneration: cachedInstall.personGeneration
            )
            return (installAfter, next, updatedAnswersSeq, updatedRecordsSeq, ackedEventCount)
        }
        cachedInstall = nextInstall
        let committedState = commitCachedState(nextState)
        nextAnswersSyncSequence = nextAnswersSeq
        nextRecordsSyncSequence = nextRecordsSeq
        return (committedState, ackedEvents)
    }

    /// Acknowledges items up to `taken` after a `409` gap error without overwriting cached state.
    /// If the acknowledged range retires an `identify`/`reset` mutation, advances cached server
    /// identity to that mutation's target and invalidates revision/facts/records/answers so the
    /// retry targets the correct person.
    /// Returns `true` if remaining sync items are contiguous starting at `taken + 1` (or empty).
    package func acknowledgeGap(through taken: Int64, installId: UUID) throws -> Bool {
        ensureHydratedPublishedVerified()
        let db = try requireDB()
        let (isContiguous, nextInstall, nextState, updatedRecordsSeq): (Bool, SyncInstallState, SyncStateSnapshot?, UInt64) = try inTransaction(db) {
            try assertActive(expectedInstallId: installId, expectedDistinctIds: nil)

            // Inspect the last acknowledged identity mutation (if any) before deleting rows <= taken.
            var lastIdentityStmt: OpaquePointer?
            try prepare(
                db,
                sql: """
                    SELECT sync_payload_json
                    FROM outbox_log
                    WHERE needs_sync = 1 AND kind IN ('identify', 'reset')
                      AND wire_n IS NOT NULL AND wire_n <= ?
                    ORDER BY wire_n DESC
                    LIMIT 1;
                    """,
                stmt: &lastIdentityStmt
            )
            defer { sqlite3_finalize(lastIdentityStmt) }
            sqlite3_bind_int64(lastIdentityStmt, 1, taken)
            var retiredIdentityTarget: String?
            if sqlite3_step(lastIdentityStmt) == SQLITE_ROW {
                let data = readBlob(lastIdentityStmt, column: 0)
                if let payload = try? decode(SyncItemPayload.self, from: data) {
                    retiredIdentityTarget = payload.identityTarget
                }
            }

            var ackStmt: OpaquePointer?
            try prepare(
                db,
                sql: "UPDATE outbox_log SET needs_sync = 0 WHERE wire_n IS NOT NULL AND wire_n <= ?;",
                stmt: &ackStmt
            )
            defer { sqlite3_finalize(ackStmt) }
            sqlite3_bind_int64(ackStmt, 1, taken)
            guard sqlite3_step(ackStmt) == SQLITE_DONE else {
                throw sqliteError(db)
            }
            try execute(db, sql: "DELETE FROM outbox_log WHERE needs_sync = 0 AND needs_edge = 0;")

            let updatedLastTaken = max(cachedInstall.lastTaken, taken)
            let updatedNextN = max(cachedInstall.nextSequenceNumber, updatedLastTaken + 1)

            var updatedState: SyncStateSnapshot?
            var updatedRecordsSeq = nextRecordsSyncSequence
            if let retiredIdentityTarget, !IdentityService.utf8Equal(retiredIdentityTarget, cachedState.distinctId) {
                var next = cachedState
                next.distinctId = retiredIdentityTarget
                next.revision = nil
                next.records = []
                next.answers = [:]
                next.answersHave = [:]
                next.answersOmittedHave = false
                next.answersPublishedTag = nil
                next.answersWereOpen = false
                next.answersSyncSequence = 0
                updatedRecordsSeq &+= 1
                next.recordsSyncSequence = .init(updatedRecordsSeq)
                next.facts = nil
                updatedState = next
                let stateData = try encodeJSON(next)
                var metaStmt: OpaquePointer?
                try prepare(
                    db,
                    sql: "UPDATE install_meta SET last_taken = ?, next_n = ?, state_json = ? WHERE id = 1;",
                    stmt: &metaStmt
                )
                defer { sqlite3_finalize(metaStmt) }
                sqlite3_bind_int64(metaStmt, 1, updatedLastTaken)
                sqlite3_bind_int64(metaStmt, 2, updatedNextN)
                bindBlob(metaStmt, index: 3, data: stateData)
                guard sqlite3_step(metaStmt) == SQLITE_DONE else {
                    throw sqliteError(db)
                }
            } else {
                var metaStmt: OpaquePointer?
                try prepare(
                    db,
                    sql: "UPDATE install_meta SET last_taken = ?, next_n = ? WHERE id = 1;",
                    stmt: &metaStmt
                )
                defer { sqlite3_finalize(metaStmt) }
                sqlite3_bind_int64(metaStmt, 1, updatedLastTaken)
                sqlite3_bind_int64(metaStmt, 2, updatedNextN)
                guard sqlite3_step(metaStmt) == SQLITE_DONE else {
                    throw sqliteError(db)
                }
            }

            let installAfter = SyncInstallState(
                installId: cachedInstall.installId,
                nextSequenceNumber: updatedNextN,
                lastTaken: updatedLastTaken,
                initialDistinctId: cachedInstall.initialDistinctId,
                currentDistinctId: cachedInstall.currentDistinctId,
                isTombstoned: false,
                personGeneration: cachedInstall.personGeneration
            )

            // Check contiguity of the lowest remaining already-assigned wire_n (if any).
            var minStmt: OpaquePointer?
            try prepare(
                db,
                sql: "SELECT MIN(wire_n) FROM outbox_log WHERE needs_sync = 1 AND wire_n IS NOT NULL;",
                stmt: &minStmt
            )
            defer { sqlite3_finalize(minStmt) }
            guard sqlite3_step(minStmt) == SQLITE_ROW else {
                throw sqliteError(db)
            }
            if sqlite3_column_type(minStmt, 0) == SQLITE_NULL {
                return (true, installAfter, updatedState, updatedRecordsSeq)
            }
            let minWireN = sqlite3_column_int64(minStmt, 0)
            return (minWireN == updatedLastTaken + 1, installAfter, updatedState, updatedRecordsSeq)
        }
        cachedInstall = nextInstall
        if let nextState {
            _ = commitCachedState(nextState)
            nextRecordsSyncSequence = updatedRecordsSeq
        }
        return isContiguous
    }

    package func acknowledgeEdgeEvents(sequences: [Int64], installId: UUID) throws {
        guard !sequences.isEmpty else { return }
        let db = try requireDB()
        try inTransaction(db) {
            guard cachedInstall.installId == installId else { return }
            var stmt: OpaquePointer?
            try prepare(db, sql: "UPDATE outbox_log SET needs_edge = 0 WHERE seq = ?;", stmt: &stmt)
            defer { sqlite3_finalize(stmt) }
            for seq in sequences {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_int64(stmt, 1, seq)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw sqliteError(db)
                }
            }
            try execute(db, sql: "DELETE FROM outbox_log WHERE needs_sync = 0 AND needs_edge = 0;")
        }
    }

    /// Reconciles unclassified or newly-counted pending `edge` events against `cachedState.published`.
    /// Only promotes events whose capture `distinct_id` still matches the install's sync timeline
    /// at their position (never promoting an old person's event into a new person's sync stream).
    @discardableResult
    package func reconcileEdgeEventsWithPublished() throws -> Int {
        ensureHydratedPublishedVerified()
        guard let published = cachedState.published else { return 0 }
        let counted = Set(published.countedEvents)
        let db = try requireDB()
        return try inTransaction(db) {
            try reconcileEdgeEventsLocked(db: db, counted: counted)
        }
    }

    @discardableResult
    private func reconcileEdgeEventsLocked(db: OpaquePointer, counted: Set<String>) throws -> Int {
        let identityTimeline = try loadPendingIdentityTimelineLocked(db: db)

        var selectStmt: OpaquePointer?
        try prepare(
            db,
            sql: """
                SELECT seq, event_name, distinct_id, classified
                FROM outbox_log
                WHERE needs_edge = 1 AND needs_sync = 0 AND wire_n IS NULL
                ORDER BY seq ASC;
                """,
            stmt: &selectStmt
        )
        defer { sqlite3_finalize(selectStmt) }

        var promoteSeqs: [Int64] = []
        var markClassifiedSeqs: [Int64] = []
        while true {
            let step = sqlite3_step(selectStmt)
            if step == SQLITE_ROW {
                let seq = sqlite3_column_int64(selectStmt, 0)
                let eventName = readText(selectStmt, column: 1)
                let captureDistinctId = readText(selectStmt, column: 2)
                let classified = sqlite3_column_int(selectStmt, 3) != 0
                let expectedAtSeq = distinctIdAtSyncPosition(
                    seq: seq,
                    timeline: identityTimeline
                )
                if counted.contains(eventName), IdentityService.utf8Equal(captureDistinctId, expectedAtSeq) {
                    promoteSeqs.append(seq)
                } else if !classified {
                    markClassifiedSeqs.append(seq)
                }
            } else if step == SQLITE_DONE {
                break
            } else {
                throw sqliteError(db)
            }
        }

        if !promoteSeqs.isEmpty {
            var promoteStmt: OpaquePointer?
            try prepare(
                db,
                sql: "UPDATE outbox_log SET needs_sync = 1, edge_sent = 1, classified = 1 WHERE seq = ?;",
                stmt: &promoteStmt
            )
            defer { sqlite3_finalize(promoteStmt) }
            for seq in promoteSeqs {
                sqlite3_reset(promoteStmt)
                sqlite3_clear_bindings(promoteStmt)
                sqlite3_bind_int64(promoteStmt, 1, seq)
                guard sqlite3_step(promoteStmt) == SQLITE_DONE else {
                    throw sqliteError(db)
                }
            }
        }
        if !markClassifiedSeqs.isEmpty {
            var classifyStmt: OpaquePointer?
            try prepare(
                db,
                sql: "UPDATE outbox_log SET classified = 1 WHERE seq = ?;",
                stmt: &classifyStmt
            )
            defer { sqlite3_finalize(classifyStmt) }
            for seq in markClassifiedSeqs {
                sqlite3_reset(classifyStmt)
                sqlite3_clear_bindings(classifyStmt)
                sqlite3_bind_int64(classifyStmt, 1, seq)
                guard sqlite3_step(classifyStmt) == SQLITE_DONE else {
                    throw sqliteError(db)
                }
            }
        }
        return promoteSeqs.count
    }

    /// Promotes pending `needs_edge = 1` events into `/v1/sync` (`edge_sent = 0`) when
    /// `POST /v1/events` returns `404` and atomically switches the store into single-lane mode.
    ///
    /// - Preserves capture identity: any stale Edge event from a prior person whose identity has
    ///   already moved on in `/v1/sync` is retired rather than attributed to the new person.
    /// - Never double-counts rows that already received a `wire_n` (`edge_sent = 1`): retires their
    ///   Edge copy without inserting a duplicate sync item.
    @discardableResult
    package func promoteAllEdgeEventsToSync(installId: UUID) throws -> Int {
        let db = try requireDB()
        let promoted: Int = try inTransaction(db) {
            try assertActive(expectedInstallId: installId, expectedDistinctIds: nil)

            let identityTimeline = try loadPendingIdentityTimelineLocked(db: db)

            // 1. Inspect `wire_n IS NULL` edge rows and promote only those matching the sync
            //    timeline's active identity; drop stale cross-identity rows instead of misattributing.
            var selectStmt: OpaquePointer?
            try prepare(
                db,
                sql: "SELECT seq, distinct_id FROM outbox_log WHERE needs_edge = 1 AND wire_n IS NULL ORDER BY seq ASC;",
                stmt: &selectStmt
            )
            defer { sqlite3_finalize(selectStmt) }

            var promoteSeqs: [Int64] = []
            var dropEdgeSeqs: [Int64] = []
            while true {
                let step = sqlite3_step(selectStmt)
                if step == SQLITE_ROW {
                    let seq = sqlite3_column_int64(selectStmt, 0)
                    let captureDistinctId = readText(selectStmt, column: 1)
                    let expectedAtSeq = distinctIdAtSyncPosition(
                        seq: seq,
                        timeline: identityTimeline
                    )
                    if IdentityService.utf8Equal(captureDistinctId, expectedAtSeq) {
                        promoteSeqs.append(seq)
                    } else {
                        dropEdgeSeqs.append(seq)
                    }
                } else if step == SQLITE_DONE {
                    break
                } else {
                    throw sqliteError(db)
                }
            }

            if !promoteSeqs.isEmpty {
                var promoteStmt: OpaquePointer?
                try prepare(
                    db,
                    sql: "UPDATE outbox_log SET needs_sync = 1, needs_edge = 0, edge_sent = 0, classified = 1 WHERE seq = ?;",
                    stmt: &promoteStmt
                )
                defer { sqlite3_finalize(promoteStmt) }
                for seq in promoteSeqs {
                    sqlite3_reset(promoteStmt)
                    sqlite3_clear_bindings(promoteStmt)
                    sqlite3_bind_int64(promoteStmt, 1, seq)
                    guard sqlite3_step(promoteStmt) == SQLITE_DONE else {
                        throw sqliteError(db)
                    }
                }
            }
            if !dropEdgeSeqs.isEmpty {
                var dropStmt: OpaquePointer?
                try prepare(db, sql: "UPDATE outbox_log SET needs_edge = 0, classified = 1 WHERE seq = ?;", stmt: &dropStmt)
                defer { sqlite3_finalize(dropStmt) }
                for seq in dropEdgeSeqs {
                    sqlite3_reset(dropStmt)
                    sqlite3_clear_bindings(dropStmt)
                    sqlite3_bind_int64(dropStmt, 1, seq)
                    guard sqlite3_step(dropStmt) == SQLITE_DONE else {
                        throw sqliteError(db)
                    }
                }
            }

            // 2. Retire Edge copies of already-numbered (`wire_n IS NOT NULL`) rows without
            //    inserting duplicates (they were already queued or acknowledged on `/v1/sync`).
            try execute(db, sql: "UPDATE outbox_log SET needs_edge = 0 WHERE needs_edge = 1 AND wire_n IS NOT NULL;")
            try execute(db, sql: "DELETE FROM outbox_log WHERE needs_sync = 0 AND needs_edge = 0;")

            return promoteSeqs.count
        }
        singleLaneFallbackActive = true
        return promoted
    }

    private func loadPendingIdentityTimelineLocked(db: OpaquePointer) throws -> [(seq: Int64, hasWireN: Bool, distinctId: String)] {
        var stmt: OpaquePointer?
        try prepare(
            db,
            sql: """
                SELECT seq, wire_n IS NOT NULL, sync_payload_json
                FROM outbox_log
                WHERE needs_sync = 1 AND kind IN ('identify', 'reset')
                ORDER BY CASE WHEN wire_n IS NOT NULL THEN 0 ELSE 1 END, wire_n ASC, seq ASC;
                """,
            stmt: &stmt
        )
        defer { sqlite3_finalize(stmt) }
        var timeline: [(seq: Int64, hasWireN: Bool, distinctId: String)] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_ROW {
                let seq = sqlite3_column_int64(stmt, 0)
                let hasWireN = sqlite3_column_int(stmt, 1) != 0
                let data = readBlob(stmt, column: 2)
                if let payload = try? decode(SyncItemPayload.self, from: data),
                   let target = payload.identityTarget
                {
                    timeline.append((seq, hasWireN, target))
                }
            } else if step == SQLITE_DONE {
                return timeline
            } else {
                throw sqliteError(db)
            }
        }
    }

    /// Computes the server's active distinct ID at the point where a newly-promoted (`wire_n IS NULL`)
    /// row at `seq` will execute on `/v1/sync`. Every already-numbered identity mutation (`hasWireN`)
    /// executes before all un-numbered rows, followed by un-numbered identity mutations with `< seq`.
    private func distinctIdAtSyncPosition(
        seq: Int64,
        timeline: [(seq: Int64, hasWireN: Bool, distinctId: String)]
    ) -> String {
        var active = cachedState.distinctId ?? cachedInstall.initialDistinctId
        for entry in timeline {
            if entry.hasWireN || entry.seq < seq {
                active = entry.distinctId
            } else {
                break
            }
        }
        return active
    }

    // MARK: - Facts, Published, & Home Updates

    @discardableResult
    package func applyFacts(
        _ facts: SyncFacts?,
        serverNow: Date,
        installId: UUID
    ) throws -> (snapshot: SyncStateSnapshot, didUpdate: Bool) {
        ensureHydratedPublishedVerified()
        let db = try requireDB()
        let result: (SyncStateSnapshot, Bool) = try inTransaction(db) {
            try assertActive(expectedInstallId: installId, expectedDistinctIds: nil)
            var next = cachedState
            next.installId = installId
            if next.lastServerNow == nil || serverNow >= next.lastServerNow! {
                next.lastServerNow = serverNow
                next.lastServerNowLocalAt = nowProvider()
            }

            var didUpdate = false
            if let facts {
                if next.pendingRegionFactsReset || next.facts == nil || facts.revision >= next.facts!.revision {
                    next.facts = facts
                    next.pendingRegionFactsReset = false
                    didUpdate = true
                }
            }
            try persistStateLocked(db: db, state: next)
            return (next, didUpdate)
        }
        let committed = commitCachedState(result.0)
        return (committed, result.1)
    }

    private func mergeEdgeCountedEventsIfNeeded(
        existing: SyncPublished,
        incomingCounted: [String],
        installId: UUID,
        db: OpaquePointer
    ) throws -> (snapshot: SyncStateSnapshot, didApply: Bool) {
        guard !incomingCounted.isEmpty else {
            return (cachedState, false)
        }
        var mergedCounted = existing.countedEvents
        var seen = Set(mergedCounted)
        var addedAny = false
        for name in incomingCounted where seen.insert(name).inserted {
            mergedCounted.append(name)
            addedAny = true
        }
        guard addedAny else {
            return (cachedState, false)
        }
        let updatedPublished = SyncPublished(
            tag: existing.tag,
            experiences: existing.experiences,
            countedEvents: mergedCounted,
            sdkCustomData: existing.sdkCustomData,
            assetBaseUrl: existing.assetBaseUrl,
            hasDroppedEntries: true,
            isProvisional: true,
            isFromOrigin: existing.isFromOrigin,
            verifiedCatalog: existing.verifiedCatalog
        )
        let next: SyncStateSnapshot = try inTransaction(db) {
            try assertActive(expectedInstallId: installId, expectedDistinctIds: nil)
            var next = cachedState
            next.published = updatedPublished
            next.publishedETag = nil
            try persistStateLocked(db: db, state: next)
            _ = try reconcileEdgeEventsLocked(db: db, counted: Set(mergedCounted))
            return next
        }
        return (commitCachedState(next), true)
    }

    /// Atomically installs `published` only if the store does not yet hold a usable
    /// catalog (`published?.hasUsableCatalog != true`), verifying signatures before
    /// acquiring the SQLite write lock. Allows startup Edge warming to commit without
    /// waiting behind a slow origin `/v1/sync`.
    package func applyPublishedIfEmpty(
        _ published: SyncPublished,
        etag: String?,
        installId: UUID
    ) throws -> (snapshot: SyncStateSnapshot, didApply: Bool) {
        ensureHydratedPublishedVerified()
        let db = try requireDB()
        try assertActive(expectedInstallId: installId, expectedDistinctIds: nil)
        let existingUnconfirmedEmptyEdge = (cachedState.published?.isFromOrigin == false)
            && cachedState.published?.experiences.isEmpty == true
            && cachedState.published?.countedEvents.isEmpty == true
            && cachedState.published?.sdkCustomData == nil
        if cachedState.published?.hasUsableCatalog == true && !existingUnconfirmedEmptyEdge {
            // Startup overwrite protection: keep the installed catalog, but when both
            // responses came from Edge (`!existing.isFromOrigin`), atomically union any
            // newly counted event names AND promote pending Edge events in the same
            // SQLite transaction so an in-flight `/v1/events` ack never deletes them.
            if let existing = cachedState.published, !existing.isFromOrigin {
                return try mergeEdgeCountedEventsIfNeeded(
                    existing: existing,
                    incomingCounted: published.countedEvents,
                    installId: installId,
                    db: db
                )
            }
            return (cachedState, false)
        }
        let preserveIncompleteIfEmpty = (cachedState.published?.hasDroppedEntries == true)
            || cachedState.preserveCachedDisksUntilSync
        let verifiedPublished = Self.filterVerifiedPublished(
            published,
            defaultEnvironment: defaultPublicationEnvironment,
            trustRoots: publicationTrustRoots
        )
        if existingUnconfirmedEmptyEdge
            && verifiedPublished.experiences.isEmpty
            && verifiedPublished.countedEvents.isEmpty
            && verifiedPublished.sdkCustomData == nil {
            return (cachedState, false)
        }
        let finalPublished: SyncPublished
        if preserveIncompleteIfEmpty {
            if verifiedPublished.experiences.isEmpty, let existing = cachedState.published {
                if !existing.isFromOrigin || existing.hasDroppedEntries {
                    return try mergeEdgeCountedEventsIfNeeded(
                        existing: existing,
                        incomingCounted: verifiedPublished.countedEvents,
                        installId: installId,
                        db: db
                    )
                }
                return (cachedState, false)
            }
            var mergedCounted = cachedState.published?.countedEvents ?? []
            var seenCounted = Set(mergedCounted)
            for name in verifiedPublished.countedEvents where seenCounted.insert(name).inserted {
                mergedCounted.append(name)
            }
            finalPublished = SyncPublished(
                tag: verifiedPublished.tag,
                experiences: verifiedPublished.experiences,
                countedEvents: mergedCounted,
                sdkCustomData: verifiedPublished.sdkCustomData,
                assetBaseUrl: verifiedPublished.assetBaseUrl,
                hasDroppedEntries: true,
                isProvisional: true,
                verifiedCatalog: verifiedPublished.verifiedCatalog
            )
        } else {
            finalPublished = verifiedPublished
        }
        let next: SyncStateSnapshot = try inTransaction(db) {
            try assertActive(expectedInstallId: installId, expectedDistinctIds: nil)
            var next = cachedState
            next.installId = installId
            next.published = finalPublished
            next.publishedSchemaVersion = SyncStateSnapshot.currentPublishedSchemaVersion
            next.verifiedTrustRootFingerprint = trustRootFingerprint
            next.publishedETag = finalPublished.hasDroppedEntries ? nil : (etag ?? finalPublished.tag)
            if finalPublished.hasDroppedEntries, next.answersPublishedTag == finalPublished.tag {
                next.answersPublishedTag = nil
            }
            if let assetBase = finalPublished.assetBaseUrl.flatMap(SyncEndpoints.validatedOrigin) {
                next.assetBaseUrl = assetBase
            }
            try persistStateLocked(db: db, state: next)
            _ = try reconcileEdgeEventsLocked(db: db, counted: Set(finalPublished.countedEvents))
            return next
        }
        return (commitCachedState(next), true)
    }

    @discardableResult
    package func applyPublished(
        _ published: SyncPublished,
        etag: String?,
        installId: UUID,
        preserveIncompleteIfEmpty: Bool = false
    ) throws -> SyncStateSnapshot {
        ensureHydratedPublishedVerified()
        let db = try requireDB()
        try assertActive(expectedInstallId: installId, expectedDistinctIds: nil)
        let verifiedPublished = Self.filterVerifiedPublished(
            published,
            defaultEnvironment: defaultPublicationEnvironment,
            trustRoots: publicationTrustRoots
        )
        let finalPublished: SyncPublished
        if preserveIncompleteIfEmpty {
            if verifiedPublished.experiences.isEmpty {
                return cachedState
            }
            // Keep an unconfirmed Edge fallback provisional (`hasDroppedEntries = true`,
            // `isProvisional = true`, no cached ETag) and preserve any existing sync
            // `countedEvents` so Edge recovery never misroutes sync-counted events or
            // authorizes pruning newer on-disk sessions until `/v1/sync` confirms.
            var mergedCounted = cachedState.published?.countedEvents ?? []
            var seenCounted = Set(mergedCounted)
            for name in verifiedPublished.countedEvents where seenCounted.insert(name).inserted {
                mergedCounted.append(name)
            }
            finalPublished = SyncPublished(
                tag: verifiedPublished.tag,
                experiences: verifiedPublished.experiences,
                countedEvents: mergedCounted,
                sdkCustomData: verifiedPublished.sdkCustomData,
                assetBaseUrl: verifiedPublished.assetBaseUrl,
                hasDroppedEntries: true,
                isProvisional: true,
                verifiedCatalog: verifiedPublished.verifiedCatalog
            )
        } else {
            finalPublished = verifiedPublished
        }
        let next: SyncStateSnapshot = try inTransaction(db) {
            try assertActive(expectedInstallId: installId, expectedDistinctIds: nil)
            var next = cachedState
            next.installId = installId
            next.published = finalPublished
            next.publishedSchemaVersion = SyncStateSnapshot.currentPublishedSchemaVersion
            next.verifiedTrustRootFingerprint = trustRootFingerprint
            next.publishedETag = finalPublished.hasDroppedEntries ? nil : (etag ?? finalPublished.tag)
            if finalPublished.hasDroppedEntries, next.answersPublishedTag == finalPublished.tag {
                next.answersPublishedTag = nil
            }
            if let assetBase = finalPublished.assetBaseUrl.flatMap(SyncEndpoints.validatedOrigin) {
                next.assetBaseUrl = assetBase
            }
            try persistStateLocked(db: db, state: next)
            _ = try reconcileEdgeEventsLocked(db: db, counted: Set(finalPublished.countedEvents))
            return next
        }
        return commitCachedState(next)
    }

    @discardableResult
    package func setHome(_ home: URL, installId: UUID) throws -> (snapshot: SyncStateSnapshot, didChange: Bool) {
        ensureHydratedPublishedVerified()
        let db = try requireDB()
        let result: (SyncStateSnapshot, Bool, UInt64) = try inTransaction(db) {
            try assertActive(expectedInstallId: installId, expectedDistinctIds: nil)
            var next = cachedState
            next.installId = installId
            let changed = next.home != home
            var updatedRecordsSeq = nextRecordsSyncSequence
            if changed {
                next.home = home
                next.pendingRegionFactsReset = true
                next.revision = nil
                next.records = []
                next.answers = [:]
                next.answersHave = [:]
                next.answersOmittedHave = false
                next.answersPublishedTag = nil
                next.answersWereOpen = false
                next.answersSyncSequence = 0
                updatedRecordsSeq &+= 1
                next.recordsSyncSequence = .init(updatedRecordsSeq)
                try persistStateLocked(db: db, state: next)
            }
            return (next, changed, updatedRecordsSeq)
        }
        if result.1 {
            let committed = commitCachedState(result.0)
            nextRecordsSyncSequence = result.2
            return (committed, true)
        }
        return (result.0, result.1)
    }

    // MARK: - Atomic 410 Gone & Install Reset

    @discardableResult
    package func markTombstoned(ifInstallId expectedInstallId: UUID? = nil) throws -> SyncStateSnapshot? {
        let db = try requireDB()
        let result: (SyncInstallState, SyncStateSnapshot)? = try inTransaction(db) {
            if let expectedInstallId, cachedInstall.installId != expectedInstallId {
                return nil
            }
            try execute(db, sql: "DELETE FROM outbox_log;")
            try execute(db, sql: "DELETE FROM nux_report_dedup;")
            try execute(db, sql: "DELETE FROM nux_captured_tracks;")
            let wiped = SyncStateSnapshot(installId: cachedInstall.installId, isTombstoned: true)
            let stateData = try encodeJSON(wiped)
            var stmt: OpaquePointer?
            try prepare(
                db,
                sql: "UPDATE install_meta SET tombstoned = 1, state_json = ? WHERE id = 1;",
                stmt: &stmt
            )
            defer { sqlite3_finalize(stmt) }
            bindBlob(stmt, index: 1, data: stateData)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw sqliteError(db)
            }
            let nextInstall = SyncInstallState(
                installId: cachedInstall.installId,
                nextSequenceNumber: cachedInstall.nextSequenceNumber,
                lastTaken: cachedInstall.lastTaken,
                initialDistinctId: cachedInstall.initialDistinctId,
                currentDistinctId: cachedInstall.currentDistinctId,
                isTombstoned: true,
                personGeneration: cachedInstall.personGeneration
            )
            return (nextInstall, wiped)
        }
        if let result {
            pendingHydrationReverify = nil
            cachedInstall = result.0
            return commitCachedState(result.1)
        }
        return nil
    }

    @discardableResult
    package func resetInstall(
        newDistinctId: String,
        newInstallId: UUID = UUID.v7()
    ) throws -> (install: SyncInstallState, state: SyncStateSnapshot) {
        let db = try requireDB()
        let result: (SyncInstallState, SyncStateSnapshot) = try inTransaction(db) {
            try execute(db, sql: "DELETE FROM outbox_log;")
            try execute(db, sql: "DELETE FROM nux_report_dedup;")
            try execute(db, sql: "DELETE FROM nux_captured_tracks;")

            let nextGeneration = cachedInstall.personGeneration &+ 1
            let freshInstall = SyncInstallState(
                installId: newInstallId,
                nextSequenceNumber: 1,
                lastTaken: 0,
                initialDistinctId: newDistinctId,
                currentDistinctId: newDistinctId,
                isTombstoned: false,
                personGeneration: nextGeneration
            )
            let freshState = SyncStateSnapshot(installId: newInstallId, isTombstoned: false)
            let stateData = try encodeJSON(freshState)

            var stmt: OpaquePointer?
            try prepare(
                db,
                sql: """
                    UPDATE install_meta
                    SET install_id = ?,
                        next_n = 1,
                        last_taken = 0,
                        initial_distinct_id = ?,
                        current_distinct_id = ?,
                        tombstoned = 0,
                        person_generation = ?,
                        state_json = ?
                    WHERE id = 1;
                    """,
                stmt: &stmt
            )
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: newInstallId.uuidString.lowercased())
            bindText(stmt, index: 2, value: newDistinctId)
            bindText(stmt, index: 3, value: newDistinctId)
            sqlite3_bind_int64(stmt, 4, Int64(bitPattern: nextGeneration))
            bindBlob(stmt, index: 5, data: stateData)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw sqliteError(db)
            }
            return (freshInstall, freshState)
        }
        pendingHydrationReverify = nil
        cachedInstall = result.0
        let committed = commitCachedState(result.1)
        return (result.0, committed)
    }

    /// Runs deferred Ed25519 verification for oversized cached publication catalogs
    /// that exceeded `syncHydrationVerifyLimit` during synchronous hydration.
    private func ensureHydratedPublishedVerified() {
        guard let rawState = pendingHydrationReverify else { return }
        pendingHydrationReverify = nil
        guard let cachedPublished = rawState.published else { return }
        let verified = Self.filterVerifiedPublished(
            cachedPublished,
            defaultEnvironment: defaultPublicationEnvironment,
            trustRoots: publicationTrustRoots
        )
        var sanitized = rawState
        let trustRootRotated = rawState.verifiedTrustRootFingerprint != nil
            && rawState.verifiedTrustRootFingerprint != trustRootFingerprint
        let legacyPublishedSchema = rawState.publishedSchemaVersion < SyncStateSnapshot.currentPublishedSchemaVersion
        let finalPublished: SyncPublished
        if trustRootRotated && !verified.hasDroppedEntries && verified.experiences.isEmpty {
            finalPublished = SyncPublished(
                tag: verified.tag,
                experiences: verified.experiences,
                countedEvents: verified.countedEvents,
                sdkCustomData: verified.sdkCustomData,
                assetBaseUrl: verified.assetBaseUrl,
                hasDroppedEntries: true,
                isProvisional: verified.isProvisional,
                isFromOrigin: verified.isFromOrigin,
                verifiedCatalog: verified.verifiedCatalog
            )
        } else {
            finalPublished = verified
        }
        sanitized.published = finalPublished
        sanitized.verifiedTrustRootFingerprint = trustRootFingerprint
        if finalPublished.hasDroppedEntries || trustRootRotated || legacyPublishedSchema {
            sanitized.publishedETag = nil
            if (finalPublished.hasDroppedEntries || trustRootRotated),
               (sanitized.answersPublishedTag == cachedPublished.tag || trustRootRotated) {
                sanitized.answersPublishedTag = nil
            }
            if finalPublished.hasDroppedEntries {
                sanitized.preserveCachedDisksUntilSync = true
            }
        }
        if cachedPublished.droppedDuringDecode
            || !finalPublished.isByteEqual(to: cachedPublished)
            || sanitized.publishedETag != rawState.publishedETag
            || sanitized.answersPublishedTag != rawState.answersPublishedTag
            || sanitized.preserveCachedDisksUntilSync != rawState.preserveCachedDisksUntilSync
            || sanitized.verifiedTrustRootFingerprint != rawState.verifiedTrustRootFingerprint
        {
            if let db = try? requireDB() {
                try? inTransaction(db) {
                    try persistStateLocked(db: db, state: sanitized)
                }
            }
        }
        _ = commitCachedState(sanitized)
    }

    @discardableResult
    private func commitCachedState(_ state: SyncStateSnapshot) -> SyncStateSnapshot {
        storeCommitVersion &+= 1
        var stamped = state
        stamped.storeCommitVersion = .init(storeCommitVersion)
        cachedState = stamped
        return stamped
    }

    // MARK: - Private Helpers

    private struct RawOutboxRow {
        let seq: Int64
        let kind: String
        let syncPayloadJSON: Data?
        let edgePayloadJSON: Data?
        let wireN: Int64?
        let edgeSent: Bool
        let propertiesAlreadySynced: Bool
    }

    private func assertActive(
        expectedInstallId: UUID?,
        expectedDistinctIds: [String]?
    ) throws {
        if let expectedInstallId, cachedInstall.installId != expectedInstallId {
            throw SyncStoreError.installMismatch
        }
        guard !cachedInstall.isTombstoned else {
            throw SyncStoreError.tombstoned
        }
        if let expectedDistinctIds, !IdentityService.utf8Contains(expectedDistinctIds, cachedInstall.currentDistinctId) {
            throw SyncStoreError.identityMismatch
        }
    }

    private func selectCandidateSyncRowsLocked(db: OpaquePointer, limit: Int) throws -> [RawOutboxRow] {
        var stmt: OpaquePointer?
        try prepare(
            db,
            sql: """
                SELECT seq, kind, sync_payload_json, edge_payload_json, wire_n, edge_sent, properties_already_synced
                FROM outbox_log
                WHERE needs_sync = 1
                ORDER BY CASE WHEN wire_n IS NOT NULL THEN 0 ELSE 1 END, wire_n ASC, seq ASC
                LIMIT ?;
                """,
            stmt: &stmt
        )
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(max(1, limit)))

        var rows: [RawOutboxRow] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_ROW {
                let seq = sqlite3_column_int64(stmt, 0)
                let kind = readText(stmt, column: 1)
                let syncJSON: Data? = sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : readBlob(stmt, column: 2)
                let edgeJSON: Data? = sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : readBlob(stmt, column: 3)
                let wireN: Int64? = sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 4)
                let edgeSent = sqlite3_column_int(stmt, 5) != 0
                let propsSynced = sqlite3_column_int(stmt, 6) != 0
                rows.append(
                    RawOutboxRow(
                        seq: seq,
                        kind: kind,
                        syncPayloadJSON: syncJSON,
                        edgePayloadJSON: edgeJSON,
                        wireN: wireN,
                        edgeSent: edgeSent,
                        propertiesAlreadySynced: propsSynced
                    )
                )
            } else if step == SQLITE_DONE {
                return rows
            } else {
                throw sqliteError(db)
            }
        }
    }

    /// Ensures a single `/v1/sync` batch never crosses an identity boundary:
    /// - If the first row is `identify`/`reset`, stops before any second `identify`/`reset`.
    /// - Otherwise, stops before the first `identify`/`reset`.
    private func sliceAtIdentityBoundary(_ rows: [RawOutboxRow]) -> [RawOutboxRow] {
        guard let first = rows.first else { return [] }
        let startsWithIdentity = first.kind == "identify" || first.kind == "reset"
        var result: [RawOutboxRow] = [first]
        for row in rows.dropFirst() {
            let isIdentity = row.kind == "identify" || row.kind == "reset"
            if isIdentity {
                break
            }
            if startsWithIdentity {
                result.append(row)
            } else {
                result.append(row)
            }
        }
        return result
    }

    private func resolveSyncPayloadLocked(row: RawOutboxRow) throws -> SyncItemPayload {
        if let syncJSON = row.syncPayloadJSON {
            return try decode(SyncItemPayload.self, from: syncJSON)
        }
        guard let edgeJSON = row.edgePayloadJSON else {
            throw SyncStoreError.invalidState("Outbox row \(row.seq) has neither sync nor edge payload")
        }
        let event = try decode(SyncEdgeEvent.self, from: edgeJSON)
        return Self.buildSyncEventPayload(
            from: event,
            edgeSent: row.edgeSent,
            propertiesAlreadySynced: row.propertiesAlreadySynced
        )
    }

    private func hasPendingIdentityMutationOutsideLocked(
        db: OpaquePointer,
        excludingSeqs: Set<Int64>
    ) throws -> Bool {
        var stmt: OpaquePointer?
        try prepare(
            db,
            sql: "SELECT seq FROM outbox_log WHERE needs_sync = 1 AND kind IN ('identify', 'reset');",
            stmt: &stmt
        )
        defer { sqlite3_finalize(stmt) }
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_ROW {
                let seq = sqlite3_column_int64(stmt, 0)
                if !excludingSeqs.contains(seq) {
                    return true
                }
            } else if step == SQLITE_DONE {
                return false
            } else {
                throw sqliteError(db)
            }
        }
    }

    private func isOutboxRowPendingSyncLocked(db: OpaquePointer, seq: Int64) throws -> Bool {
        var stmt: OpaquePointer?
        try prepare(db, sql: "SELECT 1 FROM outbox_log WHERE seq = ? AND needs_sync = 1 LIMIT 1;", stmt: &stmt)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, seq)
        let step = sqlite3_step(stmt)
        if step == SQLITE_ROW { return true }
        if step == SQLITE_DONE { return false }
        throw sqliteError(db)
    }

    private func insertOutboxRowLocked(
        db: OpaquePointer,
        kind: String,
        needsSync: Bool,
        needsEdge: Bool,
        eventId: String?,
        eventName: String?,
        distinctId: String?,
        atEpoch: Double?,
        syncPayloadJSON: Data?,
        edgePayloadJSON: Data?,
        edgeSent: Bool,
        propertiesAlreadySynced: Bool,
        classified: Bool
    ) throws -> Int64 {
        var stmt: OpaquePointer?
        try prepare(
            db,
            sql: """
                INSERT INTO outbox_log (
                    kind, needs_sync, needs_edge, event_id, event_name, distinct_id,
                    at_epoch, sync_payload_json, edge_payload_json, wire_n,
                    edge_sent, properties_already_synced, classified
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?);
                """,
            stmt: &stmt
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: kind)
        sqlite3_bind_int(stmt, 2, needsSync ? 1 : 0)
        sqlite3_bind_int(stmt, 3, needsEdge ? 1 : 0)
        if let eventId { bindText(stmt, index: 4, value: eventId) } else { sqlite3_bind_null(stmt, 4) }
        if let eventName { bindText(stmt, index: 5, value: eventName) } else { sqlite3_bind_null(stmt, 5) }
        if let distinctId { bindText(stmt, index: 6, value: distinctId) } else { sqlite3_bind_null(stmt, 6) }
        if let atEpoch { sqlite3_bind_double(stmt, 7, atEpoch) } else { sqlite3_bind_null(stmt, 7) }
        if let syncPayloadJSON { bindBlob(stmt, index: 8, data: syncPayloadJSON) } else { sqlite3_bind_null(stmt, 8) }
        if let edgePayloadJSON { bindBlob(stmt, index: 9, data: edgePayloadJSON) } else { sqlite3_bind_null(stmt, 9) }
        sqlite3_bind_int(stmt, 10, edgeSent ? 1 : 0)
        sqlite3_bind_int(stmt, 11, propertiesAlreadySynced ? 1 : 0)
        sqlite3_bind_int(stmt, 12, classified ? 1 : 0)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw sqliteError(db)
        }
        return sqlite3_last_insert_rowid(db)
    }

    private func updateCurrentDistinctIdLocked(db: OpaquePointer, distinctId: String) throws -> SyncInstallState {
        // Preserve personGeneration through an anonymous user's first sign-in (matching PrimerExperienceRunner contract);
        // only advance when switching from one already-identified person to a different distinct ID.
        let wasAlreadyIdentified = !IdentityService.utf8Equal(cachedInstall.currentDistinctId, cachedInstall.initialDistinctId)
            && !cachedInstall.currentDistinctId.hasPrefix("$anon_")
        let nextGeneration = (wasAlreadyIdentified && !IdentityService.utf8Equal(cachedInstall.currentDistinctId, distinctId))
            ? (cachedInstall.personGeneration &+ 1)
            : cachedInstall.personGeneration
        var stmt: OpaquePointer?
        try prepare(db, sql: "UPDATE install_meta SET current_distinct_id = ?, person_generation = ? WHERE id = 1;", stmt: &stmt)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: distinctId)
        sqlite3_bind_int64(stmt, 2, Int64(bitPattern: nextGeneration))
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw sqliteError(db)
        }
        return SyncInstallState(
            installId: cachedInstall.installId,
            nextSequenceNumber: cachedInstall.nextSequenceNumber,
            lastTaken: cachedInstall.lastTaken,
            initialDistinctId: cachedInstall.initialDistinctId,
            currentDistinctId: distinctId,
            isTombstoned: cachedInstall.isTombstoned,
            personGeneration: nextGeneration
        )
    }

    private func persistStateLocked(db: OpaquePointer, state: SyncStateSnapshot) throws {
        let data = try encodeJSON(state)
        var stmt: OpaquePointer?
        try prepare(db, sql: "UPDATE install_meta SET state_json = ? WHERE id = 1;", stmt: &stmt)
        defer { sqlite3_finalize(stmt) }
        bindBlob(stmt, index: 1, data: data)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw sqliteError(db)
        }
    }

    private func encodeCheckedSyncPayload(_ payload: SyncItemPayload, maxBytes: Int? = nil) throws -> Data {
        let data = try encodeJSON(payload)
        let effectiveLimit = maxBytes.map { $0 > 0 ? min(maxItemBytes, $0) : maxItemBytes } ?? maxItemBytes
        if data.count > effectiveLimit {
            throw SyncStoreError.payloadTooLarge(bytes: data.count, limit: effectiveLimit)
        }
        return data
    }

    private func encodeCheckedEdgeEvent(_ event: SyncEdgeEvent, maxBytes: Int? = nil) throws -> Data {
        let data = try encodeJSON(event)
        let effectiveLimit = maxBytes.map { $0 > 0 ? min(maxItemBytes, $0) : maxItemBytes } ?? maxItemBytes
        if data.count > effectiveLimit {
            throw SyncStoreError.payloadTooLarge(bytes: data.count, limit: effectiveLimit)
        }
        return data
    }

    private func encodeJSON<T: Encodable>(_ value: T) throws -> Data {
        do {
            return try encoder.encode(value)
        } catch {
            throw SyncStoreError.encodingError(error.localizedDescription)
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw SyncStoreError.decodingError(error.localizedDescription)
        }
    }

    // MARK: - Payload Validation & Helpers

    private static func buildSyncEventPayload(
        from event: SyncEdgeEvent,
        edgeSent: Bool,
        propertiesAlreadySynced: Bool
    ) -> SyncItemPayload {
        var props = event.properties
        if propertiesAlreadySynced {
            props.removeValue(forKey: "$set")
            props.removeValue(forKey: "$set_once")
        }
        if !edgeSent {
            props = mergeFallbackMetadata(into: props, value: event.value, entityId: event.entityId)
        }
        return .event(name: event.event, at: event.at, properties: props, edgeSent: edgeSent)
    }

    private static func mergeFallbackMetadata(
        into properties: [String: AnyCodable],
        value: Double?,
        entityId: String?
    ) -> [String: AnyCodable] {
        guard value != nil || entityId != nil else { return properties }
        var merged = properties
        if let value, merged["value"] == nil {
            merged["value"] = AnyCodable(value)
        }
        if let entityId, merged["entity_id"] == nil {
            merged["entity_id"] = AnyCodable(entityId)
        }
        return merged
    }

    private static func extractPropertyMutations(
        from properties: [String: AnyCodable]
    ) -> (set: [String: AnyCodable], setOnce: [String: AnyCodable]) {
        func extractObject(key: String) -> [String: AnyCodable] {
            guard let raw = properties[key]?.value as? [String: Any] else { return [:] }
            return raw.mapValues { AnyCodable($0) }
        }
        return (extractObject(key: "$set"), extractObject(key: "$set_once"))
    }

    private static func validateNuxReportInput(
        sessionId: String,
        experience: String,
        plan: String,
        kind: SyncPrimerSaidKind,
        saidExperience: String?,
        saidPlan: String?,
        said: Data
    ) throws {
        func isValidKey(_ value: String) -> Bool {
            !value.isEmpty && !value.utf8.contains(0)
        }
        func isValidWireText(_ value: String) -> Bool {
            isValidKey(value) && value.utf8.count <= maxWireTextBytes
        }
        guard isValidKey(sessionId), isValidKey(experience), isValidKey(plan) else {
            throw SyncStoreError.invalidState("Nux report dedup key fields must be non-empty without NUL")
        }
        let headerLen = SyncPrimerSaidKind.conversationHeaderLength
        guard said.count > headerLen else {
            throw SyncStoreError.invalidState("Nux report said payload is truncated")
        }
        let bytes = Array(said.prefix(headerLen + 1))
        let version = UInt16(bytes[5]) | (UInt16(bytes[6]) << 8)
        guard Array(bytes[0..<4]) == SyncPrimerSaidKind.conversationMagic,
              bytes[4] == SyncPrimerSaidKind.conversationSaidKindByte,
              version == SyncPrimerSaidKind.conversationVersion else {
            throw SyncStoreError.invalidState("Nux report said payload has invalid conversation header or version")
        }
        guard bytes[headerLen] == kind.wireTag else {
            throw SyncStoreError.invalidState("Nux report said payload tag (\(bytes[headerLen])) does not match kind \(kind.rawValue)")
        }
        switch kind {
        case .word:
            guard saidExperience == nil, saidPlan == nil else {
                throw SyncStoreError.invalidState("Nux word report must not include experience or plan")
            }
        case .start, .told:
            guard let saidExperience, isValidWireText(saidExperience), saidExperience == experience,
                  let saidPlan, isValidWireText(saidPlan), saidPlan == plan else {
                throw SyncStoreError.invalidState("Nux \(kind.rawValue) report requires matching valid experience and plan")
            }
        case .opened:
            guard let saidExperience, isValidWireText(saidExperience), saidExperience == experience,
                  saidPlan == nil else {
                throw SyncStoreError.invalidState("Nux opened report requires matching valid experience and no plan")
            }
        case .saved, .note, .send, .ending:
            guard let saidExperience, isValidWireText(saidExperience), saidExperience == experience else {
                throw SyncStoreError.invalidState("Nux \(kind.rawValue) report requires matching valid experience")
            }
            if let saidPlan {
                guard isValidWireText(saidPlan), saidPlan == plan else {
                    throw SyncStoreError.invalidState("Nux \(kind.rawValue) report plan must match originating plan")
                }
            }
        }
    }

    // MARK: - Schema Init & Hydration

    private static func filterVerifiedPublished(
        _ published: SyncPublished,
        defaultEnvironment: String,
        trustRoots: [PrimerPinnedPublicKey]
    ) -> SyncPublished {
        var verifiedEntries: [SyncPublishedExperience] = []
        verifiedEntries.reserveCapacity(published.experiences.count)
        var verifiedPublications: [PrimerPublication] = []
        verifiedPublications.reserveCapacity(published.experiences.count)
        var dropped = published.hasDroppedEntries
        for entry in published.experiences {
            if let publication = PrimerPublication(
                syncEntry: entry,
                defaultEnvironment: defaultEnvironment,
                trustedKeys: trustRoots
            ) {
                verifiedEntries.append(entry)
                verifiedPublications.append(publication)
            } else {
                dropped = true
            }
        }
        return SyncPublished(
            tag: published.tag,
            experiences: verifiedEntries,
            countedEvents: published.countedEvents,
            sdkCustomData: published.sdkCustomData,
            assetBaseUrl: published.assetBaseUrl,
            hasDroppedEntries: dropped || published.isProvisional,
            isProvisional: published.isProvisional,
            isFromOrigin: published.isFromOrigin,
            verifiedCatalog: VerifiedPublishedCatalog(
                publications: verifiedPublications,
                defaultEnvironment: defaultEnvironment,
                trustRoots: trustRoots
            )
        )
    }

    private static func computeTrustRootFingerprint(
        _ trustRoots: [PrimerPinnedPublicKey]
    ) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("nuxie.trust-roots.v1\0".utf8))
        for root in trustRoots {
            if let keyId = root.keyId {
                hasher.update(data: Data([1]))
                hasher.update(data: Data(keyId.utf8))
            } else {
                hasher.update(data: Data([0]))
            }
            hasher.update(data: Data([0]))
            hasher.update(data: root.publicKeyBytes)
            hasher.update(data: Data([0]))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func persistStateStatic(
        db: OpaquePointer,
        state: SyncStateSnapshot,
        encoder: JSONEncoder
    ) throws {
        let data = try encoder.encode(state)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "UPDATE install_meta SET state_json = ? WHERE id = 1;",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK else {
            throw SyncStoreError.sqliteError(code: sqlite3_errcode(db), message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        if data.isEmpty {
            _ = sqlite3_bind_blob(stmt, 1, "", 0, syncSQLiteTransient)
        } else {
            _ = data.withUnsafeBytes { rawBuffer in
                sqlite3_bind_blob(
                    stmt,
                    1,
                    rawBuffer.baseAddress,
                    Int32(rawBuffer.count),
                    syncSQLiteTransient
                )
            }
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SyncStoreError.sqliteError(code: sqlite3_errcode(db), message: String(cString: sqlite3_errmsg(db)))
        }
    }

    private static func configureAndHydrate(
        db: OpaquePointer,
        initialDistinctId: String?,
        installId: UUID?,
        encoder: JSONEncoder,
        decoder: JSONDecoder,
        defaultPublicationEnvironment: String,
        publicationTrustRoots: [PrimerPinnedPublicKey],
        trustRootFingerprint: String
    ) throws -> (SyncInstallState, SyncStateSnapshot, SyncStateSnapshot?) {
        _ = sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        _ = sqlite3_exec(db, "PRAGMA synchronous=NORMAL;", nil, nil, nil)

        try executeStatic(db, sql: "BEGIN IMMEDIATE;")
        do {
            let currentVersion = try queryVersionStatic(db)
            if currentVersion == 0 {
                let schemaSQL = """
                    CREATE TABLE IF NOT EXISTS install_meta (
                        id INTEGER PRIMARY KEY CHECK (id = 1),
                        install_id TEXT NOT NULL,
                        next_n INTEGER NOT NULL,
                        last_taken INTEGER NOT NULL,
                        initial_distinct_id TEXT NOT NULL,
                        current_distinct_id TEXT NOT NULL,
                        tombstoned INTEGER NOT NULL DEFAULT 0,
                        person_generation INTEGER NOT NULL DEFAULT 1,
                        state_json BLOB
                    );
                    CREATE TABLE IF NOT EXISTS outbox_log (
                        seq INTEGER PRIMARY KEY AUTOINCREMENT,
                        kind TEXT NOT NULL,
                        needs_sync INTEGER NOT NULL DEFAULT 0,
                        needs_edge INTEGER NOT NULL DEFAULT 0,
                        event_id TEXT UNIQUE,
                        event_name TEXT,
                        distinct_id TEXT,
                        at_epoch REAL,
                        sync_payload_json BLOB,
                        edge_payload_json BLOB,
                        wire_n INTEGER UNIQUE,
                        edge_sent INTEGER NOT NULL DEFAULT 0,
                        properties_already_synced INTEGER NOT NULL DEFAULT 0,
                        classified INTEGER NOT NULL DEFAULT 1
                    );
                    CREATE INDEX IF NOT EXISTS idx_outbox_sync
                        ON outbox_log (wire_n, seq)
                        WHERE needs_sync = 1;
                    CREATE INDEX IF NOT EXISTS idx_outbox_edge
                        ON outbox_log (seq)
                        WHERE needs_edge = 1;
                    CREATE TABLE IF NOT EXISTS nux_report_dedup (
                        session_id TEXT NOT NULL,
                        experience TEXT NOT NULL,
                        plan TEXT NOT NULL,
                        report_number INTEGER NOT NULL,
                        outbox_seq INTEGER NOT NULL,
                        PRIMARY KEY (session_id, experience, plan, report_number)
                    );
                    CREATE TABLE IF NOT EXISTS nux_captured_tracks (
                        track_id TEXT PRIMARY KEY
                    );
                    PRAGMA user_version = \(schemaVersion);
                    """
                try executeStatic(db, sql: schemaSQL)
            } else if currentVersion == 1 {
                let migrationSQL = """
                    ALTER TABLE install_meta ADD COLUMN person_generation INTEGER NOT NULL DEFAULT 1;
                    CREATE TABLE IF NOT EXISTS nux_captured_tracks (
                        track_id TEXT PRIMARY KEY
                    );
                    PRAGMA user_version = \(schemaVersion);
                    """
                try executeStatic(db, sql: migrationSQL)
            } else if currentVersion != schemaVersion {
                throw SyncStoreError.invalidState("Unsupported sync store schema version: \(currentVersion)")
            }

            let metaExists = try queryIntStatic(db, sql: "SELECT COUNT(*) FROM install_meta WHERE id = 1;") > 0
            if !metaExists {
                let newInstall = (installId ?? UUID.v7()).uuidString.lowercased()
                let distinct = initialDistinctId ?? "$anon_\(UUID.v7().uuidString.lowercased())"
                var insertStmt: OpaquePointer?
                guard sqlite3_prepare_v2(
                    db,
                    """
                    INSERT INTO install_meta (
                        id, install_id, next_n, last_taken, initial_distinct_id, current_distinct_id, tombstoned, state_json
                    ) VALUES (1, ?, 1, 0, ?, ?, 0, NULL);
                    """,
                    -1,
                    &insertStmt,
                    nil
                ) == SQLITE_OK else {
                    throw SyncStoreError.sqliteError(code: sqlite3_errcode(db), message: String(cString: sqlite3_errmsg(db)))
                }
                defer { sqlite3_finalize(insertStmt) }
                sqlite3_bind_text(insertStmt, 1, newInstall, -1, syncSQLiteTransient)
                sqlite3_bind_text(insertStmt, 2, distinct, -1, syncSQLiteTransient)
                sqlite3_bind_text(insertStmt, 3, distinct, -1, syncSQLiteTransient)
                guard sqlite3_step(insertStmt) == SQLITE_DONE else {
                    throw SyncStoreError.sqliteError(code: sqlite3_errcode(db), message: String(cString: sqlite3_errmsg(db)))
                }
            }

            let hydrated = try hydrateRowStatic(db: db, decoder: decoder)
            let rawState = hydrated.1
            guard let cachedPublished = rawState.published else {
                try executeStatic(db, sql: "COMMIT;")
                return (hydrated.0, rawState, nil)
            }

            let trustRootRotated = rawState.verifiedTrustRootFingerprint != nil
                && rawState.verifiedTrustRootFingerprint != trustRootFingerprint
            let legacyPublishedSchema = rawState.publishedSchemaVersion < SyncStateSnapshot.currentPublishedSchemaVersion

            var eagerPrefix: [SyncPublishedExperience] = []
            eagerPrefix.reserveCapacity(min(cachedPublished.experiences.count, syncHydrationVerifyLimit))
            var cumulativeManifestBytes = 0
            for entry in cachedPublished.experiences {
                guard eagerPrefix.count < syncHydrationVerifyLimit else { break }
                let entryBytes = entry.manifestBytesBase64.utf8.count
                guard cumulativeManifestBytes + entryBytes <= syncHydrationVerifyMaxTotalBytes else { break }
                cumulativeManifestBytes += entryBytes
                eagerPrefix.append(entry)
            }

            if eagerPrefix.count == cachedPublished.experiences.count {
                // Fast-verify cached publications synchronously against the compiled-in
                // pinned Ed25519 trust roots so Frame 0 receives the verified catalog +
                // starts without stalling behind async re-verify, while failing closed
                // on trust-root rotation or any signature mismatch.
                let verified = Self.filterVerifiedPublished(
                    cachedPublished,
                    defaultEnvironment: defaultPublicationEnvironment,
                    trustRoots: publicationTrustRoots
                )
                let finalPublished: SyncPublished
                if trustRootRotated && !verified.hasDroppedEntries && verified.experiences.isEmpty {
                    finalPublished = SyncPublished(
                        tag: verified.tag,
                        experiences: verified.experiences,
                        countedEvents: verified.countedEvents,
                        sdkCustomData: verified.sdkCustomData,
                        assetBaseUrl: verified.assetBaseUrl,
                        hasDroppedEntries: true,
                        isProvisional: verified.isProvisional,
                        isFromOrigin: verified.isFromOrigin,
                        verifiedCatalog: verified.verifiedCatalog
                    )
                } else {
                    finalPublished = verified
                }

                var sanitized = rawState
                sanitized.published = finalPublished
                sanitized.verifiedTrustRootFingerprint = trustRootFingerprint
                if finalPublished.hasDroppedEntries || trustRootRotated || legacyPublishedSchema {
                    sanitized.publishedETag = nil
                    if (finalPublished.hasDroppedEntries || trustRootRotated),
                       (sanitized.answersPublishedTag == cachedPublished.tag || trustRootRotated) {
                        sanitized.answersPublishedTag = nil
                    }
                    if finalPublished.hasDroppedEntries {
                        sanitized.preserveCachedDisksUntilSync = true
                    }
                }
                if cachedPublished.droppedDuringDecode
                    || !finalPublished.isByteEqual(to: cachedPublished)
                    || sanitized.publishedETag != rawState.publishedETag
                    || sanitized.answersPublishedTag != rawState.answersPublishedTag
                    || sanitized.preserveCachedDisksUntilSync != rawState.preserveCachedDisksUntilSync
                    || sanitized.verifiedTrustRootFingerprint != rawState.verifiedTrustRootFingerprint
                {
                    try persistStateStatic(db: db, state: sanitized, encoder: encoder)
                }
                try executeStatic(db, sql: "COMMIT;")
                return (hydrated.0, sanitized, nil)
            }

            // Oversized catalog (> syncHydrationVerifyLimit or > syncHydrationVerifyMaxTotalBytes):
            // fast-verify only the bounded leading slice synchronously in provisional/partial mode
            // (never pruning tail experiences or reusing validators) and verify the full catalog
            // lazily on the actor's first call.
            let prefixRaw = SyncPublished(
                tag: cachedPublished.tag,
                experiences: eagerPrefix,
                countedEvents: cachedPublished.countedEvents,
                sdkCustomData: cachedPublished.sdkCustomData,
                assetBaseUrl: cachedPublished.assetBaseUrl,
                hasDroppedEntries: true,
                droppedDuringDecode: cachedPublished.droppedDuringDecode,
                isProvisional: true,
                isFromOrigin: cachedPublished.isFromOrigin
            )
            let prefixVerified = Self.filterVerifiedPublished(
                prefixRaw,
                defaultEnvironment: defaultPublicationEnvironment,
                trustRoots: publicationTrustRoots
            )
            var initialPartial = rawState
            initialPartial.published = prefixVerified
            initialPartial.publishedETag = nil
            initialPartial.preserveCachedDisksUntilSync = true
            try executeStatic(db, sql: "COMMIT;")
            return (hydrated.0, initialPartial, rawState)
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw error
        }
    }

    private static func hydrateRowStatic(
        db: OpaquePointer,
        decoder: JSONDecoder
    ) throws -> (SyncInstallState, SyncStateSnapshot) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            """
            SELECT install_id, next_n, last_taken, initial_distinct_id, current_distinct_id, tombstoned, state_json, person_generation
            FROM install_meta WHERE id = 1;
            """,
            -1,
            &stmt,
            nil
        ) == SQLITE_OK else {
            throw SyncStoreError.sqliteError(code: sqlite3_errcode(db), message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw SyncStoreError.invalidState("Missing install_meta row")
        }
        let rawInstallId = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
        guard let installId = UUID(uuidString: rawInstallId) else {
            throw SyncStoreError.invalidState("Stored install_id is not a valid UUID")
        }
        let nextN = sqlite3_column_int64(stmt, 1)
        let lastTaken = sqlite3_column_int64(stmt, 2)
        let initialDistinctId = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
        let currentDistinctId = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? ""
        let tombstoned = sqlite3_column_int(stmt, 5) != 0
        let personGeneration = max(1, UInt64(bitPattern: sqlite3_column_int64(stmt, 7)))

        var state: SyncStateSnapshot
        if sqlite3_column_type(stmt, 6) != SQLITE_NULL {
            let count = Int(sqlite3_column_bytes(stmt, 6))
            if count > 0, let bytes = sqlite3_column_blob(stmt, 6) {
                let data = Data(bytes: bytes, count: count)
                switch StrictJSONDuplicateKeyChecker.scanCatalog(in: data, insidePublishedObject: true) {
                case .valid(let sanitized):
                    if let decoded = try? decoder.decode(SyncStateSnapshot.self, from: sanitized) {
                        state = decoded
                    } else {
                        // Keep `published == nil` so event classification stays unknown
                        // while `preserveCachedDisksUntilSync` prevents stale empty Edge
                        // responses from authorizing cache pruning before `/v1/sync`.
                        state = SyncStateSnapshot(
                            installId: installId,
                            isTombstoned: tombstoned,
                            preserveCachedDisksUntilSync: true
                        )
                    }
                case .envelopeDuplicate:
                    var decoded = (try? decoder.decode(SyncStateSnapshot.self, from: data))
                        ?? SyncStateSnapshot(installId: installId, isTombstoned: tombstoned)
                    decoded.published = nil
                    decoded.publishedETag = nil
                    decoded.preserveCachedDisksUntilSync = true
                    state = decoded
                }
            } else {
                state = SyncStateSnapshot(installId: installId, isTombstoned: tombstoned)
            }
        } else {
            state = SyncStateSnapshot(installId: installId, isTombstoned: tombstoned)
        }
        state.installId = installId
        state.isTombstoned = tombstoned

        let install = SyncInstallState(
            installId: installId,
            nextSequenceNumber: nextN,
            lastTaken: lastTaken,
            initialDistinctId: initialDistinctId,
            currentDistinctId: currentDistinctId,
            isTombstoned: tombstoned,
            personGeneration: personGeneration
        )
        return (install, state)
    }

    // MARK: - Low-Level SQLite Utilities

    private func requireDB() throws -> OpaquePointer {
        guard let db = handle.pointer else {
            throw SyncStoreError.invalidState("SyncStore is closed")
        }
        return db
    }

    private func inTransaction<T>(_ db: OpaquePointer, _ body: () throws -> T) throws -> T {
        try execute(db, sql: "BEGIN IMMEDIATE;")
        do {
            let result = try body()
            try execute(db, sql: "COMMIT;")
            return result
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw error
        }
    }

    private func execute(_ db: OpaquePointer, sql: String) throws {
        try Self.executeStatic(db, sql: sql)
    }

    private static func executeStatic(_ db: OpaquePointer, sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            sqlite3_free(errMsg)
            throw SyncStoreError.sqliteError(code: rc, message: message)
        }
    }

    private static func queryVersionStatic(_ db: OpaquePointer) throws -> Int32 {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK else {
            throw SyncStoreError.sqliteError(code: sqlite3_errcode(db), message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int(stmt, 0) : 0
    }

    private static func queryIntStatic(_ db: OpaquePointer, sql: String) throws -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SyncStoreError.sqliteError(code: sqlite3_errcode(db), message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw SyncStoreError.sqliteError(code: sqlite3_errcode(db), message: String(cString: sqlite3_errmsg(db)))
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func queryInt(_ db: OpaquePointer, sql: String) throws -> Int {
        try Self.queryIntStatic(db, sql: sql)
    }

    private func queryExists(_ db: OpaquePointer, sql: String) throws -> Bool {
        var stmt: OpaquePointer?
        try prepare(db, sql: sql, stmt: &stmt)
        defer { sqlite3_finalize(stmt) }
        let step = sqlite3_step(stmt)
        if step == SQLITE_ROW { return true }
        if step == SQLITE_DONE { return false }
        throw sqliteError(db)
    }

    private func prepare(_ db: OpaquePointer, sql: String, stmt: inout OpaquePointer?) throws {
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK else {
            throw sqliteError(db)
        }
    }

    private func sqliteError(_ db: OpaquePointer) -> SyncStoreError {
        SyncStoreError.sqliteError(
            code: sqlite3_errcode(db),
            message: String(cString: sqlite3_errmsg(db))
        )
    }

    private func bindText(_ stmt: OpaquePointer?, index: Int32, value: String) {
        sqlite3_bind_text(stmt, index, value, -1, syncSQLiteTransient)
    }

    private func bindBlob(_ stmt: OpaquePointer?, index: Int32, data: Data) {
        if data.isEmpty {
            _ = sqlite3_bind_blob(stmt, index, "", 0, syncSQLiteTransient)
        } else {
            _ = data.withUnsafeBytes { rawBuffer in
                sqlite3_bind_blob(
                    stmt,
                    index,
                    rawBuffer.baseAddress,
                    Int32(rawBuffer.count),
                    syncSQLiteTransient
                )
            }
        }
    }

    private func readText(_ stmt: OpaquePointer?, column: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, column) else { return "" }
        return String(cString: ptr)
    }

    private func readBlob(_ stmt: OpaquePointer?, column: Int32) -> Data {
        let count = Int(sqlite3_column_bytes(stmt, column))
        guard count > 0, let ptr = sqlite3_column_blob(stmt, column) else { return Data() }
        return Data(bytes: ptr, count: count)
    }
}
