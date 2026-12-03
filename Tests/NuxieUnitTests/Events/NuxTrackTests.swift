import Foundation
import XCTest
@_spi(Testing) @testable import Nuxie
#if SWIFT_PACKAGE
@testable import NuxieTestSupport
#endif

/// A Nux Experience's track's event id ([`NuxTrackID`]) against ids
/// computed outside the SDK, with Python's `uuid.uuid5`:
///
///     ns = uuid.uuid5(uuid.NAMESPACE_URL, "https://nuxie.io/ns/nux-track")
///     uuid.uuid5(ns, name)
final class NuxTrackIDTests: XCTestCase {
    private let install = UUID(uuidString: "0F9E2C7A-1B3D-4E5F-8A9B-0C1D2E3F4A5B")!

    func testTheNamespaceIsTheURLsVersionFiveId() {
        XCTAssertEqual(NuxTrackID.namespace.uuidString.lowercased(), "96cbb7c6-a032-5e95-abe8-982bc54823ed")
    }

    func testTheNameHashedIsExactlyThisText() {
        XCTAssertEqual(
            NuxTrackID.name(install: install, experience: "exp_stillwater", event: "paywall_closed", properties: "{}",
                            record: 7, generation: 2, counter: 41, at: 1_796_300_000_123),
            "nux-track:v1:0f9e2c7a-1b3d-4e5f-8a9b-0c1d2e3f4a5b:7:2:41:1796300000123:14:exp_stillwater:14:paywall_closed:{}")
    }

    func testIdsMatchThoseComputedOutsideTheSDK() {
        let vectors: [(String, String, String, UInt64, UInt32, UInt64, Int64, String)] = [
            ("exp_stillwater", "paywall_closed", "{}", 7, 2, 41, 1_796_300_000_123,
             "7c5fb420-949c-5596-8795-b4f8748baf0b"),
            // One millisecond later: another track.
            ("exp_stillwater", "paywall_closed", "{}", 7, 2, 41, 1_796_300_000_124,
             "326d267b-a1f6-58e9-9115-d27e34d191bd"),
            // Colons, text past ASCII, properties and every part at its limit.
            ("exp:with:colons", "café ☕", #"{"plan":"monthly","n":1.5}"#, .max, .max, 0, -1,
             "b3f17635-c0a8-5cb7-a69b-22a920f97ef8"),
            // A colon moved between the name and the properties is another
            // name hashed: the lengths keep the parts apart.
            ("exp_stillwater", "a:b", "{}", 7, 2, 41, 1_796_300_000_123, "860df7ae-292f-5ff2-a28f-410cc6cdd50e"),
            ("exp_stillwater", "a", "b:{}", 7, 2, 41, 1_796_300_000_123, "a262c099-85c5-50c2-98f7-1ff383c5f3ed"),
        ]
        for (experience, event, properties, record, generation, counter, at, expected) in vectors {
            let id = NuxTrackID.make(install: install, experience: experience, event: event, properties: properties,
                                     record: record, generation: generation, counter: counter, at: at)
            XCTAssertEqual(id.uuidString.lowercased(), expected, "\(experience) \(event) \(properties) \(at)")
        }
    }
}

