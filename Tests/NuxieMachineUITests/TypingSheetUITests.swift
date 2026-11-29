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
/// Where the sheet is, and the detent UIKit has it at, come from the
/// host's `nuxie-machine-segment` line. The detent says which height the
/// sheet rests at; the frame only compares one height with another, since
/// UIKit draws a sheet below large differently by version (on iOS 27 it
/// floats, 8 points in and scaled down). Screenshots are kept.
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
        XCTAssertEqual(try detent(app).identifier, Self.large, "focus did not raise the sheet to large: \(raised)")
        XCTAssertGreaterThan(raised.height, resting.height + 100, "focus did not raise the sheet: it rested at "
                             + "\(resting) and is at \(raised)")

        try done(app)
        waitUntil("the keyboard did not go down") { !app.keyboards.firstMatch.exists }
        let back = try settledSheet(app)
        keep("s9-2-back", app)
        XCTAssertEqual(try detent(app).identifier, Self.at320, "the sheet did not come back to 320 points: \(back)")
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
        XCTAssertEqual(try detent(app).identifier, Self.large, "focus did not raise the sheet to large: \(raised)")

        // The sheet shows no grabber, so the drag starts on the sheet's top
        // band, right of the field, and ends with the sheet's top at the
        // middle of the screen, nearer medium than large or 320 points.
        let from = CGPoint(x: raised.maxX - 30, y: raised.minY + 12)
        drag(app, from: from, to: CGPoint(x: from.x, y: app.frame.height / 2 + 12))
        let moved = try settledSheet(app)
        keep("s9-3-dragged", app)
        XCTAssertEqual(try detent(app).identifier, Self.medium, "the drag did not take the sheet to medium: "
                       + "\(moved)")
        XCTAssertGreaterThan(moved.height, resting.height + 20, "the drag took the sheet to 320 points, not "
                             + "medium: it rested at \(resting) and is at \(moved)")

        // On iOS 27 dragging the sheet ends typing and the keyboard goes
        // with it; before, typing goes on until Done.
        if app.keyboards.firstMatch.exists { try done(app) }
        waitUntil("the keyboard did not go down") { !app.keyboards.firstMatch.exists }
        let after = try settledSheet(app)
        keep("s9-4-stayed", app)
        XCTAssertEqual(try detent(app).identifier, Self.medium, "the sheet did not stay at medium: \(after)")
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

    /// A14. At 320 points, "Code" sits on its box, wherever and at whatever
    /// scale UIKit draws the sheet, and "Low" starts inside the sheet and
    /// reaches past its bottom edge, where it is cut. A tap on its part
    /// inside the sheet focuses it.
    func testAFieldPartlyPastTheSheetsEdgeIsCutThere() throws {
        let app = try launch()
        let sheet = try openOffer(app)
        // "Code" sits on its box. The page is a column, 24 of padding all
        // round, whose children keep their size (`flex-shrink=0`): they add
        // up to 44 + 244 + 60 + 43.09 = 391.09 points, more than the page
        // has, and the page is as tall as the sheet. Code's box is at (24,
        // 24), 280 by 44 with 12 of padding all round, so the field, which
        // fills the box's content, is at (36, 36), 256 by 20. Low's box
        // follows the 244 of space at y 312, 280 by 60, so its field is at
        // (36, 324), 256 by 36, and ends at 360, past the page's 354 (320
        // and the 34 of the home indicator).
        // The page fills the sheet and is drawn into the sheet's frame from
        // its bounds, so each of those is scaled by the frame's width over
        // the bounds' width and moved by the frame's origin. On iOS 27 the
        // sheet at 320 floats: its page is drawn 8 points in at 374/390 =
        // 0.95897, so the sheet's frame is 374 by 354 × 0.95897 = 339.48,
        // at (8, 496.52), ending at 836. In the window Code is then at
        // (42.52, 531.05), 245.50 by 19.18, and Low at (42.52, 807.23),
        // 245.50 by 34.52, ending at 841.75. Before iOS 27 the scale is 1
        // and the origin (0, ...). Where each field is comes from the host,
        // which reads UIKit's frame for the field itself.
        let bounds = try surfaceBounds(app)
        let scale = sheet.width / bounds.width
        let box = CGRect(x: sheet.minX + 36 * scale, y: sheet.minY + 36 * scale, width: 256 * scale,
                         height: 20 * scale)
        let code = try fieldFrame("Code", app)
        let placed = "Code is at \(code), not on its box at \(box), in the sheet \(sheet) drawn from \(bounds)"
        XCTAssertEqual(code.minX, box.minX, accuracy: 0.5, placed)
        XCTAssertEqual(code.minY, box.minY, accuracy: 0.5, placed)
        XCTAssertEqual(code.width, box.width, accuracy: 0.5, placed)
        XCTAssertEqual(code.height, box.height, accuracy: 0.5, placed)

        let low = app.textFields["Low"]
        XCTAssertTrue(low.waitForExistence(timeout: 10), app.debugDescription)
        let field = try fieldFrame("Low", app)
        XCTAssertLessThan(field.minY, sheet.maxY, "Low starts below the sheet: \(field) in \(sheet)")
        XCTAssertGreaterThan(field.maxY, sheet.maxY, "Low does not reach past the sheet's edge: \(field) in \(sheet)")
        keep("a14-1-cut", app)

        // Two points into the field from its top, which is inside the
        // sheet: on iOS 27, y 809.2, above the home indicator's band, which
        // starts at 810 (844 less its 34).
        let at = CGPoint(x: field.midX, y: field.minY + 2)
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

    /// Tap "Offer" and wait for the `plans` sheet to rest at its 320-point
    /// detent, which resolves to 320 points: its frame.
    private func openOffer(_ app: XCUIApplication) throws -> CGRect {
        app.buttons["Offer"].tap()
        XCTAssertTrue(app.textFields["Code"].waitForExistence(timeout: 30), app.debugDescription)
        let sheet = try settledSheet(app)
        let resting = try detent(app)
        XCTAssertEqual(resting.identifier, Self.at320, "the sheet does not rest at its 320-point detent: \(sheet)")
        XCTAssertEqual(resting.height ?? 0, 320, accuracy: 0.5,
                       "the 320-point detent resolves to \(String(describing: resting.height))")
        keep("1-plans", app)
        return sheet
    }

    /// The `plans` sheet's detents as the host names them: the one written
    /// `320`, and UIKit's medium and large.
    private static let at320 = "nuxie.points.320.0"
    private static let medium = UISheetPresentationController.Detent.Identifier.medium.rawValue
    private static let large = UISheetPresentationController.Detent.Identifier.large.rawValue

    /// The detent UIKit has the top segment at, and the height it resolves
    /// to (none for medium and large), from the host's
    /// `nuxie-machine-segment` line (`... detent ID height H ...`).
    private func detent(_ app: XCUIApplication) throws -> (identifier: String, height: Double?) {
        let label = app.descendants(matching: .any)["nuxie-machine-segment"].label
        let words = label.split(separator: " ").map(String.init)
        guard let at = words.firstIndex(of: "detent"), at + 3 < words.count, words[at + 2] == "height"
        else { throw Unread(what: "the sheet's detent", last: label) }
        return (words[at + 1], Double(words[at + 3]))
    }

    /// The island field labeled `label` on the top segment, its frame in
    /// the window as UIKit has it, from the host's `nuxie-machine-fields`
    /// line (`LABEL X Y W H; ...`).
    private func fieldFrame(_ label: String, _ app: XCUIApplication) throws -> CGRect {
        let line = app.descendants(matching: .any)["nuxie-machine-fields"].label
        for entry in line.components(separatedBy: "; ") {
            let words = entry.split(separator: " ").map(String.init)
            let numbers = words.suffix(4).compactMap { Double($0) }
            guard words.count >= 5, numbers.count == 4, words.dropLast(4).joined(separator: " ") == label
            else { continue }
            return CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
        }
        throw Unread(what: "the field \(label)", last: line)
    }

    /// The presented Screen's surface bounds, in its own points, from the
    /// host's `nuxie-machine-surface` line (`bounds W H ...`).
    private func surfaceBounds(_ app: XCUIApplication) throws -> CGSize {
        let label = app.descendants(matching: .any)["nuxie-machine-surface"].label
        let words = label.split(separator: " ").map(String.init)
        guard let at = words.firstIndex(of: "bounds"), at + 2 < words.count,
              let width = Double(words[at + 1]), let height = Double(words[at + 2]), width > 0
        else { throw Unread(what: "the surface's bounds", last: label) }
        return CGSize(width: width, height: height)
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

    /// Add the Japanese Romaji keyboard in Settings, when this simulator
    /// has none: General, Keyboard, Keyboards, and if Romaji is not there,
    /// Add New Keyboard, Japanese, Romaji and Done. Each row is found by
    /// its label, or the identifier Settings gives it ([`tapRow`]).
    private func addTheJapaneseRomajiKeyboard() {
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.launch()
        // iOS 27 lists each row as a button named `com.apple.settings.*`;
        // earlier versions as a cell holding the row's text.
        tapRow(in: settings, identifier: "com.apple.settings.general", label: "General")
        tapRow(in: settings, identifier: "com.apple.settings.general.keyboard", label: "Keyboard")
        tapRow(in: settings, identifier: "KEYBOARDS", label: "Keyboards")
        let romaji = NSPredicate(format: "label CONTAINS 'Japanese' AND label CONTAINS 'Romaji'")
        if !settings.staticTexts.matching(romaji).firstMatch.waitForExistence(timeout: 2) {
            tapRow(in: settings, identifier: "AddNewKeyboard", label: "Add New Keyboard")
            tapRow(in: settings, identifier: "", label: "Japanese")
            tapRow(in: settings, identifier: "", label: "Romaji")
            let done = settings.buttons["Done"]
            XCTAssertTrue(done.waitForExistence(timeout: 5), "no Done: \(settings.debugDescription)")
            done.tap()
        }
        settings.terminate()
    }

    /// Tap the Settings row whose label begins with `label`, or failing
    /// that the one `identifier` names, once it is on the screen with a
    /// frame that has stopped moving: a push's rows arrive while it
    /// animates. It is tapped at its frame's middle, never asked whether it
    /// can be tapped, since Settings holds rows XCUITest cannot answer that
    /// for. The tree is printed when the row is not there.
    private func tapRow(in settings: XCUIApplication, identifier: String, label: String) {
        let kinds = [XCUIElement.ElementType.button.rawValue, XCUIElement.ElementType.cell.rawValue,
                     XCUIElement.ElementType.staticText.rawValue]
        let labeled = settings.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@ AND elementType IN %@", label, kinds))
        let named = settings.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ AND elementType IN %@", identifier, kinds))
        let screen = settings.frame
        func shown(_ query: XCUIElementQuery) -> CGRect? {
            query.allElementsBoundByIndex.lazy.map(\.frame)
                .first { !$0.isEmpty && $0.width > 1 && $0.height > 1 && screen.contains(CGPoint(x: $0.midX, y: $0.midY)) }
        }
        var frame: CGRect?
        var last: CGRect?
        let deadline = Date().addingTimeInterval(10)
        while frame == nil, Date() < deadline {
            let seen = shown(labeled) ?? (identifier.isEmpty ? nil : shown(named))
            if let seen, seen == last { frame = seen } else {
                last = seen
                Thread.sleep(forTimeInterval: 0.3)
            }
        }
        guard let frame else {
            print("typing-sheet settings, no \(label): \(settings.debugDescription)")
            XCTFail("Settings has no \(label) row to tap")
            return
        }
        settings.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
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
