import Foundation
import SQLite3

private let deviceStateSQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// MARK: - State Store Types & Errors

package enum DeviceStateStoreError: LocalizedError, Equatable, Sendable {
    case tombstoned
    case sqliteError(code: Int32, message: String)
    case encodingError(String)
    case decodingError(String)
    case invalidState(String)

    package var errorDescription: String? {
        switch self {
        case .tombstoned:
            return "Device state store is tombstoned (410 Gone); call resetForNewInstall() before mutating"
        case .sqliteError(let code, let message):
            return "Device state store SQLite error (\(code)): \(message)"
        case .encodingError(let message):
            return "Device state store encoding error: \(message)"
        case .decodingError(let message):
            return "Device state store decoding error: \(message)"
        case .invalidState(let message):
            return "Device state store invalid state: \(message)"
        }
    }
}

/// Immutable snapshot of all cached device sync state persisted on disk.
package struct DeviceStateSnapshot: Codable, Equatable, Sendable {
    /// Install UUID that owns this cached snapshot, used to detect and recover from
    /// interrupted cross-store resets.
    package var installId: UUID?
    package var distinctId: String?
    package var revision: Int64?
    package var heard: Date?
    package var lastServerNow: Date?
    package var facts: DeviceFacts?
    package var published: DevicePublished?
    package var records: [DeviceSyncRecord]
    package var answers: [String: DevicePlanAnswer]
    package var home: URL?
    package var assetBaseUrl: URL?
    package var isTombstoned: Bool
    /// Set to `true` when `home` changes due to a regional redirect (`421`),
    /// allowing the next facts response from the destination region to replace cached facts
    /// even if the destination region's sequence starts at a lower revision.
    package var pendingRegionFactsReset: Bool
    /// Monotonic counter incremented whenever `home` changes via regional redirect (`421`)
    /// or install reset/tombstone, used to reject stale cross-region responses.
    package var regionGeneration: UInt64
    /// Distinct ID that owns the currently cached `facts` (tracks identity even if `facts`
    /// were updated by `purchase`/`spend` before the first `sync` response set `distinctId`).
    package var factsDistinctId: String?
    /// Monotonic counter incremented whenever `published` is updated (via `POST /v1/sync`
    /// or `GET /v1/published`) or wiped, used to prevent stale `GET /v1/published` responses
    /// from rolling back newer sync publications.
    package var publishedVersion: UInt64
    /// Raw HTTP `ETag` validator returned by `GET /v1/published` (which may differ from
    /// `published.tag`, e.g. when Edge folds `asset_base_url` into the ETag).
    package var publishedETag: String?

    package init(
        installId: UUID? = nil,
        distinctId: String? = nil,
        revision: Int64? = nil,
        heard: Date? = nil,
        lastServerNow: Date? = nil,
        facts: DeviceFacts? = nil,
        published: DevicePublished? = nil,
        records: [DeviceSyncRecord] = [],
        answers: [String: DevicePlanAnswer] = [:],
        home: URL? = nil,
        assetBaseUrl: URL? = nil,
        isTombstoned: Bool = false,
        pendingRegionFactsReset: Bool = false,
        regionGeneration: UInt64 = 0,
        factsDistinctId: String? = nil,
        publishedVersion: UInt64 = 0,
        publishedETag: String? = nil
    ) {
        self.installId = installId
        self.distinctId = distinctId
        self.revision = revision
        self.heard = heard
        self.lastServerNow = lastServerNow
        self.facts = facts
        self.published = published
        self.records = records
        self.answers = answers
        self.home = home
        self.assetBaseUrl = assetBaseUrl
        self.isTombstoned = isTombstoned
        self.pendingRegionFactsReset = pendingRegionFactsReset
        self.regionGeneration = regionGeneration
        self.factsDistinctId = factsDistinctId
        self.publishedVersion = publishedVersion
        self.publishedETag = publishedETag
    }

    private enum CodingKeys: String, CodingKey {
        case installId
        case distinctId
        case revision
        case heard
        case lastServerNow
        case facts
        case published
        case records
        case answers
        case home
        case assetBaseUrl
        case isTombstoned
        case pendingRegionFactsReset
        case regionGeneration
        case factsDistinctId
        case publishedVersion
        case publishedETag
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.installId = try container.decodeIfPresent(UUID.self, forKey: .installId)
        self.distinctId = try container.decodeIfPresent(String.self, forKey: .distinctId)
        self.revision = try container.decodeIfPresent(Int64.self, forKey: .revision)
        self.heard = try container.decodeIfPresent(Date.self, forKey: .heard)
        self.lastServerNow = try container.decodeIfPresent(Date.self, forKey: .lastServerNow)
        self.facts = try container.decodeIfPresent(DeviceFacts.self, forKey: .facts)
        self.published = try container.decodeIfPresent(DevicePublished.self, forKey: .published)
        self.records = try container.decodeIfPresent([DeviceSyncRecord].self, forKey: .records) ?? []
        self.answers = try container.decodeIfPresent([String: DevicePlanAnswer].self, forKey: .answers) ?? [:]
        self.home = try container.decodeIfPresent(URL.self, forKey: .home)
        self.assetBaseUrl = try container.decodeIfPresent(URL.self, forKey: .assetBaseUrl)
        self.isTombstoned = try container.decodeIfPresent(Bool.self, forKey: .isTombstoned) ?? false
        self.pendingRegionFactsReset = try container.decodeIfPresent(Bool.self, forKey: .pendingRegionFactsReset) ?? false
        self.regionGeneration = try container.decodeIfPresent(UInt64.self, forKey: .regionGeneration) ?? 0
        self.factsDistinctId = try container.decodeIfPresent(String.self, forKey: .factsDistinctId)
        self.publishedVersion = try container.decodeIfPresent(UInt64.self, forKey: .publishedVersion) ?? 0
        self.publishedETag = try container.decodeIfPresent(String.self, forKey: .publishedETag)
    }

    package var factsRevision: Int64? {
        facts?.revision
    }

    /// Facts revision to include in outbound requests; omitted while waiting for the first
    /// facts payload from a new region after a `421` redirect.
    package var requestFactsRevision: Int64? {
        pendingRegionFactsReset ? nil : facts?.revision
    }

    package var publishedTag: String? {
        published?.tag
    }

    package var countedEvents: Set<String> {
        Set(published?.countedEvents ?? [])
    }

    /// Returns decoded `Answer` bytes only when the cached answer matches `planSha256`.
    package func answerData(for experience: String, planSha256: String) -> Data? {
        guard let entry = answers[experience], entry.plan == planSha256 else {
            return nil
        }
        return entry.answerData
    }
}

