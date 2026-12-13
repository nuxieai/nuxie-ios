#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import XCTest
import PrimerMachine
import NuxieRuntime

/// `move` rows drawn inside a native page, on a simulator with no window,
/// over `Fixtures/move-stack`: `plans`, a cover, whose Continue moves
/// `checkout` in over it, the Yearly card flying into checkout's header
/// while the progress bar both pages hold stays where it is; "Questions?",
/// a `move` row that shares no `id` with the plans; "Redeem a code", which
/// shows `checkout` and `code` in one tap; checkout's "Start free trial",
/// which puts `confirmed` in its place; and code, whose promo line both it
/// and checkout name, collapsed to no height in code, so the engine refuses
/// the step between the two at take-off.
///
/// The oracle for the order of the calls is the header's (`primer_machine.h`,
/// ROWS INSIDE A PAGE): a move forward writes the arriving row's phase to
/// entering, steps the page until it holds no writes, begins a step between
/// `other`, the row beneath, and the arriving row, says right after the begin
/// is accepted that the arriving row's step began, waits until the row says
/// it has entered or its watchdog runs out at the step's length and 250
/// milliseconds, writes it idle, ends the step and puts the row beneath to
/// sleep; a move back wakes the row beneath, writes the leaving row's phase
/// to exiting, begins a step between the leaving row and `other`, says the
/// leaving row's step began, waits for the row to say it has exited, ends
/// the step and says the row has left. A begin the engine refuses is said
/// to have begun for no row (`primer_machine_scene_row_begun`). Nothing in
/// move-stack is `transferable`, so saying a step began carries nothing and
/// gives no rows; the edge logs it all the same.
/// The step's name and `other` are the session's: the log names `other` as
/// the step's first row, and the name is never spelled here.
///
/// The frame clock moves one sixtieth of a second a frame, as the engine
/// does, so the watchdog reads the time the step plays in.
final class MoveStackEdgeTests: XCTestCase {
    // Oracle for the words: `Fixtures/move-stack/pages.pr` as written.
    private static let plansHeading = "Choose your plan"
    private static let checkoutDue = "Due today: $0.00"
    private static let codeHeading = "Enter your promo code"
    private static let questionsHeading = "Questions about your plan"
    private static let confirmedHeading = "You're all set"

