import Foundation

/// Persistent JSON disk cache of StoreKit `Product` snapshots and active
/// entitlement / ownership (`has`) snapshots for Nux Experiences (`UNIV-6488`).
///
/// When StoreKit is offline or times out during a pre-start hold or product
/// read, `PrimerStore` falls back to cached snapshots here so Experiences
/// can still evaluate `product(...)` / `has(...)` without blocking forever.
///
/// Calling `clearEntitlements()` (on `reset()` or sign-out / person switch)
/// wipes all cached ownership/entitlement snapshots and clears the `owned`
/// flag on any cached `PrimerStoreProduct` entries while preserving public
/// catalog metadata (titles, formatted prices, introductory offers).
package final class PrimerProductDiskCache: @unchecked Sendable {
    private struct Snapshot: Codable {
        var version: Int = 1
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

    package let fileURL: URL
    private let lock = NSLock()
    private var snapshot: Snapshot

    package convenience init(directory: URL) {
        self.init(fileURL: directory.appendingPathComponent("primer-product-cache.json", isDirectory: false))
    }

    package init(fileURL: URL) {
        self.fileURL = fileURL
        self.snapshot = Self.load(from: fileURL) ?? Snapshot()
    }

    /// Reads the cached product snapshot for `id`, overlaying the latest
    /// cached ownership flag if one is present (or `false` if ownership cache
    /// was cleared). Returns `nil` when absent or older than `maxAge`.
    package func product(for id: String, maxAge: TimeInterval? = nil, now: Date = Date()) -> PrimerStoreProduct? {
        lock.withLock {
            guard let entry = snapshot.products[id] else { return nil }
            if let maxAge, now.timeIntervalSince(entry.cachedAt) > maxAge {
                return nil
            }
            let owned = snapshot.entitlements[id]?.owned ?? entry.product.owned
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
    /// persisting atomically to disk.
    package func store(product: PrimerStoreProduct, at now: Date = Date()) {
        let encoded: Data? = lock.withLock {
            snapshot.products[product.id] = CachedProduct(product: product, cachedAt: now)
            snapshot.entitlements[product.id] = CachedEntitlement(owned: product.owned, cachedAt: now)
            return Self.encode(snapshot)
        }
        if let encoded {
            Self.writeAtomically(encoded, to: fileURL)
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
    /// to disk.
    package func store(entitlement id: String, owned: Bool, at now: Date = Date()) {
        let encoded: Data? = lock.withLock {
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
            return Self.encode(snapshot)
        }
        if let encoded {
            Self.writeAtomically(encoded, to: fileURL)
        }
    }

    /// All product identifiers currently held in the disk cache.
    package func cachedProductIDs() -> [String] {
        lock.withLock { Array(snapshot.products.keys).sorted() }
    }

    /// Clears all ownership/entitlement snapshots on `reset()` / sign-out so
    /// ownership state never leaks across users. Cached product metadata keeps
    /// its catalog details with `owned` reset to `false`.
    package func clearEntitlements() {
        let encoded: Data? = lock.withLock {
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
            return Self.encode(snapshot)
        }
        if let encoded {
            Self.writeAtomically(encoded, to: fileURL)
        }
    }

    /// Clears all cached products and entitlements and removes the cache file.
    package func clearAll() {
        lock.withLock {
            snapshot = Snapshot()
        }
        try? FileManager.default.removeItem(at: fileURL)
    }

    private static func load(from url: URL) -> Snapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Snapshot.self, from: data)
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
