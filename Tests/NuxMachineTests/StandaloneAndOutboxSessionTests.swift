#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import NuxMachine
import NuxMachineTestSupport
@testable import Nuxie
import XCTest

/// Focused unit tests for Phase 3A CAPI additions (`UNIV-8676`):
/// - `NuxMachineSession(standalonePlan:)`
/// - `NuxMachineSession.setOutboxLimits(...)`, `outboxFull`, `outboxEntryTooLarge`, `serverUnavailable`
/// - `PrimerDevice` opening and draining when a restored cloud outbox is full.
final class StandaloneAndOutboxSessionTests: XCTestCase {
    private static let clockPlan = """
        event client opened()

        component Welcome
          state armed = false

          on opened
            arm

          action arm
            armed = true

          task later  when armed
            after(next 18:00, done)

          action done
            armed = false
        """

    private actor AckTransport: PrimerTransport {
        private(set) var reportsAcked = 0

        func post(_ request: PrimerRequest, for person: UInt64) async -> PrimerReply {
            switch request.kind {
            case .report:
                guard request.body.count >= 15 else { return .faulted("short_report") }
                reportsAcked += 1
                // `ItemTaken` wire payload: "PRMC" + kind(3) + version(5, u16 LE) + report number (u64 LE).
                var reply = Data([0x50, 0x52, 0x4D, 0x43, 0x03, 0x05, 0x00])
                reply.append(request.body[7..<15])
                return .answer(reply)
            default:
                return .later("unexpected_\(request.kind.rawValue)")
            }
        }
    }

    func testStandalonePlanRunsLocallyAndRefusesSyncOperations() throws {
        let folder = try NuxMachineSessionBytesTests.folder("views-slice-1")
        let planBytes = try Data(contentsOf: folder.appendingPathComponent("plan.bin"))

        let session = try NuxMachineSession(standalonePlan: planBytes)
        let rows = try session.start(event: "opened", now: 1_000)
        XCTAssertTrue(rows.contains { row in
            if case .present(route: "counter", _, _) = row { return true }
            return false
        })
        XCTAssertTrue(try session.reportSaids().isEmpty)

        // Standalone sync queries are no-ops with zero reports; server-ack operations fail cleanly.
        try session.reached()
        try session.say()
        XCTAssertTrue(try session.reportSaids().isEmpty)
        XCTAssertNil(try session.askIfCurrent())
        XCTAssertThrowsError(try session.taken(through: 1)) { error in
            XCTAssertEqual(error as? NuxMachineError, .serverUnavailable)
        }

        // Restoring a standalone disk snapshot works cleanly.
        let disk = try session.disk()
        let relaunched = try NuxMachineSession(standalonePlan: planBytes)
        try relaunched.restore(disk)
        _ = try relaunched.start(event: "opened", now: 2_000)
        XCTAssertEqual(try relaunched.topRoute()?.route, "counter")
        XCTAssertTrue(try relaunched.reportSaids().isEmpty)
    }

    func testCloudOutboxLimitsRollBackAtomicallyAndDrainViaHandshakeReserve() throws {
        let session = try NuxMachineSession(
            files: [("main.pr", Self.clockPlan)],
            assets: [],
            root: "main",
            app: "app",
            experience: "exp_outbox_limits",
            version: 1
        )
        _ = try session.clock(PrimerClock(timeZone: TimeZone(secondsFromGMT: 0)!), now: 1_000)
        _ = try session.start(event: "opened", now: 1_000)
        try session.say()
        let existingCount = try session.reportSaids().count
        XCTAssertGreaterThan(existingCount, 0)

        // Cap outbox at its current occupancy so new deliveries roll back with `outboxFull`.
        try session.setOutboxLimits(
            maxEntries: existingCount,
            maxBytes: 64 * 1024,
            maxSingleReportBytes: 64 * 1024
        )
        XCTAssertThrowsError(try session.clear(false, now: 2_000)) { error in
            XCTAssertEqual(error as? NuxMachineError, .outboxFull)
        }
        // Clock replacement rollback (different time zone producing a new `Told` report)
        // must keep the prior clock callback alive.
        XCTAssertThrowsError(
            try session.clock(PrimerClock(timeZone: TimeZone(secondsFromGMT: 3600)!), now: 2_000)
        ) { error in
            XCTAssertEqual(error as? NuxMachineError, .outboxFull)
        }

        // Handshake reserve still lets `reached()` + `say()` + `taken(through:)` drain.
        try session.reached()
        try session.say()
        let reports = try session.reportSaids()
        XCTAssertGreaterThan(reports.count, existingCount)
        let ack = try XCTUnwrap(reports.map(\.number).max())
        _ = try session.taken(through: ack)
        XCTAssertTrue(try session.reportSaids().isEmpty)

        // Once drained, deferred facts succeed.
        _ = try session.clear(false, now: 2_100)
    }

