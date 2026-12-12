#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import UIKit
import XCTest
import PrimerMachine
import NuxieRuntime

/// Fields of rows drawn inside a native page, on a simulator with no
/// window, over `Fixtures/fade-stack-input`: a paywall, a cover, with its
/// Email field; `promo`, a `fade` row inside the cover's page with its own
/// Promo code field, whose Apply code and Cancel take it away; `gift`, a
/// `none` row with its own Recipient field, whose Done takes it away; and
/// `team`, a see-through `fade` row, a dim scrim and a card with Join and
/// Not now, with no field. The root holds `email`, `code` and `recipient`,
/// each written by its field's `change=` alone. A task of the root applies
/// SPRING, this season's code, 800 milliseconds after `code` becomes it,
/// and closes the promo code; another shows the team's offer 800
/// milliseconds after `email` becomes ada@mossbank.com, once. The paywall's
/// "Join with a team invite" pushes `promo` and then `team` in one step.
///
/// Oracle for where each field sits: the fixture's layout, worked out by
/// hand at a phone's 390 points. Every page is a column 100% wide with
/// padding 120 at its top and 24 at its sides, and a gap of 12. Its first
/// child is a header block 64 points tall (96 on `promo`), then the
/// input, 100% wide, so 390 - 48 = 342 by 44. The paywall's and the gift's
/// inputs sit at (24, 120 + 64 + 12) = (24, 196), and the promo code's at
/// (24, 120 + 96 + 12) = (24, 228).
///
/// Oracle for the rest: the machine's header (`primer_machine.h`). ISLANDS:
/// only the top presentation of a native page has islands, the row mounted
/// last while it is not leaving, else the bottom entry; the round that
/// mounts an arriving row takes the islands of the row beneath, a row has
/// none from the delivery that pops it, and the row beneath gets its
/// islands back in the round that removes the row that left; an input that
/// is no island draws its text in the engine, and an island's engine copy
/// draws as its box alone while `platform_controls` is told.
/// `primer_machine_control` answers PRIMER_MACHINE_NOT_AN_ISLAND for a field that
/// is no `input` of the presentation named, and hears an edit for an input
/// of a presentation still shown beneath the top of its page. ROWS INSIDE A
/// PAGE: an edit reported for a leaving row's field is dropped, and every
/// row of several arriving in one action but the top one cuts. The
/// coordinator's ruling on UNIV-7550: a page mid-step focuses nothing. And
/// the rulings on UNIV-7573: a field whose page a row covered takes the
/// keyboard back once the row has left, and the marked text it commits as
/// it goes is heard.
final class RowFieldEdgeTests: XCTestCase {
    /// The phone's width less the pages' 24 points of padding each side.
    private static let fieldWidth: CGFloat = 390 - 48

