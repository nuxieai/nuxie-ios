import Foundation
import SQLite3

private let deviceOutboxSQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// MARK: - Outbox Types & Errors

package enum DeviceOutboxError: LocalizedError, Equatable, Sendable {
    case tombstoned
    case installMismatch
    case payloadTooLarge(bytes: Int, limit: Int)
    case sqliteError(code: Int32, message: String)
    case encodingError(String)
    case decodingError(String)
    case invalidState(String)

    package var errorDescription: String? {
        switch self {
        case .tombstoned:
            return "Device install is tombstoned (410 Gone); call resetInstall(newDistinctId:) to resume"
        case .installMismatch:
            return "Device install changed before outbox mutation could commit"
        case .payloadTooLarge(let bytes, let limit):
            return "Device outbox item payload too large (\(bytes) bytes exceeds \(limit) byte limit)"
        case .sqliteError(let code, let message):
            return "Device outbox SQLite error (\(code)): \(message)"
        case .encodingError(let message):
            return "Device outbox encoding error: \(message)"
        case .decodingError(let message):
            return "Device outbox decoding error: \(message)"
        case .invalidState(let message):
            return "Device outbox invalid state: \(message)"
        }
    }
}

package struct DeviceInstallState: Equatable, Sendable {
    package let installId: UUID
    package let nextSequenceNumber: Int64
    package let lastTaken: Int64
    package let maxSentSequenceNumber: Int64
    package let initialDistinctId: String
    package let currentDistinctId: String
    /// Distinct ID active on the server at `max(lastTaken, maxSentSequenceNumber)`.
    package let sentDistinctId: String
    package let isTombstoned: Bool

    package init(
        installId: UUID,
        nextSequenceNumber: Int64,
        lastTaken: Int64,
        maxSentSequenceNumber: Int64 = 0,
        initialDistinctId: String,
        currentDistinctId: String,
        sentDistinctId: String? = nil,
        isTombstoned: Bool
    ) {
        self.installId = installId
        self.nextSequenceNumber = nextSequenceNumber
        self.lastTaken = lastTaken
        self.maxSentSequenceNumber = maxSentSequenceNumber
        self.initialDistinctId = initialDistinctId
        self.currentDistinctId = currentDistinctId
        self.sentDistinctId = sentDistinctId ?? initialDistinctId
        self.isTombstoned = isTombstoned
    }
}

package struct PendingDeviceEdgeEvent: Equatable, Sendable {
    package let sequence: Int64
    package let event: DeviceEdgeEvent
    package let syncItemN: Int64?
    package let afterSyncN: Int64
    package let propertiesAlreadySynced: Bool

    package init(
        sequence: Int64,
        event: DeviceEdgeEvent,
        syncItemN: Int64?,
        afterSyncN: Int64 = 0,
        propertiesAlreadySynced: Bool
    ) {
        self.sequence = sequence
        self.event = event
        self.syncItemN = syncItemN
        self.afterSyncN = afterSyncN
        self.propertiesAlreadySynced = propertiesAlreadySynced
    }
}

package struct DualLaneEnqueueResult: Equatable, Sendable {
    package let syncItem: DeviceSyncItem?
    package let edgeEvent: PendingDeviceEdgeEvent?

    package init(syncItem: DeviceSyncItem?, edgeEvent: PendingDeviceEdgeEvent?) {
        self.syncItem = syncItem
        self.edgeEvent = edgeEvent
    }
}

// MARK: - DeviceOutboxStore Actor

/// Durable SQLite-backed outbox for `apps/nuxie-device` and `apps/nuxie-device-edge`.
///
/// Guarantees:
/// - Persists `install` UUID and strictly monotonic `n` starting at `1` per install.
/// - Never reuses or decrements `n` for the same `install`.
/// - Retains pending `sync_items` until acknowledged via `acknowledgeSync(through:)`.
/// - Retains pending `edge_events` for `/v1/events` batching and promotes them atomically
///   into `sync_items` (`edge_sent: false`) on `404` fallback without losing events.
/// - Supports `410 Gone` tombstoning (`markTombstoned()`) and clean recovery via
///   `resetInstall(newDistinctId:)` with a fresh `install` UUID and `next_n = 1`.
private final class DeviceOutboxSQLiteHandle: @unchecked Sendable {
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

package actor DeviceOutboxStore {
    private static let schemaVersion: Int32 = 1
    /// Default single-item encoded byte cap, leaving ample headroom under `apps/nuxie-device`'s
    /// 2 MiB Axum default body limit for the sync request envelope and `have` list.
    package static let defaultMaxItemBytes: Int = 1_000_000

    private let handle: DeviceOutboxSQLiteHandle
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    package let maxItemBytes: Int

    package init(
        databaseURL: URL? = nil,
        initialDistinctId: String? = nil,
        installId: UUID? = nil,
        maxItemBytes: Int = DeviceOutboxStore.defaultMaxItemBytes
    ) throws {
        self.encoder = DeviceJSONCodec.makeEncoder()
        self.decoder = DeviceJSONCodec.makeDecoder()
        self.maxItemBytes = max(1, maxItemBytes)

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
            resolvedPath = baseDir.appendingPathComponent("device_outbox.db").path
        }

        var rawHandle: OpaquePointer?
        let openResult = sqlite3_open(resolvedPath, &rawHandle)
        guard openResult == SQLITE_OK, let rawHandle else {
            let message = rawHandle.map { String(cString: sqlite3_errmsg($0)) } ?? "Unable to open database"
            if let rawHandle { sqlite3_close(rawHandle) }
            throw DeviceOutboxError.sqliteError(code: openResult, message: message)
        }

        _ = sqlite3_busy_timeout(rawHandle, 5_000)

        do {
            try Self.configureAndMigrate(db: rawHandle, initialDistinctId: initialDistinctId, installId: installId)
        } catch {
            sqlite3_close(rawHandle)
            throw error
        }

        self.handle = DeviceOutboxSQLiteHandle(rawHandle)
    }

    package func close() {
        handle.close()
    }

    // MARK: - State Inspection

    package func installState() throws -> DeviceInstallState {
        let db = try requireDB()
        return try readInstallState(db: db)
    }

    package func isTombstoned() throws -> Bool {
        try installState().isTombstoned
    }

