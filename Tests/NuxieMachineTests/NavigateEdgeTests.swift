#if os(iOS) && !targetEnvironment(macCatalyst)
import XCTest
import NuxieMachine
import NuxieRuntime

/// The address of a link the person opened, read and delivered through the
/// session and the edge (`nux_machine_navigate_would`,
/// `nux_machine_navigate`).
///
/// Oracle: the header's rule. An address is taken only when the root hears
/// `navigate` (it has an `on navigate` line) and the address matches a
/// route's path or the routes have a `notfound` row, and the delivery takes
/// it only while a record is open. [`routed`] has routes (`/home`,
/// `/plans`) and no `on navigate` line, so no address is taken: not one of
/// its own routes' paths, not one that matches none. One not taken delivers
/// nothing and leaves the rows as they were.
final class NavigateEdgeTests: XCTestCase {
    private static let hour: Int64 = 3_600_000

    /// Addresses that match a route of [`routed`], one that matches none,
    /// one with a query, and the empty one.
    private static let addresses = ["/plans", "/home", "/nowhere", "/plans?code=FRIEND", "/", ""]

    // MARK: The session

    /// The read answers from the plan alone: false for every address, with
    /// no record yet and with one open.
    func testNothingHearsNavigateSoTheReadSaysFalseBeforeAndDuringARecord() throws {
        let session = try Self.session()
        for address in Self.addresses {
            XCTAssertFalse(try session.navigateWould(address), "taken before a record: \(address)")
        }
        _ = try session.start(event: "opened", now: 9 * Self.hour)
        XCTAssertTrue(try session.recordOpen())
        for address in Self.addresses {
            XCTAssertFalse(try session.navigateWould(address), "taken with a record open: \(address)")
        }
    }

    /// The delivery says false too, before a record and with one open, and
    /// delivers nothing: the rows are the start's, as they were.
    func testNothingHearsNavigateSoTheDeliverySaysFalseAndLeavesTheRows() throws {
        let session = try Self.session()
        let unopened = try session.navigate(to: "/plans", now: 9 * Self.hour)
        XCTAssertEqual(unopened.taken, false, "taken with no record")
        XCTAssertEqual(unopened.rows, [])

        let started = try session.start(event: "opened", now: 9 * Self.hour)
        XCTAssertFalse(started.isEmpty, "the start left no rows")
        let shown = try session.presented()
        for (step, address) in Self.addresses.enumerated() {
            let answer = try session.navigate(to: address, now: 9 * Self.hour + Int64(step + 1))
            XCTAssertFalse(answer.taken, "taken: \(address)")
            XCTAssertEqual(answer.rows, [], "an address not taken gave rows: \(address)")
            XCTAssertEqual(try session.rows(), started, "an address not taken replaced the rows: \(address)")
        }
        XCTAssertEqual(try session.presented(), shown, "an address not taken moved what is shown")
        XCTAssertTrue(try session.recordOpen())
    }

    /// A record that has ended takes nothing: the read still answers from
    /// the plan, and the delivery says false.
    func testAnEndedRecordTakesNothing() throws {
        let session = try Self.session(plan: Self.endsAtTen)
        _ = try session.start(event: "began", now: 9 * Self.hour)
        _ = try session.wake(now: 10 * Self.hour)
        XCTAssertFalse(try session.recordOpen(), "the record did not end")
        XCTAssertFalse(try session.navigateWould("/plans"))
        let answer = try session.navigate(to: "/plans", now: 10 * Self.hour + 1)
        XCTAssertFalse(answer.taken)
        XCTAssertEqual(answer.rows, [])
    }

    // MARK: The edge

