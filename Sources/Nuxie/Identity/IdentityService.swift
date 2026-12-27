import Foundation

/// Synchronous snapshot of the active customer on this device.
struct IdentitySnapshot: Equatable, Sendable {
    let distinctId: String
    let anonymousId: String
    let isIdentified: Bool
    /// Monotonic local generation bumped on every `identify` and `reset`, used by `PrimerExperienceRunner`
    /// and `TransactionService` to reject work belonging to a previous person.
    let personGeneration: UInt64

    static func == (lhs: IdentitySnapshot, rhs: IdentitySnapshot) -> Bool {
        IdentityService.utf8Equal(lhs.distinctId, rhs.distinctId)
            && IdentityService.utf8Equal(lhs.anonymousId, rhs.anonymousId)
            && lhs.isIdentified == rhs.isIdentified
            && lhs.personGeneration == rhs.personGeneration
    }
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
    private var identitySessionId: UInt64 = 1
    /// In-memory ONLY signed customer identity proof (`v1.<expires>.<hmac>`).
    /// Never persisted to `UserDefaults`, SQLite, or disk files.
    private var identityProof: String?

    private struct PendingSessionProof {
        let distinctId: String
        var proof: String?
    }

    /// In-memory ONLY transient proofs keyed by `identitySessionId` for unacknowledged
    /// `identify` transitions. Updated synchronously by `setIdentityProof(_:)` and
    /// `applyIdentify(_:proof:)` so explicit revocations and refreshed proofs are visible
    /// immediately to concurrent sync preparation, and pruned on acknowledgement or reset.
    private var sessionProofs: [UInt64: PendingSessionProof] = [:]

    init(initialDistinctId: String, currentDistinctId: String, personGeneration: UInt64 = 1) {
        self.anonymousId = initialDistinctId
        self.distinctId = currentDistinctId
        self.identified = !Self.utf8Equal(currentDistinctId, initialDistinctId) && !Self.isAnonymousFormat(currentDistinctId)
        self.personGeneration = max(1, personGeneration)
    }

    /// Byte-exact UTF-8 string comparison matching `apps/nuxie-device` customer ID and
    /// HMAC-SHA256 identity proof semantics (never aliasing canonically equivalent Unicode forms
    /// such as `"é"` vs `"e\u{301}"`).
    static func utf8Equal(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.elementsEqual(rhs.utf8)
    }

