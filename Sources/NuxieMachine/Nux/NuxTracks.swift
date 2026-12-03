#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import Nuxie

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
    /// The latest captures handed; each waits for those handed before it.
    private var last: Task<Void, Never>?

    package init(service: any NuxTrackService, install: UUID) {
        self.service = service
        self.install = install
    }

    /// The tracks `listed` of the Experience `experience`, made for
    /// `person`: each not yet captured in this launch is captured, oldest
    /// first, after every capture handed before.
    package func hand(_ listed: [NuxieMachineTrack], experience: String, person: UInt64) {
        let tracks = listed.map { track in
            NuxTrack(name: track.name, properties: track.properties, experienceId: experience,
                     eventId: NuxTrackID.make(install: install, experience: experience, event: track.name,
                                              properties: track.properties, record: track.record,
                                              generation: track.generation, counter: track.counter, at: track.at),
                     at: Date(timeIntervalSince1970: Double(track.at) / 1000), person: person)
        }
        lock.lock()
        defer { lock.unlock() }
        let fresh = tracks.filter { handed.insert($0.eventId).inserted }
        guard !fresh.isEmpty else { return }
        let before = last
        let service = service
        last = Task { [weak self] in
            await before?.value
            for track in fresh {
                let captured = await service.capture(track)
                if !captured { self?.forget(track.eventId) }
            }
        }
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