    /// A move forward and back, call by call. The tap's own frame writes
    /// Checkout's phase, begins the step between Plans and Checkout and says
    /// Checkout's step began, so the frame drawn after it is the start of
    /// the step; it plays across frames and ends when Checkout says it has
    /// entered, and only Checkout is then read. Back wakes Plans, writes
    /// Checkout's phase to exiting, begins the step from Checkout to Plans
    /// and says Checkout's step began; once Checkout has exited the step
    /// ends and Checkout is told left, and Plans is read again.
    ///
    /// Oracle: the header's move forward and move back, which say the step
    /// began right after each accepted begin.
    func testAMoveArrivesAndLeavesInTheHeadersOrder() async throws {
        let run = try Fades(folder: "move-stack")
        do {
            await run.start()
            let plans = try await run.page()
            var written = await run.edge.log.count
            let tapped = try await run.tap("Continue", on: plans)
            let checkout = try await run.top()
            let stack = await run.edge.stack
            XCTAssertEqual(stack.map(\.route), ["plans", "checkout"])
            XCTAssertEqual(stack.map(\.presentation), [.cover, .move])
            XCTAssertEqual(stack.last?.page, plans, "the move row is not drawn in the cover's page")
            var since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [.rowPhase(checkout, .entering, held: true),
                                   .rowStepBetweenBegan(from: plans, to: checkout), .rowBegun(checkout)],
                           "the tap's frame did not begin the move")
            XCTAssertTrue(tapped.stepping.contains(plans))
            let forward = try await run.untilStill(plans)
            XCTAssertGreaterThan(forward, 2, "the move did not play across frames")
            since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowPhase(checkout, .entering, held: true), .rowStepBetweenBegan(from: plans, to: checkout),
                .rowBegun(checkout), .rowPhase(checkout, .idle, held: true),
                .rowStepBetweenEnded(from: plans, to: checkout, watchdog: false),
                .rowAsleep(plans, true),
            ])
            let arrived = try await run.read(plans, name: "move-checkout")
            XCTAssertTrue(arrived.contains(Self.checkoutDue), "Checkout is not read: \(arrived)")
            XCTAssertFalse(arrived.contains(Self.plansHeading), "the row beneath is still read: \(arrived)")

            written = await run.edge.log.count
            _ = try await run.tap("Back", on: plans)
            let after = await run.edge.stack
            XCTAssertEqual(after.map(\.route), ["plans"], "a leaving row is still shown")
            since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [.rowAsleep(plans, false), .rowPhase(checkout, .exiting, held: true),
                                   .rowStepBetweenBegan(from: checkout, to: plans), .rowBegun(checkout)],
                           "the tap's frame did not begin the way back")
            let back = try await run.untilStill(plans)
            XCTAssertGreaterThan(back, 2, "the move did not play across frames")
            since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowAsleep(plans, false), .rowPhase(checkout, .exiting, held: true),
                .rowStepBetweenBegan(from: checkout, to: plans), .rowBegun(checkout),
                .rowStepBetweenEnded(from: checkout, to: plans, watchdog: false), .rowLeft(checkout),
            ])
            let returned = try await run.read(plans, name: "move-plans-again")
            XCTAssertTrue(returned.contains(Self.plansHeading), "Plans is not read again: \(returned)")
            XCTAssertFalse(returned.contains(Self.checkoutDue), "Checkout is still read: \(returned)")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// A move whose row has not said it has entered by its watchdog's
    /// moment ends there all the same, in the same order, marked as the
    /// watchdog's, and that is no fault.
    ///
    /// Oracle: the header's move forward: the watchdog ends the step at its
    /// length and 250 milliseconds more. Ten seconds on the frame clock is
    /// past any step's length, with no time for the engine.
    func testTheWatchdogEndsAMoveAtItsLengthAnd250() async throws {
        let run = try Fades(folder: "move-stack")
        do {
            await run.start()
            let plans = try await run.page()
            _ = try await run.tap("Continue", on: plans)
            let checkout = try await run.top()
            let written = await run.edge.log.count
            // Zero-`.riv` empty surfaces advance `SurfaceFade` off the session
            // wall clock rather than `.riv` `elapsedSeconds`, so hold `rowHalf`
            // unfinished to exercise the edge's watchdog deadline.
            await run.edge.setRowHalfReader { _ in nil }
            let late = await run.frame(jump: 10_000, elapsedSeconds: 0)
            XCTAssertFalse(late.stepping.contains(plans), "the watchdog did not end the step")
            let since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [.rowPhase(checkout, .idle, held: true),
                                   .rowStepBetweenEnded(from: plans, to: checkout, watchdog: true),
                                   .rowAsleep(plans, true)])
            let fault = await run.edge.fault
            XCTAssertNil(fault, "the watchdog is no fault")
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// With Reduce Motion told before the start, Checkout plays the plain
    /// fade both ways: a row step on Checkout forward and on Plans back, the
    /// same calls a `fade` row makes, and never a step between two rows.
    ///
    /// Oracle: the header's rule that a `move` row plays the plain fade when
    /// the environment says to reduce motion, and that the session chooses,
    /// not the host; the header's fade order.
    func testWithReduceMotionAMoveRowFadesBothWays() async throws {
        let run = try Fades(folder: "move-stack")
        do {
            await run.edge.environment(Self.environment(reduced: true), now: run.now)
            await run.start()
            let plans = try await run.page()
            let written = await run.edge.log.count
            _ = try await run.tap("Continue", on: plans)
            let checkout = try await run.top()
            _ = try await run.untilStill(plans)
            _ = try await run.tap("Back", on: plans)
            _ = try await run.untilStill(plans)
            let since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowPhase(checkout, .entering, held: true), .rowStepBegan(checkout),
                .rowPhase(checkout, .idle, held: true), .rowStepEnded(checkout, watchdog: false),
                .rowAsleep(plans, true),
                .rowAsleep(plans, false), .rowPhase(checkout, .exiting, held: true), .rowStepBegan(plans),
                .rowStepEnded(plans, watchdog: false), .rowLeft(checkout),
            ])
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// The environment changing while a step plays changes nothing in
    /// flight, and the next step reads it, both ways: Reduce Motion turned
    /// on once the move has begun leaves it a move to its end, and the way
    /// back fades; turned off once the fade has begun leaves it a fade, and
    /// the way back moves.
    ///
    /// Oracle: the header's rule that a step is chosen as the phase write
    /// that starts it is made, and holds until the row's next such write.
    func testTheEnvironmentChangingMidMoveChangesNothingInFlight() async throws {
        for reducedFirst in [false, true] {
            let run = try Fades(folder: "move-stack")
            do {
                await run.edge.environment(Self.environment(reduced: reducedFirst), now: run.now)
                await run.start()
                let plans = try await run.page()
                let written = await run.edge.log.count
                _ = try await run.tap("Continue", on: plans)
                let checkout = try await run.top()
                await run.edge.environment(Self.environment(reduced: !reducedFirst), now: run.advance())
                _ = try await run.untilStill(plans)
                _ = try await run.tap("Back", on: plans)
                _ = try await run.untilStill(plans)
                let since = await run.rowCalls(since: written)
                let forward: [PrimerMachineEdgeEntry] = reducedFirst
                    ? [.rowStepBegan(checkout), .rowPhase(checkout, .idle, held: true),
                       .rowStepEnded(checkout, watchdog: false)]
                    : [.rowStepBetweenBegan(from: plans, to: checkout), .rowBegun(checkout),
                       .rowPhase(checkout, .idle, held: true),
                       .rowStepBetweenEnded(from: plans, to: checkout, watchdog: false)]
                let back: [PrimerMachineEdgeEntry] = reducedFirst
                    ? [.rowStepBetweenBegan(from: checkout, to: plans), .rowBegun(checkout),
                       .rowStepBetweenEnded(from: checkout, to: plans, watchdog: false)]
                    : [.rowStepBegan(plans), .rowStepEnded(plans, watchdog: false)]
                XCTAssertEqual(since, [.rowPhase(checkout, .entering, held: true)] + forward
                    + [.rowAsleep(plans, true), .rowAsleep(plans, false), .rowPhase(checkout, .exiting, held: true)]
                    + back + [.rowLeft(checkout)], "reduced first: \(reducedFirst)")
                let fault = await run.edge.fault
                XCTAssertNil(fault)
                try await run.close()
            } catch {
                try? await run.close()
                throw error
            }
        }
    }

    /// A `move` row that shares no `id` with the row beneath plays the
    /// plain fade: Questions arrives on a row step on itself and leaves on a
    /// row step on Plans.
    ///
    /// Oracle: the header's rule that a `move` row plays the plain fade when
    /// it and the other row share no `id` that flies; Questions names no
    /// `id` Plans names (`pages.pr`).
    func testAMoveRowThatSharesNoIdFades() async throws {
        let run = try Fades(folder: "move-stack")
        do {
            await run.start()
            let plans = try await run.page()
            let written = await run.edge.log.count
            _ = try await run.tap("Questions", on: plans)
            let questions = try await run.top()
            let stack = await run.edge.stack
            XCTAssertEqual(stack.map(\.route), ["plans", "questions"])
            _ = try await run.untilStill(plans)
            let shown = try await run.read(plans, name: "questions")
            XCTAssertTrue(shown.contains(Self.questionsHeading), "Questions is not read: \(shown)")
            _ = try await run.tap("Back to plans", on: plans)
            _ = try await run.untilStill(plans)
            let since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowPhase(questions, .entering, held: true), .rowStepBegan(questions),
                .rowPhase(questions, .idle, held: true), .rowStepEnded(questions, watchdog: false),
                .rowAsleep(plans, true),
                .rowAsleep(plans, false), .rowPhase(questions, .exiting, held: true), .rowStepBegan(plans),
                .rowStepEnded(plans, watchdog: false), .rowLeft(questions),
            ])
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// A begin the engine refuses is shown as a cut, both ways, and the page
    /// goes on: Code's promo line has no height, so the step between
    /// Checkout and Code is refused at take-off. Forward, Code is written
    /// idle at once and Checkout put to sleep, with no end call, and Code is
    /// read whole; back, Checkout is woken, Code written exiting and told
    /// left at once, and Checkout is read again. No frame plays a step, and
    /// nothing is a fault. Neither way is said to have begun.
    ///
    /// Oracle: the header's order for a refused begin, and
    /// `primer_machine_scene_row_begun`, which a refused begin does not call;
    /// the engine refuses a flight whose box is empty at take-off, which
    /// Code's promo line, `height=applied` with `applied` 0, is
    /// (`pages.pr`).
    func testARefusedBeginIsShownAsACutAndThePageGoesOn() async throws {
        let run = try Fades(folder: "move-stack")
        do {
            await run.start()
            let plans = try await run.page()
            _ = try await run.tap("Continue", on: plans)
            let checkout = try await run.top()
            _ = try await run.untilStill(plans)

            // Zero-`.riv` empty surfaces treat legacy `.riv` `stepBeginBetween`
            // as a no-op in `nux-capi`, so inject the refused begin on the edge
            // to keep exercising `PrimerMachineEdge.shownAsCut` both ways.
            await run.edge.setRowStepBeginRefuser { _, isBetween in isBetween }
            var written = await run.edge.log.count
            let forward = try await run.tap("Add a promo code", on: plans)
            let code = try await run.top()
            var since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [.rowPhase(code, .entering, held: true), .rowStepRefused(code),
                                   .rowPhase(code, .idle, held: true), .rowAsleep(checkout, true)])
            XCTAssertFalse(since.contains(.rowBegun(code)), "a refused begin was said to have begun: \(since)")
            XCTAssertFalse(forward.stepping.contains(plans), "a step plays after the refused begin")
            let shown = try await run.read(plans, name: "refused-code")
            XCTAssertTrue(shown.contains(Self.codeHeading), "Code is not read whole at once: \(shown)")
            XCTAssertFalse(shown.contains(Self.checkoutDue), "the row beneath is still read: \(shown)")

            written = await run.edge.log.count
            let back = try await run.tap("Apply", on: plans)
            since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [.rowAsleep(checkout, false), .rowPhase(code, .exiting, held: true),
                                   .rowStepRefused(code), .rowLeft(code)])
            XCTAssertFalse(since.contains(.rowBegun(code)), "a refused begin was said to have begun: \(since)")
            XCTAssertFalse(back.stepping.contains(plans), "a step plays after the refused begin")
            let stack = await run.edge.stack
            XCTAssertEqual(stack.map(\.route), ["plans", "checkout"])
            let again = try await run.read(plans, name: "refused-checkout")
            XCTAssertTrue(again.contains(Self.checkoutDue), "Checkout is not read again: \(again)")
            let fault = await run.edge.fault
            XCTAssertNil(fault, "a refused begin is a fault")
            let faults = run.owner.reports.filter { if case .fault = $0 { true } else { false } }
            XCTAssertEqual(faults.count, 0, "\(run.owner.reports)")
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// A replace inside a page is one forward step in the arriving row's
    /// style, from the replaced row: Confirmed moves in from Checkout, which
    /// sleeps and is told left once the step ends.
    ///
    /// Oracle: the header's replace inside a page: a `move` one from the
    /// replaced row, which is its `other`; the replaced row has left once
    /// the step ends.
    func testAReplaceMovesFromTheReplacedRow() async throws {
        let run = try Fades(folder: "move-stack")
        do {
            await run.start()
            let plans = try await run.page()
            _ = try await run.tap("Continue", on: plans)
            let checkout = try await run.top()
            _ = try await run.untilStill(plans)

            let written = await run.edge.log.count
            _ = try await run.tap("Start free trial", on: plans)
            let stack = await run.edge.stack
            XCTAssertEqual(stack.map(\.route), ["plans", "confirmed"], "the replaced row is still shown")
            let confirmed = try await run.top()
            var since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [.rowPhase(confirmed, .entering, held: true),
                                   .rowStepBetweenBegan(from: checkout, to: confirmed), .rowBegun(confirmed)])
            _ = try await run.untilStill(plans)
            since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowPhase(confirmed, .entering, held: true), .rowStepBetweenBegan(from: checkout, to: confirmed),
                .rowBegun(confirmed), .rowPhase(confirmed, .idle, held: true),
                .rowStepBetweenEnded(from: checkout, to: confirmed, watchdog: false),
                .rowAsleep(checkout, true), .rowLeft(checkout),
            ])
            let shown = try await run.read(plans, name: "confirmed")
            XCTAssertTrue(shown.contains(Self.confirmedHeading), "Confirmed is not read: \(shown)")
            XCTAssertFalse(shown.contains(Self.checkoutDue), "the replaced row is still read: \(shown)")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// Several `move` rows leaving at once play the plain fade, in the
    /// style of the top one: Cancel on Code takes Code and Checkout back to
    /// Plans with a row step on Plans, waiting on Code alone, and both are
    /// told left once it ends, bottom first.
    ///
    /// Oracle: the header's several rows at once: one step in the style of
    /// the row on top, which for a `move` row is the plain fade; every row
    /// that left has left once it ends.
    func testSeveralMoveRowsLeaveWithThePlainFade() async throws {
        let run = try Fades(folder: "move-stack")
        do {
            await run.start()
            let plans = try await run.page()
            _ = try await run.tap("Redeem a code", on: plans)
            _ = try await run.untilStill(plans)
            let stack = await run.edge.stack
            XCTAssertEqual(stack.map(\.route), ["plans", "checkout", "code"])
            let (checkout, code) = (stack[1].shown, stack[2].shown)

            let written = await run.edge.log.count
            _ = try await run.tap("Cancel", on: plans)
            let after = await run.edge.stack
            XCTAssertEqual(after.map(\.route), ["plans"])
            var since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [.rowAsleep(plans, false), .rowPhase(code, .exiting, held: true),
                                   .rowStepBegan(plans)], "a row beneath the top one was phased")
            _ = try await run.untilStill(plans)
            since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowAsleep(plans, false), .rowPhase(code, .exiting, held: true), .rowStepBegan(plans),
                .rowStepEnded(plans, watchdog: false), .rowLeft(checkout), .rowLeft(code),
            ])
            let shown = try await run.read(plans, name: "cancelled")
            XCTAssertTrue(shown.contains(Self.plansHeading), "Plans is not read again: \(shown)")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// Two rows arriving in one tap: Checkout, beneath, cuts. It is written
    /// idle, holding nothing, mounted in the page's next round and put to
    /// sleep before the step begins, so no drawn frame shows it; Code's step
    /// flies from Plans, the row on top before the tap. Plans sleeps once
    /// the step ends.
    ///
    /// Oracle: the header's several rows arriving in one action: every row
    /// but the top one cuts, is put to sleep after the round that mounts it
    /// so it is never shown, and the top row's step names the row that was
    /// on top before as `other`.
    func testTwoRowsArrivingAtOnceFlyFromTheOldTop() async throws {
        let run = try Fades(folder: "move-stack")
        do {
            await run.start()
            let plans = try await run.page()
            let written = await run.edge.log.count
            let tapped = try await run.tap("Redeem a code", on: plans)
            let stack = await run.edge.stack
            XCTAssertEqual(stack.map(\.route), ["plans", "checkout", "code"])
            let (checkout, code) = (stack[1].shown, stack[2].shown)
            var since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowPhase(checkout, .idle, held: false), .rowPhase(code, .entering, held: true),
                .rowAsleep(checkout, true), .rowStepBetweenBegan(from: plans, to: code), .rowBegun(code),
            ], "the middle row was not asleep before the step began")
            XCTAssertTrue(tapped.stepping.contains(plans))
            let during = try await run.look(plans, name: "two-arriving", framed: false)
            XCTAssertFalse(during.text.contains(Self.checkoutDue), "the middle row is drawn: \(during.text)")

            _ = try await run.untilStill(plans)
            since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowPhase(checkout, .idle, held: false), .rowPhase(code, .entering, held: true),
                .rowAsleep(checkout, true), .rowStepBetweenBegan(from: plans, to: code), .rowBegun(code),
                .rowPhase(code, .idle, held: true), .rowStepBetweenEnded(from: plans, to: code, watchdog: false),
                .rowAsleep(plans, true),
            ])
            XCTAssertFalse(since.contains(.rowAsleep(checkout, false)), "the middle row was woken")
            let shown = try await run.read(plans, name: "two-arrived")
            XCTAssertTrue(shown.contains(Self.codeHeading), "Code is not read: \(shown)")
            XCTAssertFalse(shown.contains(Self.checkoutDue), "the middle row is read: \(shown)")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// A close the session does not take leaves a move playing. Plans is
    /// the first entry, a cover, which no swipe closes, so a `closed` for it
    /// while Checkout flies in changes nothing: the stack, the cover's
    /// Screen and its step stay, no row is called for at the close, and the
    /// move then ends as it would have, with no fault.
    ///
    /// Oracle: the machine's router (`nux-machine` `router::closes`, and
    /// the `closed` case of its step): a cover has no swipe that closes it,
    /// and a `closed` for an entry whose row has none is refused, so the
    /// stack stays as it was; and the header's WHAT IS SHOWN, that the next
    /// comparison shows what the machine then says. The header's rule that
    /// a native page that closes takes its rows with no step is the fade
    /// suite's, on a sheet a swipe closes
    /// (`FadeStackEdgeTests.testAPageClosedMidStepTakesItsRowsWithNoFault`).
    func testAClosedCoverMidMoveChangesNothingAndTheMoveEnds() async throws {
        let run = try Fades(folder: "move-stack")
        do {
            await run.start()
            let plans = try await run.page()
            let tapped = try await run.tap("Continue", on: plans)
            XCTAssertTrue(tapped.stepping.contains(plans), "no step plays inside the cover's page")
            let checkout = try await run.top()

            let written = await run.edge.log.count
            await run.edge.closed(plans, now: run.advance())
            let stack = await run.edge.stack
            XCTAssertEqual(stack.map(\.route), ["plans", "checkout"], "the session took a close of its cover")
            let kept = await run.edge.screen(for: plans)
            XCTAssertNotNil(kept, "the cover's Screen went with a close the session did not take")
            let atClose = await Array(run.edge.log.dropFirst(written))
            XCTAssertFalse(atClose.contains(.gone(plans)), "\(atClose)")
            XCTAssertEqual(atClose.filter(Fades.isRowCall), [], "a row was called for at the close")

            _ = try await run.untilStill(plans)
            let since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowPhase(checkout, .idle, held: true),
                .rowStepBetweenEnded(from: plans, to: checkout, watchdog: false),
                .rowAsleep(plans, true),
            ])
            let fault = await run.edge.fault
            XCTAssertNil(fault, "a close the session did not take is a fault")
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// A phone's environment at the default text size, motion reduced or
    /// not.
    private static func environment(reduced: Bool) -> PrimerMachineEnvironment {
        var environment = PrimerMachineEnvironment(dark: false, textSize: 17)
        environment.reduceMotion = reduced
        return environment
    }
}
#endif
