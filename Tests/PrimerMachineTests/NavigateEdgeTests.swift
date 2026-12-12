#if os(iOS) && !targetEnvironment(macCatalyst)
import XCTest
import PrimerMachine
import PrimerMachineTestSupport
import NuxieRuntime

/// The address of a link the person opened, read and delivered through the
/// session and the edge (`primer_machine_navigate_would`,
/// `primer_machine_navigate`).
///
/// Oracle: the header's rule. An address is taken only when the root hears
/// `navigate` (it has an `on navigate` line) and the address matches a
/// route's path or the routes have a `notfound` row, and the delivery takes
/// it only while a record is open. [`routed`] has routes (`/home`,
/// `/plans`) and no `on navigate` line, so no address is taken: not one of
/// its own routes' paths, not one that matches none. One not taken delivers
/// nothing and leaves the rows as they were.
///
/// The rows where an address is taken rest on the `router-navigate`
/// fixture and its `main.test.pr`, which `nux check` runs at the fixture's
/// `nuxieDevCommit`: each test here names the test of that file it rests
/// on. Its root hears `navigate`, pushes the location the address matched,
/// counts it in `follows`, and each page shows the `code` its address's
/// query carries.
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
        let edge = try PrimerMachineEdge(plan: Self.routed, store: PrimerMachineStandInStore(),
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
        let edge = try PrimerMachineEdge(plan: Self.endsAtTen, store: PrimerMachineStandInStore(),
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

    // MARK: Taken: the session

    /// The read is true for a route's path, a route's path with a query, a
    /// path that fills a route's parameter, and a path no route matches,
    /// since the routes have a `notfound` row; with no record yet and with
    /// one open. An address whose path is not text is not taken.
    /// Rests on `router-navigate/main.test.pr`: "an address of a route
    /// pushes that route", "an address with a query shows the code it
    /// carries", "an address of a route with a parameter shows that route
    /// with it", "an address no route matches shows the notfound row" and
    /// "an address whose path is not text is turned away".
    func testTheReadIsTrueForARouteAQueryAParameterAndAPathNoRouteMatches() throws {
        let session = try Self.session(plan: Self.linkedPlan())
        let taken = ["/", "/plans", "/plans?code=FRIEND", "/detail/42?code=AUTUMN", "/nowhere"]
        for address in taken {
            XCTAssertTrue(try session.navigateWould(address), "not taken before a record: \(address)")
        }
        XCTAssertFalse(try session.navigateWould("/%FF"), "an address whose path is not text was taken")
        _ = try session.start(event: "onboarding_completed", now: 9 * Self.hour)
        XCTAssertTrue(try session.recordOpen())
        for address in taken {
            XCTAssertTrue(try session.navigateWould(address), "not taken with a record open: \(address)")
        }
        XCTAssertFalse(try session.navigateWould("/%FF"), "an address whose path is not text was taken")
    }

    /// With a record open the delivery takes what the read says it takes,
    /// and its step replaces the rows: the route the address matched is
    /// pushed, with its parameter, and `follows` counts it. An address no
    /// route matches pushes the `notfound` row. One whose path is not text
    /// gives no rows and moves nothing.
    /// Rests on `router-navigate/main.test.pr`: "an address of a route with
    /// a parameter shows that route with it", "an address no route matches
    /// shows the notfound row" and "an address whose path is not text is
    /// turned away".
    func testAnOpenRecordTakesAnAddressAndItsStepReplacesTheRows() throws {
        let session = try Self.session(plan: Self.linkedPlan())
        _ = try session.start(event: "onboarding_completed", now: 9 * Self.hour)
        XCTAssertEqual(try session.topRoute()?.route, "home")

        let detail = try session.navigate(to: "/detail/42?code=AUTUMN", now: 9 * Self.hour + 1)
        XCTAssertTrue(detail.taken)
        XCTAssertFalse(detail.rows.isEmpty, "a step that pushed a route gave no rows")
        XCTAssertEqual(detail.rows, try session.rows(), "the rows given are not the session's rows")
        XCTAssertEqual(try session.topRoute()?.route, "detail")
        XCTAssertEqual(try session.presented().count, 2, "the route was not pushed over home")
        XCTAssertEqual(try session.slot("follows"), .number(1))

        let lost = try session.navigate(to: "/nowhere", now: 9 * Self.hour + 2)
        XCTAssertTrue(lost.taken)
        XCTAssertEqual(try session.topRoute()?.route, "notfound")
        XCTAssertEqual(try session.slot("follows"), .number(2))

        let rows = try session.rows()
        let refused = try session.navigate(to: "/%FF", now: 9 * Self.hour + 3)
        XCTAssertFalse(refused.taken)
        XCTAssertEqual(refused.rows, [])
        XCTAssertEqual(try session.rows(), rows, "an address not taken replaced the rows")
        XCTAssertEqual(try session.topRoute()?.route, "notfound")
        XCTAssertEqual(try session.slot("follows"), .number(2))
    }

    // MARK: Taken: the edge

    /// With a record open the edge's delivery is taken: it is logged as
    /// taken, the route is pushed over home, the owner is told, and the
    /// page on top shows the query's code. Once the person closes that page
    /// the record ends, and the next address is delivered and not taken.
    /// Rests on `router-navigate/main.test.pr`: "an address with a query
    /// shows the code it carries" and "the person closes the page and the
    /// Experience ends".
    func testTheEdgeTakesAnAddressWhileARecordIsOpenAndNothingOnceItEnds() async throws {
        let owner = NavigateOwner()
        let edge = try PrimerMachineEdge(plan: Self.linkedPlan(), store: PrimerMachineStandInStore(),
                                        bytes: NoFolderFiles(), onReport: { owner.heard($0) })
        do {
            var now = 9 * Self.hour
            await edge.start(event: "onboarding_completed", now: now)
            let home = await edge.stack
            XCTAssertEqual(home.map(\.route), ["home"], "the start opens home")
            let heard = owner.reports.count
            let written = await edge.log.count

            now += 1000
            let taken = await edge.navigate(to: "/plans?code=FRIEND", now: now)
            XCTAssertTrue(taken)
            let since = await Array(edge.log.dropFirst(written))
            XCTAssertEqual(since.first, .navigate("/plans?code=FRIEND", taken: true), "\(since)")
            let stack = await edge.stack
            XCTAssertEqual(stack.map(\.route), ["home", "plans"], "the address did not push plans")
            XCTAssertGreaterThan(owner.reports.count, heard, "the owner was not told of the push")
            let follows = try await edge.slot("follows")
            XCTAssertEqual(follows, .number(1))
            let fault = await edge.fault
            XCTAssertNil(fault)

            let plans = try XCTUnwrap(stack.last).shown
            now += 1000
            let page = try await Self.read(plans, on: edge, now: now)
            XCTAssertTrue(page.contains { $0.label == "Plans" }, "plans is not on top: \(page.map(\.label))")
            XCTAssertTrue(page.contains { $0.label == "Code: FRIEND" }, "the code is not shown: \(page.map(\.label))")

            let close = try XCTUnwrap(page.first { $0.label == "Close" }, "no Close among \(page.map(\.label))")
            now += 1000
            let press = [NuxieNativePointerKind.down, .up].map {
                NuxieNativePointerEvent(kind: $0, x: Float(close.bounds.midX), y: Float(close.bounds.midY))
            }
            await edge.frame(pointers: press, on: plans, elapsedSeconds: Self.tick, now: now)
            let open = try await edge.recordOpen()
            XCTAssertFalse(open, "Close did not end the record")

            let ended = await edge.log.count
            now += 1000
            let after = await edge.navigate(to: "/plans", now: now)
            XCTAssertFalse(after, "an ended record took an address")
            let last = await Array(edge.log.dropFirst(ended))
            XCTAssertEqual(last, [.navigate("/plans", taken: false)])
            try await edge.close()
        } catch {
            try? await edge.close()
            throw error
        }
    }

    /// One frame of the edge with no touch, then what the page of `shown`
    /// says, read from its semantic snapshot: laid out and drawn at a
    /// phone's size, as a Screen's view does. The presenter's tests read a
    /// page with it too.
    static func read(_ shown: PrimerMachineShown, on edge: PrimerMachineEdge,
                             now: Int64) async throws -> [NuxieNativeSemanticNode] {
        let screen = await edge.screen(for: shown)
        let player = try XCTUnwrap(screen, "the edge holds no player for \(shown)")
        try await player.setLayoutSize(width: Float(CounterDriverEdgeTests.width),
                                       height: Float(CounterDriverEdgeTests.height))
        _ = try await player.resize(pixelWidth: UInt32(2 * CounterDriverEdgeTests.width),
                                    pixelHeight: UInt32(2 * CounterDriverEdgeTests.height))
        await edge.frame(elapsedSeconds: tick, now: now)
        let drawn = try await DrawnFrame.read(player, reported: [], name: "navigate-\(shown.instance)",
                                              capturesSemantics: true)
        return try XCTUnwrap(drawn.semantics, "the frame was read without its semantic snapshot")
            .tree.visibleReadingOrder
    }

    static let tick: Float = 1.0 / 60.0

    // MARK: Plans

    /// A record that presents nothing and ends at the wake its start asks
    /// for, an hour later.
    private static let endsAtTen = PrimerMachinePlanSource(
        files: [PrimerMachineSourceFile(path: "main.pr", text: """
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
    private static let routed = PrimerMachinePlanSource(
        files: [PrimerMachineSourceFile(path: "main.pr", text: """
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
                  if e.name == "home"
                    Page(close=close)
                  if e.name == "plans"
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

    /// The `router-navigate` fixture's two program files, as the test
    /// bundle carries them; the folder's `main.test.pr` is not one of
    /// them.
    static func linkedPlan() throws -> PrimerMachinePlanSource {
        func text(_ name: String) throws -> String {
            let url = try XCTUnwrap(Bundle(for: NavigateOwner.self).url(
                forResource: name, withExtension: "nux", subdirectory: "router-navigate"),
                "the test bundle carries router-navigate/\(name).pr")
            return try String(contentsOf: url, encoding: .utf8)
        }
        return PrimerMachinePlanSource(
            files: [PrimerMachineSourceFile(path: "main.pr", text: try text("main")),
                    PrimerMachineSourceFile(path: "pages.pr", text: try text("pages"))],
            assets: [], root: "main", app: "app", experience: "router-navigate", version: 1)
    }

    private static func session(plan: PrimerMachinePlanSource = routed) throws -> PrimerMachineSession {
        try PrimerMachineSession(
            files: plan.files.map { ($0.path, $0.text) }, assets: plan.assets, drawings: plan.drawings,
            root: plan.root, app: plan.app, experience: plan.experience, version: plan.version)
    }
}

/// The edge's owner: the reports it was told, one per delivery that did
/// something for it.
private final class NavigateOwner: @unchecked Sendable {
    private let lock = NSLock()
    private var heardReports: [PrimerMachineEdgeReport] = []

    var reports: [PrimerMachineEdgeReport] {
        lock.withLock { heardReports }
    }

    func heard(_ report: PrimerMachineEdgeReport) {
        lock.withLock { heardReports.append(report) }
    }
}
#endif