    /// Promo fades in over the paywall: the page's islands are the row's
    /// alone, naming the row, and the paywall beneath it has none. An edit
    /// in the Promo code field, sent to the row, writes `code` and leaves
    /// `email` as it was; the same edit sent to the paywall is no `input` of
    /// it, so it is dropped and writes nothing.
    func testAnEditInAFadeRowsFieldReachesThatRowAndNotThePage() async throws {
        let run = try Fades(folder: "fade-stack-input")
        do {
            await run.start()
            let paywall = try await run.page()
            _ = try await run.player(paywall)
            let first = await run.frame()
            let alone = try XCTUnwrap(first.islands[paywall], "the frame read no islands: \(first.islands)")
            XCTAssertEqual(alone.map(\.shown), [paywall])

            _ = try await run.tap("Have a promo code", on: paywall)
            let promo = try await run.top()
            XCTAssertNotEqual(promo, paywall, "the promo code is not shown over the paywall")
            _ = try await run.untilStill(paywall)
            let arrived = await run.frame()
            let reads = try XCTUnwrap(arrived.islands[paywall], "the frame read no islands: \(arrived.islands)")
            XCTAssertEqual(reads.map(\.shown), [promo], "the islands are not the row's alone")
            XCTAssertNil(arrived.islands[promo], "the row's islands are listed apart from its page's")
            let code = try XCTUnwrap(reads.last)
            XCTAssertTrue(code.frame.visible)
            XCTAssertEqual(code.frame.opacity, 1)
            IslandEdgeTests.assertTransform(code.frame.worldTransform, CGAffineTransform(translationX: 24, y: 228))
            IslandEdgeTests.assertRect(code.frame.frame, CGRect(x: 0, y: 0, width: Self.fieldWidth, height: 44))

            let sent = await run.edge.control(.change("SPRING"), field: code.island.field, on: promo,
                                              now: run.advance())
            XCTAssertEqual(sent, .delivered)
            let next = await run.frame()
            let written = try await run.edge.slot("code")
            let untouched = try await run.edge.slot("email")
            XCTAssertEqual(written, .text("SPRING"))
            XCTAssertEqual(untouched, .text(""), "the row's edit reached the paywall's email")
            XCTAssertEqual(next.islands[paywall]?.map(\.text), ["SPRING"])

            let misnamed = await run.edge.control(.change("WINTER"), field: code.island.field, on: paywall,
                                                  now: run.advance())
            XCTAssertEqual(misnamed, .dropped, "the row's field took an edit named for the paywall")
            let log = await run.edge.log
            XCTAssertTrue(log.contains(.droppedControl(paywall)), "the drop is not recorded: \(log)")
            _ = await run.frame()
            let still = try await run.edge.slot("code")
            XCTAssertEqual(still, .text("SPRING"))
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// The gift cuts in over the paywall with no fade: its Recipient field
    /// is the page's one island, naming the gift, at (24, 196), and an edit
    /// in it writes `recipient` and leaves `email` as it was.
    func testAnEditInANoneRowsFieldReachesThatRowAndNotThePage() async throws {
        let run = try Fades(folder: "fade-stack-input")
        do {
            await run.start()
            let paywall = try await run.page()
            _ = try await run.player(paywall)
            _ = await run.frame()

            let cut = try await run.tap("Send as a gift", on: paywall)
            XCTAssertFalse(cut.stepping.contains(paywall), "a none row waits on something")
            let gift = try await run.top()
            XCTAssertNotEqual(gift, paywall, "the gift is not shown over the paywall")
            let arrived = await run.frame()
            let reads = try XCTUnwrap(arrived.islands[paywall], "the frame read no islands: \(arrived.islands)")
            XCTAssertEqual(reads.map(\.shown), [gift], "the islands are not the row's alone")
            let recipient = try XCTUnwrap(reads.last)
            XCTAssertTrue(recipient.frame.visible)
            IslandEdgeTests.assertTransform(recipient.frame.worldTransform,
                                            CGAffineTransform(translationX: 24, y: 196))

            let sent = await run.edge.control(.change("Sam"), field: recipient.island.field, on: gift,
                                              now: run.advance())
            XCTAssertEqual(sent, .delivered)
            let next = await run.frame()
            let written = try await run.edge.slot("recipient")
            let untouched = try await run.edge.slot("email")
            XCTAssertEqual(written, .text("Sam"))
            XCTAssertEqual(untouched, .text(""), "the row's edit reached the paywall's email")
            XCTAssertEqual(next.islands[paywall]?.map(\.text), ["Sam"])
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// Cancel fades the promo code out and drops what was typed in it, so
    /// `code` is empty again. From Cancel's frame the row has no island,
    /// and the paywall none either while the row is drawn over it; an edit
    /// in the row's field is dropped and recorded as dropped, and `code`
    /// stays as Cancel left it. The paywall's field comes back in the frame
    /// whose round removes the row, the one that tells it left, and in no
    /// frame before.
    func testALeavingRowsFieldTakesNoEdit() async throws {
        let run = try Fades(folder: "fade-stack-input")
        do {
            await run.start()
            let paywall = try await run.page()
            _ = try await run.player(paywall)
            _ = await run.frame()
            _ = try await run.tap("Have a promo code", on: paywall)
            let promo = try await run.top()
            _ = try await run.untilStill(paywall)
            let arrived = await run.frame()
            let code = try XCTUnwrap(arrived.islands[paywall]?.last, "the frame read no islands: \(arrived.islands)")
            XCTAssertEqual(code.shown, promo)
            let sent = await run.edge.control(.change("SPRING"), field: code.island.field, on: promo,
                                              now: run.advance())
            XCTAssertEqual(sent, .delivered)
            _ = await run.frame()

            let written = await run.edge.log.count
            let leaving = try await run.tap("Cancel", on: paywall)
            XCTAssertTrue(leaving.stepping.contains(paywall), "the promo code's leaving did not begin")
            XCTAssertNil(leaving.islands[paywall], "a field is read while the promo code leaves")
            let late = await run.edge.control(.change("SPRINGTIME"), field: code.island.field, on: promo,
                                              now: run.advance())
            XCTAssertEqual(late, .dropped, "the leaving row's field took an edit")
            let since = await Array(run.edge.log.dropFirst(written))
            XCTAssertTrue(since.contains(.droppedControl(promo)), "the drop is not recorded: \(since)")
            XCTAssertFalse(since.contains(.control(promo, .change)), "the edit was recorded as sent: \(since)")

            let back = try await run.untilLeft(promo, in: paywall)
            let kept = try await run.edge.slot("code")
            XCTAssertEqual(kept, .text(""), "the leaving row's edit was written")
            let reads = try XCTUnwrap(back.islands[paywall], "the frame read no islands: \(back.islands)")
            XCTAssertEqual(reads.map(\.shown), [paywall], "the row's field is read after it has left")
            XCTAssertTrue(try XCTUnwrap(reads.first).frame.visible, "the paywall is not drawn again")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// Which fields a frame reads, and whether they may hold the focus,
    /// frame by frame over the season code's story. The frame whose round
    /// mounts the promo code reads the row's field alone, which keeps a
    /// focus it has and takes none while it fades in: a page mid-step
    /// focuses nothing. At rest it may take it. SPRING sent to the row arms
    /// the task, and the first frame after it has run, the frame whose step
    /// begins the row's leaving, reads no field at all. Once the row has
    /// left, the paywall's field is read and may take the focus again.
    func testATaskClosingTheRowTakesItsFieldAwayOnTheFirstFrameOfItsLeaving() async throws {
        let run = try Fades(folder: "fade-stack-input")
        do {
            await run.start()
            let paywall = try await run.page()
            _ = try await run.player(paywall)
            let opened = await run.frame()
            XCTAssertEqual(opened.islands[paywall]?.map(\.focus), [.open])

            let tapped = try await run.tap("Have a promo code", on: paywall)
            let promo = try await run.top()
            XCTAssertTrue(tapped.stepping.contains(paywall), "the promo code's fade did not begin in the tap's frame")
            let fading = try XCTUnwrap(tapped.islands[paywall], "the frame read no islands: \(tapped.islands)")
            XCTAssertEqual(fading.map(\.shown), [promo], "the frame that mounts the row reads the paywall's field")
            XCTAssertTrue(fading.allSatisfy { $0.focus == .kept },
                          "a field of a page mid-step may take the focus: \(fading.map(\.focus))")
            _ = try await run.untilStill(paywall)
            let arrived = await run.frame()
            let reads = try XCTUnwrap(arrived.islands[paywall], "the frame read no islands: \(arrived.islands)")
            XCTAssertEqual(reads.map(\.shown), [promo])
            XCTAssertEqual(reads.map(\.focus), [.open], "the page at rest keeps its fields from the focus")
            let code = try XCTUnwrap(reads.last)

            let sent = await run.edge.control(.change("SPRING"), field: code.island.field, on: promo,
                                              now: run.advance())
            XCTAssertEqual(sent, .delivered)
            let written = await run.edge.log.count
            var leaving: PrimerMachineFrame?
            for _ in 0..<60 {
                let frame = await run.frame()
                if frame.islands[paywall]?.map(\.shown) != [promo] {
                    leaving = frame
                    break
                }
            }
            let first = try XCTUnwrap(leaving, "the task did not close the promo code within a second")
            XCTAssertNil(first.islands[paywall], "a field is read as the promo code begins to leave")
            XCTAssertTrue(first.stepping.contains(paywall), "the promo code's leaving did not begin")
            let since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [.rowAsleep(paywall, false), .rowPhase(promo, .exiting, held: true),
                                   .rowStepBegan(paywall)],
                           "the frame that ended the row's focus is not the first of its leaving")
            let applied = try await run.edge.slot("applied")
            XCTAssertEqual(applied, .text("SPRING"), "the task did not apply the season's code")

            _ = try await run.untilStill(paywall)
            let after = await run.frame()
            XCTAssertEqual(after.islands[paywall]?.map(\.focus), [.open])
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// The same story on a Screen in a window, with the Promo code field
    /// focused and SPRING still being composed in it, as an input method
    /// that spells a word before committing it holds it. The field keeps
    /// the keyboard while the row is at rest, and on the frame the task's
    /// pop begins the row's leaving, before the row has left, the field is
    /// taken away and gives up the keyboard: the keyboard goes as the fade
    /// begins.
    ///
    /// Ending the editing commits the marked text, and the commit is an
    /// edit for the leaving row like any other, so the edge drops it and
    /// records it as dropped. With no app to dispatch UIKit's actions, the
    /// check sends the change UIKit sends for the commit itself, as the
    /// field suites do (`Typing.commit`).
    @MainActor
    func testATaskClosingTheRowTakesTheKeyboardFromItsFieldAsItsLeavingBegins() async throws {
        let run = try Fades(folder: "fade-stack-input")
        let loop = PrimerMachineScreenLoop(edge: run.edge, clock: { run.advance() })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        var field: PrimerMachineIslandField?
        do {
            await run.start()
            let paywall = try await run.page()
            _ = try await run.player(paywall)
            _ = await run.frame()
            _ = try await run.tap("Have a promo code", on: paywall)
            let promo = try await run.top()
            _ = try await run.untilStill(paywall)
            let arrived = await run.frame()
            let stack = await run.edge.stack
            let presented = try XCTUnwrap(stack.first { $0.shown == paywall }, "the paywall is not shown")
            let controller = PrimerMachineScreenViewController(presenting: presented, loop: loop)
            window.rootViewController = controller
            window.isHidden = false
            controller.view.setNeedsLayout()
            window.layoutIfNeeded()
            let reads = try XCTUnwrap(arrived.islands[paywall], "the frame read no islands: \(arrived.islands)")
            controller.placeFields(reads, covered: arrived.covered[paywall] ?? [])
            let code = try XCTUnwrap(reads.last)
            XCTAssertEqual(code.shown, promo)
            let typing = try XCTUnwrap(controller.field(for: code.island.box), "no field over the promo code")
            field = typing
            try Typing.focus(typing)
            try Typing.mark("SPRING", in: typing)
            await typing.editsDelivered()
            let typed = try await run.edge.slot("code")
            XCTAssertEqual(typed, .text("SPRING"), "the composed text did not reach the row")

            let written = await run.edge.log.count
            var leaving: PrimerMachineFrame?
            for _ in 0..<60 {
                let frame = await run.frame()
                controller.placeFields(frame.islands[paywall] ?? [], covered: frame.covered[paywall] ?? [])
                if frame.islands[paywall] == nil {
                    leaving = frame
                    break
                }
                XCTAssertTrue(typing.isFirstResponder, "the field gave up the keyboard before its row began to leave")
            }
            let first = try XCTUnwrap(leaving, "the task did not close the promo code within a second")
            XCTAssertTrue(first.stepping.contains(paywall), "the promo code's leaving did not begin")
            XCTAssertFalse(typing.isFirstResponder, "the keyboard stayed up as the row began to leave")
            XCTAssertNil(controller.field(for: code.island.box), "the leaving row's field is still placed")
            // Committing marked text when a field resigns is UIKit's, done by
            // the keyboard's input system, which a bare window in the unit
            // bundle does not have, so the field's marked range is not
            // asserted here; the commit is sent by hand below.
            let calls = await run.rowCalls(since: written)
            XCTAssertTrue(calls.contains(.rowPhase(promo, .exiting, held: true)), "the leaving has not begun: \(calls)")
            XCTAssertFalse(calls.contains(.rowLeft(promo)), "the keyboard went only once the row had left")

            typing.editingChanged()
            await typing.editsDelivered()
            let since = await Array(run.edge.log.dropFirst(written))
            XCTAssertTrue(since.contains(.droppedControl(promo)), "the commit was not dropped: \(since)")
            XCTAssertFalse(since.contains(.control(promo, .change)), "the commit was sent to the leaving row")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            loop.stop()
            window.isHidden = true
            try await run.close()
        } catch {
            field?.resignFirstResponder()
            loop.stop()
            window.isHidden = true
            try? await run.close()
            throw error
        }
    }

    /// The paywall's Email field, with the engine told that the platform's
    /// fields are placed, under the team's offer. While Email is the page's
    /// island the engine draws its box alone, so the typed address is not
    /// in the engine's drawing. The frames before the offer's round keep
    /// the field; the frame whose round mounts the offer, its opacity at
    /// 0, reads no field, and the engine draws the address there. Not now
    /// fades the offer out: no frame reads a field until the one that tells
    /// it left, whose round gives the paywall its field back, with the
    /// address, free to take the focus, and the engine draws the box alone
    /// again.
    ///
    /// Oracle: the header's ISLANDS (an island's engine copy draws as its
    /// box alone while `platform_controls` is told, and every other input's
    /// draws its text; the round that mounts an arriving row takes the
    /// islands of the row beneath, and the row beneath gets them back in
    /// the round that removes the row that left), and the fixture's address
    /// read by text recognition.
    func testAFieldUnderAnArrivingRowIsTheEnginesUntilTheRowHasLeft() async throws {
        let run = try Fades(folder: "fade-stack-input")
        var environment = PrimerMachineEnvironment(dark: false, textSize: 17)
        environment.platformControls = true
        do {
            await run.edge.environment(environment, now: run.now)
            await run.start()
            let paywall = try await run.page()
            _ = try await run.player(paywall)
            let first = await run.frame()
            let email = try XCTUnwrap(first.islands[paywall]?.first, "the frame read no islands: \(first.islands)")
            let sent = await run.edge.control(.change(Self.workAddress), field: email.island.field, on: paywall,
                                              now: run.advance())
            XCTAssertEqual(sent, .delivered)
            let typed = await run.frame()
            XCTAssertEqual(typed.islands[paywall]?.map(\.text), [Self.workAddress])
            let placed = try await run.look(paywall, name: "email-placed", framed: false)
            XCTAssertFalse(placed.text.contains("mossbank"),
                           "the engine draws the address while the field is placed: \(placed.text)")

            var mounting: PrimerMachineFrame?
            for _ in 0..<90 {
                let frame = await run.frame()
                if frame.stepping.contains(paywall) {
                    mounting = frame
                    break
                }
                XCTAssertEqual(frame.islands[paywall]?.map(\.shown), [paywall],
                               "the field went before the round that mounts the offer")
            }
            let arriving = try XCTUnwrap(mounting, "the team's offer did not arrive within a second and a half")
            let stack = await run.edge.stack
            XCTAssertEqual(stack.map(\.route), ["paywall", "team"])
            let team = try await run.top()
            XCTAssertNil(arriving.islands[paywall], "a field is read in the frame that mounts the offer")
            let swapped = try await run.look(paywall, name: "team-mounted", framed: false)
            XCTAssertTrue(swapped.text.contains("mossbank"),
                          "the engine does not draw the address as the offer arrives: \(swapped.text)")
            _ = try await run.untilStill(paywall)
            let rest = await run.frame()
            XCTAssertNil(rest.islands[paywall], "a field is read under the offer at rest")

            let leaving = try await run.tap("Not now", on: paywall)
            XCTAssertTrue(leaving.stepping.contains(paywall), "the offer's leaving did not begin")
            XCTAssertNil(leaving.islands[paywall], "a field is read as the offer begins to leave")
            let back = try await run.untilLeft(team, in: paywall)
            let reads = try XCTUnwrap(back.islands[paywall], "the frame that removes the offer read no islands")
            XCTAssertEqual(reads.map(\.shown), [paywall])
            XCTAssertEqual(reads.map(\.text), [Self.workAddress])
            XCTAssertEqual(reads.map(\.focus), [.open])
            let returned = try await run.look(paywall, name: "email-returned", framed: false)
            XCTAssertFalse(returned.text.contains("mossbank"),
                           "the engine still draws the address once the field is back: \(returned.text)")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// "Join with a team invite" pushes the promo code and then the team's
    /// offer over the paywall in one step. Both are mounted in one pass:
    /// the promo code, beneath, is written idle, holding nothing, and the
    /// offer entering in the tap's frame, before the round that mounts
    /// them, and the promo code is put to sleep before the offer's fade
    /// begins. So no frame, the tap's, the fade's or the rest's, reads a
    /// field: the offer has none, and the promo code is never the top of
    /// the page. Not now fades the offer out, and the Promo code field is
    /// read first in the frame that tells the offer it left.
    ///
    /// Oracle: the header's several rows arriving in one action (every row
    /// but the top one cuts, and is put to sleep before the step begins)
    /// and ISLANDS (the top is the row mounted last; the round that mounts
    /// an arriving row takes the islands of the row beneath; the row
    /// beneath gets its islands back in the round that removes the row that
    /// left).
    func testTwoRowsPushedInOneStepMountTogetherSoTheMiddleOneNeverHasAField() async throws {
        let run = try Fades(folder: "fade-stack-input")
        do {
            await run.start()
            let paywall = try await run.page()
            _ = try await run.player(paywall)
            _ = await run.frame()
            let written = await run.edge.log.count
            let tapped = try await run.tap("Join with a team invite", on: paywall)
            let stack = await run.edge.stack
            XCTAssertEqual(stack.map(\.route), ["paywall", "promo", "team"])
            let (promo, team) = (stack[1].shown, stack[2].shown)
            let since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowPhase(promo, .idle, held: false), .rowPhase(team, .entering, held: true),
                .rowAsleep(promo, true), .rowStepBegan(team),
            ], "the two rows were not mounted in one pass")
            XCTAssertTrue(tapped.stepping.contains(paywall), "the offer's fade did not begin in the tap's frame")
            XCTAssertNil(tapped.islands[paywall], "a field is read in the frame that mounts the two rows")
            for _ in 0..<240 {
                let frame = await run.frame()
                XCTAssertNil(frame.islands[paywall], "a field is read while the offer fades in")
                if !frame.stepping.contains(paywall) { break }
            }
            let rest = await run.frame()
            XCTAssertFalse(rest.stepping.contains(paywall), "the offer's fade did not end")
            XCTAssertNil(rest.islands[paywall], "a field is read under the offer at rest")

            _ = try await run.tap("Not now", on: paywall)
            let back = try await run.untilLeft(team, in: paywall)
            let reads = try XCTUnwrap(back.islands[paywall], "the frame that removes the offer read no islands")
            XCTAssertEqual(reads.map(\.shown), [promo], "the promo code is not the top once the offer has left")
            XCTAssertEqual(reads.map(\.focus), [.open])
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// Each frame says which presentations of the page a row is drawn
    /// over, as its islands are read. The team's offer arriving by its
    /// task: nothing is covered until the frame whose round mounts the
    /// offer, then the paywall is, at rest and while the offer leaves, and
    /// nothing again in the frame that removes it. A team invite then pushes
    /// the promo code and the offer in one step: both the paywall and the
    /// promo code are covered from the tap's frame, and once the offer has
    /// left, the paywall alone, beneath the promo code. In every frame a
    /// covered presentation has no island read.
    ///
    /// Oracle: the header's ISLANDS (only the top of a page has islands; the
    /// top is the bottom entry with no row over it, otherwise the row
    /// mounted last while it is not leaving; the round that mounts a row
    /// takes the islands of the row beneath, which gets them back in the
    /// round that removes the row that left) and the fixture's story.
    func testEachFrameSaysWhichPresentationsOfThePageARowIsOver() async throws {
        let run = try Fades(folder: "fade-stack-input")
        do {
            await run.start()
            let paywall = try await run.page()
            _ = try await run.player(paywall)
            let first = await run.frame()
            XCTAssertNil(first.covered[paywall], "a presentation is covered with no row over the paywall")
            let email = try XCTUnwrap(first.islands[paywall]?.first, "the frame read no islands: \(first.islands)")
            let sent = await run.edge.control(.change(Self.workAddress), field: email.island.field, on: paywall,
                                              now: run.advance())
            XCTAssertEqual(sent, .delivered)

            var mounting: PrimerMachineFrame?
            for _ in 0..<90 {
                let frame = await run.frame()
                if frame.stepping.contains(paywall) {
                    mounting = frame
                    break
                }
                XCTAssertNil(frame.covered[paywall], "the paywall is covered before the round that mounts the offer")
            }
            let arriving = try XCTUnwrap(mounting, "the team's offer did not arrive within a second and a half")
            let team = try await run.top()
            XCTAssertEqual(arriving.covered[paywall], [paywall], "the frame that mounts the offer")
            _ = try await run.untilStill(paywall)
            let rest = await run.frame()
            XCTAssertEqual(rest.covered[paywall], [paywall], "the offer at rest")
            let leaving = try await run.tap("Not now", on: paywall)
            XCTAssertEqual(leaving.covered[paywall], [paywall], "the offer's leaving begun")
            let back = try await run.untilLeft(team, in: paywall)
            XCTAssertNil(back.covered[paywall], "the frame that removes the offer")
            XCTAssertEqual(back.islands[paywall]?.map(\.shown), [paywall])

            let tapped = try await run.tap("Join with a team invite", on: paywall)
            let stack = await run.edge.stack
            XCTAssertEqual(stack.map(\.route), ["paywall", "promo", "team"])
            let (promo, invited) = (stack[1].shown, stack[2].shown)
            XCTAssertEqual(tapped.covered[paywall], [paywall, promo], "the frame that mounts the two rows")
            XCTAssertNil(tapped.islands[paywall])
            _ = try await run.untilStill(paywall)
            _ = try await run.tap("Not now", on: paywall)
            let promoTop = try await run.untilLeft(invited, in: paywall)
            XCTAssertEqual(promoTop.covered[paywall], [paywall], "the promo code on top once the offer has left")
            XCTAssertEqual(promoTop.islands[paywall]?.map(\.shown), [promo])
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// The team's story on a Screen in a window, with the Email field
    /// focused and the address's last letter still being composed in it.
    /// The field keeps the keyboard until the frame whose round mounts the
    /// offer, where it is taken away and gives the keyboard up. Its commit
    /// is an edit for the paywall, still shown beneath the offer, so the
    /// edge hears it. Not now: in the frame that tells the offer it left,
    /// the Email field is placed again, holding the address, and takes the
    /// keyboard back, since nothing else has it.
    ///
    /// Ending the editing commits the marked text; with no app to dispatch
    /// UIKit's actions, the check sends the change UIKit sends for the
    /// commit itself, as the field suites do (`Typing.commit`).
    ///
    /// Oracle: the header's ISLANDS and `primer_machine_control` (an edit for
    /// an input of a presentation still shown beneath the top of its page
    /// is heard), and the coordinator's rulings 1 and 4 on UNIV-7573.
    @MainActor
    func testAFieldARowCoversCommitsAsItGoesAndTakesTheKeyboardBackOnceTheRowHasLeft() async throws {
        let run = try Fades(folder: "fade-stack-input")
        let loop = PrimerMachineScreenLoop(edge: run.edge, clock: { run.advance() })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        var focused: PrimerMachineIslandField?
        do {
            await run.start()
            let paywall = try await run.page()
            _ = try await run.player(paywall)
            let opened = await run.frame()
            let stack = await run.edge.stack
            let presented = try XCTUnwrap(stack.first { $0.shown == paywall }, "the paywall is not shown")
            let controller = PrimerMachineScreenViewController(presenting: presented, loop: loop)
            window.rootViewController = controller
            window.isHidden = false
            controller.view.setNeedsLayout()
            window.layoutIfNeeded()
            let reads = try XCTUnwrap(opened.islands[paywall], "the frame read no islands: \(opened.islands)")
            controller.placeFields(reads, covered: opened.covered[paywall] ?? [])
            let email = try XCTUnwrap(reads.first)
            let typing = try XCTUnwrap(controller.field(for: email.island.box), "no field over Email")
            focused = typing
            try Typing.focus(typing)
            Typing.type("ada@mossbank.co", in: typing)
            try Typing.mark("m", in: typing)
            await typing.editsDelivered()
            let typed = try await run.edge.slot("email")
            XCTAssertEqual(typed, .text(Self.workAddress), "the composed address did not reach the paywall")

            let written = await run.edge.log.count
            var mounting: PrimerMachineFrame?
            for _ in 0..<90 {
                let frame = await run.frame()
                controller.placeFields(frame.islands[paywall] ?? [], covered: frame.covered[paywall] ?? [])
                if frame.stepping.contains(paywall) {
                    mounting = frame
                    break
                }
                XCTAssertTrue(typing.isFirstResponder, "the field gave up the keyboard before the offer arrived")
            }
            let arriving = try XCTUnwrap(mounting, "the team's offer did not arrive within a second and a half")
            XCTAssertNil(arriving.islands[paywall], "a field is read in the frame that mounts the offer")
            XCTAssertFalse(typing.isFirstResponder, "the keyboard stayed up as the offer arrived")
            XCTAssertNil(controller.field(for: email.island.box), "the covered field is still placed")
            let team = try await run.top()

            typing.editingChanged()
            await typing.editsDelivered()
            let since = await Array(run.edge.log.dropFirst(written))
            XCTAssertTrue(since.contains(.control(paywall, .change)), "the commit was not heard: \(since)")
            XCTAssertFalse(since.contains(.droppedControl(paywall)), "the commit was dropped: \(since)")

            _ = try await run.untilStill(paywall)
            _ = try await run.tap("Not now", on: paywall)
            let back = try await run.untilLeft(team, in: paywall)
            controller.placeFields(back.islands[paywall] ?? [], covered: back.covered[paywall] ?? [])
            let returned = try XCTUnwrap(controller.field(for: email.island.box), "Email is not placed again")
            focused = returned
            XCTAssertEqual(returned.text, Self.workAddress)
            XCTAssertTrue(returned.isFirstResponder, "Email did not take the keyboard back once the offer had left")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            returned.resignFirstResponder()
            loop.stop()
            window.isHidden = true
            try await run.close()
        } catch {
            focused?.resignFirstResponder()
            loop.stop()
            window.isHidden = true
            try? await run.close()
            throw error
        }
    }

    /// The address at Mossbank, whose team the fixture's task offers.
    private static let workAddress = "ada@mossbank.com"
}

extension Fades {
    /// Frames until the edge tells `row` it has left the native page
    /// `page`: the frame that tells it, whose round removes the row. Every
    /// frame before it reads no field on the page, since a leaving row has
    /// none and the row beneath has none while the leaving row is drawn
    /// over it (`primer_machine.h`, ISLANDS). Fails past four seconds of
    /// frames.
    func untilLeft(_ row: PrimerMachineShown, in page: PrimerMachineShown) async throws -> PrimerMachineFrame {
        for _ in 0..<240 {
            let written = await edge.log.count
            let frame = await frame()
            let fault = await edge.fault
            XCTAssertNil(fault, "a frame faulted")
            if await rowCalls(since: written).contains(.rowLeft(row)) { return frame }
            XCTAssertNil(frame.islands[page], "a field is read while row \(row.instance) is drawn over the page")
        }
        throw Unended(page: page)
    }
}
#endif
