#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import Vision
import XCTest
import Nuxie
import PrimerMachine
import PrimerMachineTestSupport
import NuxieRuntime

/// The counter of `Fixtures/views-slice-1` on a simulator, with no window:
/// the edge draws the plan's own compiled view on the engine, and the
/// session's driver carries the machine inside each engine step. Real
/// pointers go in, frames are drawn with Metal and read back, and what they
/// show is read with text recognition, since compiled text has no other
/// reading yet. Frames are kept as attachments.
///
/// The view is a column: the count line, the line under `if noted`, a line
/// below it, then the buttons "Count", "Hide the note" and "Close".
final class CounterDriverEdgeTests: XCTestCase {
    static let width = 390
    static let height = 844
    static let tick: Float = 1.0 / 60.0

    /// 1. The writes the presenting step made reach the engine in the
    ///    player's first step: the first frame drawn shows the starting
    ///    count, and the line under `if` is hidden.
    func testTheFirstFramesWritesLandInTheFirstStep() async throws {
        let run = try Counter(plan: Counter.counterPlan())
        do {
            await run.edge.start(event: "opened", now: run.now)
            let presented = await run.edge.log.compactMap { entry -> String? in
                if case .present(let route, _, .cover) = entry { return route }
                return nil
            }
            XCTAssertEqual(presented, ["counter"], "the start presents the counter as a cover")
            XCTAssertEqual(run.owner.reports.count, 1, "\(run.owner.reports)")
            try await run.layOut()

            let first = try await run.frame(after: [], name: "1-first-step")
            XCTAssertTrue(first.text.contains("Tapped 0 times"), "Recognized: \(first.text)")
            XCTAssertFalse(first.text.contains("You have counted"), "the line under if shows: \(first.text)")
            XCTAssertTrue(first.text.contains("This line sits below the note."), "Recognized: \(first.text)")
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// 2. A tap on "Count" round-trips in one step: the engine reports it to
    ///    the driver, the machine steps, and its writes are drawn in the
    ///    frame of that same step: the count line changes, the line under
    ///    `if` shows and the line below it moves down. With nothing
    ///    happening after, the engine asks for no frame.
    func testATapRoundTripsInOneStep() async throws {
        let run = try Counter(plan: Counter.counterPlan())
        do {
            await run.edge.start(event: "opened", now: run.now)
            try await run.layOut()
            let first = try await run.frame(after: [], name: "1-first-step", capturesSemantics: true)
            let count = try first.center(of: "Count")
            let below = try first.laidOut("This line sits below the note.")

            let tapped = try await run.frame(after: run.tap(at: count), name: "2-tap-step", capturesSemantics: true)
            XCTAssertTrue(tapped.reported.contains("tap"), "the engine reported the tap: \(tapped.reported)")
            XCTAssertTrue(tapped.text.contains("Tapped 1 times"), "Recognized: \(tapped.text)")
            XCTAssertTrue(tapped.text.contains("You have counted at least once."), "Recognized: \(tapped.text)")
            let moved = try tapped.laidOut("This line sits below the note.")
            XCTAssertGreaterThan(moved.minY - below.minY, 16, "the line below moved down: \(below) to \(moved)")

            // With no input, the step's writes laid out, nothing asks for
            // another frame.
            var keepGoing = true
            for _ in 0..<4 {
                keepGoing = await run.edge.frame(elapsedSeconds: Self.tick, now: run.advance()).keepGoing
            }
            XCTAssertFalse(keepGoing, "the counter keeps asking for frames")

            // "Hide the note" takes it away, and the line below comes back.
            let settled = try await run.frame(after: [], name: "3-settled")
            let hidden = try await run.frame(after: run.tap(at: settled.center(of: "Hide the note")),
                                             name: "4-hide-step", capturesSemantics: true)
            XCTAssertFalse(hidden.text.contains("You have counted"), "Recognized: \(hidden.text)")
            let back = try hidden.laidOut("This line sits below the note.")
            XCTAssertEqual(back.minY, below.minY, accuracy: 1, "the line below came back")
            let noFault = await run.edge.fault
            XCTAssertNil(noFault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// 3. A round that fails ends the session by its one fault path: a tap
    ///    whose color write the engine writer refuses fails the step; the
    ///    session's rows end in the dismissal and the end in `engine.failed`;
    ///    the edge stops with that fault, tells its owner once, and closes
    ///    the Screen.
    ///
    ///    (Since UNIV-7901, `nux-scene-driver` passes over an unparseable
    ///    color string instead of faulting, so the round failure is triggered
    ///    by a refusing `set_color` writer, as `driver.rs`'s
    ///    `a_writer_that_refuses_fails_the_round_and_ends_the_session` does.)
    func testAFailedRoundEndsTheSessionByItsOneFaultPathAndTheEdgeClosesTheScreen() async throws {
        RefusingColorWriter.refuse(false)
        defer { RefusingColorWriter.refuse(false) }
        let run = try Counter(plan: Counter.spoilingPlan(), writers: RefusingColorWriter.writers)
        do {
            await run.edge.start(event: "opened", now: run.now)
            try await run.layOut()
            let first = try await run.frame(after: [], name: "1-first-step")
            let spoil = try first.center(of: "Spoil the color")
            let written = await run.edge.log.count

            RefusingColorWriter.refuse(true)
            let touched = await run.edge.shown
            let stepped = await run.edge.frame(pointers: run.tap(at: spoil), on: touched, elapsedSeconds: Self.tick,
                                               now: run.advance())
            let recorded = await run.edge.fault
            let fault = try XCTUnwrap(recorded, "the failed round stopped nothing")
            XCTAssertEqual(fault.code, "engine.failed")
            XCTAssertFalse(stepped.keepGoing)
            let ending = await Array(run.edge.log.dropFirst(written))
            XCTAssertEqual(ending.filter { entry in
                if case .dismiss = entry { return true }
                if case .end = entry { return true }
                return false
            }, [.dismiss(reason: nil), .end(reason: .fault, fault: "engine.failed")])
            XCTAssertEqual(run.owner.reports.last, .fault(fault))
            XCTAssertEqual(run.owner.dismissals, [.fault(fault)], "the owner hears one dismissal, the fault")
            let screen = await run.edge.screen()
            XCTAssertNil(screen, "the edge closed the Screen")

            // A stopped edge steps nothing more.
            let after = await run.edge.frame(elapsedSeconds: Self.tick, now: run.advance())
            XCTAssertEqual(after.reported, [])
            XCTAssertEqual(run.owner.reports.count, 2, "\(run.owner.reports)")
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }
}

// MARK: - A delivery outside a step

/// On the driver path the session holds a scene write until the presented
/// instance's next round, which runs inside a step, and only a frame
/// delivers a store's answer. So whatever leaves such work outside a frame
/// (a store's answer, a wake) must have the edge ask for one more frame,
/// and a Screen at rest has nothing waiting for one. Each check here runs
/// frames the way the Screen's view does: when the edge asks, and while the
/// engine's step keeps going; nothing else.
final class DriverStepOwedEdgeTests: XCTestCase {
    /// A purchase the stand-in store fails, answered after the view has
    /// settled: the error line shows with no touch.
    func testAStoreAnswerThatChangesASettledViewIsDrawnWithNoTouch() async throws {
        let run = try Counter(plan: Counter.answeredPlan())
        do {
            await run.edge.start(event: "opened", now: run.now)
            try await run.layOut()
            let first = try await run.frame(after: [], name: "1-first-step")
            XCTAssertFalse(first.text.contains("did not go through"), "Recognized: \(first.text)")

            // "Buy" starts the purchase; the host steps while the edge asks.
            let buy = run.tap(at: try first.center(of: "Buy"))
            let touched = await run.edge.shown
            let bought = await run.edge.frame(pointers: buy, on: touched, elapsedSeconds: CounterDriverEdgeTests.tick,
                                              now: run.advance())
            let called = await run.edge.log.contains {
                if case .call(let call) = $0 { return call.externName == "purchase" }
                return false
            }
            XCTAssertTrue(called, "the purchase was not started")
            try await run.settle(another: bought.keepGoing)

            let settled = try await run.look(name: "2-settled-after-the-answer")
            XCTAssertTrue(settled.text.contains("The purchase did not go through."), "Recognized: \(settled.text)")
            try await run.expectAtRest()
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// A wake that changes the view's text after it has settled: the new
    /// text shows with no touch.
    func testAWakeThatChangesASettledViewIsDrawnWithNoTouch() async throws {
        let run = try Counter(plan: Counter.eveningPlan())
        do {
            await run.edge.start(event: "opened", now: run.now)
            try await run.layOut()
            let first = try await run.frame(after: [], name: "1-first-step")
            XCTAssertTrue(first.text.contains("Not evening yet."), "Recognized: \(first.text)")
            try await run.settle(another: true)
            try await run.expectAtRest()

            let log = await run.edge.log
            let asked = log.compactMap { entry -> Int64? in
                if case .wakeAt(let moment?) = entry { return moment }
                return nil
            }
            let moment = try XCTUnwrap(asked.last, "the record asked for no wake: \(log)")
            run.jump(to: moment)
            await run.edge.wake(now: moment)
            try await run.afterDelivery()

            let woken = try await run.look(name: "2-settled-after-the-wake")
            XCTAssertTrue(woken.text.contains("It is evening."), "Recognized: \(woken.text)")
            try await run.expectAtRest()
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// A wake on a settled view starts a purchase. The store answers with
    /// no frame running, and only a frame delivers an answer: the record
    /// takes it and the view shows the failure, with no touch.
    func testAWakeThatStartsAPurchaseOnAPresentedViewMovesTheRecordOnWithNoTouch() async throws {
        let run = try Counter(plan: Counter.wakePurchasePlan(presentsFirst: true))
        do {
            await run.edge.start(event: "opened", now: run.now)
            try await run.layOut()
            let first = try await run.frame(after: [], name: "1-first-step")
            XCTAssertTrue(first.text.contains("Not evening yet."), "Recognized: \(first.text)")
            try await run.afterDelivery()
            try await run.expectAtRest()

            let moment = try await run.wakeAsked()
            run.jump(to: moment)
            await run.edge.wake(now: moment)
            try await run.afterDelivery()

            let failed = try await run.edge.slot("purchase_failed")
            XCTAssertEqual(failed, .bool(true), "the store's answer never reached the record")
            let shown = try await run.look(name: "2-settled-after-the-answer")
            XCTAssertTrue(shown.text.contains("The purchase did not go through."), "Recognized: \(shown.text)")
            try await run.expectAtRest()
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// The same with nothing presented: the record waits with no view, the
    /// wake starts a purchase, and the answer, delivered at a frame no
    /// touch asked for, presents the view with the failure.
    func testAWakeThatStartsAPurchaseWithNothingPresentedMovesTheRecordOnWithNoTouch() async throws {
        let run = try Counter(plan: Counter.wakePurchasePlan(presentsFirst: false))
        do {
            await run.edge.start(event: "opened", now: run.now)
            try await run.afterDelivery()
            let nothing = await run.edge.screen()
            XCTAssertNil(nothing, "the start presents nothing")
            try await run.expectAtRest()

            let moment = try await run.wakeAsked()
            run.jump(to: moment)
            await run.edge.wake(now: moment)
            try await run.afterDelivery()

            let failed = try await run.edge.slot("purchase_failed")
            XCTAssertEqual(failed, .bool(true), "the store's answer never reached the record")
            let route = try await run.edge.topRoute()
            XCTAssertEqual(route?.route, "clock", "the answer presented the view")
            try await run.expectAtRest()
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }
}

// MARK: - One run

/// A fresh session on the driver path, its clock, and what its owner heard.
final class Counter {
    let edge: PrimerMachineEdge
    let owner = CounterOwner()
    private(set) var now: Int64 = 9 * 3_600_000
    private var drawn = 0

    /// The edge's asks for a frame, as a Screen's view hears them.
    let asks: FrameAskCount

    init(
        plan: PrimerMachinePlanSource,
        writers: NuxieNativeSceneWriterFunctions = .engine,
        serverCall: (@Sendable (PrimerMachineCallID, Data) async -> PrimerReply)? = nil
    ) throws {
        let owner = self.owner
        let mappedServerCall: (@Sendable (PrimerMachineCallID, Data) async -> PrimerMachineServerCallOutcome)? =
            serverCall.map { call in { id, body in PrimerMachineServerCallOutcome(await call(id, body)) } }
        edge = try PrimerMachineEdge(session: PrimerMachineSession(compiling: plan), store: PrimerMachineStandInStore(),
                                    bytes: NoFolderFiles(), serverCall: mappedServerCall, writers: writers,
                                    onReport: { owner.heard($0) })
        asks = FrameAskCount(edge)
    }

    func advance() -> Int64 {
        now += 1000
        return now
    }

    /// Lay the presented Screen out at a phone's size in points and size
    /// its renderer for a frame drawn at twice that, as a Screen's view
    /// does before its first step.
    func layOut(at size: CGSize = CGSize(width: CounterDriverEdgeTests.width,
                                         height: CounterDriverEdgeTests.height)) async throws {
        let screen = try await presented()
        try await screen.setLayoutSize(width: Float(size.width), height: Float(size.height))
        _ = try await screen.resize(pixelWidth: UInt32(2 * size.width), pixelHeight: UInt32(2 * size.height))
    }

    /// A press and release at `point`, in one step.
    func tap(at point: CGPoint) -> [NuxieNativePointerEvent] {
        [.down, .up].map { NuxieNativePointerEvent(kind: $0, x: Float(point.x), y: Float(point.y)) }
    }

    /// One frame with `pointers`, then the Screen drawn as that step left
    /// it, read back and read with text recognition; with
    /// `capturesSemantics`, also read for its semantic snapshot.
    func frame(after pointers: [NuxieNativePointerEvent], name: String,
               capturesSemantics: Bool = false) async throws -> DrawnFrame {
        let touched = await edge.shown
        let stepped = await edge.frame(pointers: pointers, on: touched, elapsedSeconds: CounterDriverEdgeTests.tick,
                                       now: advance())
        let fault = await edge.fault
        XCTAssertNil(fault, "the frame faulted")
        drawn += 1
        return try await DrawnFrame.read(presented(), reported: stepped.reported, name: "counter-\(drawn)-\(name)",
                                         capturesSemantics: capturesSemantics)
    }

    func close() async throws {
        try await edge.close()
    }

    /// Move the clock to `moment`, as a host does before delivering a wake.
    func jump(to moment: Int64) {
        now = max(now, moment)
    }

    /// Frames with no touch, run the way the Screen's view runs them: for
    /// each ask the edge made, and while the engine's step keeps going.
    /// `another` is whether the engine's last step asked to keep going.
    func settle(another first: Bool) async throws {
        try await settleAsAView(edge, asks: asks, keepGoing: first, onScreen: true,
                                now: { self.advance() }, elapsedSeconds: CounterDriverEdgeTests.tick)
    }

    /// What a Screen's view does after a delivery of its own (a start, a
    /// wake): nothing, unless the edge asks.
    func afterDelivery() async throws {
        try await settle(another: false)
    }

    /// The moment the record last asked to be woken at.
    func wakeAsked() async throws -> Int64 {
        let log = await edge.log
        let asked = log.compactMap { entry -> Int64? in
            if case .wakeAt(let moment?) = entry { return moment }
            return nil
        }
        return try XCTUnwrap(asked.last, "the record asked for no wake: \(log)")
    }

    /// The presented Screen drawn as it is, with no step.
    func look(name: String) async throws -> DrawnFrame {
        drawn += 1
        return try await DrawnFrame.read(presented(), reported: [], name: "counter-\(drawn)-\(name)")
    }

    /// At rest: nothing only a frame consumes waits (no step owed, no answer
    /// to deliver), and no ask is left unanswered.
    func expectAtRest() async throws {
        let waiting = await edge.waitingForFrame()
        XCTAssertFalse(waiting, "the Screen is at rest with work waiting for a frame")
        XCTAssertFalse(asks.take(), "the Screen is at rest with an ask unanswered")
    }

    private func presented() async throws -> NuxieNativeRuntime {
        let screen = await edge.screen()
        return try XCTUnwrap(screen, "nothing is presented")
    }

    /// The counter's two program files, as the host app bundles them; the
    /// folder's `main.test.pr` is not one of them.
    static func counterPlan() throws -> PrimerMachinePlanSource {
        func text(_ name: String) throws -> String {
            let url = try XCTUnwrap(Bundle(for: Counter.self).url(
                forResource: name, withExtension: "nux", subdirectory: "views-slice-1"),
                "the test bundle carries views-slice-1/\(name).pr")
            return try String(contentsOf: url, encoding: .utf8)
        }
        return PrimerMachinePlanSource(
            files: [PrimerMachineSourceFile(path: "main.pr", text: try text("main")),
                    PrimerMachineSourceFile(path: "counter.pr", text: try text("counter"))],
            assets: [], root: "main", app: "app", experience: "tally", version: 1)
    }

    /// A paywall whose "Buy" starts a purchase; the stand-in store fails it,
    /// and the failure shows a line under `if`.
    static func answeredPlan() -> PrimerMachinePlanSource {
        let main = """
        use product, purchase, Purchase from "nuxie/store"
        use Paywall from "paywall"

        routes nav
          paywall "/"

        event client opened()

        component Upgrade
          resource annual_product = product(ios="app.pro.yearly", android="pro:yearly")

          state purchase_failed = false

          mutation bought: Purchase  then purchased

          on opened
            start

          action start
            nav = push(nav, path("paywall"))

          action buy
            purchase_failed = false
            send bought = purchase(annual_product)

          action purchased
            match bought
              case some(bought)
                if bought.status == "completed"
                  exit
                else if bought.status == "failed"
                  purchase_failed = true
              case none

          action close
            exit

          view
            for e in stack(nav) key=e.id
              Paywall(failed=purchase_failed, buy=buy, close=close)  presentation="cover"
        """
        let paywall = """
        component Paywall
          props
            failed: boolean
            buy: action
            close: action

          view
            column padding=24 gap=12 background-color=#0d1214
              text "Go further" color=#eef3f1 font-size=24 id="title"
              if failed
                text "The purchase did not go through." color=#e8a598 font-size=16 id="error"
              button padding=12 background-color=#232c30 press=buy id="buy"
                text "Buy" color=#eef3f1 font-size=16
              button padding=12 press=close id="close"
                text "Close" color=#8a9794 font-size=16
        """
        return PrimerMachinePlanSource(
            files: [PrimerMachineSourceFile(path: "main.pr", text: main + "\n"),
                    PrimerMachineSourceFile(path: "paywall.pr", text: paywall + "\n")],
            assets: [], root: "main", app: "app", experience: "upgrade", version: 1)
    }

    /// A line of text the record changes when its evening task comes due.
    static func eveningPlan() -> PrimerMachinePlanSource {
        let main = """
        use Clock from "clock"

        routes nav
          clock "/"

        event client opened()

        component Evening
          state armed = false
          state line = "Not evening yet."

          on opened
            start

          action start
            armed = true
            nav = push(nav, path("clock"))

          task evening  when armed
            after(next 18:00, ring)

          action ring
            armed = false
            line = "It is evening."

          action close
            exit

          view
            for e in stack(nav) key=e.id
              Clock(line=line, close=close)  presentation="cover"
        """
        let clock = """
        component Clock
          props
            line: string
            close: action

          view
            column padding=24 gap=12 background-color=#0d1214
              text line color=#eef3f1 font-size=24 id="line"
              button padding=12 press=close id="close"
                text "Close" color=#8a9794 font-size=16
        """
        return PrimerMachinePlanSource(
            files: [PrimerMachineSourceFile(path: "main.pr", text: main + "\n"),
                    PrimerMachineSourceFile(path: "clock.pr", text: clock + "\n")],
            assets: [], root: "main", app: "app", experience: "evening", version: 1)
    }

    /// A record that waits for the evening, then starts a purchase there;
    /// the stand-in store fails it, and the failure changes the line. With
    /// `presentsFirst` the start presents the view; without it the record
    /// waits with nothing presented and the failure presents it.
    static func wakePurchasePlan(presentsFirst: Bool) -> PrimerMachinePlanSource {
        let main = """
        use product, purchase, Purchase from "nuxie/store"
        use Clock from "clock"

        routes nav
          clock "/"

        event client opened()

        component Evening
          resource annual_product = product(ios="app.pro.yearly", android="pro:yearly")

          state armed = false
          state ready = false
          state purchase_failed = false
          state line = "Not evening yet."

          mutation bought: Purchase  then purchased

          on opened
            start

          action start
            armed = true
        \(presentsFirst ? "    nav = push(nav, path(\"clock\"))\n" : "")
          task evening  when armed
            after(next 18:00, mark_ready)

          task ring_now  when ready and here
            change(ring)

          action mark_ready
            armed = false
            ready = true

          action ring
            ready = false
            send bought = purchase(annual_product)

          action purchased
            match bought
              case some(bought)
                if bought.status == "completed"
                  exit
                else if bought.status == "failed"
                  purchase_failed = true
                  line = "The purchase did not go through."
        \(presentsFirst ? "" : "          nav = push(nav, path(\"clock\"))\n")
              case none
          action close
            exit

          view
            for e in stack(nav) key=e.id
              Clock(line=line, close=close)  presentation="cover"
        """
        let clock = """
        component Clock
          props
            line: string
            close: action

          view
            column padding=24 gap=12 background-color=#0d1214
              text line color=#eef3f1 font-size=24 id="line"
              button padding=12 press=close id="close"
                text "Close" color=#8a9794 font-size=16
        """
        return PrimerMachinePlanSource(
            files: [PrimerMachineSourceFile(path: "main.pr", text: main + "\n"),
                    PrimerMachineSourceFile(path: "clock.pr", text: clock + "\n")],
            assets: [], root: "main", app: "app", experience: "evening", version: 1)
    }

    /// A component whose button writes a color the records cannot carry.
    static func spoilingPlan() -> PrimerMachinePlanSource {
        let main = """
        use Paint from "paint"

        routes nav
          paint "/"

        event client opened()

        component Spoiled
          on opened
            open

          action open
            nav = push(nav, path("paint"))

          action close
            exit

          view
            for e in stack(nav) key=e.id
              Paint(close=close)  presentation="cover"
        """
        let paint = """
        component Paint
          props
            close: action

          state shade = "#232c30"

          action spoil
            shade = "#ff0000"

          view
            column padding=24 gap=12 background-color=#0d1214
              button padding=12 background-color=shade press=spoil id="spoil"
                text "Spoil the color" color=#eef3f1 font-size=16
              button padding=12 press=close id="close"
                text "Close" color=#8a9794 font-size=16
        """
        return PrimerMachinePlanSource(
            files: [PrimerMachineSourceFile(path: "main.pr", text: main + "\n"),
                    PrimerMachineSourceFile(path: "paint.pr", text: paint + "\n")],
            assets: [], root: "main", app: "app", experience: "spoiled", version: 1)
    }
}

/// Engine scene writer table whose `setColor` forwards to the engine until
/// `refuse(true)` is set, then returns a non-zero `NuxStatus` so the round
/// fails through `engine.failed`.
private enum RefusingColorWriter {
    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var refusing = false
        func set(_ flag: Bool) { lock.withLock { refusing = flag } }
        var isRefusing: Bool { lock.withLock { refusing } }
    }

    private static let state = State()

    static func refuse(_ flag: Bool) { state.set(flag) }

    static let setColor: @convention(c) (OpaquePointer?, UnsafeRawPointer?, UInt16, UInt32,
                                         UnsafeMutablePointer<Bool>?) -> UInt32 = { writer, object, key, value, changed in
        if state.isRefusing {
            return 1
        }
        typealias Fn = @convention(c) (OpaquePointer?, UnsafeRawPointer?, UInt16, UInt32,
                                       UnsafeMutablePointer<Bool>?) -> UInt32
        let engine = unsafeBitCast(NuxieNativeSceneWriterFunctions.engine.setColor, to: Fn.self)
        return engine(writer, object, key, value, changed)
    }

    static var writers: NuxieNativeSceneWriterFunctions {
        let base = NuxieNativeSceneWriterFunctions.engine
        return NuxieNativeSceneWriterFunctions(
            setNumber: base.setNumber,
            setUnsigned: base.setUnsigned,
            setBool: base.setBool,
            setColor: unsafeBitCast(setColor, to: UnsafeRawPointer.self),
            setText: base.setText,
            reset: base.reset,
            mountRow: base.mountRow,
            removeRow: base.removeRow,
            moveRow: base.moveRow,
            mountRowFrom: base.mountRowFrom,
            setRowInputNumber: base.setRowInputNumber,
            applyCommands: base.applyCommands)
    }
}

/// The edge's owner: the reports it was told, one per delivery that did
/// something for it.
final class CounterOwner: @unchecked Sendable {
    private let lock = NSLock()
    private var heardReports: [PrimerMachineEdgeReport] = []

    var reports: [PrimerMachineEdgeReport] {
        lock.withLock { heardReports }
    }

    var dismissals: [PrimerMachineEdgeDismissal] {
        reports.compactMap(\.dismissal)
    }

    func heard(_ report: PrimerMachineEdgeReport) {
        lock.withLock { heardReports.append(report) }
    }
}

// MARK: - Reading a frame

/// One frame drawn at twice the layout size, and the lines text recognition
/// found in it, with their boxes in layout points. The stack checks read
/// their Screens with it too.
struct DrawnFrame {
    let reported: [String]
    let lines: [(text: String, box: CGRect)]
    /// The frame's semantic snapshot, when it was read with it.
    var semantics: NuxieNativeSemanticCapture?

    var text: String { lines.map(\.text).joined(separator: " ") }

    struct Missing: LocalizedError, CustomStringConvertible {
        let line: String
        let found: [String]
        var description: String { "no line \"\(line)\" among \(found)" }
        var errorDescription: String? { description }
    }

    /// Where text recognition found `line`. A word that is a lone letter O
    /// is read as the digit zero, which recognition cannot tell from it.
    func box(of line: String) throws -> CGRect {
        func asDigits(_ text: String) -> String {
            text.split(separator: " ", omittingEmptySubsequences: false)
                .map { $0 == "O" ? "0" : String($0) }.joined(separator: " ")
        }
        guard let found = lines.first(where: { $0.text == line || asDigits($0.text) == line }) else {
            throw Missing(line: line, found: lines.map(\.text))
        }
        return found.box
    }

    /// Where the semantic snapshot lays the text `line` out, in points. A
    /// recognized line's box is only near the glyphs it found, so a check on
    /// where a line sits reads the layout. The frame must have been read
    /// with its snapshot.
    func laidOut(_ line: String) throws -> CGRect {
        let nodes = try XCTUnwrap(semantics, "the frame was read without its semantic snapshot").tree.visibleReadingOrder
        guard let found = nodes.first(where: { $0.label == line }) else {
            throw Missing(line: line, found: nodes.map(\.label))
        }
        return found.bounds
    }

    func center(of line: String) throws -> CGPoint {
        let found = try box(of: line)
        return CGPoint(x: found.midX, y: found.midY)
    }

    /// The Screen drawn at twice `size`, its layout size, over `clearColor`,
    /// read back and read with text recognition; with `capturesSemantics`,
    /// also read for its semantic snapshot.
    static func read(_ runtime: NuxieNativeRuntime, reported: [String], name: String,
                     size: CGSize = CGSize(width: CounterDriverEdgeTests.width, height: CounterDriverEdgeTests.height),
                     clearColor: UInt32 = 0xFF00_0000,
                     capturesSemantics: Bool = false) async throws -> DrawnFrame {
        let scale = 2
        let width = Int(size.width) * scale
        let height = Int(size.height) * scale
        let (pixels, semantics) = try await Pixels.render(runtime, width: width, height: height, scale: Float(scale),
                                                          clearColor: clearColor, capturesSemantics: capturesSemantics)
        try await Pixels.attach(pixels, width: width, height: height, name: name)
        let image = try XCTUnwrap(image(pixels, width: width, height: height))
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        let lines = (request.results ?? []).compactMap { observation -> (String, CGRect)? in
            guard let text = observation.topCandidates(1).first?.string else { return nil }
            // Vision's box is normalized with its origin at the bottom left.
            let box = observation.boundingBox
            return (text, CGRect(x: box.minX * size.width, y: (1 - box.maxY) * size.height,
                                 width: box.width * size.width, height: box.height * size.height))
        }
        return DrawnFrame(reported: reported, lines: lines, semantics: semantics)
    }

    private static func image(_ pixels: Data, width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
#endif