    static func utf8Equal(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (l?, r?):
            return utf8Equal(l, r)
        default:
            return false
        }
    }

    static func utf8Contains(_ values: [String], _ target: String) -> Bool {
        values.contains { utf8Equal($0, target) }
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
        _ = setIdentityProofWithSession(proof, registerInitialSession: false)
    }

    /// Sets or clears the active in-memory proof and synchronously updates all pending
    /// queued identify sessions for the current byte-exact customer.
    ///
    /// When `registerInitialSession` is `true` and this process is still on its initial
    /// restored session (`identitySessionId == 1`), registers `sessionProofs[1]` so a restored
    /// unacknowledged `.identify` row from `sync.db` shares the exact same synchronous
    /// session-backed lifecycle as same-process identifies.
    @discardableResult
    func setIdentityProofWithSession(
        _ proof: String?,
        registerInitialSession: Bool = true
    ) -> (distinctId: String, sessionId: UInt64) {
        let normalized = Self.normalizeIdentityProof(proof)
        return lock.withLock {
            identityProof = normalized
            if registerInitialSession,
               identitySessionId == 1,
               sessionProofs[1] == nil,
               normalized != nil {
                sessionProofs[1] = PendingSessionProof(distinctId: distinctId, proof: normalized)
            }
            for (sessionId, entry) in sessionProofs where Self.utf8Equal(entry.distinctId, distinctId) {
                sessionProofs[sessionId] = PendingSessionProof(distinctId: entry.distinctId, proof: normalized)
            }
            return (distinctId, identitySessionId)
        }
    }

    func getIdentityProof() -> String? {
        lock.withLock { identityProof }
    }

    func currentSessionId() -> UInt64 {
        lock.withLock { identitySessionId }
    }

    /// Returns the active in-memory proof only when it belongs to `targetDistinctId`,
    /// preventing a newly signed-in user's proof from being attached to a prior user's
    /// queued sync batch or in-flight request.
    func identityProof(for targetDistinctId: String) -> String? {
        lock.withLock {
            guard Self.utf8Equal(distinctId, targetDistinctId) else { return nil }
            return identityProof
        }
    }

    /// Returns the live in-memory proof for an unacknowledged identify `sessionId` when its
    /// customer matches `targetDistinctId` byte-for-byte.
    func sessionProof(for sessionId: UInt64, distinctId targetDistinctId: String) -> String? {
        lock.withLock {
            guard let entry = sessionProofs[sessionId],
                  Self.utf8Equal(entry.distinctId, targetDistinctId) else {
                return nil
            }
            return entry.proof
        }
    }

    /// Releases transient queued-identify proof storage once the server acknowledges the row.
    func releaseSessionProof(_ sessionId: UInt64) {
        lock.withLock {
            _ = sessionProofs.removeValue(forKey: sessionId)
        }
    }

    /// Switches to `newDistinctId` with an optional signed `proof`.
    /// Returns `(changed, personChanged, snapshot)`.
    ///
    /// - Preserves `personGeneration` through an anonymous user's first sign-in so an active
    ///   Nux Experience continues uninterrupted; bumps `personGeneration` when switching between
    ///   two distinct identified accounts.
    /// - When a non-empty `proof` is supplied, stores it in memory for `newDistinctId` and
    ///   refreshes any pending queued identify sessions for that exact byte-for-byte customer.
    /// - When switching to a different `distinctId` without supplying a new `proof`, clears
    ///   any stale previous user's proof immediately.
    @discardableResult
    func applyIdentify(
        _ newDistinctId: String,
        proof: String? = nil
    ) -> (changed: Bool, personChanged: Bool, snapshot: IdentitySnapshot) {
        let result = applyIdentifyWithSession(newDistinctId, proof: proof)
        return (result.changed, result.personChanged, result.snapshot)
    }

    /// Same as `applyIdentify(_:proof:)`, also returning the monotonic in-memory `sessionId`
    /// associated with this identity state for synchronous queued-proof tracking.
    @discardableResult
    func applyIdentifyWithSession(
        _ newDistinctId: String,
        proof: String? = nil
    ) -> (changed: Bool, personChanged: Bool, snapshot: IdentitySnapshot, sessionId: UInt64) {
        let normalizedProof = Self.normalizeIdentityProof(proof)
        return lock.withLock {
            let distinctChanged = !Self.utf8Equal(distinctId, newDistinctId)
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
            if changed {
                identitySessionId &+= 1
                sessionProofs[identitySessionId] = PendingSessionProof(
                    distinctId: newDistinctId,
                    proof: identityProof
                )
            } else if identitySessionId == 1, sessionProofs[1] == nil, let normalizedProof {
                sessionProofs[1] = PendingSessionProof(
                    distinctId: newDistinctId,
                    proof: normalizedProof
                )
            }
            if let normalizedProof {
                for (sessionId, entry) in sessionProofs where Self.utf8Equal(entry.distinctId, newDistinctId) {
                    sessionProofs[sessionId] = PendingSessionProof(
                        distinctId: entry.distinctId,
                        proof: normalizedProof
                    )
                }
            }
            return (
                changed,
                personChanged,
                IdentitySnapshot(
                    distinctId: distinctId,
                    anonymousId: anonymousId,
                    isIdentified: identified,
                    personGeneration: personGeneration
                ),
                identitySessionId
            )
        }
    }

    /// Resets to a fresh anonymous ID after `SyncCoordinator.resetInstall`, always clearing
    /// any in-memory `identityProof` and pending queued identify proofs.
    @discardableResult
    func applyReset(newAnonymousId: String) -> IdentitySnapshot {
        lock.withLock {
            anonymousId = newAnonymousId
            distinctId = newAnonymousId
            identified = false
            identityProof = nil
            sessionProofs.removeAll()
            identitySessionId &+= 1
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
