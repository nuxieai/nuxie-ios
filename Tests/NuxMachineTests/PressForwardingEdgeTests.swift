#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import XCTest
@testable import NuxMachine
import NuxMachineTestSupport
import NuxEngine

/// Press reports read from `nux_player_step_result_press` and forwarded by
/// `NuxMachineEdge` to `nux_machine_scene_press`.
final class PressForwardingEdgeTests: XCTestCase {
    private static let size = CGSize(width: 390, height: 844)
    private static let tick: Float = 1.0 / 60.0

    /// Taps on a loaded button, a command-created `if` arm button, and a button
    /// inside a `for` keyed list row all reach `nux_machine_scene_press` with
    /// the right object kind/value, path, and row keys, and their held writes
    /// land in the same frame's settling passes.
    func testLoadedCreatedAndKeyedRowPressesReachScenePressWithPathAndRowKeys() async throws {
        let session = try NuxMachineSession(compiling: Self.loadedAndCreatedPlan())
        let recorded = PressRecorder()
        let owner = CounterOwner()
        let edge = NuxMachineEdge(
            session: session,
            store: NuxMachineStandInStore(),
            bytes: NoFolderFiles(),
            deliverPress: { press, shown, now in
                recorded.record(press: press, shown: shown, now: now)
                return try session.scenePress(press, on: shown, now: now)
            },
            onReport: { owner.heard($0) }
        )
        do {
            var now: Int64 = 9 * 3_600_000
            await edge.start(event: "opened", now: now)
            try await Self.layOut(edge)
            now += 1000
            await edge.frame(elapsedSeconds: Self.tick, now: now)

            // 1. Tap the command-created button inside `if shown`.
            let bumpPoint = try await Self.center(of: "Bump", in: edge)
            let shown = await edge.shown
            now += 1000
            let bumpFrame = await edge.frame(
                pointers: Self.tap(at: bumpPoint),
                on: shown,
                elapsedSeconds: Self.tick,
                now: now
            )
            let fault1 = await edge.fault
            XCTAssertNil(fault1)
            XCTAssertTrue(bumpFrame.reported.contains("tap"))
            let count1 = try await edge.slot("count")
            XCTAssertEqual(count1, .number(1))

            let hasPageFile = !(try session.sceneRecords().isEmpty)
            let createdPress = try XCTUnwrap(recorded.last?.press)
            XCTAssertEqual(createdPress.kind, .tap)
            XCTAssertEqual(createdPress.object.kind, NuxieNativeCommandObject.createdID)
            XCTAssertGreaterThan(createdPress.object.value, 0)
            if hasPageFile {
                XCTAssertFalse(createdPress.path.isEmpty, "page row path must be carried")
                XCTAssertFalse(createdPress.rowKeys.isEmpty, "page row key must be carried")
            }

            // 2. Tap the Toggle button to hide the arm, then tap again to rebuild it.
            let togglePoint = try await Self.center(of: "Toggle", in: edge)
            now += 1000
            await edge.frame(pointers: Self.tap(at: togglePoint), on: shown, elapsedSeconds: Self.tick, now: now)
            let fault2 = await edge.fault
            XCTAssertNil(fault2)
            let togglePress = try XCTUnwrap(recorded.last?.press)
            XCTAssertEqual(togglePress.kind, .tap)
            XCTAssertEqual(togglePress.object.kind, NuxieNativeCommandObject.createdID)
            XCTAssertGreaterThan(togglePress.object.value, 0)
            if hasPageFile {
                XCTAssertFalse(togglePress.path.isEmpty)
                XCTAssertFalse(togglePress.rowKeys.isEmpty)
            }

            now += 1000
            await edge.frame(pointers: Self.tap(at: togglePoint), on: shown, elapsedSeconds: Self.tick, now: now)
            let fault3 = await edge.fault
            XCTAssertNil(fault3)

            // Rebuilt `if` arm gets a fresh, higher created ID and still works.
            let rebuiltPoint = try await Self.center(of: "Bump", in: edge)
            now += 1000
            await edge.frame(pointers: Self.tap(at: rebuiltPoint), on: shown, elapsedSeconds: Self.tick, now: now)
            let fault4 = await edge.fault
            XCTAssertNil(fault4)
            let count2 = try await edge.slot("count")
            XCTAssertEqual(count2, .number(2))
            let rebuiltPress = try XCTUnwrap(recorded.last?.press)
            XCTAssertEqual(rebuiltPress.object.kind, NuxieNativeCommandObject.createdID)
            XCTAssertGreaterThan(rebuiltPress.object.value, createdPress.object.value)

            // 3. Tap buttons inside `for` keyed list rows (built as command-placed subtrees since UNIV-7604).
            let pickPoint = try await Self.center(of: "Pick Monthly", in: edge)
            now += 1000
            await edge.frame(pointers: Self.tap(at: pickPoint), on: shown, elapsedSeconds: Self.tick, now: now)
            let fault5 = await edge.fault
            XCTAssertNil(fault5)
            let chosen = try await edge.slot("chosen")
            XCTAssertEqual(chosen, .text("Monthly"))
            let monthlyPress = try XCTUnwrap(recorded.last?.press)
            XCTAssertEqual(monthlyPress.kind, .tap)
            XCTAssertEqual(monthlyPress.object.kind, NuxieNativeCommandObject.createdID)
            XCTAssertGreaterThan(monthlyPress.object.value, 0)
            if hasPageFile {
                XCTAssertFalse(monthlyPress.path.isEmpty, "expected page host in path")
                XCTAssertFalse(monthlyPress.rowKeys.isEmpty, "expected page row key")
            }

            let pickYearlyPoint = try await Self.center(of: "Pick Yearly", in: edge)
            now += 1000
            await edge.frame(pointers: Self.tap(at: pickYearlyPoint), on: shown, elapsedSeconds: Self.tick, now: now)
            let fault6 = await edge.fault
            XCTAssertNil(fault6)
            let chosenYearly = try await edge.slot("chosen")
            XCTAssertEqual(chosenYearly, .text("Yearly"))
            let yearlyPress = try XCTUnwrap(recorded.last?.press)
            XCTAssertEqual(yearlyPress.kind, .tap)
            XCTAssertEqual(yearlyPress.object.kind, NuxieNativeCommandObject.createdID)
            if hasPageFile {
                XCTAssertFalse(yearlyPress.path.isEmpty)
                XCTAssertFalse(yearlyPress.rowKeys.isEmpty)
            }
            XCTAssertNotEqual(
                yearlyPress.object.value,
                monthlyPress.object.value,
                "distinct keyed list rows must carry distinct command-created press targets"
            )

            try await edge.close()
        } catch {
            try? await edge.close()
            throw error
        }
    }