// MARK: - DeviceStateStore Actor

/// Durable SQLite-backed store for device state returned by `POST /v1/sync`,
/// `POST /v1/purchase`, `POST /v1/spend`, `GET /v1/published`, and `421` redirects.
///
/// Preserves cached `records`, `answers`, `published`, and `facts` whenever a sync
/// response omits them (e.g. `still_open` shortcut or matching tag/revision).
private final class DeviceStateSQLiteHandle: @unchecked Sendable {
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

package actor DeviceStateStore {
    private static let schemaVersion: Int32 = 1

    private let handle: DeviceStateSQLiteHandle
    private var cached: DeviceStateSnapshot
    /// Monotonic in-memory sequence incremented on every `cached` update so observers
    /// never receive out-of-order or regressed snapshots across concurrent actor awaits.
    private var stateSequence: UInt64 = 0
    /// Set when `resetForNewInstall` wipes in-memory state but fails to persist to SQLite,
    /// so subsequent operations retry durable persistence before allowing traffic.
    private var pendingInstallResetId: UUID?
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    package init(databaseURL: URL? = nil) throws {
        self.encoder = DeviceJSONCodec.makeEncoder()
        self.decoder = DeviceJSONCodec.makeDecoder()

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
            resolvedPath = baseDir.appendingPathComponent("device_state.db").path
        }

        var rawHandle: OpaquePointer?
        let openResult = sqlite3_open(resolvedPath, &rawHandle)
        guard openResult == SQLITE_OK, let rawHandle else {
            let message = rawHandle.map { String(cString: sqlite3_errmsg($0)) } ?? "Unable to open database"
            if let rawHandle { sqlite3_close(rawHandle) }
            throw DeviceStateStoreError.sqliteError(code: openResult, message: message)
        }

        _ = sqlite3_busy_timeout(rawHandle, 5_000)

        do {
            try Self.configureAndMigrate(db: rawHandle)
            self.cached = try Self.loadSnapshot(db: rawHandle, decoder: self.decoder)
        } catch {
            sqlite3_close(rawHandle)
            throw error
        }

        self.handle = DeviceStateSQLiteHandle(rawHandle)
    }