    func testOversizedReportReturnsOutboxEntryTooLarge() throws {
        let session = try NuxMachineSession(
            files: [("main.pr", Self.clockPlan)],
            assets: [],
            root: "main",
            app: "app",
            experience: "exp_outbox_oversize",
            version: 1
        )
        try session.setOutboxLimits(
            maxEntries: 64,
            maxBytes: 64 * 1024,
            maxSingleReportBytes: 1
        )
        XCTAssertThrowsError(try session.start(event: "opened", now: 1_000)) { error in
            XCTAssertEqual(error as? NuxMachineError, .outboxEntryTooLarge)
        }
        XCTAssertFalse(try session.recordOpen())
    }

    @MainActor
    func testPrimerDeviceOpensAndDrainsFullRestoredOutbox() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("primer-device-full-outbox-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let disk = PrimerDisk(directory: dir)
        let kept = PrimerDisk.Kept(
            person: 1,
            experience: "exp_outbox_reopen",
            plan: String(repeating: "ab", count: 32)
        )

        let seed = try NuxMachineSession(
            files: [("main.pr", Self.clockPlan)],
            assets: [],
            root: "main",
            app: "app",
            experience: "exp_outbox_reopen",
            version: 1
        )
        _ = try seed.start(event: "opened", now: 1_000)
        try seed.say()
        let restoredCount = try seed.reportSaids().count
        XCTAssertGreaterThan(restoredCount, 0)
        try disk.describe(kept, sessionId: "sess-reopen-full")
        try disk.write(try seed.disk(), as: kept)

        let transport = AckTransport()
        let device = try PrimerDevice(
            kept: kept,
            openSession: {
                let s = try NuxMachineSession(
                    files: [("main.pr", Self.clockPlan)],
                    assets: [],
                    root: "main",
                    app: "app",
                    experience: "exp_outbox_reopen",
                    version: 1
                )
                try s.setOutboxLimits(
                    maxEntries: restoredCount,
                    maxBytes: 64 * 1024,
                    maxSingleReportBytes: 64 * 1024
                )
                return s
            },
            transport: transport,
            disk: disk,
            tracks: nil,
            refusal: PrimerRefusal(),
            askWait: 5,
            appHere: { true },
            worldNow: { (online: true, clear: true) }
        )
        defer { device.end() }

        XCTAssertTrue(device.launchClockPending)
        XCTAssertNil(device.told.online)
        XCTAssertNil(device.told.clear)

        // Launching drains the restored full outbox via handshake reserve,
        // then replays the deferred launch presence, clock, and world facts.
        device.launch()
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if !device.launchClockPending,
               device.told.online == true,
               device.told.clear == true,
               device.told.here == true
            {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let acked = await transport.reportsAcked
        XCTAssertGreaterThanOrEqual(acked, restoredCount)
        XCTAssertFalse(device.launchClockPending)
        XCTAssertEqual(device.told.online, true)
        XCTAssertEqual(device.told.clear, true)
        XCTAssertEqual(device.told.here, true)
    }
}
#endif