    /// Two taps in one `nux_player_step` produce two presses in the step result;
    /// each `nux_machine_scene_press` call's effect rows are read and handled
    /// before the next call replaces the session's rows.
    func testTwoPressesInOneStepEachHaveTheirRowsHandled() async throws {
        let session = try NuxMachineSession(compiling: Self.twoCallsPlan())
        let recorded = PressRecorder()
        let owner = CounterOwner()
        let edge = NuxMachineEdge(
            session: session,
            store: NuxMachineStandInStore(),
            bytes: NoFolderFiles(),
            deliverPress: { press, shown, now in
                recorded.record(press: press, shown: shown, now: now)
                return try session.scenePress(press, on: shown, now: now)
            },
            onReport: { owner.heard($0) }
        )
        do {
            var now: Int64 = 9 * 3_600_000
            await edge.start(event: "opened", now: now)
            await edge.storeAnswered()
            try await Self.layOut(edge)
            now += 1000
            await edge.frame(elapsedSeconds: Self.tick, now: now)

            let buyPoint = try await Self.center(of: "Buy", in: edge)
            let restorePoint = try await Self.center(of: "Restore", in: edge)
            let shown = await edge.shown
            let beforeLog = await edge.log.count
            recorded.clear()

            // Two taps in a single engine step.
            now += 1000
            let stepped = await edge.frame(
                pointers: Self.tap(at: buyPoint) + Self.tap(at: restorePoint),
                on: shown,
                elapsedSeconds: Self.tick,
                now: now
            )
            let fault = await edge.fault
            XCTAssertNil(fault)
            XCTAssertEqual(recorded.count, 2, "both taps must be forwarded from the single step")
            XCTAssertEqual(stepped.reported.filter { $0 == "tap" }.count, 2)

            let addedCalls = await Array(edge.log.dropFirst(beforeLog)).compactMap { entry -> String? in
                if case .call(let call) = entry { return call.externName }
                return nil
            }
            XCTAssertEqual(
                addedCalls,
                ["purchase", "restore"],
                "each press call's effect rows must be handled before the next call replaces them"
            )
            let buyTaps = try await edge.slot("buy_taps")
            XCTAssertEqual(buyTaps, .number(1))
            let restoreTaps = try await edge.slot("restore_taps")
            XCTAssertEqual(restoreTaps, .number(1))

            await edge.storeAnswered()
            try await edge.close()
        } catch {
            try? await edge.close()
            throw error
        }
    }

