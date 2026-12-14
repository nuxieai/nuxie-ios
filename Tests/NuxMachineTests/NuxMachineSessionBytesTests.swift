#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import NuxMachine
import XCTest

/// A session opened from the plan and views a server compiled, as `nux
/// build` wrote them (`bytes/<name>`), with no compiler. The oracle is each
/// folder's own `.pr` source and its `main.test.pr`, copied beside it.
final class NuxMachineSessionBytesTests: XCTestCase {
    /// The folder `bytes/<name>` in the test bundle.
    static func folder(_ name: String) throws -> URL {
        let manifest = try XCTUnwrap(Bundle(for: NuxMachineSessionBytesTests.self).url(
            forResource: "manifest", withExtension: "json", subdirectory: "bytes/\(name)"),
            "the test bundle carries bytes/\(name)")
        return manifest.deletingLastPathComponent()
    }

    private static func open(_ name: String) throws -> NuxMachineSession {
        let folder = try folder(name)
        return try NuxMachineSession(plan: Data(contentsOf: folder.appendingPathComponent("plan.bin")))
    }

    /// views-slice-1's main.pr declares one event, `event client opened()`.
    func testAServerCompiledPlanListsTheEventsItStartsOn() throws {
        let starts = try Self.open("views-slice-1").starts()
        XCTAssertEqual(starts.map(\.event), ["opened"])
        XCTAssertEqual(starts.map(\.place), [.client])
    }

    /// Its main.test.pr: `event opened`, then `expect route counter`.
    func testAStartPresentsTheRouteItsTestsName() throws {
        let session = try Self.open("views-slice-1")
        let rows = try session.start(event: "opened", now: 1_000)
        XCTAssertTrue(rows.contains { row in
            if case .present(route: "counter", _, _) = row { return true }
            return false
        }, "rows: \(rows)")
        XCTAssertEqual(try session.topRoute()?.route, "counter")
    }

    func testPlanCutShortIsRefused() throws {
        let folder = try Self.folder("views-slice-1")
        let plan = try Data(contentsOf: folder.appendingPathComponent("plan.bin"))
        XCTAssertThrowsError(try NuxMachineSession(plan: plan.prefix(plan.count / 2)))
    }

    /// store-call's main.pr reads three products as it starts, each with
    /// its `ios` and `android` ids.
    func testAStoreCallCarriesTheArgumentsItsSourceWrites() throws {
        let session = try Self.open("store-call")
        let rows = try session.start(event: "onboarding_completed", now: 1_000)
        let products = rows.compactMap { row -> [NuxMachineField]? in
            guard case .call(let call) = row, call.externName == "product" else { return nil }
            return call.arguments
        }
        let named = products.map { fields in
            fields.compactMap { field -> String? in
                guard case .text(let text) = field.value else { return nil }
                return "\(field.name)=\(text)"
            }
        }
        XCTAssertEqual(Set(named), [
            ["ios=fieldnote.pro.yearly", "android=pro:yearly"],
            ["ios=fieldnote.pro.monthly", "android=pro:monthly"],
            ["ios=fieldnote.pro.weekly", "android=pro:weekly"],
        ])
    }

    /// A value its event does not declare is dropped, and the session says
    /// which.
    func testAValueTheEventDoesNotDeclareIsDroppedByName() throws {
        let session = try Self.open("views-slice-1")
        _ = try session.start(event: "opened", values: [NuxMachineNamedValue(name: "plan", value: .text("pro"))],
                              now: 1_000)
        XCTAssertTrue(session.dropped.contains("plan"), session.dropped)
    }
}
#endif
