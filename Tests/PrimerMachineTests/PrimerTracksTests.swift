#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import Nuxie
import PrimerMachine
import XCTest

/// The host's hand to the track service: a session lists the same tracks
/// after every delivery, and each is captured once in a launch, oldest
/// first, unless its capture failed.
final class PrimerTracksTests: XCTestCase {
    private let install = UUID(uuidString: "0f9e2c7a-1b3d-4e5f-8a9b-0c1d2e3f4a5b")!
    private let closed = PrimerMachineTrack(record: 7, generation: 2, counter: 41, at: 1_796_300_000_123,
                                           name: "paywall_closed", properties: "{}")
    private let declined = PrimerMachineTrack(record: 7, generation: 2, counter: 42, at: 1_796_300_005_000,
                                             name: "offer_declined", properties: #"{"plan":"annual"}"#)

    func testTheSameListHandedAgainCapturesNothingNew() async {
        let service = Service()
        let tracks = PrimerTracks(service: service, install: install)
        tracks.hand([closed], experience: "exp_stillwater", person: 1)
        tracks.hand([closed], experience: "exp_stillwater", person: 1)
        tracks.hand([closed, declined], experience: "exp_stillwater", person: 1)
        tracks.hand([closed, declined], experience: "exp_stillwater", person: 1)
        await tracks.drain()
        XCTAssertEqual(service.tried.map(\.name), ["paywall_closed", "offer_declined"])
        let first = service.tried[0]
        // Computed outside the SDK; see PrimerTrackIDTests.
        XCTAssertEqual(first.eventId, UUID(uuidString: "7c5fb420-949c-5596-8795-b4f8748baf0b"))
        XCTAssertEqual(first.at, Date(timeIntervalSince1970: 1_796_300_000.123))
        XCTAssertEqual(first.experienceId, "exp_stillwater")
        XCTAssertEqual(first.person, 1)
        XCTAssertEqual(first.properties, "{}")
        XCTAssertEqual(service.tried[1].properties, #"{"plan":"annual"}"#)
    }

    func testATrackWhoseCaptureFailedIsCapturedWhenListedAgain() async {
        let service = Service(failing: 1)
        let tracks = PrimerTracks(service: service, install: install)
        tracks.hand([closed], experience: "exp_stillwater", person: 1)
        await tracks.drain()
        tracks.hand([closed], experience: "exp_stillwater", person: 1)
        await tracks.drain()
        tracks.hand([closed], experience: "exp_stillwater", person: 1)
        await tracks.drain()
        XCTAssertEqual(service.tried.count, 2, "\(service.tried)")
        XCTAssertEqual(service.tried[0], service.tried[1])
    }

    /// A list is captured once each of its tracks has been, and not while
    /// one is on its way or after one failed; `settled` hears the same once
    /// the captures handed before it are over.
    func testAListIsCapturedOnlyOnceEachOfItsTracksHasBeen() async {
        let service = Service(failing: 1)
        let tracks = PrimerTracks(service: service, install: install)
        XCTAssertFalse(tracks.captured([closed], experience: "exp_stillwater"))
        let heard = Heard()
        tracks.hand([closed, declined], experience: "exp_stillwater", person: 1) { heard.add($0) }
        await tracks.drain()
        XCTAssertEqual(heard.all, [false], "the first capture failed")
        XCTAssertFalse(tracks.captured([closed, declined], experience: "exp_stillwater"))
        XCTAssertTrue(tracks.captured([declined], experience: "exp_stillwater"))

        tracks.hand([closed, declined], experience: "exp_stillwater", person: 1) { heard.add($0) }
        await tracks.drain()
        XCTAssertEqual(heard.all, [false, true])
        XCTAssertTrue(tracks.captured([closed, declined], experience: "exp_stillwater"))
        XCTAssertFalse(tracks.captured([closed], experience: "exp_other"), "another Experience's track is another event")

        tracks.hand([closed], experience: "exp_stillwater", person: 1) { heard.add($0) }
        await tracks.drain()
        XCTAssertEqual(heard.all, [false, true, true], "a list already captured is heard as captured")
        XCTAssertEqual(service.tried.map(\.name), ["paywall_closed", "offer_declined", "paywall_closed"])
    }

    /// The same track of two Experiences is two events.
    func testTheSameTrackOfAnotherExperienceIsAnotherEvent() async {
        let service = Service()
        let tracks = PrimerTracks(service: service, install: install)
        tracks.hand([closed], experience: "exp_stillwater", person: 1)
        tracks.hand([closed], experience: "exp_other", person: 1)
        await tracks.drain()
        XCTAssertEqual(Set(service.tried.map(\.eventId)).count, 2)
    }
}

/// What `settled` heard, in order.
private final class Heard: @unchecked Sendable {
    private let lock = NSLock()
    private var heard: [Bool] = []

    var all: [Bool] { lock.withLock { heard } }

    func add(_ captured: Bool) {
        lock.withLock { heard.append(captured) }
    }
}

/// A track service that keeps what it is handed, in order, and fails the
/// first `failing` captures.
private final class Service: PrimerTrackService, @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [PrimerTrack] = []
    private var failing: Int

    init(failing: Int = 0) {
        self.failing = failing
    }

    var tried: [PrimerTrack] { lock.withLock { kept } }

    func capture(_ track: PrimerTrack) async -> Bool {
        lock.withLock {
            kept.append(track)
            guard failing > 0 else { return true }
            failing -= 1
            return false
        }
    }
}
#endif