    /// A press on a page that has ended is passed over without faulting, both
    /// when the first tap in a two-tap step ends the page and when `scenePress`
    /// is called directly after the page ended.
    func testPressOnEndedPageIsPassedOver() async throws {
        let session = try NuxMachineSession(compiling: Self.closeAndCountPlan())
        let recorded = PressRecorder()
        let owner = CounterOwner()
        let edge = NuxMachineEdge(
            session: session,
            store: NuxMachineStandInStore(),
            bytes: NoFolderFiles(),
            deliverPress: { press, shown, now in
                recorded.record(press: press, shown: shown, now: now)
                return try session.scenePress(press, on: shown, now: now)
            },
            onReport: { owner.heard($0) }
        )
        do {
            var now: Int64 = 9 * 3_600_000
            await edge.start(event: "opened", now: now)
            try await Self.layOut(edge)
            now += 1000
            await edge.frame(elapsedSeconds: Self.tick, now: now)

            let closePoint = try await Self.center(of: "Close", in: edge)
            let countPoint = try await Self.center(of: "Count", in: edge)
            let currentShown = await edge.shown
            let shown = try XCTUnwrap(currentShown)
            recorded.clear()

            // Tap Close (exits the record and ends the page) and Count in one step.
            now += 1000
            await edge.frame(
                pointers: Self.tap(at: closePoint) + Self.tap(at: countPoint),
                on: shown,
                elapsedSeconds: Self.tick,
                now: now
            )
            let fault = await edge.fault
            XCTAssertNil(fault, "a press on an ended page must be passed over without faulting")
            XCTAssertEqual(recorded.count, 2)
            let shownAfter = await edge.shown
            XCTAssertNil(shownAfter, "the Close tap ended the page")
            let count = try await edge.slot("count")
            XCTAssertEqual(count, .number(0), "the second press on the ended page must not run")

            let endedPress = try XCTUnwrap(recorded.last?.press)
            XCTAssertThrowsError(try session.scenePress(endedPress, on: shown, now: now + 1000)) { error in
                XCTAssertEqual(error as? NuxMachineError, .unknownInstance)
            }

            try await edge.close()
        } catch {
            try? await edge.close()
            throw error
        }
    }

    /// Using the edge's test seam directly: `.change` and `.submit` presses are
    /// ignored, two `.tap` presses each have their rows applied before the next
    /// call, and `.unknownInstance` stops forwarding cleanly without faulting.
    func testSyntheticPressesSkipNonTapKindsHandleRowsInOrderAndStopOnUnknownInstance() async throws {
        let session = try NuxMachineSession(compiling: Self.closeAndCountPlan())
        let harness = SyntheticPressHarness()
        let edge = NuxMachineEdge(
            session: session,
            store: NuxMachineStandInStore(),
            bytes: NoFolderFiles(),
            deliverPress: { press, _, _ in
                try harness.deliver(press)
            },
            onReport: { report in
                harness.recordReport(report)
            }
        )
        do {
            let page = NuxMachineShown(journey: 1, instance: 1)
            let loadedTap = NuxieNativePress(
                kind: .tap,
                object: NuxieNativeCommandObject(kind: NuxieNativeCommandObject.loaded, value: 10)
            )
            let fieldChange = NuxieNativePress(
                kind: .change,
                object: NuxieNativeCommandObject(kind: NuxieNativeCommandObject.loaded, value: 20),
                text: "abc"
            )
            let fieldSubmit = NuxieNativePress(
                kind: .submit,
                object: NuxieNativeCommandObject(kind: NuxieNativeCommandObject.loaded, value: 30),
                text: "abc"
            )
            let controlBlur = NuxieNativePress(
                kind: .blur,
                object: NuxieNativeCommandObject(kind: NuxieNativeCommandObject.createdID, value: 35)
            )
            let overlayDismiss = NuxieNativePress(
                kind: .dismiss,
                object: NuxieNativeCommandObject(kind: NuxieNativeCommandObject.createdID, value: 36)
            )
            let createdTap = NuxieNativePress(
                kind: .tap,
                object: NuxieNativeCommandObject(kind: NuxieNativeCommandObject.createdID, value: 40)
            )

            await edge.forwardStepPresses([loadedTap, fieldChange, fieldSubmit, controlBlur, overlayDismiss, createdTap], on: page, now: 1000)
            let fault1 = await edge.fault
            XCTAssertNil(fault1)

            let wakes = await edge.log.compactMap { entry -> Int64? in
                if case .wakeAt(let moment?) = entry { return moment }
                return nil
            }
            XCTAssertEqual(wakes, [10_000, 40_000], "only tap presses are forwarded and both sets of rows apply")
            XCTAssertEqual(
                harness.snapshot(),
                ["deliver:1:10", "deliver:2:40", "report:10000", "report:40000"]
            )

            // When the first press sees an ended page (`unknownInstance`), the
            // remaining press is passed over with no fault.
            harness.reset(throwUnknownInstance: true)
            await edge.forwardStepPresses([loadedTap, createdTap], on: page, now: 2000)
            let fault2 = await edge.fault
            XCTAssertNil(fault2)
            XCTAssertEqual(harness.snapshot(), ["deliver:1:10"])

            try await edge.close()
        } catch {
            try? await edge.close()
            throw error
        }
    }

