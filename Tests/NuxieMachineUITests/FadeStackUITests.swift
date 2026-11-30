import UIKit
import XCTest

/// The machine suite's `fade-stack` in the runtime host app, driven by the
/// Nux machine. The host launches with
/// `--nuxie-machine-paywall --nuxie-machine-fade-stack`; "Finish onboarding"
/// starts a record with `onboarding_completed`, which opens `welcome`, a
/// cover. Continue fades `goal` in inside the cover's page, and its Back
/// fades it out; See plans opens `plans`, a sheet that rests at its
/// content's height, inside which Yearly details fades in `details`, a
/// taller row.
///
/// The oracle is the fixture's rows as written, read as the machine's
/// header says a host plays a step inside a page: the arriving row's phase
/// write is held when it fades, its step ends when the row says it has
/// entered, and the row beneath sleeps; leaving, the row beneath wakes and
/// the leaving row is told left. The host shows each of those calls
/// (`nuxie-machine-row-steps`), what the session is told for Reduce Motion
/// (`nuxie-machine-reduce-motion`), and each environment it took
/// (`nuxie-machine-environments`). Screenshots are kept.
final class FadeStackUITests: XCTestCase {
    // Oracle for the words: `Fixtures/fade-stack/pages.nux` as written.
    private static let welcomeTitle = "Ten quiet minutes, every day."
    private static let goalTitle = "What brings you here?"

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    /// Scenario (a): Goal fades in over Welcome inside the cover's one
    /// Screen, then fades back out, each step ended by the row and not by
    /// the watchdog.
    func testAFadeRowArrivesAndLeavesInsideTheCover() throws {
        let app = launch()
        let next = app.buttons["Continue"]
        XCTAssertTrue(next.waitForExistence(timeout: 30), app.debugDescription)
        let cover = try settled(screen(holding: "Continue", app))
        XCTAssertEqual(cover.height, app.frame.height, "welcome is not a cover: \(cover) in \(app.frame)")
        keep("fade-1-welcome", app)

        next.tap()
        let back = app.buttons["Back"]
        XCTAssertTrue(back.waitForExistence(timeout: 10), app.debugDescription)
        waitUntilGone(next, "Goal did not take Welcome's place")
        let steps = try rowSteps(app, containing: ["entering held", "asleep"])
        XCTAssertFalse(steps.contains("watchdog"), "the watchdog ended the fade: \(steps)")
        XCTAssertEqual(try settled(screen(holding: "Back", app)), cover, "the fade row is not drawn in the cover")
        XCTAssertEqual(screens(app), 1, "the fade row has a Screen of its own: \(app.debugDescription)")
        keep("fade-2-goal", app)

        back.tap()
        XCTAssertTrue(next.waitForExistence(timeout: 10), app.debugDescription)
        waitUntilGone(back, "Back did not fade Goal out")
        let after = try rowSteps(app, containing: ["exiting held", "awake", "left"])
        XCTAssertFalse(after.contains("watchdog"), "the watchdog ended the fade: \(after)")
        keep("fade-3-welcome-again", app)
    }