    package func pendingSyncItemCount() throws -> Int {
        let db = try requireDB()
        var stmt: OpaquePointer?
        try prepare(db, sql: "SELECT COUNT(*) FROM sync_items;", stmt: &stmt)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw sqliteError(db)
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    package func pendingSyncEventCount() throws -> Int {
        let db = try requireDB()
        var stmt: OpaquePointer?
        try prepare(db, sql: "SELECT COUNT(*) FROM sync_items WHERE kind = 'event';", stmt: &stmt)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw sqliteError(db)
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    package func pendingEdgeEventCount() throws -> Int {
        let db = try requireDB()
        var stmt: OpaquePointer?
        try prepare(db, sql: "SELECT COUNT(*) FROM edge_events;", stmt: &stmt)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw sqliteError(db)
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    package func hasPendingIdentityMutation() throws -> Bool {
        let db = try requireDB()
        return try hasPendingIdentityMutationLocked(db: db)
    }

    package func hasPendingEventSyncWork() throws -> Bool {
        let db = try requireDB()
        var stmt: OpaquePointer?
        try prepare(
            db,
            sql: "SELECT 1 FROM sync_items WHERE kind IN ('event', 'set') LIMIT 1;",
            stmt: &stmt
        )
        defer { sqlite3_finalize(stmt) }
        let step = sqlite3_step(stmt)
        if step == SQLITE_ROW { return true }
        if step == SQLITE_DONE { return false }
        throw sqliteError(db)
    }

    package func hasUnclassifiedEdgeEvents() throws -> Bool {
        let db = try requireDB()
        var stmt: OpaquePointer?
        try prepare(
            db,
            sql: "SELECT 1 FROM edge_events WHERE classified_with_published = 0 LIMIT 1;",
            stmt: &stmt
        )
        defer { sqlite3_finalize(stmt) }
        let step = sqlite3_step(stmt)
        if step == SQLITE_ROW { return true }
        if step == SQLITE_DONE { return false }
        throw sqliteError(db)
    }

    // MARK: - Enqueueing

    package func enqueueSyncItem(
        _ payload: DeviceSyncItemPayload,
        ifInstallId expectedInstallId: UUID? = nil,
        maxBytes: Int? = nil
    ) throws -> DeviceSyncItem {
        let effectiveMaxBytes = maxBytes.map { min(maxItemBytes, max(1, $0)) } ?? maxItemBytes
        let db = try requireDB()
        return try inTransaction(db) {
            let state = try readInstallState(db: db)
            if let expectedInstallId, state.installId != expectedInstallId {
                throw DeviceOutboxError.installMismatch
            }
            guard !state.isTombstoned else {
                throw DeviceOutboxError.tombstoned
            }
            return try insertSyncItemLocked(
                db: db,
                payload: payload,
                nextN: state.nextSequenceNumber,
                maxBytes: effectiveMaxBytes
            )
        }
    }

    /// Enqueues a tracked event according to the dual-lane analytics rules:
    /// - When `routeDirectlyToSync` is `true` (`POST /v1/events` unsupported):
    ///   enqueues a single `sync_items` `.event` with `edgeSent: false`.
    /// - Otherwise (Edge primary):
    ///   - Always enqueues the raw event into `edge_events`.
    ///   - If `isCounted` is `true`: also enqueues `.event(..., edgeSent: true)` into `sync_items`.
    ///   - Else if `properties` carries non-empty `$set` or `$set_once`: also enqueues `.set(...)` into `sync_items`.
    package func enqueueDualLaneEvent(
        id: String,
        name: String,
        distinctId: String? = nil,
        at: Date,
        properties: [String: AnyCodable] = [:],
        value: Double? = nil,
        entityId: String? = nil,
        isCounted: Bool,
        classifiedWithPublished: Bool = true,
        routeDirectlyToSync: Bool,
        ifInstallId expectedInstallId: UUID? = nil,
        maxBytes: Int? = nil
    ) throws -> DualLaneEnqueueResult {
        let effectiveMaxBytes = maxBytes.map { min(maxItemBytes, max(1, $0)) } ?? maxItemBytes
        let db = try requireDB()
        return try inTransaction(db) {
            let state = try readInstallState(db: db)
            if let expectedInstallId, state.installId != expectedInstallId {
                throw DeviceOutboxError.installMismatch
            }
            guard !state.isTombstoned else {
                throw DeviceOutboxError.tombstoned
            }

            let resolvedDistinctId = distinctId ?? state.currentDistinctId

            if routeDirectlyToSync {
                let fallbackProps = Self.mergeFallbackMetadata(
                    into: properties,
                    value: value,
                    entityId: entityId
                )
                let syncItem = try insertSyncItemLocked(
                    db: db,
                    payload: .event(name: name, at: at, properties: fallbackProps, edgeSent: false),
                    nextN: state.nextSequenceNumber,
                    maxBytes: effectiveMaxBytes
                )
                return DualLaneEnqueueResult(syncItem: syncItem, edgeEvent: nil)
            }

            var syncItem: DeviceSyncItem?
            var syncItemN: Int64?
            var propertiesAlreadySynced = false

            if isCounted {
                let item = try insertSyncItemLocked(
                    db: db,
                    payload: .event(name: name, at: at, properties: properties, edgeSent: true),
                    nextN: state.nextSequenceNumber,
                    maxBytes: effectiveMaxBytes
                )
                syncItem = item
                syncItemN = item.n
            } else {
                let (setProps, setOnceProps) = Self.extractPropertyMutations(from: properties)
                if !setProps.isEmpty || !setOnceProps.isEmpty {
                    let item = try insertSyncItemLocked(
                        db: db,
                        payload: .set(set: setProps, setOnce: setOnceProps),
                        nextN: state.nextSequenceNumber,
                        maxBytes: effectiveMaxBytes
                    )
                    syncItem = item
                    propertiesAlreadySynced = true
                }
            }

            let afterSyncN: Int64
            if let syncItem {
                afterSyncN = syncItem.n
            } else {
                afterSyncN = state.nextSequenceNumber - 1
            }

            let edgeEvent = DeviceEdgeEvent(
                id: id,
                event: name,
                distinctId: resolvedDistinctId,
                at: at,
                properties: properties,
                value: value,
                entityId: entityId
            )
            let pendingEdge = try insertEdgeEventLocked(
                db: db,
                event: edgeEvent,
                syncItemN: syncItemN,
                afterSyncN: afterSyncN,
                propertiesAlreadySynced: propertiesAlreadySynced,
                classifiedWithPublished: classifiedWithPublished,
                maxBytes: effectiveMaxBytes,
                nextNForFallbackEstimate: state.nextSequenceNumber
            )
            return DualLaneEnqueueResult(syncItem: syncItem, edgeEvent: pendingEdge)
        }
    }

    /// Reclassifies any pending unlinked `edge_events` (`sync_item_n IS NULL`) against
    /// `countedEvents` — covering both events captured before the first `published` list arrived
    /// (`classified_with_published = 0`) and still-unsent events captured under an older
    /// publication whose `counted_events` list later expanded.
    ///
    /// Events whose name appears in `countedEvents` receive a linked `sync_items` entry
    /// (`edge_sent: true`) spliced at their original capture position (`after_sync_n`) relative
    /// to unsent `sync_items` (never mutating `n <= max_sent_n`), preserving capture-time
    /// ordering before any unsent `.set`/`.nux`/`.identify`/`.reset`.
    package func reconcileEdgeEventsWithCountedNames(
        _ countedEvents: Set<String>,
        ifInstallId expectedInstallId: UUID? = nil
    ) throws -> [DeviceSyncItem] {
        let db = try requireDB()
        return try inTransaction(db) {
            let state = try readInstallState(db: db)
            if let expectedInstallId, state.installId != expectedInstallId {
                throw DeviceOutboxError.installMismatch
            }
            guard !state.isTombstoned else {
                throw DeviceOutboxError.tombstoned
            }

            var selectStmt: OpaquePointer?
            try prepare(
                db,
                sql: """
                    SELECT seq, payload_json, sync_item_n, after_sync_n, properties_already_synced
                    FROM edge_events
                    WHERE sync_item_n IS NULL
                    ORDER BY seq ASC;
                    """,
                stmt: &selectStmt
            )
            defer { sqlite3_finalize(selectStmt) }

            var candidates: [PendingDeviceEdgeEvent] = []
            while true {
                let step = sqlite3_step(selectStmt)
                if step == SQLITE_ROW {
                    let seq = sqlite3_column_int64(selectStmt, 0)
                    let data = readBlob(selectStmt, column: 1)
                    let syncItemN: Int64? = sqlite3_column_type(selectStmt, 2) == SQLITE_NULL
                        ? nil
                        : sqlite3_column_int64(selectStmt, 2)
                    let afterSyncN = sqlite3_column_int64(selectStmt, 3)
                    let propsSynced = sqlite3_column_int(selectStmt, 4) != 0
                    let event = try decoder.decode(DeviceEdgeEvent.self, from: data)
                    candidates.append(
                        PendingDeviceEdgeEvent(
                            sequence: seq,
                            event: event,
                            syncItemN: syncItemN,
                            afterSyncN: afterSyncN,
                            propertiesAlreadySynced: propsSynced
                        )
                    )
                } else if step == SQLITE_DONE {
                    break
                } else {
                    throw sqliteError(db)
                }
            }

            guard !candidates.isEmpty else {
                try execute(db, sql: "UPDATE edge_events SET classified_with_published = 1 WHERE classified_with_published = 0;")
                return []
            }

            let sentBoundary = max(state.lastTaken, state.maxSentSequenceNumber)

            let toPromote = candidates.filter { entry in
                guard entry.syncItemN == nil && countedEvents.contains(entry.event.event) else {
                    return false
                }
                // Never insert a pre-boundary event captured for a previous person after an
                // already-transmitted/acknowledged identity change (`identify`/`reset`).
                if entry.afterSyncN <= sentBoundary && entry.event.distinctId != state.sentDistinctId {
                    return false
                }
                return true
            }
            if toPromote.isEmpty {
                try execute(db, sql: "UPDATE edge_events SET classified_with_published = 1 WHERE classified_with_published = 0;")
                return []
            }

            var selectUnsentStmt: OpaquePointer?
            try prepare(
                db,
                sql: "SELECT payload_json FROM sync_items WHERE n > ? ORDER BY n ASC;",
                stmt: &selectUnsentStmt
            )
            defer { sqlite3_finalize(selectUnsentStmt) }
            sqlite3_bind_int64(selectUnsentStmt, 1, sentBoundary)

            var unsentSyncItems: [DeviceSyncItem] = []
            while true {
                let step = sqlite3_step(selectUnsentStmt)
                if step == SQLITE_ROW {
                    let data = readBlob(selectUnsentStmt, column: 0)
                    unsentSyncItems.append(try decoder.decode(DeviceSyncItem.self, from: data))
                } else if step == SQLITE_DONE {
                    break
                } else {
                    throw sqliteError(db)
                }
            }

            let unsentNs = Set(unsentSyncItems.map(\.n))
            func anchorBucket(for afterSyncN: Int64) -> Int64 {
                if afterSyncN <= sentBoundary {
                    return 0
                } else if unsentNs.contains(afterSyncN) {
                    return afterSyncN
                } else if let firstUnsentN = unsentSyncItems.first?.n, afterSyncN < firstUnsentN {
                    return 0
                } else {
                    let tailAnchor = unsentSyncItems.last?.n ?? sentBoundary
                    return tailAnchor <= sentBoundary ? 0 : tailAnchor
                }
            }

            var spliceBeforeFirstUnsent: [PendingDeviceEdgeEvent] = []
            var spliceAfterAnchor: [Int64: [PendingDeviceEdgeEvent]] = [:]

            for entry in toPromote {
                let bucket = anchorBucket(for: entry.afterSyncN)
                if bucket == 0 {
                    spliceBeforeFirstUnsent.append(entry)
                } else {
                    spliceAfterAnchor[bucket, default: []].append(entry)
                }
            }

            func makeCountedPayload(from entry: PendingDeviceEdgeEvent) -> DeviceSyncItemPayload {
                let properties: [String: AnyCodable]
                if entry.propertiesAlreadySynced {
                    var stripped = entry.event.properties
                    stripped.removeValue(forKey: "$set")
                    stripped.removeValue(forKey: "$set_once")
                    properties = stripped
                } else {
                    properties = entry.event.properties
                }
                return .event(
                    name: entry.event.event,
                    at: entry.event.at,
                    properties: properties,
                    edgeSent: true
                )
            }

            enum MergedEntry {
                case existing(oldN: Int64, payload: DeviceSyncItemPayload)
                case newlyCounted(edgeSeq: Int64, payload: DeviceSyncItemPayload)
            }

            var merged: [MergedEntry] = []
            for entry in spliceBeforeFirstUnsent {
                merged.append(.newlyCounted(edgeSeq: entry.sequence, payload: makeCountedPayload(from: entry)))
            }
            for item in unsentSyncItems {
                merged.append(.existing(oldN: item.n, payload: item.payload))
                if let attached = spliceAfterAnchor[item.n] {
                    for entry in attached {
                        merged.append(.newlyCounted(edgeSeq: entry.sequence, payload: makeCountedPayload(from: entry)))
                    }
                }
            }

            var deleteUnsentStmt: OpaquePointer?
            try prepare(db, sql: "DELETE FROM sync_items WHERE n > ?;", stmt: &deleteUnsentStmt)
            defer { sqlite3_finalize(deleteUnsentStmt) }
            sqlite3_bind_int64(deleteUnsentStmt, 1, sentBoundary)
            guard sqlite3_step(deleteUnsentStmt) == SQLITE_DONE else {
                throw sqliteError(db)
            }

            var insertStmt: OpaquePointer?
            try prepare(
                db,
                sql: "INSERT INTO sync_items (n, kind, payload_json, created_at) VALUES (?, ?, ?, ?);",
                stmt: &insertStmt
            )
            defer { sqlite3_finalize(insertStmt) }

            var createdItems: [DeviceSyncItem] = []
            var remappedNs: [Int64: Int64] = [:]
            var newSyncNByEdgeSeq: [Int64: Int64] = [:]
            var nextN = sentBoundary + 1
            let nowEpoch = Date().timeIntervalSince1970

            for entry in merged {
                let payload: DeviceSyncItemPayload
                switch entry {
                case .existing(let oldN, let existingPayload):
                    remappedNs[oldN] = nextN
                    payload = existingPayload
                case .newlyCounted(let edgeSeq, let countedPayload):
                    newSyncNByEdgeSeq[edgeSeq] = nextN
                    payload = countedPayload
                }
                let item = DeviceSyncItem(n: nextN, payload: payload)
                let data: Data
                do {
                    data = try encoder.encode(item)
                } catch {
                    throw DeviceOutboxError.encodingError(error.localizedDescription)
                }
                sqlite3_reset(insertStmt)
                sqlite3_clear_bindings(insertStmt)
                sqlite3_bind_int64(insertStmt, 1, item.n)
                bindText(insertStmt, index: 2, value: payload.kindName)
                bindBlob(insertStmt, index: 3, data: data)
                sqlite3_bind_double(insertStmt, 4, nowEpoch)
                guard sqlite3_step(insertStmt) == SQLITE_DONE else {
                    throw sqliteError(db)
                }
                if case .newlyCounted = entry {
                    createdItems.append(item)
                }
                nextN += 1
            }

            let updatedNextN = max(state.nextSequenceNumber, nextN)
            var metaStmt: OpaquePointer?
            try prepare(db, sql: "UPDATE install_meta SET next_n = ? WHERE id = 1;", stmt: &metaStmt)
            defer { sqlite3_finalize(metaStmt) }
            sqlite3_bind_int64(metaStmt, 1, updatedNextN)
            guard sqlite3_step(metaStmt) == SQLITE_DONE else {
                throw sqliteError(db)
            }

            // Remap sync_item_n and after_sync_n across all pending edge_events so any
            // subsequent 404 promotion preserves exact capture positions and links.
            var selectAllEdgeRefsStmt: OpaquePointer?
            try prepare(
                db,
                sql: "SELECT seq, sync_item_n, after_sync_n FROM edge_events ORDER BY seq ASC;",
                stmt: &selectAllEdgeRefsStmt
            )
            defer { sqlite3_finalize(selectAllEdgeRefsStmt) }
            var edgeRefs: [(seq: Int64, syncItemN: Int64?, afterSyncN: Int64)] = []
            while true {
                let step = sqlite3_step(selectAllEdgeRefsStmt)
                if step == SQLITE_ROW {
                    let seq = sqlite3_column_int64(selectAllEdgeRefsStmt, 0)
                    let syncN: Int64? = sqlite3_column_type(selectAllEdgeRefsStmt, 1) == SQLITE_NULL
                        ? nil
                        : sqlite3_column_int64(selectAllEdgeRefsStmt, 1)
                    let afterN = sqlite3_column_int64(selectAllEdgeRefsStmt, 2)
                    edgeRefs.append((seq, syncN, afterN))
                } else if step == SQLITE_DONE {
                    break
                } else {
                    throw sqliteError(db)
                }
            }

            var updateEdgeStmt: OpaquePointer?
            try prepare(
                db,
                sql: "UPDATE edge_events SET sync_item_n = ?, after_sync_n = ?, classified_with_published = 1 WHERE seq = ?;",
                stmt: &updateEdgeStmt
            )
            defer { sqlite3_finalize(updateEdgeStmt) }

            var latestPromotedNByBucket: [Int64: Int64] = [:]

            for ref in edgeRefs {
                let bucket = anchorBucket(for: ref.afterSyncN)
                let updatedSyncN: Int64?
                let updatedAfterN: Int64
                if let assigned = newSyncNByEdgeSeq[ref.seq] {
                    updatedSyncN = assigned
                    updatedAfterN = assigned
                    latestPromotedNByBucket[bucket] = assigned
                } else {
                    if let existing = ref.syncItemN, let moved = remappedNs[existing] {
                        updatedSyncN = moved
                    } else {
                        updatedSyncN = ref.syncItemN
                    }
                    if let precededByPromoted = latestPromotedNByBucket[bucket] {
                        updatedAfterN = precededByPromoted
                    } else if let moved = remappedNs[ref.afterSyncN] {
                        updatedAfterN = moved
                    } else {
                        updatedAfterN = ref.afterSyncN
                    }
                }

                sqlite3_reset(updateEdgeStmt)
                sqlite3_clear_bindings(updateEdgeStmt)
                if let updatedSyncN {
                    sqlite3_bind_int64(updateEdgeStmt, 1, updatedSyncN)
                } else {
                    sqlite3_bind_null(updateEdgeStmt, 1)
                }
                sqlite3_bind_int64(updateEdgeStmt, 2, updatedAfterN)
                sqlite3_bind_int64(updateEdgeStmt, 3, ref.seq)
                guard sqlite3_step(updateEdgeStmt) == SQLITE_DONE else {
                    throw sqliteError(db)
                }
            }

            return createdItems
        }
    }

    // MARK: - Reading Pending Items

    package func pendingSyncItems(after lowerExclusive: Int64? = nil, limit: Int? = nil) throws -> [DeviceSyncItem] {
        let db = try requireDB()
        var sql = "SELECT payload_json FROM sync_items"
        if lowerExclusive != nil {
            sql += " WHERE n > ?"
        }
        sql += " ORDER BY n ASC"
        if limit != nil {
            sql += " LIMIT ?"
        }
        sql += ";"

        var stmt: OpaquePointer?
        try prepare(db, sql: sql, stmt: &stmt)
        defer { sqlite3_finalize(stmt) }

        var bindIndex: Int32 = 1
        if let lowerExclusive {
            sqlite3_bind_int64(stmt, bindIndex, lowerExclusive)
            bindIndex += 1
        }
        if let limit {
            sqlite3_bind_int64(stmt, bindIndex, Int64(limit))
        }

        var items: [DeviceSyncItem] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_ROW {
                let data = readBlob(stmt, column: 0)
                do {
                    let item = try decoder.decode(DeviceSyncItem.self, from: data)
                    items.append(item)
                } catch {
                    throw DeviceOutboxError.decodingError(error.localizedDescription)
                }
            } else if step == SQLITE_DONE {
                break
            } else {
                throw sqliteError(db)
            }
        }
        return items
    }

    package func pendingEdgeEvents(limit: Int = 500) throws -> [PendingDeviceEdgeEvent] {
        let db = try requireDB()
        var stmt: OpaquePointer?
        try prepare(
            db,
            sql: """
                SELECT seq, payload_json, sync_item_n, after_sync_n, properties_already_synced
                FROM edge_events
                ORDER BY seq ASC
                LIMIT ?;
                """,
            stmt: &stmt
        )
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(max(1, limit)))

        var results: [PendingDeviceEdgeEvent] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_ROW {
                let seq = sqlite3_column_int64(stmt, 0)
                let data = readBlob(stmt, column: 1)
                let syncItemN: Int64? = sqlite3_column_type(stmt, 2) == SQLITE_NULL
                    ? nil
                    : sqlite3_column_int64(stmt, 2)
                let afterSyncN = sqlite3_column_int64(stmt, 3)
                let propsSynced = sqlite3_column_int(stmt, 4) != 0
                let event: DeviceEdgeEvent
                do {
                    event = try decoder.decode(DeviceEdgeEvent.self, from: data)
                } catch {
                    throw DeviceOutboxError.decodingError(error.localizedDescription)
                }
                results.append(
                    PendingDeviceEdgeEvent(
                        sequence: seq,
                        event: event,
                        syncItemN: syncItemN,
                        afterSyncN: afterSyncN,
                        propertiesAlreadySynced: propsSynced
                    )
                )
            } else if step == SQLITE_DONE {
                break
            } else {
                throw sqliteError(db)
            }
        }
        return results
    }