    // MARK: Helpers

    private static func layOut(_ edge: NuxMachineEdge) async throws {
        let screen = await edge.screen()
        let player = try XCTUnwrap(screen, "nothing is presented")
        try await player.setLayoutSize(width: Float(size.width), height: Float(size.height))
        _ = try await player.resize(pixelWidth: UInt32(2 * size.width), pixelHeight: UInt32(2 * size.height))
    }

    private static func tap(at point: CGPoint) -> [NuxieNativePointerEvent] {
        [.down, .up].map { NuxieNativePointerEvent(kind: $0, x: Float(point.x), y: Float(point.y)) }
    }

    private static func center(of label: String, in edge: NuxMachineEdge) async throws -> CGPoint {
        let screen = await edge.screen()
        let player = try XCTUnwrap(screen, "nothing is presented")
        let (_, semantics) = try await Pixels.render(
            player,
            width: Int(size.width) * 2,
            height: Int(size.height) * 2,
            scale: 2,
            capturesSemantics: true
        )
        let nodes = try XCTUnwrap(semantics, "expected semantic snapshot").tree.visibleReadingOrder
        guard let found = nodes.first(where: { $0.label == label }) else {
            throw DrawnFrame.Missing(line: label, found: nodes.map(\.label))
        }
        return CGPoint(x: found.bounds.midX, y: found.bounds.midY)
    }

    // MARK: Plans

    private static func loadedAndCreatedPlan() -> NuxMachinePlanSource {
        let main = """
        use Page from "page"

        routes nav
          home "/"

        event client opened()

        component App
          state count = 0
          state chosen = "none"

          on opened
            begin

          action begin
            nav = push(nav, path("home"))

          action bump
            count = count + 1

          action pick(name: string)
            chosen = name

          view
            for e in stack(nav) key=e.id
              Page(count=count, bump=bump, pick=pick)  presentation="cover"
        """
        let page = """
        use Card from "card"

        component Page
          props
            count: number
            bump: action
            pick: action(string)

          state shown = true

          action toggle
            shown = not shown

          view
            column padding=24 gap=12 background-color=#0d1214 id="wrap"
              text `Count ${count}` color=#eef3f1 font-size=17 id="status"
              button padding=12 height=44 press=toggle id="toggle"
                text "Toggle" color=#eef3f1 font-size=16
              if shown
                button padding=12 height=44 press=bump id="arm_btn"
                  text "Bump" color=#9fcdb9 font-size=16
              column gap=8 id="plans"
                for name in ["Yearly", "Monthly"] key=name
                  Card(name=name, choose=pick(name))
        """
        let card = """
        component Card
          props
            name: string
            choose: action

          view
            button padding=12 height=44 press=choose id="pick"
              text `Pick ${name}` color=#eef3f1 font-size=16
        """
        return NuxMachinePlanSource(
            files: [
                NuxMachineSourceFile(path: "main.pr", text: main + "\n"),
                NuxMachineSourceFile(path: "page.pr", text: page + "\n"),
                NuxMachineSourceFile(path: "card.pr", text: card + "\n"),
            ],
            assets: [],
            root: "main",
            app: "app",
            experience: "presses",
            version: 1
        )
    }