    /// The edge delivers the address as one delivery, the machine does not
    /// take it, and the edge says so: the log records it, the owner hears
    /// nothing, and what is shown stays.
    func testTheEdgeDeliversAnAddressNothingHearsAndTellsTheOwnerNothing() async throws {
        let owner = NavigateOwner()
        let edge = try NuxieMachineEdge(plan: Self.routed, store: NuxieMachineStandInStore(),
                                        bytes: NoFolderFiles(), onReport: { owner.heard($0) })
        await edge.start(event: "opened", now: 9 * Self.hour)
        let stack = await edge.stack
        XCTAssertEqual(stack.map(\.route), ["home"], "the start opens home")
        let heard = owner.reports.count
        let written = await edge.log.count

        let taken = await edge.navigate(to: "/plans?code=FRIEND", now: 9 * Self.hour + 1)
        XCTAssertFalse(taken)
        let since = await Array(edge.log.dropFirst(written))
        XCTAssertEqual(since, [.navigate("/plans?code=FRIEND", taken: false)])
        XCTAssertEqual(owner.reports.count, heard, "an address not taken told the owner \(owner.reports)")
        let fault = await edge.fault
        XCTAssertNil(fault)
        let after = await edge.stack
        XCTAssertEqual(after, stack, "an address not taken moved what is shown")
        try await edge.close()
    }

    /// An edge whose record has ended still delivers, and the machine takes
    /// nothing. A closed edge delivers nothing at all.
    func testAnEndedRecordTakesNothingAndAClosedEdgeDeliversNothing() async throws {
        let edge = try NuxieMachineEdge(plan: Self.endsAtTen, store: NuxieMachineStandInStore(),
                                        bytes: NoFolderFiles(), onReport: { _ in })
        await edge.start(event: "began", now: 9 * Self.hour)
        await edge.wake(now: 10 * Self.hour)
        let open = try await edge.recordOpen()
        XCTAssertFalse(open, "the record did not end")

        let ended = await edge.navigate(to: "/plans", now: 10 * Self.hour + 1)
        XCTAssertFalse(ended)
        let log = await edge.log
        XCTAssertEqual(log.last, .navigate("/plans", taken: false))

        try await edge.close()
        let written = await edge.log.count
        let closed = await edge.navigate(to: "/plans", now: 10 * Self.hour + 2)
        XCTAssertFalse(closed)
        let since = await Array(edge.log.dropFirst(written))
        XCTAssertEqual(since, [], "a closed edge delivered \(since)")
    }

    // MARK: Plans

    /// A record that presents nothing and ends at the wake its start asks
    /// for, an hour later.
    private static let endsAtTen = NuxieMachinePlanSource(
        files: [NuxieMachineSourceFile(path: "main.nux", text: """
            event client began()

            component App
              state due = false

              on began
                arm

              action arm
                due = true

              task later  when due
                after(1h, finish)

              action finish
                due = false
                exit

            """)],
        assets: [], root: "main", app: "app", experience: "ends", version: 1)

    /// A router with two routes and their paths, `/home` and `/plans`, and
    /// no `on navigate` line. The event `opened` pushes home.
    private static let routed = NuxieMachinePlanSource(
        files: [NuxieMachineSourceFile(path: "main.nux", text: """
            event client opened()

            routes nav
              home "/home"
              plans "/plans"

            component Pages
              on opened
                open

              action open
                nav = push(nav, path("home"))

              action close
                exit

              view
                for e in stack(nav) key=e.id
                  match e.name
                    case home
                      Page(close=close)
                    case plans
                      Page(close=close)

            component Page
              props
                close: action

              view
                column
                  text "A page" id="line"
                  button id="close" press=close
                    text "Close"

            """)],
        assets: [], root: "main", app: "app", experience: "routed", version: 1)

    private static func session(plan: NuxieMachinePlanSource = routed) throws -> NuxieMachineSession {
        try NuxieMachineSession(
            files: plan.files.map { ($0.path, $0.text) }, assets: plan.assets, drawings: plan.drawings,
            root: plan.root, app: plan.app, experience: plan.experience, version: plan.version)
    }
}

/// The edge's owner: the reports it was told, one per delivery that did
/// something for it.
private final class NavigateOwner: @unchecked Sendable {
    private let lock = NSLock()
    private var heardReports: [NuxieMachineEdgeReport] = []

    var reports: [NuxieMachineEdgeReport] {
        lock.withLock { heardReports }
    }

    func heard(_ report: NuxieMachineEdgeReport) {
        lock.withLock { heardReports.append(report) }
    }
}
#endif