    // MARK: - Wire Tracking, Acknowledgement, & Fallback Promotion

    /// Atomically reads a bounded contiguous prefix of pending `sync_items` and freezes
    /// their sequence numbers (`max_sent_n = MAX(max_sent_n, batch.last.n)`) in a single
    /// SQLite transaction.
    ///
    /// Because selection and freezing execute atomically with no suspension points, a
    /// concurrent `promoteAllEdgeEventsToSync()` can never renumber or shift any item
    /// inside the returned batch.
    ///
    /// When `requireEmptyEdgeBeforeDrainSensitive` is `true` and the candidate batch contains
    /// an `edge_sent: true` event or an `identify`/`reset` while `edge_events` is non-empty,
    /// returns `needsPreSyncEdgeDrain = true` WITHOUT advancing `max_sent_n`, allowing the
    /// coordinator to drain `edge_events` first.
    package func selectAndFreezeSyncBatch(
        limit: Int,
        maxBytes: Int,
        requireEmptyEdgeBeforeDrainSensitive: Bool,
        requireEmptyEdgeBeforeAnySync: Bool = false,
        ifInstallId expectedInstallId: UUID? = nil
    ) throws -> (install: DeviceInstallState, items: [DeviceSyncItem], needsPreSyncEdgeDrain: Bool) {
        let db = try requireDB()
        return try inTransaction(db) {
            let state = try readInstallState(db: db)
            if let expectedInstallId, state.installId != expectedInstallId {
                throw DeviceOutboxError.installMismatch
            }
            guard !state.isTombstoned else {
                throw DeviceOutboxError.tombstoned
            }

            if requireEmptyEdgeBeforeAnySync {
                var edgeCountStmt: OpaquePointer?
                try prepare(db, sql: "SELECT 1 FROM edge_events LIMIT 1;", stmt: &edgeCountStmt)
                defer { sqlite3_finalize(edgeCountStmt) }
                if sqlite3_step(edgeCountStmt) == SQLITE_ROW {
                    return (state, [], true)
                }
            }

            var selectStmt: OpaquePointer?
            try prepare(
                db,
                sql: "SELECT payload_json FROM sync_items ORDER BY n ASC LIMIT ?;",
                stmt: &selectStmt
            )
            defer { sqlite3_finalize(selectStmt) }
            sqlite3_bind_int64(selectStmt, 1, Int64(max(1, limit)))

            var rawRows: [(item: DeviceSyncItem, bytes: Int)] = []
            while true {
                let step = sqlite3_step(selectStmt)
                if step == SQLITE_ROW {
                    let data = readBlob(selectStmt, column: 0)
                    let item = try decoder.decode(DeviceSyncItem.self, from: data)
                    rawRows.append((item, data.count))
                } else if step == SQLITE_DONE {
                    break
                } else {
                    throw sqliteError(db)
                }
            }

            // Trim to byte budget while always retaining at least 1 item.
            var items: [DeviceSyncItem] = []
            items.reserveCapacity(rawRows.count)
            var totalBytes = 0
            for row in rawRows {
                if !items.isEmpty && maxBytes > 0 && totalBytes + row.bytes + 2 > maxBytes {
                    break
                }
                items.append(row.item)
                totalBytes += row.bytes + 2
            }

            if requireEmptyEdgeBeforeDrainSensitive {
                let hasDrainSensitive = items.contains { item in
                    switch item.payload {
                    case .event(_, _, _, let edgeSent):
                        return edgeSent
                    case .identify, .reset:
                        return true
                    default:
                        return false
                    }
                }
                if hasDrainSensitive {
                    var edgeCountStmt: OpaquePointer?
                    try prepare(db, sql: "SELECT 1 FROM edge_events LIMIT 1;", stmt: &edgeCountStmt)
                    defer { sqlite3_finalize(edgeCountStmt) }
                    if sqlite3_step(edgeCountStmt) == SQLITE_ROW {
                        return (state, [], true)
                    }
                }
            }

            var updatedMaxSent = state.maxSentSequenceNumber
            var updatedSentDistinctId = state.sentDistinctId
            if let lastN = items.last?.n, lastN > state.maxSentSequenceNumber {
                // Only advance `max_sent_n` and `sent_distinct_id` for items strictly beyond the
                // existing frozen high-water mark, so retrying a shorter prefix (e.g. after 413)
                // never rolls `sent_distinct_id` back behind `max_sent_n`.
                for item in items where item.n > state.maxSentSequenceNumber {
                    switch item.payload {
                    case .identify(let id), .reset(let id):
                        updatedSentDistinctId = id
                    default:
                        break
                    }
                }
                updatedMaxSent = lastN
                var freezeStmt: OpaquePointer?
                try prepare(
                    db,
                    sql: "UPDATE install_meta SET max_sent_n = ?, sent_distinct_id = ? WHERE id = 1;",
                    stmt: &freezeStmt
                )
                defer { sqlite3_finalize(freezeStmt) }
                sqlite3_bind_int64(freezeStmt, 1, updatedMaxSent)
                bindText(freezeStmt, index: 2, value: updatedSentDistinctId)
                guard sqlite3_step(freezeStmt) == SQLITE_DONE else {
                    throw sqliteError(db)
                }
            }

            let updatedState = DeviceInstallState(
                installId: state.installId,
                nextSequenceNumber: state.nextSequenceNumber,
                lastTaken: state.lastTaken,
                maxSentSequenceNumber: updatedMaxSent,
                initialDistinctId: state.initialDistinctId,
                currentDistinctId: state.currentDistinctId,
                sentDistinctId: updatedSentDistinctId,
                isTombstoned: state.isTombstoned
            )
            return (updatedState, items, false)
        }
    }

