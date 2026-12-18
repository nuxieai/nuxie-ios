#if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import Foundation
import NuxMachine
import XCTest

/// Verifies that the pinned `nux-machine-v0.13.0` product archive statically links
/// and executes the cross-surface web C API symbols directly without dynamic lookup.
final class PrimerWebSurfaceCAPITests: XCTestCase {
    private static func fixturePlan(_ name: String) throws -> Data {
        let planURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Tests/NuxMachineTests/Fixtures/bytes/\(name)/plan.bin")
        return try Data(contentsOf: planURL)
    }

    func testPinnedV013MachineExecutesStaticWebSurfaceCAPI() throws {
        let plan = try Self.fixturePlan("views-slice-1")
        let session = try NuxMachineSession(plan: plan)

        let starts = try session.starts()
        XCTAssertEqual(starts.count, 1)
        XCTAssertEqual(starts[0].event, "opened")
        XCTAssertEqual(starts[0].place, .client)
        XCTAssertEqual(starts[0].surface, .client)

        XCTAssertEqual(try session.startEntrySurface(at: 0), .client)
        XCTAssertThrowsError(try session.startEntrySurface(at: -1)) { error in
            XCTAssertEqual(error as? NuxMachineError, .outOfRange)
        }
        XCTAssertThrowsError(try session.startEntrySurface(at: 1)) { error in
            XCTAssertEqual(error as? NuxMachineError, .outOfRange)
        }

        XCTAssertFalse(try session.isWaitingWebSurface())

        _ = try session.start(event: "opened", now: 1_000)
        XCTAssertEqual(try session.topRoute()?.route, "counter")
        XCTAssertFalse(try session.isWaitingWebSurface())

        // Calling web-surface cancel while not waiting returns a non-fatal refusal
        // from the static v0.13.0 C API without faulting the session.
        XCTAssertThrowsError(try session.webSurfaceCancel(now: 1_100)) { error in
            guard let machineError = error as? NuxMachineError else {
                return XCTFail("Expected NuxMachineError, got \(error)")
            }
            if case .faulted = machineError {
                XCTFail("Non-waiting webSurfaceCancel must not fault the session")
            }
        }

        // Resuming onto an unknown route or with invalid JSON rejects non-fatally.
        XCTAssertThrowsError(
            try session.webSurfaceResume(
                route: "does_not_exist",
                params: [],
                stateJSON: "",
                mode: .replace,
                now: 1_150
            )
        ) { error in
            if case .faulted = error as? NuxMachineError {
                XCTFail("Unknown-route webSurfaceResume must not fault the session")
            }
        }

        XCTAssertThrowsError(
            try session.webSurfaceResume(
                route: "counter",
                params: [],
                stateJSON: "{not-json",
                mode: .replace,
                now: 1_175
            )
        ) { error in
            if case .faulted = error as? NuxMachineError {
                XCTFail("Malformed-JSON webSurfaceResume must not fault the session")
            }
        }

        // Resuming onto a declared native route succeeds across all three return modes
        // (`NUX_MACHINE_WEB_RETURN_PUSH`, `_REPLACE`, `_GO`) against live v0.13.0.
        XCTAssertEqual(try session.presented().count, 1)

        let pushRows = try session.webSurfaceResume(
            route: "counter",
            params: [],
            stateJSON: "",
            mode: .push,
            now: 1_200
        )
        XCTAssertTrue(pushRows.contains { row in
            if case .present(route: "counter", _, _) = row { return true }
            return false
        }, "Expected .present row for .push, got \(pushRows)")
        XCTAssertEqual(try session.presented().count, 2)
        let pushedTopInstance = try XCTUnwrap(try session.topRoute()?.instance)

        let replaceRows = try session.webSurfaceResume(
            route: "counter",
            params: [],
            stateJSON: "",
            mode: .replace,
            now: 1_250
        )
        XCTAssertTrue(replaceRows.contains { row in
            if case .present(route: "counter", _, _) = row { return true }
            return false
        }, "Expected .present row for .replace, got \(replaceRows)")
        XCTAssertEqual(try session.presented().count, 2)
        let replacedTopInstance = try XCTUnwrap(try session.topRoute()?.instance)
        XCTAssertNotEqual(replacedTopInstance, pushedTopInstance)

        // `.go` targets the already-showing `counter` route without pushing a duplicate.
        _ = try session.webSurfaceResume(
            route: "counter",
            params: [],
            stateJSON: "",
            mode: .go,
            now: 1_300
        )
        XCTAssertEqual(try session.topRoute()?.route, "counter")
        XCTAssertEqual(try session.topRoute()?.instance, replacedTopInstance)

        XCTAssertTrue(try session.recordOpen())
        XCTAssertFalse(try session.isWaitingWebSurface())
        XCTAssertEqual(try session.topRoute()?.route, "counter")
    }
}
#endif
