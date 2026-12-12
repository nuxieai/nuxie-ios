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

    /// Switches to `newDistinctId`. Returns `(changed, personChanged, snapshot)`.
    ///
    /// Preserves `personGeneration` through an anonymous user's first sign-in so an active
    /// Nux Experience continues uninterrupted; bumps `personGeneration` when switching between
    /// two distinct identified accounts.
    @discardableResult
    func applyIdentify(_ newDistinctId: String) -> (changed: Bool, personChanged: Bool, snapshot: IdentitySnapshot) {
        lock.withLock {
            let distinctChanged = (distinctId != newDistinctId)
            let wasIdentified = identified
            let changed = distinctChanged || !wasIdentified
            let personChanged = wasIdentified && distinctChanged
            distinctId = newDistinctId
            identified = true
            if personChanged {
                personGeneration &+= 1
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

    /// Resets to a fresh anonymous ID after `SyncCoordinator.resetInstall`.
    @discardableResult
    func applyReset(newAnonymousId: String) -> IdentitySnapshot {
        lock.withLock {
            anonymousId = newAnonymousId
            distinctId = newAnonymousId
            identified = false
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