    private static func twoCallsPlan() -> NuxMachinePlanSource {
        let main = """
        use product, purchase, restore, Purchase from "nux/store"
        use TwoButtons from "two"

        routes nav
          home "/"

        event client opened()

        component App
          resource annual = product(ios="app.pro.yearly", android="pro:yearly")
          state buy_taps = 0
          state restore_taps = 0
          state settled_count = 0
          mutation bought: Purchase  then settled
          mutation restored: Purchase  then settled

          on opened
            begin

          action begin
            nav = push(nav, path("home"))

          action buy
            buy_taps = buy_taps + 1
            send bought = purchase(annual)

          action recover
            restore_taps = restore_taps + 1
            send restored = restore()

          action settled
            settled_count = settled_count + 1

          view
            for e in stack(nav) key=e.id
              TwoButtons(buy=buy, recover=recover)  presentation="cover"
        """
        let two = """
        component TwoButtons
          props
            buy: action
            recover: action

          view
            column padding=24 gap=16 background-color=#0d1214 id="wrap"
              button padding=12 height=48 press=buy id="buy"
                text "Buy" color=#eef3f1 font-size=16
              button padding=12 height=48 press=recover id="restore"
                text "Restore" color=#9fcdb9 font-size=16
        """
        return NuxMachinePlanSource(
            files: [
                NuxMachineSourceFile(path: "main.pr", text: main + "\n"),
                NuxMachineSourceFile(path: "two.pr", text: two + "\n"),
            ],
            assets: [],
            root: "main",
            app: "app",
            experience: "two-presses",
            version: 1
        )
    }

    private static func closeAndCountPlan() -> NuxMachinePlanSource {
        let main = """
        use CloseAndCount from "page"

        routes nav
          home "/"

        event client opened()

        component App
          state count = 0

          on opened
            begin

          action begin
            nav = push(nav, path("home"))

          action bump
            count = count + 1

          action close
            exit

          view
            for e in stack(nav) key=e.id
              CloseAndCount(bump=bump, close=close)  presentation="cover"
        """
        let page = """
        component CloseAndCount
          props
            bump: action
            close: action

          view
            column padding=24 gap=16 background-color=#0d1214 id="wrap"
              button padding=12 height=48 press=close id="close"
                text "Close" color=#eef3f1 font-size=16
              button padding=12 height=48 press=bump id="count"
                text "Count" color=#9fcdb9 font-size=16
        """
        return NuxMachinePlanSource(
            files: [
                NuxMachineSourceFile(path: "main.pr", text: main + "\n"),
                NuxMachineSourceFile(path: "page.pr", text: page + "\n"),
            ],
            assets: [],
            root: "main",
            app: "app",
            experience: "ended-press",
            version: 1
        )
    }
}

private final class PressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(press: NuxieNativePress, shown: NuxMachineShown, now: Int64)] = []

    var count: Int { lock.withLock { entries.count } }
    var last: (press: NuxieNativePress, shown: NuxMachineShown, now: Int64)? { lock.withLock { entries.last } }

    func record(press: NuxieNativePress, shown: NuxMachineShown, now: Int64) {
        lock.withLock { entries.append((press, shown, now)) }
    }

    func clear() {
        lock.withLock { entries.removeAll() }
    }
}

private final class SyntheticPressHarness: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    private var throwUnknownInstance = false

    func deliver(_ press: NuxieNativePress) throws -> [NuxMachineRow] {
        let shouldThrow = lock.withLock { () -> Bool in
            events.append("deliver:\(press.object.kind):\(press.object.value)")
            return throwUnknownInstance
        }
        if shouldThrow {
            throw NuxMachineError.unknownInstance
        }
        return [.wakeAt(Int64(press.object.value * 1000))]
    }

    func recordReport(_ report: NuxMachineEdgeReport) {
        guard case .delivered(_, let rows) = report else { return }
        lock.withLock {
            for row in rows {
                if case .wakeAt(let moment?) = row {
                    events.append("report:\(moment)")
                }
            }
        }
    }

    func snapshot() -> [String] {
        lock.withLock { events }
    }

    func reset(throwUnknownInstance: Bool) {
        lock.withLock {
            events.removeAll()
            self.throwUnknownInstance = throwUnknownInstance
        }
    }
}
#endif
