import UIKit
import XCTest

/// The machine suite's `typing-sheet` in the runtime host app, driven by
/// the Nux machine, with real taps, drags and keys. The host launches with
/// `--nuxie-machine-paywall --nuxie-machine-typing-sheet`; "Finish
/// onboarding" starts a record with `onboarding_completed`, which opens
/// `home`, a cover holding the "Name" field, the name as text under it, and
/// "Write x", "Offer" and "Cover".
///
/// Each Nux `input` is a platform text field on a native island, found by
/// its label ("Name", "Code", "Low"). The oracle is the fixture as written
/// (`Fixtures/typing-sheet/`) and UIKit's own sheet, keyboard and cover:
///
/// - `plans` is a sheet resting at 320 points, medium and large. Focusing a
///   field in it raises it to large; when typing ends it goes back to where
///   it rested, unless the person moved it while typing (S9);
/// - a cover over a page takes its keyboard, and when the cover goes the
///   field that had it takes it back (S10);
/// - a write to a field's value while the Japanese keyboard composes in it
///   waits for the composition to end, and then wins (Q2);
/// - the "Low" field reaches past the sheet's edge at 320 points, and is
///   cut there (A14).
///
/// Where the sheet is comes from the host's `nuxie-machine-segment` line.
/// Screenshots are kept.
final class TypingSheetUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    /// S9. Focusing "Code" raises the sheet from 320 points to large; Done
    /// ends typing, and the sheet comes back to 320 points.
    func testFocusRaisesTheSheetAndItComesBackWhenTypingEnds() throws {
        let app = try launch()
        let resting = try openOffer(app)

        let code = app.textFields["Code"]
        code.tap()
        waitForKeyboard(app)
        waitUntil("Code did not take the focus") { self.isFocused(code) }
        let raised = try settledSheet(app)
        keep("s9-1-raised", app)
        XCTAssertLessThan(raised.minY, app.frame.height / 4, "focus did not raise the sheet to large: \(raised)")
        XCTAssertGreaterThan(raised.height, resting.height + 100, "focus did not raise the sheet: it rested at "
                             + "\(resting) and is at \(raised)")

        try done(app)
        waitUntil("the keyboard did not go down") { !app.keyboards.firstMatch.exists }
        let back = try settledSheet(app)
        keep("s9-2-back", app)
        XCTAssertEqual(back.minY, resting.minY, accuracy: 0.5, "the sheet did not come back: it rested at "
                       + "\(resting) and is at \(back)")
        XCTAssertEqual(back.height, resting.height, accuracy: 0.5, "the sheet did not come back: it rested at "
                       + "\(resting) and is at \(back)")
    }

    /// S9. Focusing "Code" raises the sheet to large; the person drags it
    /// down to medium while typing, then taps Done. The sheet stays at
    /// medium, where she put it, and does not go back to 320 points.
    func testADraggedSheetStaysWhereItWasPut() throws {
        let app = try launch()
        let resting = try openOffer(app)

        let code = app.textFields["Code"]
        code.tap()
        waitForKeyboard(app)
        let raised = try settledSheet(app)
        XCTAssertLessThan(raised.minY, app.frame.height / 4, "focus did not raise the sheet to large: \(raised)")

        // The sheet shows no grabber, so the drag starts on the sheet's top
        // band, right of the field, and ends with the sheet's top at the
        // middle of the screen, nearer medium than large or 320 points.
        let from = CGPoint(x: raised.maxX - 30, y: raised.minY + 12)
        drag(app, from: from, to: CGPoint(x: from.x, y: app.frame.height / 2 + 12))
        let moved = try settledSheet(app)
        keep("s9-3-dragged", app)
        XCTAssertGreaterThan(moved.minY, app.frame.height / 4, "the drag did not take the sheet down from large: "
                             + "\(moved)")
        XCTAssertGreaterThan(moved.height, resting.height + 20, "the drag took the sheet to 320 points, not "
                             + "medium: it rested at \(resting) and is at \(moved)")

        try done(app)
        waitUntil("the keyboard did not go down") { !app.keyboards.firstMatch.exists }
        let after = try settledSheet(app)
        keep("s9-4-stayed", app)
        XCTAssertEqual(after.minY, moved.minY, accuracy: 0.5, "the sheet did not stay where it was put: it was "
                       + "dragged to \(moved) and is at \(after)")
        XCTAssertEqual(after.height, moved.height, accuracy: 0.5, "the sheet did not stay where it was put: it "
                       + "was dragged to \(moved) and is at \(after)")
        XCTAssertGreaterThan(after.height, resting.height + 20, "the sheet went back to 320 points: \(after)")
    }

    /// S10. "Name" has the keyboard; "Cover" opens a cover over home, and
    /// the keyboard goes with "Name"'s focus. "Close" takes the cover away,
    /// and "Name" takes the focus and the keyboard back.
    func testCoveringAPageLowersItsKeyboardAndItComesBack() throws {
        let app = try launch()
        let name = app.textFields["Name"]
        name.tap()
        waitForKeyboard(app)
        waitUntil("Name did not take the focus") { self.isFocused(name) }
        keep("s10-1-typing", app)

        app.buttons["Cover"].tap()
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10), app.debugDescription)
        waitUntil("the cover did not lower the keyboard") { !app.keyboards.firstMatch.exists }
        XCTAssertFalse(isFocused(name), "Name kept the focus under the cover")
        keep("s10-2-covered", app)

        close.tap()
        waitUntilGone(close, "Close did not take the cover away")
        waitUntil("Name did not take the focus back") { self.isFocused(name) }
        waitForKeyboard(app)
        keep("s10-3-back", app)
    }

    /// Q2. With the Japanese Romaji keyboard, n, i, h, o compose "にほ",
    /// still marked, and the name under the field follows it. "Write x"
    /// sets the name to "x" while it composes: the text under the field
    /// reads "x", and the field keeps "にほ", marked, holding the write.
    /// The keyboard's confirm key ends the composition, and the held write
    /// wins: the field and the text under it both read "x".
    func testJapaneseCompositionFollowsTheBoundValueAndAHeldWriteWaits() throws {
        addTheJapaneseRomajiKeyboard()
        let app = try launch()
        let name = app.textFields["Name"]
        name.tap()
        waitForKeyboard(app)
        switchToJapanese(app)
        for key in ["n", "i", "h", "o"] {
            let button = app.keys[key]
            XCTAssertTrue(button.waitForExistence(timeout: 5), "the Japanese Romaji key \(key) is not there")
            button.tap()
        }
        waitUntil("the field does not read にほ: \(String(describing: name.value))") {
            name.value as? String == "にほ"
        }
        XCTAssertTrue(confirmKey(app).waitForExistence(timeout: 5),
                      "the keyboard shows no confirm key, so にほ is not marked: \(app.keyboards.firstMatch.debugDescription)")
        waitUntil("the text under the field does not read にほ") { self.shows("にほ", app) }
        keep("q2-1-composing", app)

        app.buttons["Write x"].tap()
        waitUntil("the text under the field does not read x") { self.shows("x", app) }
        XCTAssertEqual(name.value as? String, "にほ", "the write did not wait for the composition")
        XCTAssertTrue(confirmKey(app).exists, "the write ended the composition")
        XCTAssertTrue(isFocused(name), "Write x took the focus from Name")
        keep("q2-2-held", app)

        confirmKey(app).tap()
        waitUntil("the held write did not win: the field reads \(String(describing: name.value))") {
            name.value as? String == "x"
        }
        XCTAssertTrue(shows("x", app), "the text under the field does not read x")
        XCTAssertFalse(shows("にほ", app), "the committed にほ reached the name")
        keep("q2-3-committed", app)
    }

    /// A14. At 320 points, "Low" starts inside the sheet and reaches past
    /// its bottom edge, where it is cut. A tap on its part inside the sheet
    /// focuses it.
    func testAFieldPartlyPastTheSheetsEdgeIsCutThere() throws {
        let app = try launch()
        let sheet = try openOffer(app)
        let low = app.textFields["Low"]
        XCTAssertTrue(low.waitForExistence(timeout: 10), app.debugDescription)
        let field = low.frame
        XCTAssertLessThan(field.minY, sheet.maxY, "Low starts below the sheet: \(field) in \(sheet)")
        XCTAssertGreaterThan(field.maxY, sheet.maxY, "Low does not reach past the sheet's edge: \(field) in \(sheet)")
        keep("a14-1-cut", app)

        // Four points into the field from its top, which is inside the
        // sheet and clear of the screen's bottom inset.
        let inside = min(field.maxY, sheet.maxY) - field.minY
        let at = CGPoint(x: field.midX, y: field.minY + min(4, inside / 2))
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: at.x, dy: at.y)).tap()
        waitUntil("a tap at \(at) on Low's part inside the sheet \(sheet) did not focus it") { self.isFocused(low) }
        waitForKeyboard(app)
        XCTAssertFalse(isFocused(app.textFields["Code"]), "the tap focused Code")
        keep("a14-2-focused", app)
    }

    // MARK: Driving the host

    /// Launch the host, tap "Finish onboarding" and wait for home's "Name".
    private func launch() throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--nuxie-machine-paywall", "--nuxie-machine-typing-sheet"]
        app.launch()
        let finish = app.buttons["nuxie-machine-finish-onboarding"]
        XCTAssertTrue(finish.waitForExistence(timeout: 20), app.debugDescription)
        finish.tap()
        XCTAssertTrue(app.textFields["Name"].waitForExistence(timeout: 30), app.debugDescription)
        keep("0-home", app)
        return app
    }

    /// Tap "Offer" and wait for the `plans` sheet to rest: its frame, at
    /// 320 points, as UIKit gives a custom detent its height, with or
    /// without the screen's bottom inset.
    private func openOffer(_ app: XCUIApplication) throws -> CGRect {
        app.buttons["Offer"].tap()
        XCTAssertTrue(app.textFields["Code"].waitForExistence(timeout: 30), app.debugDescription)
        let sheet = try settledSheet(app)
        let bottom = try insets(app).bottom
        XCTAssertTrue(abs(sheet.height - 320) <= 1 || abs(sheet.height - 320 - bottom) <= 1,
                      "the sheet does not rest at 320 points: \(sheet), bottom inset \(bottom)")
        XCTAssertEqual(sheet.maxY, app.frame.maxY, accuracy: 0.5, "the sheet does not reach the bottom: \(sheet)")
        keep("1-plans", app)
        return sheet
    }

    /// The top segment's frame in its window, from the host's
    /// `nuxie-machine-segment` line (`segment X Y W H ...`), once two
    /// readings a moment apart agree.
    private func settledSheet(_ app: XCUIApplication) throws -> CGRect {
        let shown = app.descendants(matching: .any)["nuxie-machine-segment"]
        XCTAssertTrue(shown.waitForExistence(timeout: 10), "the host does not show the segment")
        var last: CGRect?
        var text = ""
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            text = shown.label
            let numbers = text.split(separator: " ").compactMap { Double($0) }
            if text.hasPrefix("segment "), numbers.count >= 4 {
                let frame = CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
                if frame == last { return frame }
                last = frame
            }
            Thread.sleep(forTimeInterval: 0.6)
        }
        throw Unread(what: "a settled segment", last: text)
    }

    private struct Unread: Error {
        let what: String
        let last: String
    }

    /// UIKit's safe-area insets for the screen, as the host shows them
    /// (`nuxie-machine-safe-area`, `T R B L`).
    private func insets(_ app: XCUIApplication) throws -> UIEdgeInsets {
        let shown = app.descendants(matching: .any)["nuxie-machine-safe-area"]
        XCTAssertTrue(shown.waitForExistence(timeout: 10), "the host does not show the safe area")
        let numbers = shown.label.split(separator: " ").compactMap { Double($0) }
        guard numbers.count == 4 else { throw Unread(what: "the safe area", last: shown.label) }
        return UIEdgeInsets(top: numbers[0], left: numbers[3], bottom: numbers[2], right: numbers[1])
    }

    /// Whether `element` is there and has the keyboard's focus.
    private func isFocused(_ element: XCUIElement) -> Bool {
        element.exists && (element.value(forKey: "hasKeyboardFocus") as? Bool ?? false)
    }

    private func waitForKeyboard(_ app: XCUIApplication) {
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "the keyboard did not come up")
    }

    /// Tap the Done above the keyboard, which ends typing.
    private func done(_ app: XCUIApplication) throws {
        let onBar = app.toolbars.buttons["Done"]
        let button = onBar.exists ? onBar : app.buttons["Done"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 5), "there is no Done above the keyboard: \(app.debugDescription)")
        button.tap()
    }

    /// Whether the page shows text reading exactly `words` above the
    /// keyboard, whose candidates may read the same.
    private func shows(_ words: String, _ app: XCUIApplication) -> Bool {
        let keyboard = app.keyboards.firstMatch
        let top = keyboard.exists ? keyboard.frame.minY : .greatestFiniteMagnitude
        return app.staticTexts.matching(NSPredicate(format: "label == %@", words)).allElementsBoundByIndex
            .contains { $0.frame.midY < top }
    }

    /// The Japanese keyboard's confirm key, shown while text is marked.
    private func confirmKey(_ app: XCUIApplication) -> XCUIElement {
        app.keyboards.descendants(matching: .any).matching(
            NSPredicate(format: "label IN %@", ["確定", "confirm", "Confirm"])).firstMatch
    }

    /// Add the Japanese Romaji keyboard in Settings, as
    /// `JapaneseKeyboardTests` does, when this simulator has none.
    private func addTheJapaneseRomajiKeyboard() {
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.launch()
        settings.staticTexts["General"].tap()
        settings.staticTexts["Keyboard"].tap()
        settings.cells["KEYBOARDS"].tap()
        let romaji = NSPredicate(format: "label CONTAINS 'Japanese' AND label CONTAINS 'Romaji'")
        if !settings.staticTexts.matching(romaji).firstMatch.exists {
            settings.cells["AddNewKeyboard"].tap()
            settings.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Japanese'")).firstMatch.tap()
            settings.staticTexts["Romaji"].tap()
            settings.buttons["Done"].tap()
        }
        settings.terminate()
    }

    /// Hold the globe and choose the Japanese keyboard, as
    /// `JapaneseKeyboardTests` does.
    private func switchToJapanese(_ app: XCUIApplication) {
        let globe = app.buttons["Next keyboard"]
        guard globe.exists else { return }
        globe.press(forDuration: 1)
        let japanese = app.cells.matching(NSPredicate(format: "label CONTAINS '日本語' OR label CONTAINS 'Japanese'"))
            .firstMatch
        XCTAssertTrue(japanese.waitForExistence(timeout: 5), app.debugDescription)
        japanese.tap()
    }

    /// One finger pressed at `from`, dragged slowly to `to`, and held there
    /// a moment before it lifts, so the drag carries no flick.
    private func drag(_ app: XCUIApplication, from: CGPoint, to: CGPoint) {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        origin.withOffset(CGVector(dx: from.x, dy: from.y))
            .press(forDuration: 0.1, thenDragTo: origin.withOffset(CGVector(dx: to.x, dy: to.y)),
                   withVelocity: .slow, thenHoldForDuration: 0.3)
    }

    /// Wait up to ten seconds for `condition`, checked a few times a second.
    private func waitUntil(_ message: @autoclosure () -> String, timeout: TimeInterval = 10,
                           _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            Thread.sleep(forTimeInterval: 0.25)
        }
        XCTAssertTrue(condition(), message())
    }

    private func waitUntilGone(_ element: XCUIElement, _ message: String) {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 10), .completed, message)
    }

    /// A screenshot of the app, kept as `name`.
    private func keep(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "typing-sheet-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