/// A track reaches the SDK's own queue through the event log's stable
/// capture: one row per event id however often it is captured, in this
/// launch or the next, with her properties and the Experience's id, at the
/// track's moment, under the distinct ID of now; routed once, with the
/// person and moment that let the Nux runner hear it; sent in `/batch` with
/// its id as the idempotency key.
final class NuxieTrackServiceTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func configuration() -> NuxieConfiguration {
        let configuration = NuxieConfiguration(apiKey: "test-nux-track")
        configuration.testingOverrides.customStoragePath = directory
        configuration.testingOverrides.flushAt = 100
        return configuration
    }

    private func track(person: UInt64) -> NuxTrack {
        NuxTrack(name: "paywall_closed", properties: #"{"plan":"monthly","experience_id":"hers"}"#,
                 experienceId: "exp_stillwater",
                 eventId: UUID(uuidString: "7c5fb420-949c-5596-8795-b4f8748baf0b")!,
                 at: Date(timeIntervalSince1970: 1_796_300_000.123), person: person)
    }

    func testTheSameTrackCapturedAgainKeepsOneRowRoutedOnceAndSentOnce() async throws {
        let identity = MockIdentityService()
        identity.setDistinctId("customer-a")
        let person = try XCTUnwrap(identity.distinctIdAndPerson().person)
        let api = MockNuxieApiForQueue()
        let routed = Routed()
        let log = EventLog(identity: identity, dateProvider: MockDateProvider(), apiClient: api,
                           store: SQLiteEventStore())
        await log.subscribeCaptured { event, capture in await routed.append(event.name, capture) }
        try await log.configure(configuration: configuration())
        let service = NuxieTrackService(events: log, identity: identity)
        let track = track(person: person)

        let first = await service.capture(track)
        let second = await service.capture(track)
        XCTAssertTrue(first)
        XCTAssertTrue(second)
        let rows = await log.getEventsForUser("customer-a", limit: 10).filter { $0.name == "paywall_closed" }
        XCTAssertEqual(rows.count, 1, "the same track was queued twice")
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.id, "7c5fb420-949c-5596-8795-b4f8748baf0b")
        XCTAssertEqual(row.timestamp, track.at)
        let properties = row.getPropertiesDict()
        XCTAssertEqual(properties["plan"] as? String, "monthly")
        XCTAssertEqual(properties["experience_id"] as? String, "exp_stillwater", "her experience_id was kept")
        XCTAssertNil(properties["journey_id"])

        for _ in 0..<200 {
            guard await routed.heard.isEmpty else { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        let heard = await routed.heard
        XCTAssertEqual(heard.map(\.name), ["paywall_closed"], "routed other than once")
        XCTAssertEqual(heard.first?.capture, EventCapture(person: person, at: track.at))

        let flushed = await log.flushEvents()
        XCTAssertTrue(flushed)
        let sent = await api.allBatchesSent.flatMap { $0 }.filter { $0.event == "paywall_closed" }
        XCTAssertEqual(sent.map(\.idempotencyKey), ["7c5fb420-949c-5596-8795-b4f8748baf0b"])
        await log.close()

        // The next launch reads the same track from its disk again.
        let reopened = EventLog(identity: identity, dateProvider: MockDateProvider(), apiClient: api,
                                store: SQLiteEventStore())
        try await reopened.configure(configuration: configuration())
        let again = await NuxieTrackService(events: reopened, identity: identity).capture(track)
        XCTAssertTrue(again)
        let kept = await reopened.getEventsForUser("customer-a", limit: 10).filter { $0.name == "paywall_closed" }
        XCTAssertEqual(kept.count, 1, "the next launch queued the same track again")
        await reopened.close()
    }

    /// A track made for someone no longer here is let go: nothing is
    /// queued, and nothing asks for it again.
    func testATrackOfSomeoneNoLongerHereQueuesNothing() async throws {
        let identity = MockIdentityService()
        identity.setDistinctId("customer-a")
        let person = try XCTUnwrap(identity.distinctIdAndPerson().person)
        let log = EventLog(identity: identity, dateProvider: MockDateProvider(), apiClient: MockNuxieApiForQueue(),
                           store: SQLiteEventStore())
        try await log.configure(configuration: configuration())
        identity.setDistinctId("customer-b")
        let captured = await NuxieTrackService(events: log, identity: identity).capture(track(person: person))
        XCTAssertTrue(captured)
        let rows = await log.getRecentEvents(limit: 10).filter { $0.name == "paywall_closed" }
        XCTAssertEqual(rows.count, 0)
        await log.close()
    }
}

private actor Routed {
    private(set) var heard: [(name: String, capture: EventCapture?)] = []
    func append(_ name: String, _ capture: EventCapture?) { heard.append((name, capture)) }
}
