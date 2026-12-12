#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import PrimerMachine
import XCTest

/// The device's half of the conversation with the server, through the C
/// library: what a session asks and says as bytes, and the server's answers
/// handed back. The oracle is the bytes recorded in the parent
/// (`Fixtures/conversation`, provenance.json): what a phone posted playing
/// phone-starts, and the server's answers its byte form pins.
final class PrimerMachineConversationTests: XCTestCase {
    private static func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle(for: PrimerMachineConversationTests.self).url(
            forResource: name, withExtension: nil, subdirectory: "conversation"), "the bundle carries \(name)")
        return try Data(contentsOf: url)
    }

    /// The server's answer `name` from vectors.json.
    private static func vector(_ name: String) throws -> Data {
        let json = try JSONSerialization.jsonObject(with: fixture("vectors.json")) as? [String: Any]
        let hex = try XCTUnwrap((json?[name] as? [String: Any])?["hex"] as? String, "vectors.json holds \(name)")
        return Data(stride(from: 0, to: hex.count, by: 2).map { at in
            let start = hex.index(hex.startIndex, offsetBy: at)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
        })
    }

    /// The server took every item up to `number`: taken-5's header, then
    /// the number, as the form writes a `u64`.
    private static func taken(_ number: UInt64) throws -> Data {
        try vector("taken-5").prefix(7) + withUnsafeBytes(of: number.littleEndian) { Data($0) }
    }

    /// A session over views-slice-1's plan and views, as a server compiled
    /// them.
    private static func session() throws -> PrimerMachineSession {
        let folder = try PrimerMachineSessionBytesTests.folder("views-slice-1")
        return try PrimerMachineSession(plan: Data(contentsOf: folder.appendingPathComponent("plan.bin")),
                                       views: Data(contentsOf: folder.appendingPathComponent("views.bin")))
    }

    private static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    /// A device holding no copy asks with none: the bytes phone-starts
    /// posted, which the form pins.
    func testAFreshDeviceAsksWithNoCopy() throws {
        let asked = try XCTUnwrap(try Self.session().askIfCurrent())
        XCTAssertEqual(asked, try Self.fixture("phone-starts.ask-if-current.bin"))
        XCTAssertEqual(asked, try Self.vector("ask-holding-none"))
    }

    /// Reaching the server, an open app owes its word first: that it is open
    /// (the client host's `Device::asked`), and, as an open app's, that she
    /// is here and nothing is in the way. The outbox folds the two into one
    /// word, item 1. Phone-starts' phone said its item 1 (here and clear)
    /// before it had reached the server, so it carries no word on the app
    /// being open; item 8 carries that one. The word here is item 1's bytes
    /// with item 8's `open`, in the form's order (`write_said`: the word's
    /// tag, then open, here, clear, closed).
    func testReachingTheServerSaysTheAppsWordAsItemOne() throws {
        let session = try Self.session()
        try session.reached()
        try session.say()
        let reports = try session.reports()
        let said = reports.map { Self.hex($0.bytes) }.joined(separator: "\n")
        XCTAssertEqual(reports.map(\.number), [1], said)
        let first = try Self.fixture("phone-starts.report-1.bin")
        let opening = try Self.fixture("phone-starts.report-8.bin")
        // Header and number (15 bytes), the word's tag, then each field:
        // item 8's open (Some(true): two bytes), then item 1's here, clear
        // and closed.
        let word = first.prefix(16) + opening.dropFirst(16).prefix(2) + first.dropFirst(17)
        XCTAssertEqual(reports.first?.bytes, word, said)
    }

    /// Coming back after leaving, the device owes the app's word that it is
    /// open and she is here: phone-starts' item 8, numbered here as this
    /// device's next.
    func testComingBackOwesTheWordThatTheAppIsOpen() throws {
        let session = try Self.session()
        _ = try session.presence(here: false, now: 1_000)
        try session.say()
        let left = try session.reports()
        _ = try session.taken(Self.taken(try XCTUnwrap(left.last?.number)))
        XCTAssertEqual(try session.reports(), [])
        _ = try session.presence(here: true, now: 2_000)
        try session.say()
        let back = try XCTUnwrap(try session.reports().last, "a word is owed")
        let recorded = try Self.fixture("phone-starts.report-8.bin")
        // The header, then the item's number (eight bytes), then what is said.
        XCTAssertEqual(back.bytes.prefix(7), recorded.prefix(7))
        XCTAssertEqual(back.bytes.dropFirst(15), recorded.dropFirst(15), Self.hex(back.bytes))
        XCTAssertEqual(back.number, UInt64(left.count + 1))
    }

    /// The server's answer to the reports forgets every one at or below its
    /// number, and the device posts the rest again until then.
    func testTakenForgetsWhatTheServerTook() throws {
        let session = try Self.session()
        try session.reached()
        try session.say()
        XCTAssertEqual(try session.reports().count, 1)
        XCTAssertEqual(try session.reports().count, 1, "a report stays until it is taken")
        XCTAssertEqual(try session.taken(Self.vector("taken-5")), [])
        XCTAssertEqual(try session.reports(), [])
    }

    /// A start made here is the server's to judge once it hears it: until
    /// then the device does not ask. Once it is taken, the device asks with
    /// the copy it holds.
    func testTheDeviceDoesNotAskWhileItsStartIsUnsaid() throws {
        let session = try Self.session()
        _ = try session.start(event: "opened", now: 1_000)
        XCTAssertNil(try session.askIfCurrent())
        try session.reached()
        try session.say()
        let reports = try session.reports()
        XCTAssertFalse(reports.isEmpty)
        _ = try session.taken(Self.taken(try XCTUnwrap(reports.last?.number)))
        let asked = try XCTUnwrap(try session.askIfCurrent())
        XCTAssertNotEqual(asked, try Self.vector("ask-holding-none"), "it names the copy it holds")
        XCTAssertEqual(asked.prefix(7), try Self.vector("ask-holding-none").prefix(7))
    }

    func testAnAnswerIsTakenAndOtherBytesAreRefused() throws {
        let session = try Self.session()
        XCTAssertEqual(try session.answer(Self.vector("answer-not-current")), [])
        XCTAssertEqual(try session.answer(Self.vector("answer-current-has-7")), [])
        XCTAssertThrowsError(try session.answer(Self.vector("taken-5"))) { error in
            XCTAssertEqual(error as? PrimerMachineError, .bytesRefused)
        }
        XCTAssertThrowsError(try session.taken(Self.vector("answer-not-current"))) { error in
            XCTAssertEqual(error as? PrimerMachineError, .bytesRefused)
        }
    }

    /// A copy given as none starts nothing; bytes that are no copy are
    /// refused.
    func testACopyOfNoneStartsNothing() throws {
        let session = try Self.session()
        XCTAssertEqual(try session.copy(Self.vector("copy-none"), now: 1_000), [])
        XCTAssertFalse(try session.recordOpen())
        XCTAssertThrowsError(try session.copy(Self.vector("taken-5"), now: 1_000)) { error in
            XCTAssertEqual(error as? PrimerMachineError, .bytesRefused)
        }
    }

    /// With no copy there is no send out to ask about, and an answer about
    /// one has no record to go to.
    func testWithNoCopyNothingIsAskedAbout() throws {
        let session = try Self.session()
        XCTAssertEqual(try session.callAsks(), [])
        let call = PrimerMachineCallID(record: 1, generation: 0, counter: 1)
        XCTAssertThrowsError(try session.asked(call, answer: Self.vector("asked-waits"), now: 1_000)) { error in
            XCTAssertEqual(error as? PrimerMachineError, .noRecord)
        }
        XCTAssertThrowsError(try session.asked(call, answer: Self.vector("taken-5"), now: 1_000)) { error in
            XCTAssertEqual(error as? PrimerMachineError, .bytesRefused)
        }
    }
}
#endif
