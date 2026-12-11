#if NUXIE_MACHINE_ENABLED && canImport(NuxieMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUXIE_MACHINE_SIM_X86_64)
import Foundation
import NuxieMachine

/// The host's hand to the SDK's event queue: each track a record's session
/// lists, with its event id ([`NuxTrackID`]), captured through the
/// services' track service ([`NuxTrackService`]) in the order handed, and
/// each once in a launch. A session lists the same tracks after every
/// delivery until the server takes the report that carries them, so the
/// same track is handed again and again: it is captured the first time,
/// and again only after a capture that failed. A new launch, or a host
/// begun again, captures them once more under the same ids, and the
/// queue keeps each once.
package final class NuxTracks: @unchecked Sendable {
    private let service: any NuxTrackService
    private let install: UUID
    private let lock = NSLock()
    /// The ids captured, or on their way.
    private var handed = Set<UUID>()
    /// The ids captured.
    private var done = Set<UUID>()
    /// The latest captures handed; each waits for those handed before it.
    private var last: Task<Void, Never>?

    package init(service: any NuxTrackService, install: UUID) {
        self.service = service
        self.install = install
    }

    /// The tracks `listed` of the Experience `experience`, made for
    /// `person`: each not yet captured in this launch is captured, oldest
    /// first, after every capture handed before. Once those captures and
    /// every one handed before are over, `settled` hears whether each of
    /// `listed` has now been captured.
    package func hand(_ listed: [NuxieMachineTrack], experience: String, person: UInt64,
                      settled: (@Sendable (Bool) -> Void)? = nil) {
        let made = events(listed, experience: experience, person: person)
        lock.lock()
        defer { lock.unlock() }
        let fresh = made.filter { handed.insert($0.eventId).inserted }
        guard !fresh.isEmpty || settled != nil else { return }
        let before = last
        let service = service
        let ids = made.map(\.eventId)
        last = Task { [weak self] in
            await before?.value
            for track in fresh {
                if await service.capture(track) {
                    self?.markCaptured(track.eventId)
                } else {
                    self?.forget(track.eventId)
                }
            }
            settled?(self?.allCaptured(ids) ?? false)
        }
    }

    /// Whether each of the tracks `listed` of the Experience `experience`
    /// has been captured in this launch.
    package func captured(_ listed: [NuxieMachineTrack], experience: String) -> Bool {
        allCaptured(events(listed, experience: experience, person: 0).map(\.eventId))
    }

    /// Each of `listed` as the event it is, with its id.
    private func events(_ listed: [NuxieMachineTrack], experience: String, person: UInt64) -> [NuxTrack] {
        listed.map { track in
            NuxTrack(name: track.name, properties: track.properties, experienceId: experience,
                     eventId: NuxTrackID.make(install: install, experience: experience, event: track.name,
                                              properties: track.properties, record: track.record,
                                              generation: track.generation, counter: track.counter, at: track.at),
                     at: Date(timeIntervalSince1970: Double(track.at) / 1000), person: person)
        }
    }

    private func allCaptured(_ ids: [UUID]) -> Bool {
        lock.withLock { ids.allSatisfy { done.contains($0) } }
    }

    private func markCaptured(_ id: UUID) {
        _ = lock.withLock { done.insert(id) }
    }

    /// Wait until every capture handed so far has been made or has failed.
    package func drain() async {
        let last = lock.withLock { self.last }
        await last?.value
    }

    /// A capture failed: the next list that holds the track captures it.
    private func forget(_ id: UUID) {
        _ = lock.withLock { handed.remove(id) }
    }
}
#endif