    package func close() {
        handle.close()
    }

    // MARK: - Queries

    package func snapshot() -> DeviceStateSnapshot {
        cached
    }

    package func snapshotWithSequence() -> (snapshot: DeviceStateSnapshot, sequence: UInt64) {
        (cached, stateSequence)
    }

    private func commitCached(_ next: DeviceStateSnapshot) {
        cached = next
        stateSequence &+= 1
    }

    /// Returns `true` if a prior `resetForNewInstall` failed to persist durably, or if the
    /// cached snapshot belongs to a different install UUID than `activeInstallId`.
    package func needsInstallReconciliation(for activeInstallId: UUID) -> Bool {
        if pendingInstallResetId != nil {
            return true
        }
        if let cachedInstallId = cached.installId, cachedInstallId != activeInstallId {
            return true
        }
        return false
    }

    /// Atomically verifies `cached` still matches `(expectedCachedInstallId, expectedRegionGeneration)`
    /// and still needs reconciliation for `activeInstallId`, then resets and persists fresh state.
    /// Prevents a stale concurrent reader from wiping a freshly reset/synced install.
    package func reconcileInstallIfNeeded(
        for activeInstallId: UUID,
        expectedCachedInstallId: UUID?,
        expectedRegionGeneration: UInt64
    ) throws -> (snapshot: DeviceStateSnapshot, didReset: Bool) {
        guard cached.installId == expectedCachedInstallId,
              cached.regionGeneration == expectedRegionGeneration else {
            return (cached, false)
        }
        guard needsInstallReconciliation(for: activeInstallId) else {
            return (cached, false)
        }
        let fresh = try resetForNewInstall(installId: activeInstallId)
        return (fresh, true)
    }

    // MARK: - Mutations

