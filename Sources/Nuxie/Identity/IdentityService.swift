import Foundation

/// Synchronous snapshot of the active customer on this device.
struct IdentitySnapshot: Equatable, Sendable {
    let distinctId: String
    let anonymousId: String
    let isIdentified: Bool
    /// Monotonic local generation bumped on every `identify` and `reset`, used by `PrimerExperienceRunner`
    /// and `TransactionService` to reject work belonging to a previous person.
    let personGeneration: UInt64
}

/// Lightweight, thread-safe customer identity state synchronized with `SyncStore` (`sync.db`).
///
/// Durable identity lives in `SyncStore` (`install_meta.initial_distinct_id` and
/// `install_meta.current_distinct_id`). `IdentityService` mirrors the active values synchronously
/// in memory so `getDistinctId()`, `getAnonymousId()`, `isIdentified`, and `PrimerExperienceRunner`
/// person checks stay 0ms non-blocking.
final class IdentityService: @unchecked Sendable {
    private let lock = NSLock()
    private var distinctId: String
    private var anonymousId: String
    private var identified: Bool
    private var personGeneration: UInt64
    /// In-memory ONLY signed customer identity proof (`v1.<expires>.<hmac>`).
    /// Never persisted to `UserDefaults`, SQLite, or disk files.
    private var identityProof: String?

    init(initialDistinctId: String, currentDistinctId: String, personGeneration: UInt64 = 1) {
        self.anonymousId = initialDistinctId
        self.distinctId = currentDistinctId
        self.identified = (currentDistinctId != initialDistinctId) && !Self.isAnonymousFormat(currentDistinctId)
        self.personGeneration = max(1, personGeneration)
    }

    static func generateAnonymousId() -> String {
        "$anon_\(UUID.v7().uuidString.lowercased())"
    }

    static func isAnonymousFormat(_ id: String) -> Bool {
        id.hasPrefix("$anon_")
    }

    static func normalizeIdentityProof(_ proof: String?) -> String? {
        guard let proof else { return nil }
        guard !proof.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return proof
    }

    func snapshot() -> IdentitySnapshot {
        lock.withLock {
            IdentitySnapshot(
                distinctId: distinctId,
                anonymousId: anonymousId,
                isIdentified: identified,
                personGeneration: personGeneration
            )
        }
    }

    func getDistinctId() -> String {
        lock.withLock { distinctId }
    }

    func getAnonymousId() -> String {
        lock.withLock { anonymousId }
    }

    var isIdentified: Bool {
        lock.withLock { identified }
    }

    func distinctIdAndPerson() -> (distinctId: String, person: UInt64) {
        lock.withLock { (distinctId, personGeneration) }
    }

    func setIdentityProof(_ proof: String?) {
        let normalized = Self.normalizeIdentityProof(proof)
        lock.withLock {
            identityProof = normalized
        }
    }

    func getIdentityProof() -> String? {
        lock.withLock { identityProof }
    }

    /// Returns the active in-memory proof only when it belongs to `targetDistinctId`,
    /// preventing a newly signed-in user's proof from being attached to a prior user's
    /// queued sync batch or in-flight request.
    func identityProof(for targetDistinctId: String) -> String? {
        lock.withLock {
            guard distinctId == targetDistinctId else { return nil }
            return identityProof
        }
    }

    /// Switches to `newDistinctId` with an optional signed `proof`.
    /// Returns `(changed, personChanged, snapshot)`.
    ///
    /// - Preserves `personGeneration` through an anonymous user's first sign-in so an active
    ///   Nux Experience continues uninterrupted; bumps `personGeneration` when switching between
    ///   two distinct identified accounts.
    /// - When a non-empty `proof` is supplied, stores it in memory for `newDistinctId`.
    /// - When switching to a different `distinctId` without supplying a new `proof`, clears
    ///   any stale previous user's proof immediately.
    @discardableResult
    func applyIdentify(
        _ newDistinctId: String,
        proof: String? = nil
    ) -> (changed: Bool, personChanged: Bool, snapshot: IdentitySnapshot) {
        let normalizedProof = Self.normalizeIdentityProof(proof)
        return lock.withLock {
            let distinctChanged = (distinctId != newDistinctId)
            let wasIdentified = identified
            let changed = distinctChanged || !wasIdentified
            let personChanged = wasIdentified && distinctChanged
            distinctId = newDistinctId
            identified = true
            if personChanged {
                personGeneration &+= 1
            }
            if let normalizedProof {
                identityProof = normalizedProof
            } else if distinctChanged {
                identityProof = nil
            }
            return (
                changed,
                personChanged,
                IdentitySnapshot(
                    distinctId: distinctId,
                    anonymousId: anonymousId,
                    isIdentified: identified,
                    personGeneration: personGeneration
                )
            )
        }
    }

    /// Resets to a fresh anonymous ID after `SyncCoordinator.resetInstall`, always clearing
    /// any in-memory `identityProof`.
    @discardableResult
    func applyReset(newAnonymousId: String) -> IdentitySnapshot {
        lock.withLock {
            anonymousId = newAnonymousId
            distinctId = newAnonymousId
            identified = false
            identityProof = nil
            personGeneration &+= 1
            return IdentitySnapshot(
                distinctId: distinctId,
                anonymousId: anonymousId,
                isIdentified: identified,
                personGeneration: personGeneration
            )
        }
    }
}