    /// Records that all `sync_items` up to `maxN` have been transmitted on the wire.
    /// Items with `n <= max_sent_n` are never renumbered or mutated in place.
    package func markSyncItemsSent(through maxN: Int64) throws {
        let db = try requireDB()
        try inTransaction(db) {
            var stmt: OpaquePointer?
            try prepare(
                db,
                sql: "UPDATE install_meta SET max_sent_n = MAX(max_sent_n, ?) WHERE id = 1;",
                stmt: &stmt
            )
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, maxN)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw sqliteError(db)
            }
        }
    }

    /// Drops all `sync_items` with `n <= taken`, advances `last_taken`, and preserves
    /// strictly monotonic `next_n` (`next_n >= taken + 1`).
    /// Updates `current_distinct_id` to `serverDistinctId` only when no newer pending
    /// `identify` or `reset` item remains in `sync_items`.
    /// When `ifInstallId` is provided, returns without mutating if the install has already
    /// been reset to a different UUID.
    package func acknowledgeSync(
        through taken: Int64,
        serverDistinctId: String? = nil,
        ifInstallId expectedInstallId: UUID? = nil
    ) throws {
        let db = try requireDB()
        try inTransaction(db) {
            let state = try readInstallState(db: db)
            if let expectedInstallId, state.installId != expectedInstallId {
                return
            }

            var deleteStmt: OpaquePointer?
            try prepare(db, sql: "DELETE FROM sync_items WHERE n <= ?;", stmt: &deleteStmt)
            defer { sqlite3_finalize(deleteStmt) }
            sqlite3_bind_int64(deleteStmt, 1, taken)
            guard sqlite3_step(deleteStmt) == SQLITE_DONE else {
                throw sqliteError(db)
            }

            let updatedLastTaken = max(state.lastTaken, taken)
            let updatedMaxSent = max(state.maxSentSequenceNumber, updatedLastTaken)
            let updatedNextN = max(state.nextSequenceNumber, updatedLastTaken + 1)

            var updatedDistinctId = state.currentDistinctId
            var updatedSentDistinctId = state.sentDistinctId
            if let serverDistinctId, !serverDistinctId.isEmpty {
                let hasPendingIdentityChange = try hasPendingIdentityMutationLocked(db: db)
                if !hasPendingIdentityChange {
                    updatedDistinctId = serverDistinctId
                }
                let hasFrozenUnackedIdentityChange = try hasFrozenIdentityMutationLocked(
                    db: db,
                    through: updatedMaxSent
                )
                if !hasFrozenUnackedIdentityChange {
                    updatedSentDistinctId = serverDistinctId
                }
            }

            var updateStmt: OpaquePointer?
            try prepare(
                db,
                sql: """
                    UPDATE install_meta
                    SET last_taken = ?, max_sent_n = ?, next_n = ?, current_distinct_id = ?, sent_distinct_id = ?
                    WHERE id = 1;
                    """,
                stmt: &updateStmt
            )
            defer { sqlite3_finalize(updateStmt) }
            sqlite3_bind_int64(updateStmt, 1, updatedLastTaken)
            sqlite3_bind_int64(updateStmt, 2, updatedMaxSent)
            sqlite3_bind_int64(updateStmt, 3, updatedNextN)
            bindText(updateStmt, index: 4, value: updatedDistinctId)
            bindText(updateStmt, index: 5, value: updatedSentDistinctId)
            guard sqlite3_step(updateStmt) == SQLITE_DONE else {
                throw sqliteError(db)
            }
        }
    }

    package func acknowledgeEdgeEvents(
        sequences: [Int64],
        ifInstallId expectedInstallId: UUID? = nil
    ) throws {
        guard !sequences.isEmpty else { return }
        let db = try requireDB()
        try inTransaction(db) {
            if let expectedInstallId {
                let state = try readInstallState(db: db)
                guard state.installId == expectedInstallId else {
                    return
                }
            }
            var stmt: OpaquePointer?
            try prepare(db, sql: "DELETE FROM edge_events WHERE seq = ?;", stmt: &stmt)
            defer { sqlite3_finalize(stmt) }
            for seq in sequences {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_int64(stmt, 1, seq)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw sqliteError(db)
                }
            }
        }
    }

    /// Promotes all pending `edge_events` into `sync_items` (`edge_sent: false`) when
    /// `POST /v1/events` returns `404`. Runs in a single atomic SQLite transaction.
    ///
    /// - Never mutates or renumbers any `sync_item` with `n <= max_sent_n` (already transmitted).
    /// - Splices unsent `edge_events` into their exact chronological capture position (`after_sync_n`)
    ///   before any unsent `identify`/`reset` items so capture-time identity and ordering are preserved!
    /// - For counted events whose linked `sync_item` (`sync_item_n`) is still unsent: flips
    ///   `edge_sent` from `true` to `false` in place at its exact position (zero double-counting).
    /// - For events whose `$set`/`$set_once` were already emitted via a `kind: "set"` item:
    ///   strips `$set` and `$set_once` from the promoted event properties.
    package func promoteAllEdgeEventsToSync(
        ifInstallId expectedInstallId: UUID? = nil
    ) throws -> [DeviceSyncItem] {
        let db = try requireDB()
        return try inTransaction(db) {
            let state = try readInstallState(db: db)
            if let expectedInstallId, state.installId != expectedInstallId {
                throw DeviceOutboxError.installMismatch
            }
            guard !state.isTombstoned else {
                throw DeviceOutboxError.tombstoned
            }

            var selectEdgeStmt: OpaquePointer?
            try prepare(
                db,
                sql: """
                    SELECT seq, payload_json, sync_item_n, after_sync_n, properties_already_synced
                    FROM edge_events
                    ORDER BY seq ASC;
                    """,
                stmt: &selectEdgeStmt
            )
            defer { sqlite3_finalize(selectEdgeStmt) }

            var pendingEdges: [PendingDeviceEdgeEvent] = []
            while true {
                let step = sqlite3_step(selectEdgeStmt)
                if step == SQLITE_ROW {
                    let seq = sqlite3_column_int64(selectEdgeStmt, 0)
                    let data = readBlob(selectEdgeStmt, column: 1)
                    let syncItemN: Int64? = sqlite3_column_type(selectEdgeStmt, 2) == SQLITE_NULL
                        ? nil
                        : sqlite3_column_int64(selectEdgeStmt, 2)
                    let afterSyncN = sqlite3_column_int64(selectEdgeStmt, 3)
                    let propsSynced = sqlite3_column_int(selectEdgeStmt, 4) != 0
                    let event = try decoder.decode(DeviceEdgeEvent.self, from: data)
                    pendingEdges.append(
                        PendingDeviceEdgeEvent(
                            sequence: seq,
                            event: event,
                            syncItemN: syncItemN,
                            afterSyncN: afterSyncN,
                            propertiesAlreadySynced: propsSynced
                        )
                    )
                } else if step == SQLITE_DONE {
                    break
                } else {
                    throw sqliteError(db)
                }
            }

            guard !pendingEdges.isEmpty else { return [] }

            let sentBoundary = max(state.lastTaken, state.maxSentSequenceNumber)

            // Read all unsent sync items (n > sentBoundary) in order.
            var selectUnsentStmt: OpaquePointer?
            try prepare(
                db,
                sql: "SELECT payload_json FROM sync_items WHERE n > ? ORDER BY n ASC;",
                stmt: &selectUnsentStmt
            )
            defer { sqlite3_finalize(selectUnsentStmt) }
            sqlite3_bind_int64(selectUnsentStmt, 1, sentBoundary)

            var unsentSyncItems: [DeviceSyncItem] = []
            while true {
                let step = sqlite3_step(selectUnsentStmt)
                if step == SQLITE_ROW {
                    let data = readBlob(selectUnsentStmt, column: 0)
                    unsentSyncItems.append(try decoder.decode(DeviceSyncItem.self, from: data))
                } else if step == SQLITE_DONE {
                    break
                } else {
                    throw sqliteError(db)
                }
            }

            // Partition pending edge events into:
            // 1. Linked counted events (flip matching unsent sync_item edge_sent -> false, preserving metadata;
            //    if the linked sync_item was already sent/acknowledged with edge_sent=true and `/v1/events`
            //    now returns 404, retire the Edge copy so it neither double-counts nor livelocks sync).
            // 2. Unlinked events to splice at their capture position (after_sync_n), refusing to promote
            //    pre-boundary events whose capture-time distinctId no longer matches `state.sentDistinctId`
            //    (e.g. after a `reset`/`identify` already synced during an `/v1/events` outage) so an old
            //    person's event is never misattributed to the current person.
            var flipSyncByN: [Int64: PendingDeviceEdgeEvent] = [:]
            var spliceBeforeFirstUnsent: [PendingDeviceEdgeEvent] = []
            var spliceAfterAnchor: [Int64: [PendingDeviceEdgeEvent]] = [:]

            let unsentNs = Set(unsentSyncItems.map(\.n))

            for entry in pendingEdges {
                if let existingN = entry.syncItemN {
                    if unsentNs.contains(existingN) {
                        flipSyncByN[existingN] = entry
                    } else {
                        LogDebug("Retiring Edge copy of already-synced counted event '\(entry.event.event)' (n=\(existingN)) on /v1/events 404")
                    }
                    continue
                }

                if entry.afterSyncN <= sentBoundary {
                    if entry.event.distinctId == state.sentDistinctId {
                        spliceBeforeFirstUnsent.append(entry)
                    } else {
                        LogWarning("Dropping stale pre-identity-change Edge event '\(entry.event.event)' on /v1/events 404 to prevent misattribution across identity boundary")
                    }
                } else if unsentNs.contains(entry.afterSyncN) {
                    spliceAfterAnchor[entry.afterSyncN, default: []].append(entry)
                } else {
                    // Anchor was already dropped or doesn't exist; place at the earliest unsent boundary
                    // if before the first unsent item (only when identity matches), otherwise append at tail.
                    if let firstUnsentN = unsentSyncItems.first?.n, entry.afterSyncN < firstUnsentN {
                        if entry.event.distinctId == state.sentDistinctId {
                            spliceBeforeFirstUnsent.append(entry)
                        } else {
                            LogWarning("Dropping stale pre-identity-change Edge event '\(entry.event.event)' on /v1/events 404 to prevent misattribution across identity boundary")
                        }
                    } else {
                        let tailAnchor = unsentSyncItems.last?.n ?? sentBoundary
                        if tailAnchor <= sentBoundary {
                            if entry.event.distinctId == state.sentDistinctId {
                                spliceBeforeFirstUnsent.append(entry)
                            } else {
                                LogWarning("Dropping stale pre-identity-change Edge event '\(entry.event.event)' on /v1/events 404 to prevent misattribution across identity boundary")
                            }
                        } else {
                            spliceAfterAnchor[tailAnchor, default: []].append(entry)
                        }
                    }
                }
            }

            func makePromotedPayload(from entry: PendingDeviceEdgeEvent) -> DeviceSyncItemPayload {
                let baseProperties: [String: AnyCodable]
                if entry.propertiesAlreadySynced {
                    var stripped = entry.event.properties
                    stripped.removeValue(forKey: "$set")
                    stripped.removeValue(forKey: "$set_once")
                    baseProperties = stripped
                } else {
                    baseProperties = entry.event.properties
                }
                let properties = Self.mergeFallbackMetadata(
                    into: baseProperties,
                    value: entry.event.value,
                    entityId: entry.event.entityId
                )
                return .event(
                    name: entry.event.event,
                    at: entry.event.at,
                    properties: properties,
                    edgeSent: false
                )
            }

            // Build the merged unsent payload list in exact chronological capture order.
            var mergedPayloads: [(payload: DeviceSyncItemPayload, isPromoted: Bool)] = []
            for entry in spliceBeforeFirstUnsent {
                mergedPayloads.append((makePromotedPayload(from: entry), true))
            }
            for item in unsentSyncItems {
                if let linkedEdge = flipSyncByN[item.n],
                   case .event(let name, let at, let properties, true) = item.payload
                {
                    let enriched = Self.mergeFallbackMetadata(
                        into: properties,
                        value: linkedEdge.event.value,
                        entityId: linkedEdge.event.entityId
                    )
                    mergedPayloads.append((.event(name: name, at: at, properties: enriched, edgeSent: false), true))
                } else {
                    mergedPayloads.append((item.payload, false))
                }
                if let attached = spliceAfterAnchor[item.n] {
                    for entry in attached {
                        mergedPayloads.append((makePromotedPayload(from: entry), true))
                    }
                }
            }

            // Replace unsent sync_items with contiguous re-numbered rows starting at sentBoundary + 1.
            var deleteUnsentStmt: OpaquePointer?
            try prepare(db, sql: "DELETE FROM sync_items WHERE n > ?;", stmt: &deleteUnsentStmt)
            defer { sqlite3_finalize(deleteUnsentStmt) }
            sqlite3_bind_int64(deleteUnsentStmt, 1, sentBoundary)
            guard sqlite3_step(deleteUnsentStmt) == SQLITE_DONE else {
                throw sqliteError(db)
            }

            var insertStmt: OpaquePointer?
            try prepare(
                db,
                sql: "INSERT INTO sync_items (n, kind, payload_json, created_at) VALUES (?, ?, ?, ?);",
                stmt: &insertStmt
            )
            defer { sqlite3_finalize(insertStmt) }

            var promotedItems: [DeviceSyncItem] = []
            var nextN = sentBoundary + 1
            let nowEpoch = Date().timeIntervalSince1970

            for entry in mergedPayloads {
                let item = DeviceSyncItem(n: nextN, payload: entry.payload)
                let data: Data
                do {
                    data = try encoder.encode(item)
                } catch {
                    throw DeviceOutboxError.encodingError(error.localizedDescription)
                }
                sqlite3_reset(insertStmt)
                sqlite3_clear_bindings(insertStmt)
                sqlite3_bind_int64(insertStmt, 1, item.n)
                bindText(insertStmt, index: 2, value: entry.payload.kindName)
                bindBlob(insertStmt, index: 3, data: data)
                sqlite3_bind_double(insertStmt, 4, nowEpoch)
                guard sqlite3_step(insertStmt) == SQLITE_DONE else {
                    throw sqliteError(db)
                }
                if entry.isPromoted {
                    promotedItems.append(item)
                }
                nextN += 1
            }

            let updatedNextN = max(state.nextSequenceNumber, nextN)
            var metaStmt: OpaquePointer?
            try prepare(db, sql: "UPDATE install_meta SET next_n = ? WHERE id = 1;", stmt: &metaStmt)
            defer { sqlite3_finalize(metaStmt) }
            sqlite3_bind_int64(metaStmt, 1, updatedNextN)
            guard sqlite3_step(metaStmt) == SQLITE_DONE else {
                throw sqliteError(db)
            }

            // All pending edge_events have either been promoted/flipped into sync_items or
            // safely retired (already-sent counted copy or pre-boundary cross-identity event).
            try execute(db, sql: "DELETE FROM edge_events;")

            return promotedItems
        }
    }

    // MARK: - Tombstone (410 Gone) & Install Reset

    /// Marks the current install permanently tombstoned (`410 Gone`) and wipes all queued items.
    /// When `ifInstallId` is provided, the mutation is atomic and conditional on the persisted
    /// `install_id` still matching `ifInstallId`, preventing a late `410` from tombstoning a
    /// freshly reset install.
    @discardableResult
    package func markTombstoned(ifInstallId expectedInstallId: UUID? = nil) throws -> Bool {
        let db = try requireDB()
        return try inTransaction(db) {
            if let expectedInstallId {
                let state = try readInstallState(db: db)
                guard state.installId == expectedInstallId else {
                    return false
                }
            }
            try execute(db, sql: "DELETE FROM sync_items;")
            try execute(db, sql: "DELETE FROM edge_events;")
            try execute(db, sql: "UPDATE install_meta SET tombstoned = 1 WHERE id = 1;")
            return true
        }
    }

    /// Mints a brand-new `install` UUID, resets `next_n = 1` and `last_taken = 0`,
    /// clears `tombstoned = false`, wipes pending queues, and sets the distinct ID
    /// for the new install.
    @discardableResult
    package func resetInstall(
        newDistinctId: String,
        newInstallId: UUID = UUID.v7()
    ) throws -> DeviceInstallState {
        let db = try requireDB()
        return try inTransaction(db) {
            try execute(db, sql: "DELETE FROM sync_items;")
            try execute(db, sql: "DELETE FROM edge_events;")

            var stmt: OpaquePointer?
            try prepare(
                db,
                sql: """
                    UPDATE install_meta
                    SET install_id = ?,
                        next_n = 1,
                        last_taken = 0,
                        max_sent_n = 0,
                        initial_distinct_id = ?,
                        current_distinct_id = ?,
                        sent_distinct_id = ?,
                        tombstoned = 0
                    WHERE id = 1;
                    """,
                stmt: &stmt
            )
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, index: 1, value: newInstallId.uuidString.lowercased())
            bindText(stmt, index: 2, value: newDistinctId)
            bindText(stmt, index: 3, value: newDistinctId)
            bindText(stmt, index: 4, value: newDistinctId)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw sqliteError(db)
            }

            return DeviceInstallState(
                installId: newInstallId,
                nextSequenceNumber: 1,
                lastTaken: 0,
                maxSentSequenceNumber: 0,
                initialDistinctId: newDistinctId,
                currentDistinctId: newDistinctId,
                sentDistinctId: newDistinctId,
                isTombstoned: false
            )
        }
    }

    // MARK: - Private SQLite Helpers

    private static func configureAndMigrate(
        db: OpaquePointer,
        initialDistinctId: String?,
        installId: UUID?
    ) throws {
        _ = sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        _ = sqlite3_exec(db, "PRAGMA synchronous=NORMAL;", nil, nil, nil)
        _ = sqlite3_exec(db, "PRAGMA foreign_keys=ON;", nil, nil, nil)

        var versionStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &versionStmt, nil) == SQLITE_OK else {
            throw DeviceOutboxError.sqliteError(
                code: sqlite3_errcode(db),
                message: String(cString: sqlite3_errmsg(db))
            )
        }
        defer { sqlite3_finalize(versionStmt) }
        let currentVersion: Int32 = sqlite3_step(versionStmt) == SQLITE_ROW ? sqlite3_column_int(versionStmt, 0) : 0

        if currentVersion == 0 {
            let schemaSQL = """
                BEGIN IMMEDIATE;
                CREATE TABLE IF NOT EXISTS install_meta (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    install_id TEXT NOT NULL,
                    next_n INTEGER NOT NULL,
                    last_taken INTEGER NOT NULL,
                    max_sent_n INTEGER NOT NULL DEFAULT 0,
                    initial_distinct_id TEXT NOT NULL,
                    current_distinct_id TEXT NOT NULL,
                    sent_distinct_id TEXT NOT NULL,
                    tombstoned INTEGER NOT NULL DEFAULT 0
                );
                CREATE TABLE IF NOT EXISTS sync_items (
                    n INTEGER PRIMARY KEY,
                    kind TEXT NOT NULL,
                    payload_json BLOB NOT NULL,
                    created_at REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS edge_events (
                    seq INTEGER PRIMARY KEY AUTOINCREMENT,
                    event_id TEXT NOT NULL UNIQUE,
                    event_name TEXT NOT NULL,
                    distinct_id TEXT NOT NULL,
                    at_epoch REAL NOT NULL,
                    payload_json BLOB NOT NULL,
                    sync_item_n INTEGER,
                    after_sync_n INTEGER NOT NULL DEFAULT 0,
                    properties_already_synced INTEGER NOT NULL DEFAULT 0,
                    classified_with_published INTEGER NOT NULL DEFAULT 1
                );
                PRAGMA user_version = \(schemaVersion);
                COMMIT;
                """
            var errMsg: UnsafeMutablePointer<CChar>?
            let rc = sqlite3_exec(db, schemaSQL, nil, nil, &errMsg)
            if rc != SQLITE_OK {
                let message = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
                sqlite3_free(errMsg)
                _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
                throw DeviceOutboxError.sqliteError(code: rc, message: message)
            }
        } else if currentVersion != schemaVersion {
            throw DeviceOutboxError.invalidState("Unsupported device_outbox schema version: \(currentVersion)")
        }

        // Seed install_meta row if absent (first open).
        var checkStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM install_meta WHERE id = 1;", -1, &checkStmt, nil) == SQLITE_OK else {
            throw DeviceOutboxError.sqliteError(
                code: sqlite3_errcode(db),
                message: String(cString: sqlite3_errmsg(db))
            )
        }
        defer { sqlite3_finalize(checkStmt) }
        let exists = sqlite3_step(checkStmt) == SQLITE_ROW && sqlite3_column_int(checkStmt, 0) > 0
        if !exists {
            let newInstall = (installId ?? UUID.v7()).uuidString.lowercased()
            let distinct = initialDistinctId ?? "$anon_\(UUID.v7().uuidString.lowercased())"
            var insertStmt: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                """
                INSERT INTO install_meta (
                    id, install_id, next_n, last_taken, max_sent_n,
                    initial_distinct_id, current_distinct_id, sent_distinct_id, tombstoned
                ) VALUES (1, ?, 1, 0, 0, ?, ?, ?, 0);
                """,
                -1,
                &insertStmt,
                nil
            ) == SQLITE_OK else {
                throw DeviceOutboxError.sqliteError(
                    code: sqlite3_errcode(db),
                    message: String(cString: sqlite3_errmsg(db))
                )
            }
            defer { sqlite3_finalize(insertStmt) }
            sqlite3_bind_text(insertStmt, 1, newInstall, -1, deviceOutboxSQLiteTransient)
            sqlite3_bind_text(insertStmt, 2, distinct, -1, deviceOutboxSQLiteTransient)
            sqlite3_bind_text(insertStmt, 3, distinct, -1, deviceOutboxSQLiteTransient)
            sqlite3_bind_text(insertStmt, 4, distinct, -1, deviceOutboxSQLiteTransient)
            guard sqlite3_step(insertStmt) == SQLITE_DONE else {
                throw DeviceOutboxError.sqliteError(
                    code: sqlite3_errcode(db),
                    message: String(cString: sqlite3_errmsg(db))
                )
            }
        }
    }

    private func insertSyncItemLocked(
        db: OpaquePointer,
        payload: DeviceSyncItemPayload,
        nextN: Int64,
        maxBytes: Int? = nil
    ) throws -> DeviceSyncItem {
        let item = DeviceSyncItem(n: nextN, payload: payload)
        let data: Data
        do {
            data = try encoder.encode(item)
        } catch {
            throw DeviceOutboxError.encodingError(error.localizedDescription)
        }
        if let maxBytes, data.count > maxBytes {
            throw DeviceOutboxError.payloadTooLarge(bytes: data.count, limit: maxBytes)
        }

        var insertStmt: OpaquePointer?
        try prepare(
            db,
            sql: "INSERT INTO sync_items (n, kind, payload_json, created_at) VALUES (?, ?, ?, ?);",
            stmt: &insertStmt
        )
        defer { sqlite3_finalize(insertStmt) }
        sqlite3_bind_int64(insertStmt, 1, item.n)
        bindText(insertStmt, index: 2, value: payload.kindName)
        bindBlob(insertStmt, index: 3, data: data)
        sqlite3_bind_double(insertStmt, 4, Date().timeIntervalSince1970)
        guard sqlite3_step(insertStmt) == SQLITE_DONE else {
            throw sqliteError(db)
        }

        let updatedDistinctId: String?
        switch payload {
        case .identify(let id), .reset(let id):
            updatedDistinctId = id
        default:
            updatedDistinctId = nil
        }

        if let updatedDistinctId {
            var metaStmt: OpaquePointer?
            try prepare(
                db,
                sql: "UPDATE install_meta SET next_n = ?, current_distinct_id = ? WHERE id = 1;",
                stmt: &metaStmt
            )
            defer { sqlite3_finalize(metaStmt) }
            sqlite3_bind_int64(metaStmt, 1, nextN + 1)
            bindText(metaStmt, index: 2, value: updatedDistinctId)
            guard sqlite3_step(metaStmt) == SQLITE_DONE else {
                throw sqliteError(db)
            }
        } else {
            var metaStmt: OpaquePointer?
            try prepare(db, sql: "UPDATE install_meta SET next_n = ? WHERE id = 1;", stmt: &metaStmt)
            defer { sqlite3_finalize(metaStmt) }
            sqlite3_bind_int64(metaStmt, 1, nextN + 1)
            guard sqlite3_step(metaStmt) == SQLITE_DONE else {
                throw sqliteError(db)
            }
        }

        return item
    }

    private func insertEdgeEventLocked(
        db: OpaquePointer,
        event: DeviceEdgeEvent,
        syncItemN: Int64?,
        afterSyncN: Int64,
        propertiesAlreadySynced: Bool,
        classifiedWithPublished: Bool,
        maxBytes: Int? = nil,
        nextNForFallbackEstimate: Int64 = 1
    ) throws -> PendingDeviceEdgeEvent {
        let data: Data
        do {
            data = try encoder.encode(event)
        } catch {
            throw DeviceOutboxError.encodingError(error.localizedDescription)
        }
        if let maxBytes {
            if data.count > maxBytes {
                throw DeviceOutboxError.payloadTooLarge(bytes: data.count, limit: maxBytes)
            }
            // Also ensure a near-limit event cannot exceed `maxBytes` if later promoted into
            // `sync_items` on `/v1/events` 404 fallback or `counted_events` reconciliation.
            if data.count > max(0, maxBytes - 512) {
                let fallbackProps = Self.mergeFallbackMetadata(
                    into: event.properties,
                    value: event.value,
                    entityId: event.entityId
                )
                let fallbackSyncItem = DeviceSyncItem(
                    n: nextNForFallbackEstimate,
                    payload: .event(name: event.event, at: event.at, properties: fallbackProps, edgeSent: false)
                )
                let fallbackData = try encoder.encode(fallbackSyncItem)
                if fallbackData.count > maxBytes {
                    throw DeviceOutboxError.payloadTooLarge(bytes: fallbackData.count, limit: maxBytes)
                }
            }
        }

        var stmt: OpaquePointer?
        try prepare(
            db,
            sql: """
                INSERT INTO edge_events (
                    event_id, event_name, distinct_id, at_epoch, payload_json,
                    sync_item_n, after_sync_n, properties_already_synced, classified_with_published
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
                """,
            stmt: &stmt
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: event.id)
        bindText(stmt, index: 2, value: event.event)
        bindText(stmt, index: 3, value: event.distinctId)
        sqlite3_bind_double(stmt, 4, event.at.timeIntervalSince1970)
        bindBlob(stmt, index: 5, data: data)
        if let syncItemN {
            sqlite3_bind_int64(stmt, 6, syncItemN)
        } else {
            sqlite3_bind_null(stmt, 6)
        }
        sqlite3_bind_int64(stmt, 7, afterSyncN)
        sqlite3_bind_int(stmt, 8, propertiesAlreadySynced ? 1 : 0)
        sqlite3_bind_int(stmt, 9, classifiedWithPublished ? 1 : 0)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw sqliteError(db)
        }
        let seq = sqlite3_last_insert_rowid(db)
        return PendingDeviceEdgeEvent(
            sequence: seq,
            event: event,
            syncItemN: syncItemN,
            afterSyncN: afterSyncN,
            propertiesAlreadySynced: propertiesAlreadySynced
        )
    }

    private func hasPendingIdentityMutationLocked(db: OpaquePointer) throws -> Bool {
        var stmt: OpaquePointer?
        try prepare(
            db,
            sql: "SELECT 1 FROM sync_items WHERE kind IN ('identify', 'reset') LIMIT 1;",
            stmt: &stmt
        )
        defer { sqlite3_finalize(stmt) }
        let step = sqlite3_step(stmt)
        if step == SQLITE_ROW { return true }
        if step == SQLITE_DONE { return false }
        throw sqliteError(db)
    }

    private func hasFrozenIdentityMutationLocked(db: OpaquePointer, through maxN: Int64) throws -> Bool {
        var stmt: OpaquePointer?
        try prepare(
            db,
            sql: "SELECT 1 FROM sync_items WHERE n <= ? AND kind IN ('identify', 'reset') LIMIT 1;",
            stmt: &stmt
        )
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, maxN)
        let step = sqlite3_step(stmt)
        if step == SQLITE_ROW { return true }
        if step == SQLITE_DONE { return false }
        throw sqliteError(db)
    }

    private func readInstallState(db: OpaquePointer) throws -> DeviceInstallState {
        var stmt: OpaquePointer?
        try prepare(
            db,
            sql: """
                SELECT install_id, next_n, last_taken, max_sent_n, initial_distinct_id, current_distinct_id, sent_distinct_id, tombstoned
                FROM install_meta
                WHERE id = 1;
                """,
            stmt: &stmt
        )
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw DeviceOutboxError.invalidState("Missing install_meta row")
        }
        let rawInstallId = readText(stmt, column: 0)
        guard let installId = UUID(uuidString: rawInstallId) else {
            throw DeviceOutboxError.invalidState("Stored install_id is not a valid UUID")
        }
        let nextN = sqlite3_column_int64(stmt, 1)
        let lastTaken = sqlite3_column_int64(stmt, 2)
        let maxSentN = sqlite3_column_int64(stmt, 3)
        let initialDistinctId = readText(stmt, column: 4)
        let currentDistinctId = readText(stmt, column: 5)
        let sentDistinctId = readText(stmt, column: 6)
        let tombstoned = sqlite3_column_int(stmt, 7) != 0
        return DeviceInstallState(
            installId: installId,
            nextSequenceNumber: nextN,
            lastTaken: lastTaken,
            maxSentSequenceNumber: maxSentN,
            initialDistinctId: initialDistinctId,
            currentDistinctId: currentDistinctId,
            sentDistinctId: sentDistinctId,
            isTombstoned: tombstoned
        )
    }

    // MARK: - Property Helpers

    /// Preserves `DeviceEdgeEvent.value` and `DeviceEdgeEvent.entityId` inside the `properties`
    /// dictionary when delivering an event through single-lane `POST /v1/sync` (whose wire
    /// schema only accepts `name`, `at`, `properties`, and `edge_sent`), without clobbering
    /// explicit caller-supplied keys.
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
            guard let raw = properties[key]?.value as? [String: Any] else {
                return [:]
            }
            return raw.mapValues { AnyCodable($0) }
        }
        return (extractObject(key: "$set"), extractObject(key: "$set_once"))
    }

    private func requireDB() throws -> OpaquePointer {
        guard let db = handle.pointer else {
            throw DeviceOutboxError.invalidState("DeviceOutboxStore is closed")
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
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            sqlite3_free(errMsg)
            throw DeviceOutboxError.sqliteError(code: rc, message: message)
        }
    }

    private func prepare(_ db: OpaquePointer, sql: String, stmt: inout OpaquePointer?) throws {
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK else {
            throw DeviceOutboxError.sqliteError(code: rc, message: String(cString: sqlite3_errmsg(db)))
        }
    }

    private func sqliteError(_ db: OpaquePointer) -> DeviceOutboxError {
        DeviceOutboxError.sqliteError(
            code: sqlite3_errcode(db),
            message: String(cString: sqlite3_errmsg(db))
        )
    }

    private func bindText(_ stmt: OpaquePointer?, index: Int32, value: String) {
        sqlite3_bind_text(stmt, index, value, -1, deviceOutboxSQLiteTransient)
    }

    private func bindBlob(_ stmt: OpaquePointer?, index: Int32, data: Data) {
        if data.isEmpty {
            _ = sqlite3_bind_blob(stmt, index, "", 0, deviceOutboxSQLiteTransient)
        } else {
            _ = data.withUnsafeBytes { rawBuffer in
                sqlite3_bind_blob(
                    stmt,
                    index,
                    rawBuffer.baseAddress,
                    Int32(rawBuffer.count),
                    deviceOutboxSQLiteTransient
                )
            }
        }
    }

    private func readText(_ stmt: OpaquePointer?, column: Int32) -> String {
        guard let cString = sqlite3_column_text(stmt, column) else { return "" }
        return String(cString: cString)
    }

    private func readBlob(_ stmt: OpaquePointer?, column: Int32) -> Data {
        let byteCount = Int(sqlite3_column_bytes(stmt, column))
        guard byteCount > 0, let bytes = sqlite3_column_blob(stmt, column) else {
            return Data()
        }
        return Data(bytes: bytes, count: byteCount)
    }
}
