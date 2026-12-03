#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import Nuxie
import NuxieMachine
import XCTest

/// The host's hand to the track service: a session lists the same tracks
/// after every delivery, and each is captured once in a launch, oldest
/// first, unless its capture failed.
final class NuxTracksTests: XCTestCase {
    private let install = UUID(uuidString: "0f9e2c7a-1b3d-4e5f-8a9b-0c1d2e3f4a5b")!
    private let closed = NuxieMachineTrack(record: 7, generation: 2, counter: 41, at: 1_796_300_000_123,
                                           name: "paywall_closed", properties: "{}")
    private let declined = NuxieMachineTrack(record: 7, generation: 2, counter: 42, at: 1_796_300_005_000,
                                             name: "offer_declined", properties: #"{"plan":"annual"}"#)

    func testTheSameListHandedAgainCapturesNothingNew() async {
        let service = Service()
        let tracks = NuxTracks(service: service, install: install)
        tracks.hand([closed], experience: "exp_stillwater", person: 1)
        tracks.hand([closed], experience: "exp_stillwater", person: 1)
        tracks.hand([closed, declined], experience: "exp_stillwater", person: 1)
        tracks.hand([closed, declined], experience: "exp_stillwater", person: 1)
        await tracks.drain()
        XCTAssertEqual(service.tried.map(\.name), ["paywall_closed", "offer_declined"])
        let first = service.tried[0]
        // Computed outside the SDK; see NuxTrackIDTests.
        XCTAssertEqual(first.eventId, UUID(uuidString: "7c5fb420-949c-5596-8795-b4f8748baf0b"))
        XCTAssertEqual(first.at, Date(timeIntervalSince1970: 1_796_300_000.123))
        XCTAssertEqual(first.experienceId, "exp_stillwater")
        XCTAssertEqual(first.person, 1)
        XCTAssertEqual(first.properties, "{}")
        XCTAssertEqual(service.tried[1].properties, #"{"plan":"annual"}"#)
    }

    func testATrackWhoseCaptureFailedIsCapturedWhenListedAgain() async {
        let service = Service(failing: 1)
        let tracks = NuxTracks(service: service, install: install)
        tracks.hand([closed], experience: "exp_stillwater", person: 1)
        await tracks.drain()
        tracks.hand([closed], experience: "exp_stillwater", person: 1)
        await tracks.drain()
        tracks.hand([closed], experience: "exp_stillwater", person: 1)
        await tracks.drain()
        XCTAssertEqual(service.tried.count, 2, "\(service.tried)")
        XCTAssertEqual(service.tried[0], service.tried[1])
    }

    /// The same track of two Experiences is two events.
    func testTheSameTrackOfAnotherExperienceIsAnotherEvent() async {
        let service = Service()
        let tracks = NuxTracks(service: service, install: install)
        tracks.hand([closed], experience: "exp_stillwater", person: 1)
        tracks.hand([closed], experience: "exp_other", person: 1)
        await tracks.drain()
        XCTAssertEqual(Set(service.tried.map(\.eventId)).count, 2)
    }
}

/// A track service that keeps what it is handed, in order, and fails the
/// first `failing` captures.
private final class Service: NuxTrackService, @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [NuxTrack] = []
    private var failing: Int

    init(failing: Int = 0) {
        self.failing = failing
    }

    var tried: [NuxTrack] { lock.withLock { kept } }

    func capture(_ track: NuxTrack) async -> Bool {
        lock.withLock {
            kept.append(track)
            guard failing > 0 else { return true }
            failing -= 1
            return false
        }
    }
}
#endif
