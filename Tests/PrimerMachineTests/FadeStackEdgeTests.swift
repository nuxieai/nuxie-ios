#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import XCTest
import PrimerMachine
import PrimerMachineTestSupport
import NuxieRuntime

/// Rows drawn inside a native page, on a simulator with no window, over
/// `Fixtures/fade-stack`: a cover, `welcome`; `goal`, a `fade` row inside
/// the cover's page with its own Back, which pushes `note`, a `none` row,
/// or replaces itself with `focus`, a `fade` row whose Start over goes back
/// to `welcome`; and `plans`, a sheet that rests at its content's height,
/// inside whose page `details`, a taller `fade` row, arrives and leaves.
///
/// The oracle is the header's order for a host (`primer_machine.h`, ROWS
/// INSIDE A PAGE): a `fade` forward writes the arriving row's phase to
/// entering, which releases its mount, steps the page once so that round
/// mounts it, begins a row step on it, steps until the row says it has
/// entered or the watchdog runs out, then writes it idle, ends the step and
/// puts the row beneath to sleep; a `fade` back wakes the row beneath,
/// writes the leaving row's phase to exiting, begins a row step on the row
/// beneath, waits for the row to say it has exited, then ends the step and
/// says the row has left. A `none` row's phase write holds nothing, and its
/// calls are one batch with no wait. A row is mounted only after its first
/// phase write, so one presented while a step plays is neither phased nor
/// drawn until that step ends, and one popped before then is forgotten.
/// The edge's log records each of those calls as it makes it. What the screen reader reads and what the sheet
/// measures are the engine's, read from the page's player.
///
/// The frame clock moves one sixtieth of a second a frame, as the engine
/// does, so the watchdog reads the time the fade plays in. Each frame first
/// delivers the wake the record last asked for once the clock has reached
/// it, as a host does: Quick start and Quick look arm tasks that present
/// and pop the note a moment into Goal's fade.
final class FadeStackEdgeTests: XCTestCase {
    // Oracle for the words: `Fixtures/fade-stack/pages.pr` as written.
    private static let welcomeTitle = "Ten quiet minutes, every day."
    private static let goalTitle = "What brings you here?"
    private static let noteTitle = "Wind down tonight"
    private static let focusTitle = "Clear your head"