    /// Applies a `POST /v1/sync` response.
    ///
    /// When `records`, `answers`, `published`, `facts`, or `home` are `nil` (such as on a
    /// `still_open` shortcut or matching tag/revision), existing cached values are preserved.
    /// Rejects mutations while tombstoned (`410 Gone`), ignores responses from a superseded
    /// region (`expectedRegionGeneration`), and refuses older `facts` revisions for the same
    /// person unless `pendingRegionFactsReset` is set (persisted across retries after a `421`).
    @discardableResult
    package func applySyncResponse(
        _ response: DeviceSyncResponse,
        installId: UUID? = nil,
        expectedRegionGeneration: UInt64? = nil,
        expectedPublishedVersion: UInt64? = nil
    ) throws -> DeviceStateSnapshot {
        guard !cached.isTombstoned else {
            throw DeviceStateStoreError.tombstoned
        }
        if let installId, let currentInstallId = cached.installId, currentInstallId != installId {
            return cached
        }
        if let expectedRegionGeneration, expectedRegionGeneration != cached.regionGeneration {
            return cached
        }
        var next = cached
        if let installId {
            next.installId = installId
        }
        let identityChanged = (cached.distinctId != nil && cached.distinctId != response.id)
            || (cached.factsDistinctId != nil && cached.factsDistinctId != response.id)
        next.distinctId = response.id
        next.revision = response.revision
        next.heard = response.heard
        if let existingNow = next.lastServerNow {
            next.lastServerNow = max(existingNow, response.now)
        } else {
            next.lastServerNow = response.now
        }
        if let records = response.records {
            next.records = records
        }
        if let answers = response.answers {
            next.answers = answers
        }
        let publishedIsCurrent = expectedPublishedVersion == nil
            || expectedPublishedVersion == cached.publishedVersion
        if let published = response.published, publishedIsCurrent {
            if cached.published?.tag != published.tag {
                next.publishedETag = nil
            }
            next.published = published
            next.publishedVersion &+= 1
        }
        if let incomingFacts = response.facts {
            if identityChanged || next.pendingRegionFactsReset || next.facts == nil
                || incomingFacts.revision >= next.facts!.revision
            {
                next.facts = incomingFacts
                next.factsDistinctId = response.id
                next.pendingRegionFactsReset = false
            }
        } else if identityChanged {
            next.facts = nil
            next.factsDistinctId = nil
        }
        if let homeURL = response.homeURL {
            next.home = homeURL
        }
        if publishedIsCurrent {
            if let assetBaseURL = response.assetBaseURL {
                next.assetBaseUrl = assetBaseURL
            } else if let publishedAssetBase = response.published?.assetBaseUrl.flatMap(DeviceEndpoints.validatedOrigin) {
                next.assetBaseUrl = publishedAssetBase
            }
        }
        try persist(next)
        commitCached(next)
        return next
    }

    /// Applies updated facts from `POST /v1/purchase` or `POST /v1/spend`.
    ///
    /// Rejects mutations while tombstoned, ignores stale responses from a previous identity
    /// (`expectedDistinctId`) or superseded region (`expectedRegionGeneration`), and prevents
    /// older `facts.revision` values from overwriting newer cached facts when concurrent
    /// requests complete out of order.
    @discardableResult
    package func applyFacts(
        _ facts: DeviceFacts?,
        serverNow: Date,
        installId: UUID? = nil,
        expectedDistinctId: String? = nil,
        expectedRegionGeneration: UInt64? = nil
    ) throws -> (snapshot: DeviceStateSnapshot, didUpdateFacts: Bool) {
        guard !cached.isTombstoned else {
            throw DeviceStateStoreError.tombstoned
        }
        if let installId, let currentInstallId = cached.installId, currentInstallId != installId {
            return (cached, false)
        }
        if let expectedRegionGeneration, expectedRegionGeneration != cached.regionGeneration {
            return (cached, false)
        }
        if let expectedDistinctId, let currentDistinctId = cached.distinctId,
           expectedDistinctId != currentDistinctId
        {
            return (cached, false)
        }
        var next = cached
        if let installId {
            next.installId = installId
        }
        if let existingNow = next.lastServerNow {
            next.lastServerNow = max(existingNow, serverNow)
        } else {
            next.lastServerNow = serverNow
        }
        var didUpdateFacts = false
        if let incomingFacts = facts {
            if next.pendingRegionFactsReset || next.facts == nil
                || incomingFacts.revision >= next.facts!.revision
            {
                next.facts = incomingFacts
                next.factsDistinctId = cached.distinctId ?? expectedDistinctId
                next.pendingRegionFactsReset = false
                didUpdateFacts = true
            }
        }
        try persist(next)
        commitCached(next)
        return (next, didUpdateFacts)
    }

