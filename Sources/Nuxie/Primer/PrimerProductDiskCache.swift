import Foundation

/// Persistent JSON disk cache of StoreKit `Product` snapshots and active
/// entitlement / ownership (`has`) snapshots for Nux Experiences (`UNIV-6488`).
///
/// When StoreKit is offline or times out during a pre-start hold or product
/// read, `PrimerStore` falls back to cached snapshots here so Experiences
/// can still evaluate `product(...)` / `has(...)` without blocking forever.
///
/// Calling `clearEntitlements()` (on `reset()` or sign-out / person switch)
/// advances the monotonic `epoch`, wipes all cached ownership/entitlement
/// snapshots, and clears the `owned` flag on any cached `PrimerStoreProduct`
/// entries while preserving public catalog metadata. In-flight async writes
/// that captured an earlier `epoch` are dropped so User A's entitlements can
/// never leak into User B's session. All disk persistence is serialized onto a
/// background queue guarded by a monotonic write sequence so out-of-order I/O
/// cannot overwrite newer state and `@MainActor` callers never block on disk.
package final class PrimerProductDiskCache: @unchecked Sendable {
    private static let supportedVersion = 1

    private struct Snapshot: Codable {
        var version: Int = PrimerProductDiskCache.supportedVersion
        var products: [String: CachedProduct] = [:]
        var entitlements: [String: CachedEntitlement] = [:]
    }

    private struct CachedProduct: Codable {
        var product: PrimerStoreProduct
        var cachedAt: Date
    }

    private struct CachedEntitlement: Codable {
        var owned: Bool
        var cachedAt: Date
    }

    private enum DiskMutation: Sendable {
        case write(Data)
        case remove
    }

    package let fileURL: URL
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "io.nuxie.primer.product-disk-cache", qos: .utility)
    private var snapshot: Snapshot
    private var epoch: UInt64 = 0
    /// Per-product monotonic entitlement write revision, incremented on every
    /// purchase, restore, clear, or product ownership write so a slower
    /// background StoreKit prewarm/refresh cannot overwrite a newer purchase.
    private var entitlementRevisions: [String: UInt64] = [:]
    private var writeSequence: UInt64 = 0

    package convenience init(directory: URL) {
        self.init(fileURL: directory.appendingPathComponent("primer-product-cache.json", isDirectory: false))
    }

    package init(fileURL: URL) {
        self.fileURL = fileURL
        self.snapshot = Self.load(from: fileURL) ?? Snapshot()
    }

    /// Current monotonic ownership epoch. Capture before starting an async
    /// StoreKit read/purchase/restore and pass as `expectedEpoch` when writing
    /// results back so writes from a prior person/session are dropped.
    package func currentEpoch() -> UInt64 {
        lock.withLock { epoch }
    }

    /// Current monotonic ownership revision for `productId`. Background
    /// StoreKit refreshes capture this before reading and pass it to
    /// `store(product:expectedEpoch:expectedEntitlementRevision:)` so a slower
    /// read observing `owned: false` cannot clobber a concurrent purchase.
    package func entitlementRevision(for productId: String) -> UInt64 {
        lock.withLock { entitlementRevisions[productId] ?? 0 }
    }

    /// Waits for all queued background disk persistence operations to finish.
    /// Intended for tests that reopen the cache file from disk.
    package func flush() {
        ioQueue.sync {}
    }

    /// Reads the cached product snapshot for `id`, overlaying the latest
    /// non-expired cached ownership flag if one is present (or `false` if the
    /// entitlement entry is expired or was cleared). Returns `nil` when absent
    /// or older than `maxAge`.
    package func product(for id: String, maxAge: TimeInterval? = nil, now: Date = Date()) -> PrimerStoreProduct? {
        lock.withLock {
            guard let entry = snapshot.products[id] else { return nil }
            if let maxAge, now.timeIntervalSince(entry.cachedAt) > maxAge {
                return nil
            }
            let owned: Bool
            if let entitlement = snapshot.entitlements[id] {
                if let maxAge, now.timeIntervalSince(entitlement.cachedAt) > maxAge {
                    owned = false
                } else {
                    owned = entitlement.owned
                }
            } else {
                owned = entry.product.owned
            }
            let p = entry.product
            if p.owned == owned {
                return p
            }
            return PrimerStoreProduct(
                id: p.id,
                title: p.title,
                price: p.price,
                period: p.period,
                perMonth: p.perMonth,
                owned: owned,
                offer: p.offer
            )
        }
    }

    /// Saves a `PrimerStoreProduct` snapshot and its `owned` entitlement state,
    /// persisting atomically on the serial background I/O queue. When
    /// `expectedEpoch` or `expectedEntitlementRevision` is provided and no
    /// longer matches current state, the stale write is dropped so ownership
    /// cannot leak across users or clobber a newer purchase/restore.
    package func store(
        product: PrimerStoreProduct,
        at now: Date = Date(),
        expectedEpoch: UInt64? = nil,
        expectedEntitlementRevision: UInt64? = nil
    ) {
        let pending: (UInt64, Data)? = lock.withLock {
            if let expectedEpoch, expectedEpoch != epoch {
                return nil
            }
            if let expectedEntitlementRevision,
               (entitlementRevisions[product.id] ?? 0) != expectedEntitlementRevision {
                return nil
            }
            entitlementRevisions[product.id, default: 0] &+= 1
            snapshot.products[product.id] = CachedProduct(product: product, cachedAt: now)
            snapshot.entitlements[product.id] = CachedEntitlement(owned: product.owned, cachedAt: now)
            guard let data = Self.encode(snapshot) else { return nil }
            writeSequence &+= 1
            return (writeSequence, data)
        }
        if let (seq, data) = pending {
            enqueueDiskMutation(.write(data), sequence: seq)
        }
    }

    /// Reads the cached ownership/entitlement snapshot for `id`. Returns `nil`
    /// when absent, cleared on sign-out/reset, or older than `maxAge`.
    package func has(entitlement id: String, maxAge: TimeInterval? = nil, now: Date = Date()) -> Bool? {
        lock.withLock {
            guard let entry = snapshot.entitlements[id] else { return nil }
            if let maxAge, now.timeIntervalSince(entry.cachedAt) > maxAge {
                return nil
            }
            return entry.owned
        }
    }

    /// Saves an entitlement/ownership snapshot for `id`, persisting atomically
    /// on the serial background I/O queue. Dropped if `expectedEpoch` is stale.
    package func store(entitlement id: String, owned: Bool, at now: Date = Date(), expectedEpoch: UInt64? = nil) {
        let pending: (UInt64, Data)? = lock.withLock {
            if let expectedEpoch, expectedEpoch != epoch {
                return nil
            }
            entitlementRevisions[id, default: 0] &+= 1
            snapshot.entitlements[id] = CachedEntitlement(owned: owned, cachedAt: now)
            if let existing = snapshot.products[id], existing.product.owned != owned {
                let p = existing.product
                snapshot.products[id] = CachedProduct(
                    product: PrimerStoreProduct(
                        id: p.id,
                        title: p.title,
                        price: p.price,
                        period: p.period,
                        perMonth: p.perMonth,
                        owned: owned,
                        offer: p.offer
                    ),
                    cachedAt: existing.cachedAt
                )
            }
            guard let data = Self.encode(snapshot) else { return nil }
            writeSequence &+= 1
            return (writeSequence, data)
        }
        if let (seq, data) = pending {
            enqueueDiskMutation(.write(data), sequence: seq)
        }
    }

    /// Removes stale `owned: false` entitlement snapshots (for example after a
    /// successful `restore()`), while preserving confirmed `owned: true` entries.
    package func clearUnownedEntitlements(expectedEpoch: UInt64? = nil) {
        let pending: (UInt64, Data)? = lock.withLock {
            if let expectedEpoch, expectedEpoch != epoch {
                return nil
            }
            // Advance entitlement revisions for EVERY cached product that is not
            // confirmed owned (including products with no entitlement entry after
            // `clearEntitlements()` or an earlier restore) so in-flight prewarm
            // reads that observed `owned: false` cannot recreate stale negatives.
            let candidateIds = Set(snapshot.entitlements.keys).union(snapshot.products.keys)
            for id in candidateIds where snapshot.entitlements[id]?.owned != true {
                entitlementRevisions[id, default: 0] &+= 1
            }
            let before = snapshot.entitlements.count
            snapshot.entitlements = snapshot.entitlements.filter { $0.value.owned }
            guard snapshot.entitlements.count != before,
                  let data = Self.encode(snapshot) else { return nil }
            writeSequence &+= 1
            return (writeSequence, data)
        }
        if let (seq, data) = pending {
            enqueueDiskMutation(.write(data), sequence: seq)
        }
    }

    /// All product identifiers currently held in the disk cache.
    package func cachedProductIDs() -> [String] {
        lock.withLock { Array(snapshot.products.keys).sorted() }
    }

    /// Returns `true` when at least one product is cached AND every cached
    /// product has a corresponding non-expired entitlement/ownership entry
    /// (i.e. ownership was not cleared by `clearEntitlements()` or
    /// `clearUnownedEntitlements()` without subsequent live hydration).
    ///
    /// Because `NuxMachineSession.startEntryClientReads` currently exposes only
    /// `ReadId`s (not price-only vs ownership field granularity), `PrimerHost`
    /// only skips the blocking pre-start StoreKit hold when both catalog
    /// metadata AND ownership snapshots are warm and complete.
    package func hasCompleteWarmSnapshot(maxAge: TimeInterval? = nil, now: Date = Date()) -> Bool {
        lock.withLock {
            guard !snapshot.products.isEmpty else { return false }
            for (id, productEntry) in snapshot.products {
                if let maxAge, now.timeIntervalSince(productEntry.cachedAt) > maxAge {
                    return false
                }
                guard let entitlementEntry = snapshot.entitlements[id] else {
                    return false
                }
                if let maxAge, now.timeIntervalSince(entitlementEntry.cachedAt) > maxAge {
                    return false
                }
            }
            return true
        }
    }

    /// Advances the ownership epoch and clears all ownership/entitlement
    /// snapshots on `reset()` / sign-out / install reset so ownership state
    /// never leaks across users. Cached product metadata keeps its catalog
    /// details with `owned` reset to `false`. Disk I/O runs asynchronously on
    /// the serial background queue so `@MainActor` callers never block.
    package func clearEntitlements() {
        let pending: (UInt64, Data)? = lock.withLock {
            epoch &+= 1
            for id in Set(snapshot.entitlements.keys).union(snapshot.products.keys) {
                entitlementRevisions[id, default: 0] &+= 1
            }
            snapshot.entitlements.removeAll()
            for (id, entry) in snapshot.products where entry.product.owned {
                let p = entry.product
                snapshot.products[id] = CachedProduct(
                    product: PrimerStoreProduct(
                        id: p.id,
                        title: p.title,
                        price: p.price,
                        period: p.period,
                        perMonth: p.perMonth,
                        owned: false,
                        offer: p.offer
                    ),
                    cachedAt: entry.cachedAt
                )
            }
            guard let data = Self.encode(snapshot) else { return nil }
            writeSequence &+= 1
            return (writeSequence, data)
        }
        if let (seq, data) = pending {
            enqueueDiskMutation(.write(data), sequence: seq)
        }
    }

    /// Advances the ownership epoch, clears all cached products and
    /// entitlements, and removes the cache file on the serial background queue.
    package func clearAll() {
        let seq: UInt64 = lock.withLock {
            epoch &+= 1
            snapshot = Snapshot()
            writeSequence &+= 1
            return writeSequence
        }
        enqueueDiskMutation(.remove, sequence: seq)
    }

    private func enqueueDiskMutation(_ mutation: DiskMutation, sequence: UInt64) {
        let url = fileURL
        ioQueue.async { [weak self] in
            guard let self else { return }
            let isLatest = self.lock.withLock { self.writeSequence == sequence }
            guard isLatest else { return }
            switch mutation {
            case .write(let data):
                Self.writeAtomically(data, to: url)
            case .remove:
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private static func load(from url: URL) -> Snapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode(Snapshot.self, from: data),
              decoded.version == supportedVersion else {
            return nil
        }
        return decoded
    }

    private static func encode(_ snapshot: Snapshot) -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(snapshot)
    }

    private static func writeAtomically(_ data: Data, to url: URL) {
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