    /// A cover and a `fade` row over it are one native page: one player,
    /// the cover's, and one view controller, as the presenter's state cuts
    /// what is shown. The row has no player of its own and is never opened;
    /// the session names the cover as its page.
    func testACoverAndAFadeRowInsideItAreOnePlayerAndOneViewController() async throws {
        let run = try Fades()
        do {
            await run.start()
            let welcome = try await run.page()
            let player = try await run.player(welcome)
            let tapped = try await run.tap("Continue", on: welcome)
            let stack = await run.edge.stack
            XCTAssertEqual(stack.map(\.route), ["welcome", "goal"])
            XCTAssertEqual(stack.map(\.presentation), [.cover, .fade])
            let goal = stack[1]
            XCTAssertEqual(goal.page, welcome, "the fade row is not drawn in the cover's page")
            XCTAssertFalse(goal.isPage)
            XCTAssertTrue(stack[0].isPage)
            let own = await run.edge.screen(for: goal.shown)
            XCTAssertNil(own, "the fade row has a player of its own")
            let same = try await run.player(welcome)
            XCTAssertTrue(same === player, "the cover's player changed")
            let top = await run.edge.shown
            XCTAssertEqual(top, welcome, "the page on top is not the cover")
            XCTAssertEqual(PrimerMachineSheetState.cut(stack).map { $0.map(\.shown) }, [[welcome]],
                           "the presenter would make more than one view controller")
            let log = await run.edge.log
            XCTAssertFalse(log.contains(.opened(goal.shown)), "the fade row was opened as a page")
            XCTAssertTrue(tapped.stepping.contains(welcome), "no step plays inside the cover's page")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// A `fade` forward and back, call by call. The tap's own frame writes
    /// Goal's phase and begins its step, so the frame drawn after it is the
    /// start of the fade; the step plays across frames and ends when Goal
    /// says it has entered, and only Goal is then read by the screen
    /// reader. Back wakes Welcome, writes Goal's phase to exiting and begins
    /// the step on Welcome; once Goal has exited, the step ends and Goal is
    /// told left, and Welcome is read again.
    func testAFadeArrivesAndLeavesInTheHeadersOrder() async throws {
        let run = try Fades()
        do {
            await run.start()
            let welcome = try await run.page()
            var written = await run.edge.log.count
            let tapped = try await run.tap("Continue", on: welcome)
            let goal = try await run.top()
            var since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [.rowPhase(goal, .entering, held: true), .rowStepBegan(goal)],
                           "the tap's frame did not begin the fade")
            XCTAssertTrue(tapped.stepping.contains(welcome))
            let forward = try await run.untilStill(welcome)
            XCTAssertGreaterThan(forward, 2, "the fade did not play across frames")
            since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowPhase(goal, .entering, held: true), .rowStepBegan(goal),
                .rowPhase(goal, .idle, held: true), .rowStepEnded(goal, watchdog: false),
                .rowAsleep(welcome, true),
            ])
            let arrived = try await run.read(welcome, name: "goal-arrived")
            XCTAssertTrue(arrived.contains(Self.goalTitle), "Goal is not read: \(arrived)")
            XCTAssertFalse(arrived.contains(Self.welcomeTitle), "the row beneath is still read: \(arrived)")

            written = await run.edge.log.count
            _ = try await run.tap("Back", on: welcome)
            let after = await run.edge.stack
            XCTAssertEqual(after.map(\.route), ["welcome"], "a leaving row is still shown")
            since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [.rowAsleep(welcome, false), .rowPhase(goal, .exiting, held: true),
                                   .rowStepBegan(welcome)], "the tap's frame did not begin the leaving")
            let back = try await run.untilStill(welcome)
            XCTAssertGreaterThan(back, 2, "the fade did not play across frames")
            since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowAsleep(welcome, false), .rowPhase(goal, .exiting, held: true), .rowStepBegan(welcome),
                .rowStepEnded(welcome, watchdog: false), .rowLeft(goal),
            ])
            let returned = try await run.read(welcome, name: "welcome-again")
            XCTAssertTrue(returned.contains(Self.welcomeTitle), "Welcome is not read again: \(returned)")
            XCTAssertFalse(returned.contains(Self.goalTitle), "Goal is still read: \(returned)")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// A fade whose row has not said it has entered by the watchdog's
    /// moment (its entering length and 250 milliseconds, on the frame
    /// clock) ends there all the same, in the same order, marked as the
    /// watchdog's.
    func testTheWatchdogEndsAFadeWhoseRowHasNotEntered() async throws {
        let run = try Fades()
        do {
            await run.start()
            let welcome = try await run.page()
            _ = try await run.tap("Continue", on: welcome)
            let goal = try await run.top()
            let written = await run.edge.log.count
            // Zero-`.riv` empty surfaces advance `SurfaceFade` off the session
            // wall clock rather than `.riv` `elapsedSeconds`, so hold `rowHalf`
            // unfinished to exercise the edge's watchdog deadline.
            await run.edge.setRowHalfReader { _ in nil }
            // Ten seconds on the frame clock, and no time for the engine.
            let late = await run.frame(jump: 10_000, elapsedSeconds: 0)
            XCTAssertFalse(late.stepping.contains(welcome), "the watchdog did not end the step")
            let since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [.rowPhase(goal, .idle, held: true), .rowStepEnded(goal, watchdog: true),
                                   .rowAsleep(welcome, true)])
            let fault = await run.edge.fault
            XCTAssertNil(fault, "the watchdog is no fault")
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// A `none` row's phase write holds nothing, so its arrival is one
    /// batch in the tap's frame (the step begun and ended, the row beneath
    /// put to sleep) and its leaving another (the row beneath woken, a step
    /// begun and ended on it, the row told left), the same calls as a fade
    /// with no wait (`primer_machine.h`, ROWS INSIDE A PAGE). No frame waits on
    /// either.
    func testANoneRowArrivesAndLeavesInOneFrameEach() async throws {
        let run = try Fades()
        do {
            await run.start()
            let welcome = try await run.page()
            _ = try await run.tap("Continue", on: welcome)
            let goal = try await run.top()
            _ = try await run.untilStill(welcome)

            var written = await run.edge.log.count
            let cut = try await run.tap("Sleep better", on: welcome)
            let stack = await run.edge.stack
            XCTAssertEqual(stack.map(\.route), ["welcome", "goal", "note"])
            XCTAssertEqual(stack.last?.presentation, PrimerMachinePresentation.none)
            let note = try await run.top()
            var since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [.rowPhase(note, .entering, held: false), .rowStepBegan(note),
                                   .rowStepEnded(note, watchdog: false), .rowAsleep(goal, true)])
            XCTAssertFalse(cut.stepping.contains(welcome), "a none row waits on something")
            let shown = try await run.read(welcome, name: "note")
            XCTAssertTrue(shown.contains(Self.noteTitle), "the note is not read: \(shown)")

            written = await run.edge.log.count
            let done = try await run.tap("Done", on: welcome)
            since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [.rowAsleep(goal, false), .rowPhase(note, .exiting, held: false),
                                   .rowStepBegan(goal), .rowStepEnded(goal, watchdog: false), .rowLeft(note)])
            XCTAssertFalse(done.stepping.contains(welcome), "a none row's leaving waits on something")
            let back = await run.edge.stack
            XCTAssertEqual(back.map(\.route), ["welcome", "goal"])
            let again = try await run.read(welcome, name: "goal-again")
            XCTAssertTrue(again.contains(Self.goalTitle), "Goal is not read again: \(again)")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// A replace inside a page is one forward step in the arriving row's
    /// style: Focus fades in over Goal, and Goal is told left when the step
    /// ends, after the row beneath is put to sleep.
    func testAReplaceFadesTheNewRowInAndTheOldOneLeavesAtTheEnd() async throws {
        let run = try Fades()
        do {
            await run.start()
            let welcome = try await run.page()
            _ = try await run.tap("Continue", on: welcome)
            let goal = try await run.top()
            _ = try await run.untilStill(welcome)

            let written = await run.edge.log.count
            _ = try await run.tap("Focus at work", on: welcome)
            let stack = await run.edge.stack
            XCTAssertEqual(stack.map(\.route), ["welcome", "focus"], "the replaced row is still shown")
            let focus = try await run.top()
            var since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [.rowPhase(focus, .entering, held: true), .rowStepBegan(focus)])
            _ = try await run.untilStill(welcome)
            since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowPhase(focus, .entering, held: true), .rowStepBegan(focus),
                .rowPhase(focus, .idle, held: true), .rowStepEnded(focus, watchdog: false),
                .rowAsleep(goal, true), .rowLeft(goal),
            ])
            let shown = try await run.read(welcome, name: "focus")
            XCTAssertTrue(shown.contains(Self.focusTitle), "Focus is not read: \(shown)")
            XCTAssertFalse(shown.contains(Self.goalTitle), "the replaced row is still read: \(shown)")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// Several rows leaving one page at once are one back step in the
    /// style of the row on top: only Focus's phase is written, Welcome is
    /// woken and the step begun on it, and once Focus has exited every row
    /// that left is told so, bottom first.
    func testSeveralRowsLeaveAtOnceInTheStyleOfTheTopOne() async throws {
        let run = try Fades()
        do {
            await run.start()
            let welcome = try await run.page()
            _ = try await run.tap("Continue", on: welcome)
            let goal = try await run.top()
            _ = try await run.untilStill(welcome)
            _ = try await run.tap("Sleep better", on: welcome)
            let note = try await run.top()
            _ = try await run.tap("Show me how", on: welcome)
            let focus = try await run.top()
            _ = try await run.untilStill(welcome)
            let stack = await run.edge.stack
            XCTAssertEqual(stack.map(\.route), ["welcome", "goal", "note", "focus"])

            let written = await run.edge.log.count
            _ = try await run.tap("Start over", on: welcome)
            let after = await run.edge.stack
            XCTAssertEqual(after.map(\.route), ["welcome"])
            var since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [.rowAsleep(welcome, false), .rowPhase(focus, .exiting, held: true),
                                   .rowStepBegan(welcome)], "a row beneath the top one was phased")
            _ = try await run.untilStill(welcome)
            since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowAsleep(welcome, false), .rowPhase(focus, .exiting, held: true), .rowStepBegan(welcome),
                .rowStepEnded(welcome, watchdog: false), .rowLeft(goal), .rowLeft(note), .rowLeft(focus),
            ])
            let shown = try await run.read(welcome, name: "start-over")
            XCTAssertTrue(shown.contains(Self.welcomeTitle), "Welcome is not read again: \(shown)")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// A native page closed while a step plays inside it takes its rows
    /// with it: the sheet goes, the step with it, nothing more is called for
    /// its rows, and nothing is a fault. The cover's page is as it was.
    func testAPageClosedMidStepTakesItsRowsWithNoFault() async throws {
        let run = try Fades()
        do {
            await run.start()
            let welcome = try await run.page()
            _ = try await run.tap("See plans", on: welcome)
            let plans = try await run.page()
            XCTAssertNotEqual(plans, welcome, "the sheet is not its own page")
            _ = try await run.player(plans, size: Fades.sheet)
            let tapped = try await run.tap("Yearly details", on: plans)
            XCTAssertTrue(tapped.stepping.contains(plans), "no step plays inside the sheet's page")

            let written = await run.edge.log.count
            await run.edge.closed(plans, now: run.advance())
            let stack = await run.edge.stack
            XCTAssertEqual(stack.map(\.route), ["welcome"])
            let gone = await run.edge.screen(for: plans)
            XCTAssertNil(gone, "the closed page's Screen, and the step it held, are still kept")
            let after = await run.frame()
            XCTAssertTrue(after.stepping.isEmpty, "a step plays on with its page gone")
            let since = await Array(run.edge.log.dropFirst(written))
            XCTAssertTrue(since.contains(.gone(plans)), "\(since)")
            XCTAssertEqual(since.filter(Fades.isRowCall), [], "a row of the closed page was called for")
            let fault = await run.edge.fault
            XCTAssertNil(fault, "a page closed mid-step is a fault")
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// A row step the engine refuses to begin is shown as a cut, with no
    /// fault: with a row step already running on the page, Goal's begin is
    /// refused, so Goal is written idle at once and Welcome put to sleep
    /// beneath it, and no end call follows. The owner hears no fault, the
    /// tap's frame plays no step, and once the check ends its own step Goal
    /// is read and Welcome is not.
    ///
    /// The running step is begun by this check on Welcome's row, mounted by
    /// the key a second session of the same plan gives Welcome's instance:
    /// the key is the session's, read and never spelled here.
    ///
    /// Oracle: the header's order for a refused begin (`primer_machine.h`, ROWS
    /// INSIDE A PAGE): the step is shown as a cut; after an entering write,
    /// the row's phase is written idle and the row beneath put to sleep. The
    /// engine refuses a step while another is running.
    func testARefusedRowStepIsShownAsACut() async throws {
        let run = try Fades()
        do {
            await run.start()
            let welcome = try await run.page()
            let player = try await run.player(welcome)
            _ = await run.frame()
            let twin = try Fades.twin()
            let twinWelcome = try XCTUnwrap(try twin.presented().first).shown
            XCTAssertEqual(twinWelcome.instance, welcome.instance, "the second session numbered Welcome apart")
            let running = try twin.rowKey(for: twinWelcome)
            try await player.stepBeginRow(incomingKey: running)
            // Zero-`.riv` empty surfaces treat legacy `.riv` `stepBeginRow` as
            // a no-op in `nux-capi`, so inject the refused begin on the edge
            // to keep exercising `PrimerMachineEdge.shownAsCut`.
            await run.edge.setRowStepBeginRefuser { _, isBetween in !isBetween }

            let seen = try await run.look(welcome, name: "refused")
            let point = try seen.center(of: "Continue")
            let written = await run.edge.log.count
            let tapped = await run.edge.frame(pointers: run.press(at: point), on: welcome,
                                              elapsedSeconds: CounterDriverEdgeTests.tick, now: run.advance())
            let fault = await run.edge.fault
            XCTAssertNil(fault, "a refused begin is a fault")
            let faults = run.owner.reports.filter { if case .fault = $0 { true } else { false } }
            XCTAssertEqual(faults.count, 0, "\(run.owner.reports)")
            let goal = try await run.top()
            let stack = await run.edge.stack
            XCTAssertEqual(stack.map(\.route), ["welcome", "goal"])
            let since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowPhase(goal, .entering, held: true), .rowStepRefused(goal),
                .rowPhase(goal, .idle, held: true), .rowAsleep(welcome, true),
            ])
            XCTAssertFalse(tapped.stepping.contains(welcome), "a step plays after the refused begin")

            try await player.stepEndRow(incomingKey: running)
            let shown = try await run.read(welcome, name: "refused-goal")
            XCTAssertTrue(shown.contains(Self.goalTitle), "Goal is not read: \(shown)")
            XCTAssertFalse(shown.contains(Self.welcomeTitle), "the row beneath is still read: \(shown)")
            let after = await run.edge.fault
            XCTAssertNil(after)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// A tap on a page while a step plays inside it does not reach the
    /// page's step, and the frame says so; the same tap once the step has
    /// ended does reach it. The islands focus a field only from a frame
    /// whose touches reached the page
    /// ([`PrimerMachineFrame.touchesForwarded`]).
    ///
    /// Oracle: (195, 200) is inside the sheet's 390 by 751 point page, half
    /// way across and 200 points down; the rule is the edge's, a page
    /// takes no input while a step plays inside it.
    func testATapDuringAStepDoesNotReachThePageAndTheSameTapAfterItDoes() async throws {
        let run = try Fades()
        do {
            await run.start()
            let welcome = try await run.page()
            _ = try await run.tap("See plans", on: welcome)
            let plans = try await run.page()
            _ = try await run.player(plans, size: Fades.sheet)
            _ = try await run.tap("Yearly details", on: plans)
            let point = CGPoint(x: 195, y: 200)

            let during = await run.frame(pointers: run.press(at: point), on: plans)
            XCTAssertTrue(during.stepping.contains(plans), "no step played as the tap landed")
            XCTAssertFalse(during.touchesForwarded, "a tap during the step reached the page")

            _ = try await run.untilStill(plans)
            let after = await run.frame(pointers: run.press(at: point), on: plans)
            XCTAssertTrue(after.touchesForwarded, "the same tap after the step did not reach the page")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// While a step plays inside a page, a change to its rows waits: a
    /// swipe down on the sheet presses Details' close as Details fades in,
    /// and Details stays shown until its arrival ends, then leaves by its
    /// own back step. A tap on the page meanwhile reaches no one.
    func testAStackChangeDuringAStepWaitsForTheStepToEnd() async throws {
        let run = try Fades()
        do {
            await run.start()
            let welcome = try await run.page()
            _ = try await run.tap("See plans", on: welcome)
            let plans = try await run.page()
            _ = try await run.player(plans, size: Fades.sheet)
            let written = await run.edge.log.count
            _ = try await run.tap("Yearly details", on: plans)
            let details = try await run.top()

            let did = await run.edge.swipe(.down, on: plans, now: run.advance())
            XCTAssertEqual(did, .delivered(.presses), "the swipe did not press Details' close")
            let queued = await run.edge.stack
            XCTAssertEqual(queued.map(\.route), ["welcome", "plans", "details"], "the pop did not wait for the step")
            let touched = await run.frame(pointers: run.press(at: CGPoint(x: 195, y: 200)), on: plans)
            XCTAssertTrue(touched.stepping.contains(plans))
            let log = await run.edge.log
            XCTAssertTrue(log.contains(.touchesDuringStep(plans)), "a tap reached the page during the step")

            _ = try await run.untilStill(plans)
            let since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowPhase(details, .entering, held: true), .rowStepBegan(details),
                .rowPhase(details, .idle, held: true), .rowStepEnded(details, watchdog: false),
                .rowAsleep(plans, true),
                .rowAsleep(plans, false), .rowPhase(details, .exiting, held: true), .rowStepBegan(plans),
                .rowStepEnded(plans, watchdog: false), .rowLeft(details),
            ])
            let after = await run.edge.stack
            XCTAssertEqual(after.map(\.route), ["welcome", "plans"])
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// A sheet that rests at its content's height takes the height of the
    /// row on top once each step ends: Details' once Plans sleeps beneath
    /// it, and Plans' again once Details has left. The Screen hands its
    /// segment what the page's player measures on its first draw after a
    /// step, as `FitContentSheetEdgeTests` checks; this reads that measure.
    ///
    /// Oracle: Details holds Plans' title and button rows and more, six
    /// lines and a 120-point block among them, so it is taller by more than
    /// 120 points; back, the page is as it was.
    func testAFitContentSheetTakesTheHeightOfTheRowOnTopWhenEachStepEnds() async throws {
        let run = try Fades()
        do {
            await run.start()
            let welcome = try await run.page()
            _ = try await run.tap("See plans", on: welcome)
            let plans = try await run.page()
            let player = try await run.player(plans, size: Fades.sheet)
            _ = try await run.untilStill(plans)
            let stack = await run.edge.stack
            XCTAssertEqual(stack.last?.detents, [.fitContent])
            let alone = try await player.contentHeight()

            _ = try await run.tap("Yearly details", on: plans)
            _ = try await run.untilStill(plans)
            let arrived = try await player.contentHeight()
            XCTAssertGreaterThan(arrived, alone + 120, "the sheet does not take Details' height: \(arrived) over \(alone)")

            _ = try await run.tap("Back to plans", on: plans)
            _ = try await run.untilStill(plans)
            let returned = try await player.contentHeight()
            XCTAssertEqual(returned, alone, accuracy: 0.5, "the sheet does not take Plans' height again")

            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// A row presented while a step plays inside its page waits for that
    /// step to end: Quick start fades Goal in, and a moment into the fade a
    /// task presents the note. The session shows the note at once, but the
    /// edge writes no phase for it, so it is not mounted and not drawn,
    /// until Goal's arrival has ended; then the note arrives as a `none` row
    /// in one batch over Goal.
    func testARowPresentedDuringAStepIsNotPhasedUntilTheStepEnds() async throws {
        let run = try Fades()
        do {
            await run.start()
            let welcome = try await run.page()
            let written = await run.edge.log.count
            _ = try await run.tap("Quick start", on: welcome)
            let goal = try await run.top()
            let note = try await run.untilTheSessionShows("note", stepping: welcome)
            let waiting = await run.edge.stack
            XCTAssertEqual(waiting.map(\.route), ["welcome", "goal"], "the waiting note is followed before its step")
            var since = await run.rowCalls(since: written)
            XCTAssertFalse(since.contains { Fades.names($0) == note }, "the note was phased during Goal's step: \(since)")
            let seen = try await run.look(welcome, name: "note-waiting", framed: false)
            XCTAssertFalse(seen.text.contains(Self.noteTitle), "the waiting note is drawn: \(seen.text)")

            _ = try await run.untilStill(welcome)
            let shown = try await run.top()
            XCTAssertEqual(shown.instance, note)
            since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowPhase(goal, .entering, held: true), .rowStepBegan(goal),
                .rowPhase(goal, .idle, held: true), .rowStepEnded(goal, watchdog: false),
                .rowAsleep(welcome, true),
                .rowPhase(shown, .entering, held: false), .rowStepBegan(shown),
                .rowStepEnded(shown, watchdog: false), .rowAsleep(goal, true),
            ])
            let after = try await run.read(welcome, name: "note-arrived")
            XCTAssertTrue(after.contains(Self.noteTitle), "the note is not read once it arrived: \(after)")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// A row presented and popped while a step plays inside its page was
    /// never mounted: Quick look fades Goal in, and a task presents the note
    /// and a second one pops it before Goal's fade ends. The edge makes no
    /// call for the note, no phase, no step and no leaving, and Goal's
    /// arrival ends as if the note had never been shown.
    func testARowPresentedAndPoppedWhileItWaitsLeavesNoStep() async throws {
        let run = try Fades()
        do {
            await run.start()
            let welcome = try await run.page()
            let written = await run.edge.log.count
            _ = try await run.tap("Quick look", on: welcome)
            let goal = try await run.top()
            let note = try await run.untilTheSessionShows("note", stepping: welcome)
            _ = try await run.untilTheSessionShows("goal", stepping: welcome)

            _ = try await run.untilStill(welcome)
            let since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowPhase(goal, .entering, held: true), .rowStepBegan(goal),
                .rowPhase(goal, .idle, held: true), .rowStepEnded(goal, watchdog: false),
                .rowAsleep(welcome, true),
            ], "a call was made for the note popped while it waited")
            XCTAssertFalse(since.contains { Fades.names($0) == note })
            let stack = await run.edge.stack
            XCTAssertEqual(stack.map(\.route), ["welcome", "goal"])
            let still = await run.frame()
            XCTAssertFalse(still.stepping.contains(welcome), "a step began for the forgotten note")
            let fault = await run.edge.fault
            XCTAssertNil(fault, "a row popped while it waited is a fault")
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }
}

/// A fresh session of a rows fixture's plan on the driver path, its frame
/// clock, and what its owner heard: `fade-stack` unless another folder is
/// named, each started by `onboarding_completed`.
final class Fades {
    let edge: PrimerMachineEdge
    let owner = FadesOwner()
    /// The fixture's folder in the test bundle.
    let folder: String
    private(set) var now: Int64 = 9 * 3_600_000
    /// The pages laid out so far, and the size each was laid out at.
    private var laidOut: [PrimerMachineShown: CGSize] = [:]
    private var drawn = 0
    /// The last wake delivered, as the record asked for it.
    private var woken: Int64 = .min

    /// A frame's length on the frame clock, in milliseconds: no less than
    /// the sixtieth of a second the engine advances by.
    static let frameMilliseconds: Int64 = 17
    /// A phone's size, in points.
    static let phone = CGSize(width: CounterDriverEdgeTests.width, height: CounterDriverEdgeTests.height)
    /// The most a sheet can be on that phone, in points, as the
    /// fit-content checks take it.
    static let sheet = CGSize(width: 390, height: 751)

    init(folder: String = "fade-stack") throws {
        let owner = self.owner
        self.folder = folder
        edge = try PrimerMachineEdge(plan: Self.plan(folder), store: PrimerMachineStandInStore(), bytes: NoFolderFiles(),
                                    onReport: { owner.heard($0) })
    }

    func start() async {
        await edge.start(event: "onboarding_completed", now: now)
    }

    /// A moment a little after the last, for a delivery between frames.
    func advance() -> Int64 {
        now += 1
        return now
    }

    /// The bottom entry of the native page on top.
    func page() async throws -> PrimerMachineShown {
        let shown = await edge.shown
        return try XCTUnwrap(shown, "nothing is shown")
    }

    /// The presentation on top of what is shown, a row included.
    func top() async throws -> PrimerMachineShown {
        let stack = await edge.stack
        return try XCTUnwrap(stack.last, "nothing is shown").shown
    }

    /// The player of the native page `page`, laid out at `size` in points
    /// and sized for a frame drawn at twice that, once, as a Screen's view
    /// does before its first step.
    func player(_ page: PrimerMachineShown, size: CGSize = Fades.phone) async throws -> NuxieNativeRuntime {
        let screen = await edge.screen(for: page)
        let player = try XCTUnwrap(screen, "the edge holds no player for \(page)")
        if laidOut[page] == nil {
            try await player.setLayoutSize(width: Float(size.width), height: Float(size.height))
            _ = try await player.resize(pixelWidth: UInt32(2 * size.width), pixelHeight: UInt32(2 * size.height))
            laidOut[page] = size
        }
        return player
    }

    /// One frame, a frame's length later on the clock and a sixtieth of a
    /// second for the engine, with `pointers` on `touched`.
    @discardableResult
    func frame(pointers: [NuxieNativePointerEvent] = [], on touched: PrimerMachineShown? = nil) async
        -> PrimerMachineFrame {
        now += Self.frameMilliseconds
        await deliverWakes()
        return await edge.frame(pointers: pointers, on: touched, elapsedSeconds: CounterDriverEdgeTests.tick,
                                now: now)
    }

    /// Deliver each wake the record asked for that the clock has reached,
    /// at its own moment and in order, before the frame at `now`.
    private func deliverWakes() async {
        for _ in 0..<8 {
            let asked = await edge.log.compactMap { entry -> Int64? in
                if case .wakeAt(let moment?) = entry { return moment }
                return nil
            }.last
            guard let moment = asked, moment > woken, moment <= now else { return }
            woken = moment
            await edge.wake(now: moment)
        }
    }

    /// Frames until the session's top route is `route`, each checked to
    /// still have a step playing inside `page`: the top's instance. Fails
    /// past a second of frames, or when the step ended first, which would
    /// mean the fixture's task runs later than the fade.
    func untilTheSessionShows(_ route: String, stepping page: PrimerMachineShown) async throws -> UInt64 {
        for _ in 0..<60 {
            let frame = await frame()
            let top = try await edge.topRoute()
            if let top, top.route == route {
                XCTAssertTrue(frame.stepping.contains(page),
                              "the step ended before the session showed \(route): the task runs after the fade")
                return top.instance
            }
            let fault = await edge.fault
            XCTAssertNil(fault, "a frame faulted")
        }
        throw Unended(page: page)
    }

    /// One frame `jump` milliseconds later on the clock, advancing the
    /// engine by `elapsedSeconds`.
    func frame(jump: Int64, elapsedSeconds: Float) async -> PrimerMachineFrame {
        now += jump
        await deliverWakes()
        return await edge.frame(elapsedSeconds: elapsedSeconds, now: now)
    }

    /// Frames until no step plays inside `page`: how many frames it still
    /// played in. Fails past four seconds of frames.
    func untilStill(_ page: PrimerMachineShown) async throws -> Int {
        var playing = 0
        for _ in 0..<240 {
            let frame = await frame()
            let fault = await edge.fault
            XCTAssertNil(fault, "a frame faulted")
            guard frame.stepping.contains(page) else { return playing }
            playing += 1
        }
        throw Unended(page: page)
    }

    struct Unended: Error {
        let page: PrimerMachineShown
    }

    /// One frame with no touch, unless `framed` is false, then the Screen of
    /// `page` read at the size it was laid out at.
    func look(_ page: PrimerMachineShown, name: String, framed: Bool = true) async throws -> DrawnFrame {
        let player = try await player(page)
        if framed { await frame() }
        drawn += 1
        return try await DrawnFrame.read(player, reported: [], name: "fades-\(drawn)-\(name)",
                                         size: laidOut[page] ?? Self.phone, capturesSemantics: true)
    }

    /// What a screen reader reads on the Screen of `page` now: the labels
    /// of its semantic snapshot, in reading order.
    func read(_ page: PrimerMachineShown, name: String) async throws -> [String] {
        let seen = try await look(page, name: name)
        return try XCTUnwrap(seen.semantics, "the frame was read without its snapshot").tree.visibleReadingOrder
            .map(\.label)
    }

    /// A press and release at `point`, in one step.
    func press(at point: CGPoint) -> [NuxieNativePointerEvent] {
        [.down, .up].map { NuxieNativePointerEvent(kind: $0, x: Float(point.x), y: Float(point.y)) }
    }

    /// Tap the button that shows `word` on the Screen of `page`, found by
    /// text recognition; the frame that carried the tap.
    func tap(_ word: String, on page: PrimerMachineShown) async throws -> PrimerMachineFrame {
        let seen = try await look(page, name: word)
        let point: CGPoint
        if let exact = try? seen.center(of: word) {
            point = exact
        } else {
            let starting = seen.lines.filter { $0.text.hasPrefix(word) }
            guard starting.count == 1, let line = starting.first else {
                throw DrawnFrame.Missing(line: word, found: seen.lines.map(\.text))
            }
            point = CGPoint(x: line.box.midX, y: line.box.midY)
        }
        let tapped = await frame(pointers: press(at: point), on: page)
        let fault = await edge.fault
        XCTAssertNil(fault, "the tap on \(word) faulted")
        return tapped
    }

    /// The calls of steps inside a page the edge logged since the first
    /// `written` entries.
    func rowCalls(since written: Int) async -> [PrimerMachineEdgeEntry] {
        await Array(edge.log.dropFirst(written)).filter(Self.isRowCall)
    }

    /// The instance a row step call names.
    static func names(_ entry: PrimerMachineEdgeEntry) -> UInt64? {
        switch entry {
        case .rowPhase(let row, _, _), .rowStepBegan(let row), .rowStepEnded(let row, _),
             .rowAsleep(let row, _), .rowLeft(let row), .rowStepRefused(let row), .rowBegun(let row),
             .rowStepBetweenBegan(_, let row), .rowStepBetweenEnded(_, let row, _):
            return row.instance
        default:
            return nil
        }
    }

    static func isRowCall(_ entry: PrimerMachineEdgeEntry) -> Bool {
        switch entry {
        case .rowPhase, .rowStepBegan, .rowStepEnded, .rowAsleep, .rowLeft, .rowStepBetweenBegan, .rowBegun,
             .rowStepBetweenEnded, .rowStepRefused:
            return true
        default: return false
        }
    }

    func close() async throws {
        try await edge.close()
    }

    /// The fixture's two program files, as the test bundle carries them;
    /// the folder's `main.test.pr` is not one of them.
    static func plan(_ folder: String = "fade-stack") throws -> PrimerMachinePlanSource {
        PrimerMachinePlanSource(files: try files(folder).map { PrimerMachineSourceFile(path: $0.path, text: $0.text) },
                               assets: [], root: "main", app: "app", experience: folder, version: 1)
    }

    private static func files(_ folder: String) throws -> [(path: String, text: String)] {
        try ["main", "pages"].map { name in
            let url = try XCTUnwrap(Bundle(for: Fades.self).url(
                forResource: name, withExtension: "pr", subdirectory: folder),
                "the test bundle carries \(folder)/\(name).pr")
            return ("\(name).pr", try String(contentsOf: url, encoding: .utf8))
        }
    }

    /// A second session of the same plan, started as the edge's is, with
    /// no player: for a check that needs what the session answers of the
    /// first page.
    static func twin(_ folder: String = "fade-stack") throws -> PrimerMachineSession {
        let session = try PrimerMachineSession(files: try files(folder), assets: [], root: "main", app: "app",
                                              experience: folder, version: 1)
        _ = try session.start(event: "onboarding_completed", now: 9 * 3_600_000)
        return session
    }
}

/// The edge's owner: the reports it was told, one per delivery that did
/// something for it.
final class FadesOwner: @unchecked Sendable {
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
