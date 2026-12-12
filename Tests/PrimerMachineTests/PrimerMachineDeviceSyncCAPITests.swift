#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import Nuxie
import PrimerMachine
import PrimerMachineTestSupport
import XCTest

/// Verifies the four device-sync CAPI wrappers added to `PrimerMachineSession`:
/// `reportSaids()`, `heldCopy()`, `taken(through:)`, and `callArrivalJSON(for:)`.
final class PrimerMachineDeviceSyncCAPITests: XCTestCase {
    private static func minimalSession() throws -> PrimerMachineSession {
        let source = """
        routes nav
          page "/"

        event client opened()

        component Welcome
          on opened
            open

          action open
            nav = push(nav, path("page"))

          view
            for e in stack(nav) key=e.id
              Page()  presentation="cover"

        component Page
          view
            column padding=24
              text "Hello"
        """
        return try PrimerMachineSession(
            files: [("main.pr", source)],
            assets: [],
            root: "main",
            app: "app",
            experience: "exp_sync_capi",
            version: 1
        )
    }

    func testReportSaidsHeldCopyAndTakenThrough() throws {
        let session = try Self.minimalSession()

        // No copy held before starting a record.
        XCTAssertNil(try session.heldCopy())

        // Reaching + say produces a standalone Said::Word report.
        try session.reached()
        try session.say()
        let wordReports = try session.reportSaids()
        XCTAssertEqual(wordReports.count, 1)
        XCTAssertEqual(wordReports[0].number, 1)
        XCTAssertEqual(wordReports[0].kind, .word)
        XCTAssertEqual(wordReports[0].kind.deviceSyncKind, .word)
        // Conversation magic "PRMC" (0x4e 0x55 0x58 0x43), kind 1 (Said), tag 1 (Word).
        XCTAssertGreaterThanOrEqual(wordReports[0].bytes.count, 8)
        XCTAssertEqual(Array(wordReports[0].bytes.prefix(5)), [0x50, 0x52, 0x4d, 0x43, 0x01])
        XCTAssertEqual(wordReports[0].bytes[7], 1)

        // Numeric taken forgets the report.
        _ = try session.taken(through: wordReports[0].number)
        XCTAssertEqual(try session.reportSaids(), [])

        // Starting a record creates a live heldCopy and a Said::Start report.
        _ = try session.start(event: "opened", now: 1_000)
        let held = try XCTUnwrap(try session.heldCopy())
        XCTAssertGreaterThan(held.record, 0)
        XCTAssertEqual(held.generation, 0)
        XCTAssertNotNil(held.entry)

        try session.say()
        let startReports = try session.reportSaids()
        XCTAssertTrue(startReports.contains { $0.kind == .start && $0.kind.deviceSyncKind == .start })
        if let startReport = startReports.first(where: { $0.kind == .start }) {
            XCTAssertEqual(Array(startReport.bytes.prefix(5)), [0x50, 0x52, 0x4d, 0x43, 0x01])
            XCTAssertEqual(startReport.bytes[7], 3)
        }

        let highest = try XCTUnwrap(startReports.map(\.number).max())
        _ = try session.taken(through: highest)
        XCTAssertEqual(try session.reportSaids(), [])
    }

    func testSaidToldMapsToNilDeviceSyncKind() {
        XCTAssertNil(PrimerMachineSaidKind.told.deviceSyncKind)
        XCTAssertEqual(PrimerMachineSaidKind.word.deviceSyncKind, .word)
        XCTAssertEqual(PrimerMachineSaidKind.start.deviceSyncKind, .start)
        XCTAssertEqual(PrimerMachineSaidKind.opened.deviceSyncKind, .opened)
        XCTAssertEqual(PrimerMachineSaidKind.saved.deviceSyncKind, .saved)
        XCTAssertEqual(PrimerMachineSaidKind.note.deviceSyncKind, .note)
        XCTAssertEqual(PrimerMachineSaidKind.send.deviceSyncKind, .send)
        XCTAssertEqual(PrimerMachineSaidKind.ending.deviceSyncKind, .ending)
    }

    func testCallArrivalJSONReturnsExternNameAndArgumentsObject() throws {
        let source = """
        routes nav
          page "/"

        shape Booking
          id: string

        send server book(email: string, seats: number): Booking

        event client opened()

        component Booker
          state booked_id = ""
          mutation booked: Booking  then confirmed

          on opened
            open

          action open
            nav = push(nav, path("page"))
            send booked = book(email="ana@example.com", seats=2)

          action confirmed
            match booked
              case some(done)
                booked_id = done.id
              case none
                booked_id = ""

          view
            for e in stack(nav) key=e.id
              Page()  presentation="cover"

        component Page
          view
            column padding=24
              text "Booking"
        """

        let session = try PrimerMachineSession(
            files: [("main.pr", source)],
            assets: [],
            root: "main",
            app: "app",
            experience: "exp_call_json",
            version: 1
        )
        let missing = PrimerMachineCallID(record: 1, generation: 0, counter: 1)
        XCTAssertThrowsError(try session.callArrivalJSON(for: missing)) { error in
            XCTAssertEqual(error as? PrimerMachineError, .noRecord)
        }

        let rows = try session.start(event: "opened", now: 1_000)
        let call = try XCTUnwrap(rows.compactMap { row -> PrimerMachineCall? in
            if case .call(let call) = row { return call }
            return nil
        }.first)
        XCTAssertEqual(call.place, .server)

        let arrival = try session.callArrivalJSON(for: call.id)
        XCTAssertEqual(arrival.send, "book")
        let data = try XCTUnwrap(arrival.argumentsJSON.data(using: .utf8))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["email"] as? String, "ana@example.com")
        XCTAssertEqual(json["seats"] as? Double, 2)
    }
}
#endif