    /// Applies a freshly fetched `GET /v1/published` payload.
    ///
    /// When `expectedPublishedVersion` is provided and no longer matches the current
    /// `publishedVersion` (e.g. a concurrent `POST /v1/sync` installed a newer publication),
    /// the stale fetch is ignored and `(cached, false)` is returned.
    @discardableResult
    package func applyPublished(
        _ published: DevicePublished,
        etag: String? = nil,
        installId: UUID? = nil,
        expectedPublishedVersion: UInt64? = nil
    ) throws -> (snapshot: DeviceStateSnapshot, didUpdate: Bool) {
        guard !cached.isTombstoned else {
            throw DeviceStateStoreError.tombstoned
        }
        if let installId, let currentInstallId = cached.installId, currentInstallId != installId {
            return (cached, false)
        }
        if let expectedPublishedVersion, expectedPublishedVersion != cached.publishedVersion {
            return (cached, false)
        }
        var next = cached
        if let installId {
            next.installId = installId
        }
        next.published = published
        next.publishedETag = etag ?? published.tag
        next.publishedVersion &+= 1
        if let assetBaseURL = published.assetBaseUrl.flatMap(DeviceEndpoints.validatedOrigin) {
            next.assetBaseUrl = assetBaseURL
        }
        try persist(next)
        commitCached(next)
        return (next, true)
    }

    /// Persists a sticky regional `home` origin (from `421 Misdirected Request`), advancing
    /// `regionGeneration` and setting `pendingRegionFactsReset = true` when switching hosts so
    /// stale responses from the previous region cannot overwrite destination-region facts.
    ///
    /// When `expectedRegionGeneration` is provided and no longer matches `cached.regionGeneration`
    /// (because another concurrent request already moved the client to a newer region), returns
    /// `(cached, false)` without overwriting the newer routing.
    @discardableResult
    package func setHome(
        _ home: URL,
        installId: UUID? = nil,
        expectedRegionGeneration: UInt64? = nil
    ) throws -> (snapshot: DeviceStateSnapshot, didUpdate: Bool) {
        guard !cached.isTombstoned else {
            throw DeviceStateStoreError.tombstoned
        }
        if let installId, let currentInstallId = cached.installId, currentInstallId != installId {
            return (cached, false)
        }
        if let expectedRegionGeneration, expectedRegionGeneration != cached.regionGeneration {
            return (cached, false)
        }
        var next = cached
        if let installId {
            next.installId = installId
        }
        if next.home != home {
            next.pendingRegionFactsReset = true
            next.regionGeneration &+= 1
        }
        next.home = home
        try persist(next)
        commitCached(next)
        return (next, true)
    }

    /// Wipes all cached state on `410 Gone` and persists `isTombstoned = true`.
    /// Updates in-memory state BEFORE persisting so deleted customer facts never remain
    /// cached even if SQLite persistence fails (e.g. disk full or busy).
    ///
    /// When `onlyIfInstallId` is provided and `cached.installId` already belongs to a different
    /// (newer) install, returns `nil` without mutating state so a late `410` cannot tombstone a
    /// freshly reset install.
    @discardableResult
    package func wipeForGone(
        installId: UUID? = nil,
        onlyIfInstallId expectedInstallId: UUID? = nil
    ) throws -> DeviceStateSnapshot? {
        if let expectedInstallId,
           let currentInstallId = cached.installId,
           currentInstallId != expectedInstallId
        {
            return nil
        }
        let wiped = DeviceStateSnapshot(
            installId: installId ?? cached.installId,
            isTombstoned: true,
            regionGeneration: cached.regionGeneration &+ 1,
            publishedVersion: cached.publishedVersion &+ 1
        )
        commitCached(wiped)
        pendingInstallResetId = nil
        try persist(wiped)
        return wiped
    }

    /// Clears all cached state and `isTombstoned` when resetting to a brand-new install.
    /// Wipes in-memory state immediately and records `pendingInstallResetId` until durable
    /// SQLite persistence succeeds, preventing old-account state from being read or synced.
    @discardableResult
    package func resetForNewInstall(installId: UUID? = nil) throws -> DeviceStateSnapshot {
        let fresh = DeviceStateSnapshot(
            installId: installId,
            isTombstoned: false,
            regionGeneration: cached.regionGeneration &+ 1,
            publishedVersion: cached.publishedVersion &+ 1
        )
        commitCached(fresh)
        pendingInstallResetId = installId ?? UUID()
        try persist(fresh)
        pendingInstallResetId = nil
        return fresh
    }

