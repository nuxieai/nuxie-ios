#if (os(iOS) || os(macOS)) && !targetEnvironment(macCatalyst)
import Foundation

/// Shared by playback owners across both published Experiences and Nux
/// machine Experiences. Selection may revoke a decoder, but its capacity
/// remains reserved until the owner acknowledges disposal with `release`.
@MainActor
package final class ExperienceVideoDecoderPool {
    // One process-wide budget includes overlapping screens and Experiences.
    // These are SDK workload ceilings, not a hardware decoder capacity claim.
    package static let shared = ExperienceVideoDecoderPool(budget: { productionBudget })
    // Cadence probes round the shortest sample interval upward.
    package static var productionBudget: NuxieNativeVideoDecoderBudget {
        .init(maxPlayers: 4, managedPlayers: 4, hardwarePlayers: 0,
            managedPixelsPerSecond: 3840 * 2160 * 61, softwarePixelsPerSecond: 0)
    }

    package struct Request {
        package let pixelsPerSecond: UInt64
        package let priority: UInt32
        package let visible: Bool

        package init(pixelsPerSecond: UInt64, priority: UInt32, visible: Bool) {
            self.pixelsPerSecond = pixelsPerSecond
            self.priority = priority
            self.visible = visible
        }
    }

    private struct Key: Hashable {
        let owner: UUID
        let componentID: Int
    }
    private struct Entry {
        let id: UInt64
        var request: Request
    }
    private let budget: () -> NuxieNativeVideoDecoderBudget
    private let allocator: ([NuxieNativeVideoDecoderRequest], NuxieNativeVideoDecoderBudget) throws -> [NuxieNativeVideoAllocation]
    private var nextID: UInt64 = 0
    private var entries: [Key: Entry] = [:]
    private var claims: [Key: UInt64] = [:]
    private var capacityListeners: [UUID: @MainActor () -> Void] = [:]

    package init(
        budget: @escaping () -> NuxieNativeVideoDecoderBudget,
        allocator: @escaping ([NuxieNativeVideoDecoderRequest], NuxieNativeVideoDecoderBudget) throws -> [NuxieNativeVideoAllocation] = NuxieNativeRuntime.allocateVideoDecoders
    ) {
        self.budget = budget
        self.allocator = allocator
    }

    /// Registers a callback invoked when another owner releases decoder
    /// capacity. Automatically removed when `remove(owner:)` is called.
    package func setCapacityListener(owner: UUID, listener: (@MainActor () -> Void)?) {
        if let listener {
            capacityListeners[owner] = listener
        } else {
            capacityListeners.removeValue(forKey: owner)
        }
    }

    /// Replaces one owner's demand and reserves admissions against *all* live
    /// claims. An owner must dispose denied or removed decoders before release.
    package func update(owner: UUID, requests: [Int: Request]) throws -> Set<Int> {
        let limits = budget()
        let previousEntries = entries
        let previousNextID = nextID
        let ordered: [(key: Key, value: Entry)]
        let choices: [NuxieNativeVideoAllocation]
        do {
            entries = entries.filter { $0.key.owner != owner || requests[$0.key.componentID] != nil }
            for componentID in requests.keys.sorted() {
                let key = Key(owner: owner, componentID: componentID)
                guard let request = requests[componentID] else { continue }
                if var entry = entries[key] {
                    entry.request = request
                    entries[key] = entry
                } else {
                    guard nextID < UInt64.max else {
                        throw NuxieNativeRuntimeError.invalidNativeValue("video decoder identity exhausted")
                    }
                    entries[key] = Entry(id: nextID, request: request)
                    nextID += 1
                }
            }
            ordered = entries.sorted { $0.value.id < $1.value.id }
            choices = try allocator(ordered.map { _, entry in
                NuxieNativeVideoDecoderRequest(id: entry.id, pixelsPerSecond: entry.request.pixelsPerSecond,
                    priority: entry.request.priority, visible: entry.request.visible)
            }, limits)
        } catch {
            entries = previousEntries
            nextID = previousNextID
            throw error
        }
        let selected = Set(zip(ordered, choices).compactMap { pair, choice in
            choice == .platformManaged ? pair.key : nil
        })
        var admitted: Set<Int> = []
        for (key, entry) in ordered where key.owner == owner && selected.contains(key) {
            // A changed cost must first retire the old decoder/reservation.
            if let held = claims[key] {
                if held == entry.request.pixelsPerSecond { admitted.insert(key.componentID) }
                continue
            }
            let playerLimit = min(limits.maxPlayers, limits.managedPlayers)
            guard claims.count < Int(playerLimit) else { continue }
            var available = limits.managedPixelsPerSecond
            for cost in claims.values { available = cost > available ? 0 : available - cost }
            guard entry.request.pixelsPerSecond <= available else { continue }
            claims[key] = entry.request.pixelsPerSecond
            admitted.insert(key.componentID)
        }
        return admitted
    }

    /// Call only after the actual decoder has relinquished its media resources.
    package func release(owner: UUID, componentID: Int) {
        if claims.removeValue(forKey: Key(owner: owner, componentID: componentID)) != nil {
            notifyCapacityFreed(excluding: owner)
        }
    }

    /// Removes demand entries and any active claims for occurrences that will
    /// not own a live decoder (for example, when an aborted admission rolls
    /// back), then notifies sibling listeners once if any claim or visible
    /// demand was withdrawn.
    package func withdraw(owner: UUID, componentIDs: Set<Int>) {
        guard !componentIDs.isEmpty else { return }
        var freed = false
        for componentID in componentIDs {
            let key = Key(owner: owner, componentID: componentID)
            if entries.removeValue(forKey: key)?.request.visible == true {
                freed = true
            }
            if claims.removeValue(forKey: key) != nil {
                freed = true
            }
        }
        if freed {
            notifyCapacityFreed(excluding: owner)
        }
    }

    /// Call only after every decoder belonging to the owner is disposed.
    package func remove(owner: UUID) {
        capacityListeners.removeValue(forKey: owner)
        entries = entries.filter { $0.key.owner != owner }
        let before = claims.count
        claims = claims.filter { $0.key.owner != owner }
        if claims.count < before {
            notifyCapacityFreed(excluding: owner)
        }
    }

    /// Number of active reservations held for `owner`, for tests.
    package func claimCount(for owner: UUID) -> Int {
        claims.keys.filter { $0.owner == owner }.count
    }

    /// Number of active demand entries held for `owner`, for tests.
    package func entryCount(for owner: UUID) -> Int {
        entries.keys.filter { $0.owner == owner }.count
    }

    /// Total active reservations across all owners, for tests.
    package var totalClaimCount: Int {
        claims.count
    }

    /// Number of registered capacity listeners, for tests.
    package var capacityListenerCount: Int {
        capacityListeners.count
    }

    private func notifyCapacityFreed(excluding owner: UUID) {
        let listeners = capacityListeners.compactMap { $0.key == owner ? nil : $0.value }
        for listener in listeners {
            listener()
        }
    }
}
#endif