    /// Scenario (a) with a `none` row: over Goal, Sleep better cuts the
    /// Note in with no fade, and its Done cuts it away, leaving Goal as it
    /// was. Neither phase write is held, so neither step waits.
    func testANoneRowCutsInAndOutInsideTheCover() throws {
        let app = launch()
        let next = app.buttons["Continue"]
        XCTAssertTrue(next.waitForExistence(timeout: 30), app.debugDescription)
        let cover = try settled(screen(holding: "Continue", app))
        next.tap()
        let skip = app.buttons["Sleep better"]
        XCTAssertTrue(skip.waitForExistence(timeout: 10), app.debugDescription)
        _ = try rowSteps(app, containing: ["entering held", "asleep"])
        keep("none-1-goal", app)

        skip.tap()
        let done = app.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 10), app.debugDescription)
        waitUntilGone(skip, "the Note did not take Goal's place")
        let steps = try rowSteps(app, containing: ["entering unheld"])
        XCTAssertEqual(try settled(screen(holding: "Done", app)), cover, "the none row is not drawn in the cover")
        XCTAssertEqual(screens(app), 1, "the none row has a Screen of its own: \(app.debugDescription)")
        XCTAssertFalse(steps.contains("watchdog"), "a none row waited on its watchdog: \(steps)")
        keep("none-2-note", app)

        done.tap()
        XCTAssertTrue(skip.waitForExistence(timeout: 10), app.debugDescription)
        waitUntilGone(done, "Done did not take the Note away")
        let after = try rowSteps(app, containing: ["exiting unheld", "left"])
        XCTAssertFalse(after.contains("watchdog"), "a none row waited on its watchdog: \(after)")
        XCTAssertTrue(app.staticTexts[Self.goalTitle].exists, "Goal is not there as it was: \(app.debugDescription)")
        keep("none-3-goal-again", app)
    }

    /// With Reduce Motion told on from the launch, the fade still plays:
    /// Goal's phase write is still held, its step is still a row step that
    /// ends by the row, and no step between two rows plays. The host stands
    /// in for the phone's setting with `--nuxie-machine-reduce-motion on`,
    /// so the device's own setting is never changed or read.
    ///
    /// Oracle: nuxie-dev `plans/nux-motion-plan.md` line 158 and the
    /// 2026-11-29 ruling it records, that a `fade` stays a fade under
    /// Reduce Motion, so no reduced-motion input exists for one. The session
    /// is told Reduce Motion, as `nuxie-machine-environments` shows. The
    /// test does not pin how long the fade lasts.
    func testAFadeStillPlaysWithReduceMotionToldOn() throws {
        let app = launch(["--nuxie-machine-reduce-motion", "on"])
        let reduceMotion = app.descendants(matching: .any)["nuxie-machine-reduce-motion"]
        XCTAssertTrue(reduceMotion.waitForExistence(timeout: 20), "the host does not show Reduce Motion")
        _ = try label("nuxie-machine-environments", app, containing: ["reduced"])
        XCTAssertEqual(reduceMotion.label, "on", "the host does not tell the session to reduce motion")
        let next = app.buttons["Continue"]
        XCTAssertTrue(next.waitForExistence(timeout: 30), app.debugDescription)
        next.tap()
        XCTAssertTrue(app.buttons["Back"].waitForExistence(timeout: 10), app.debugDescription)
        let steps = try rowSteps(app, containing: ["entering held", "began", "asleep"])
        XCTAssertFalse(steps.contains("entering unheld"), "the fade did not play with Reduce Motion on: \(steps)")
        XCTAssertFalse(steps.contains("between"), "a step between two rows played for a fade: \(steps)")
        XCTAssertFalse(steps.contains("watchdog"), "the watchdog ended the fade: \(steps)")
        keep("fade-reduce-motion-goal", app)
    }

    /// Once Goal has arrived, the screen reader reads only the row on top:
    /// Welcome's words, asleep beneath it, are not in the tree.
    func testTheScreenReaderReadsOnlyTheRowOnTop() throws {
        let app = launch()
        let next = app.buttons["Continue"]
        XCTAssertTrue(next.waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertTrue(app.staticTexts[Self.welcomeTitle].exists, "Welcome's title is not read: \(app.debugDescription)")
        next.tap()
        XCTAssertTrue(app.staticTexts[Self.goalTitle].waitForExistence(timeout: 10), app.debugDescription)
        _ = try rowSteps(app, containing: ["asleep"])
        waitUntilGone(app.staticTexts[Self.welcomeTitle], "the row beneath is still read")
        XCTAssertFalse(app.buttons["Continue"].exists, "the row beneath's button is still read")
        XCTAssertFalse(app.buttons["See plans"].exists, "the row beneath's button is still read")
        keep("fade-reader-goal", app)
    }

    /// A sheet that rests at its content's height takes the taller row's
    /// height once Details has faded in, and its own again once Details has
    /// left.
    func testAFitContentSheetTakesTheHeightOfTheRowOnTop() throws {
        let app = launch()
        let plans = app.buttons["See plans"]
        XCTAssertTrue(plans.waitForExistence(timeout: 30), app.debugDescription)
        plans.tap()
        let details = app.buttons["Yearly details"]
        XCTAssertTrue(details.waitForExistence(timeout: 10), app.debugDescription)
        let alone = try sheetNow(app, other: nil, kept: "fade-segment-plans")
        XCTAssertGreaterThan(alone.minY, 0, "plans is not a sheet: \(alone)")
        keep("fade-sheet-1-plans", app)

        details.tap()
        let close = app.buttons["Back to plans"]
        XCTAssertTrue(close.waitForExistence(timeout: 10), app.debugDescription)
        let taller = try sheetNow(app, other: alone, kept: "fade-segment-details")
        XCTAssertGreaterThan(taller.height, alone.height + 120, "the sheet did not take Details' height")
        XCTAssertEqual(taller.maxY, alone.maxY, accuracy: 0.5, "the sheet left the bottom of the screen")
        keep("fade-sheet-2-details", app)

        close.tap()
        XCTAssertTrue(details.waitForExistence(timeout: 10), app.debugDescription)
        let again = try sheetNow(app, other: taller, kept: "fade-segment-plans-again")
        XCTAssertEqual(again.height, alone.height, accuracy: 0.5, "the sheet did not take Plans' height again")
        keep("fade-sheet-3-plans-again", app)
    }

    // MARK: Driving the host

    private func launch(_ more: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--nuxie-machine-paywall", "--nuxie-machine-fade-stack"] + more
        app.launch()
        let finish = app.buttons["nuxie-machine-finish-onboarding"]
        XCTAssertTrue(finish.waitForExistence(timeout: 20), app.debugDescription)
        finish.tap()
        return app
    }

    /// The host's list of row step calls once it holds every one of
    /// `parts` and two readings a moment apart agree.
    private func rowSteps(_ app: XCUIApplication, containing parts: [String]) throws -> String {
        try label("nuxie-machine-row-steps", app, containing: parts)
    }

    /// The label of the host's element `identifier` once it holds every one
    /// of `parts` and two readings a moment apart agree.
    private func label(_ identifier: String, _ app: XCUIApplication, containing parts: [String]) throws -> String {
        let shown = app.descendants(matching: .any)[identifier]
        XCTAssertTrue(shown.waitForExistence(timeout: 10), "the host does not show \(identifier)")
        let deadline = Date().addingTimeInterval(20)
        var last = ""
        while Date() < deadline {
            let text = shown.label
            if text == last, parts.allSatisfy(text.contains) {
                let note = XCTAttachment(string: text)
                note.name = identifier.replacingOccurrences(of: "nuxie-machine-", with: "")
                note.lifetime = .keepAlways
                add(note)
                return text
            }
            last = text
            Thread.sleep(forTimeInterval: 0.6)
        }
        throw Unread(what: "\(identifier) holding \(parts)", last: last)
    }

    /// The top segment's frame in its window, as the host reads it
    /// (`nuxie-machine-segment`), once it differs from `other` and two
    /// readings a moment apart agree; kept as the text attachment `name`.
    private func sheetNow(_ app: XCUIApplication, other: CGRect?, kept name: String) throws -> CGRect {
        let shown = app.descendants(matching: .any)["nuxie-machine-segment"]
        XCTAssertTrue(shown.waitForExistence(timeout: 10), "the host does not show the segment")
        let deadline = Date().addingTimeInterval(20)
        var last = ""
        while Date() < deadline {
            let text = shown.label
            let numbers = text.split(separator: " ").compactMap { Double($0) }
            if text == last, text.hasPrefix("segment "), numbers.count >= 4 {
                let frame = CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
                if frame != other {
                    let note = XCTAttachment(string: text)
                    note.name = name
                    note.lifetime = .keepAlways
                    add(note)
                    return frame
                }
            }
            last = text
            Thread.sleep(forTimeInterval: 0.6)
        }
        throw Unread(what: "the segment apart from \(String(describing: other))", last: last)
    }

    private struct Unread: Error {
        let what: String
        let last: String
    }

    /// How many Screens the host shows.
    private func screens(_ app: XCUIApplication) -> Int {
        app.descendants(matching: .any).matching(identifier: "nuxie-machine-screen").count
    }

    /// The Screen that holds the button `button`.
    private func screen(holding button: String, _ app: XCUIApplication) throws -> XCUIElement {
        let at = app.buttons[button].frame
        let screens = app.descendants(matching: .any).matching(identifier: "nuxie-machine-screen")
            .allElementsBoundByIndex
        return try XCTUnwrap(screens.first { $0.frame.contains(CGPoint(x: at.midX, y: at.midY)) },
                             "no Screen holds \(button): \(app.debugDescription)")
    }

    /// `element`'s frame once it has stopped moving.
    private func settled(_ element: XCUIElement) throws -> CGRect {
        var last = element.frame
        let deadline = Date().addingTimeInterval(10)
        repeat {
            Thread.sleep(forTimeInterval: 0.4)
            let now = element.frame
            if now == last { return now }
            last = now
        } while Date() < deadline
        throw Unsettled(frame: last)
    }

    private struct Unsettled: Error {
        let frame: CGRect
    }

    private func waitUntilGone(_ element: XCUIElement, _ message: String) {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 10), .completed, message)
    }

    /// A screenshot of the app, kept as `name`.
    private func keep(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