    // MARK: - Private SQLite Helpers

    private static func configureAndMigrate(db: OpaquePointer) throws {
        _ = sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        _ = sqlite3_exec(db, "PRAGMA synchronous=NORMAL;", nil, nil, nil)
        _ = sqlite3_exec(db, "PRAGMA foreign_keys=ON;", nil, nil, nil)

        var versionStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &versionStmt, nil) == SQLITE_OK else {
            throw DeviceStateStoreError.sqliteError(
                code: sqlite3_errcode(db),
                message: String(cString: sqlite3_errmsg(db))
            )
        }
        defer { sqlite3_finalize(versionStmt) }
        let currentVersion: Int32 = sqlite3_step(versionStmt) == SQLITE_ROW ? sqlite3_column_int(versionStmt, 0) : 0

        if currentVersion == 0 {
            let schemaSQL = """
                BEGIN IMMEDIATE;
                CREATE TABLE IF NOT EXISTS device_state (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    snapshot_json BLOB NOT NULL,
                    updated_at REAL NOT NULL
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
                throw DeviceStateStoreError.sqliteError(code: rc, message: message)
            }
        } else if currentVersion != schemaVersion {
            throw DeviceStateStoreError.invalidState("Unsupported device_state schema version: \(currentVersion)")
        }
    }

    private static func loadSnapshot(db: OpaquePointer, decoder: JSONDecoder) throws -> DeviceStateSnapshot {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT snapshot_json FROM device_state WHERE id = 1;", -1, &stmt, nil) == SQLITE_OK else {
            throw DeviceStateStoreError.sqliteError(
                code: sqlite3_errcode(db),
                message: String(cString: sqlite3_errmsg(db))
            )
        }
        defer { sqlite3_finalize(stmt) }
        let step = sqlite3_step(stmt)
        if step == SQLITE_ROW {
            let count = Int(sqlite3_column_bytes(stmt, 0))
            guard count > 0, let bytes = sqlite3_column_blob(stmt, 0) else {
                return DeviceStateSnapshot()
            }
            let data = Data(bytes: bytes, count: count)
            do {
                return try decoder.decode(DeviceStateSnapshot.self, from: data)
            } catch {
                throw DeviceStateStoreError.decodingError(error.localizedDescription)
            }
        } else if step == SQLITE_DONE {
            return DeviceStateSnapshot()
        } else {
            throw DeviceStateStoreError.sqliteError(
                code: sqlite3_errcode(db),
                message: String(cString: sqlite3_errmsg(db))
            )
        }
    }

    private func persist(_ snapshot: DeviceStateSnapshot) throws {
        guard let db = handle.pointer else {
            throw DeviceStateStoreError.invalidState("DeviceStateStore is closed")
        }
        let data: Data
        do {
            data = try encoder.encode(snapshot)
        } catch {
            throw DeviceStateStoreError.encodingError(error.localizedDescription)
        }

        var stmt: OpaquePointer?
        let sql = """
            INSERT INTO device_state (id, snapshot_json, updated_at)
            VALUES (1, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                snapshot_json = excluded.snapshot_json,
                updated_at = excluded.updated_at;
            """
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK else {
            throw DeviceStateStoreError.sqliteError(
                code: rc,
                message: String(cString: sqlite3_errmsg(db))
            )
        }
        defer { sqlite3_finalize(stmt) }

        _ = data.withUnsafeBytes { rawBuffer in
            sqlite3_bind_blob(
                stmt,
                1,
                rawBuffer.baseAddress,
                Int32(rawBuffer.count),
                deviceStateSQLiteTransient
            )
        }
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DeviceStateStoreError.sqliteError(
                code: sqlite3_errcode(db),
                message: String(cString: sqlite3_errmsg(db))
            )
        }
    }
}
