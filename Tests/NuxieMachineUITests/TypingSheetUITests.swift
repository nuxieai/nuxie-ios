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
///   cut there (A14);
/// - `long` is a sheet at medium and large holding a `scroll`, with the
///   "Note" field at its top: a drag that starts on the field scrolls the
///   page and does not focus it, and a press that barely moves focuses it
///   (UNIV-7490);
/// - a tap off the focused field ends its editing and the keyboard goes,
///   as a tap off a focused input blurs it in Chrome; a tap on a button
///   still presses it; a tap on another field moves the keyboard to it
///   without lowering it; and a drag a scroll takes keeps the editing
///   (UNIV-7540).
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

    /// Q2. With the Japanese Romaji keyboard, the host's only keyboard for
    /// this launch, n, i, h, o compose "にほ", still marked, and the name
    /// under the field follows it. "Write x" sets the name to "x" while it
    /// composes: the text under the field reads "x", and the field keeps
    /// "にほ", marked, holding the write. The keyboard's confirm key ends
    /// the composition, and the held write wins: the field and the text
    /// under it both read "x".
    func testJapaneseCompositionFollowsTheBoundValueAndAHeldWriteWaits() throws {
        throw XCTSkip("The Romaji keyboard does not come up on the builder's simulator; tracked by UNIV-7510.")
        let app = try launch(keyboards: Self.japaneseRomaji)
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
        // 24), 280 by 44, and the field is placed on the whole box. Low's
        // box follows the 244 of space at y 312, 280 by 60, so its field is
        // at (24, 312), 280 by 60, and ends at 372, past the page's 354 (320
        // and the 34 of the home indicator).
        // The page fills the sheet and is drawn into the sheet's frame from
        // its bounds, so each of those is scaled by the frame's width over
        // the bounds' width and moved by the frame's origin. On iOS 27 the
        // sheet at 320 floats: its page is drawn 8 points in at 374/390 =
        // 0.95897, so the sheet's frame is 374 by 354 × 0.95897 = 339.48,
        // at (8, 496.52), ending at 836. In the window Code is then at
        // (31.02, 519.54), 268.51 by 42.19, and Low at (31.02, 795.72),
        // 268.51 by 57.54, ending at 853.26. Before iOS 27 the scale is 1
        // and the origin (0, ...). Where each field is comes from the host,
        // which reads UIKit's frame for the field itself.
        let bounds = try surfaceBounds(app)
        let scale = sheet.width / bounds.width
        let box = CGRect(x: sheet.minX + 24 * scale, y: sheet.minY + 24 * scale, width: 280 * scale,
                         height: 44 * scale)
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

        // Two points into the field from its top, in its padding, which is
        // inside the sheet: on iOS 27, y 797.72, above the home indicator's
        // band, which starts at 810 (844 less its 34). The tap reaches the
        // surface, whose tap focuses the field.
        let at = CGPoint(x: field.midX, y: field.minY + 2)
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: at.x, dy: at.y)).tap()
        waitUntil("a tap at \(at) on Low's part inside the sheet \(sheet) did not focus it") { self.isFocused(low) }
        waitForKeyboard(app)
        XCTAssertFalse(isFocused(app.textFields["Code"]), "the tap focused Code")
        keep("a14-2-focused", app)
    }

    /// UNIV-7490. A quick drag of 30 points up that starts on "Note", in
    /// the `long` sheet's `scroll`, scrolls the page and does not focus
    /// the field. It is well inside UIKit's own tap, which allows 45 points
    /// and 0.75 seconds, so only the engine's word that its scroll took the
    /// touch keeps the field from focusing.
    ///
    /// By hand: the engine's scroll starts once the press has moved more
    /// than 10 points of the page, and the page then follows the finger,
    /// carrying on after the flick. The finger moves 30 window points, which
    /// is 30 / s page points on a sheet drawn at scale s, so the page moves
    /// up at least 30 / s - 10 page points, at least 30 - 10 s window
    /// points. The sheet stays at medium: a drag up over a `scroll` stays
    /// with the page.
    func testADragFromAFieldInAScrollScrollsThePageAndDoesNotFocusIt() throws {
        let app = try launch()
        let sheet = try openLong(app)
        let scale = sheet.width / (try surfaceBounds(app).width)
        let note = app.textFields["Note"]
        let before = try fieldFrame("Note", app)
        let from = CGPoint(x: before.midX, y: before.midY)
        let origin = app.coordinate(withNormalizedOffset: .zero)
        origin.withOffset(CGVector(dx: from.x, dy: from.y))
            .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: from.x, dy: from.y - 30)),
                   withVelocity: .fast, thenHoldForDuration: 0)
        Thread.sleep(forTimeInterval: 1.5)
        let after = try settledFieldFrame("Note", app)
        keep("7490-1-dragged", app)
        XCTAssertLessThanOrEqual(after.minY, before.minY - (30 - 10 * scale) + 0.5,
                                 "the page did not scroll: Note was at \(before) and is at \(after), scale \(scale)")
        XCTAssertFalse(isFocused(note), "the drag focused Note")
        XCTAssertFalse(app.keyboards.firstMatch.exists, "the drag brought the keyboard up")
        XCTAssertEqual(try detent(app).identifier, Self.medium, "the drag moved the sheet")
    }

    /// UNIV-7490. A press on "Note" that moves 3 points, less than the
    /// engine's scroll needs, is a tap: Note takes the focus and the
    /// keyboard comes up, and the page does not scroll. Focus raises the
    /// sheet to large, so the page is compared in its own points: Note's
    /// top less the sheet's top, over the sheet's scale, is the same before
    /// and after (24, the page's padding, when nothing scrolled).
    func testAPressThatBarelyMovesOnAFieldInAScrollFocusesIt() throws {
        let app = try launch()
        let sheet = try openLong(app)
        let note = app.textFields["Note"]
        let before = try fieldFrame("Note", app)
        let pageBefore = (before.minY - sheet.minY) / (sheet.width / (try surfaceBounds(app).width))
        let from = CGPoint(x: before.midX, y: before.midY)
        let origin = app.coordinate(withNormalizedOffset: .zero)
        origin.withOffset(CGVector(dx: from.x, dy: from.y))
            .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: from.x, dy: from.y - 3)),
                   withVelocity: .slow, thenHoldForDuration: 0)
        waitForKeyboard(app)
        waitUntil("the press did not focus Note") { self.isFocused(note) }
        let raised = try settledSheet(app)
        let after = try settledFieldFrame("Note", app)
        let pageAfter = (after.minY - raised.minY) / (raised.width / (try surfaceBounds(app).width))
        keep("7490-2-focused", app)
        XCTAssertEqual(pageAfter, pageBefore, accuracy: 0.5,
                       "the page scrolled: Note was \(pageBefore) down the page and is \(pageAfter)")
        XCTAssertEqual(pageBefore, 24, accuracy: 0.5, "Note is not at the page's top: \(pageBefore)")
    }

    // MARK: A tap off the focused field (UNIV-7540)

    /// A tap on empty page ends Name's editing and lowers the keyboard.
    /// Home's column holds one child to a row, Name 280 points wide at 20
    /// points in, so 45 points right of Name, on its middle, is empty
    /// page, inside the phone's 390-point width.
    func testATapOnEmptyPageEndsTypingAndLowersTheKeyboard() throws {
        let app = try launch()
        let name = app.textFields["Name"]
        name.tap()
        waitForKeyboard(app)
        let frame = try fieldFrame("Name", app)
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.maxX + 45, dy: frame.midY)).tap()
        waitUntil("the keyboard stayed up after a tap on empty page") { !app.keyboards.firstMatch.exists }
        XCTAssertFalse(isFocused(name), "Name kept the focus after a tap on empty page")
        keep("7540-1-blurred", app)
    }

    /// A tap on "Write x" while Name has the keyboard presses it, as
    /// Chrome presses a button and blurs the input: the name under the
    /// field reads "x", and the keyboard goes. The tap leaves the page
    /// every touch, so the press lands.
    func testATapOnAButtonPressesItAndEndsTyping() throws {
        let app = try launch()
        let name = app.textFields["Name"]
        name.tap()
        waitForKeyboard(app)
        name.typeText("ab")
        waitUntil("the text under the field does not read ab") { self.shows("ab", app) }
        app.buttons["Write x"].tap()
        waitUntil("Write x was not pressed: the text under the field does not read x") { self.shows("x", app) }
        waitUntil("the keyboard stayed up after the press") { !app.keyboards.firstMatch.exists }
        XCTAssertFalse(isFocused(name), "Name kept the focus after the press")
        keep("7540-2-pressed", app)
    }

    /// With "Code" focused, a tap on "Low" moves the focus to Low, and the
    /// keyboard stays up throughout: UIKit says the keyboard will hide only
    /// when it goes down, and the host's count of those does not move.
    /// Focus raises the sheet to large, so all of Low is on the sheet.
    func testATapOnAnotherFieldMovesTheKeyboardWithoutLoweringIt() throws {
        let app = try launch()
        _ = try openOffer(app)
        let code = app.textFields["Code"]
        let low = app.textFields["Low"]
        code.tap()
        waitForKeyboard(app)
        _ = try settledSheet(app)
        let hides = try keyboardHides(app)
        let target = try settledFieldFrame("Low", app)
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: target.midX, dy: target.midY)).tap()
        waitUntil("the tap did not focus Low") { self.isFocused(low) }
        XCTAssertFalse(isFocused(code), "Code kept the focus")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "the keyboard went down")
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(try keyboardHides(app), hides, "the keyboard went down on the way from Code to Low")
        keep("7540-3-moved", app)
    }

    /// With "Note" focused, a drag up the page from 100 points below it,
    /// where the `scroll`'s 900 points of page lie, is taken by the scroll:
    /// Note moves up past the engine's scroll start, 10 page points. How
    /// far the page then goes depends on how fast the drag is, so nothing
    /// here bounds it. A press a scroll takes is no tap, so Note keeps the
    /// keyboard and its focus, which is what this checks.
    func testADragOffTheFocusedFieldKeepsTyping() throws {
        let app = try launch()
        _ = try openLong(app)
        let note = app.textFields["Note"]
        note.tap()
        waitForKeyboard(app)
        _ = try settledSheet(app)
        let frame = try settledFieldFrame("Note", app)
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let from = CGPoint(x: frame.midX, y: frame.maxY + 100)
        origin.withOffset(CGVector(dx: from.x, dy: from.y))
            .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: from.x, dy: from.y - 200)),
                   withVelocity: .fast, thenHoldForDuration: 0)
        Thread.sleep(forTimeInterval: 1.5)
        keep("7540-4-dragged", app)
        let after = try settledFieldFrame("Note", app)
        XCTAssertLessThan(after.minY, frame.minY - 10,
                          "no scroll took the drag: Note was at \(frame) and is at \(after)")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "the drag lowered the keyboard")
        XCTAssertTrue(isFocused(note), "the drag ended Note's editing")
    }

    /// How many times UIKit has said the keyboard will hide, from the
    /// host's `nuxie-machine-keyboard` line (`hides N`).
    private func keyboardHides(_ app: XCUIApplication) throws -> Int {
        let label = app.descendants(matching: .any)["nuxie-machine-keyboard"].label
        let words = label.split(separator: " ")
        guard words.count == 2, words[0] == "hides", let count = Int(words[1])
        else { throw Unread(what: "the keyboard's hides", last: label) }
        return count
    }

    // MARK: Driving the host

    /// Launch the host, tap "Finish onboarding" and wait for home's "Name".
    /// `keyboards`, when given, is the host's keyboard list for this launch
    /// alone, passed as the `AppleKeyboards` default, with the list shown
    /// (`AppleKeyboardsExpanded`); the simulator's own settings are left
    /// alone.
    private func launch(keyboards: String? = nil) throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--nuxie-machine-paywall", "--nuxie-machine-typing-sheet"]
        if let keyboards {
            app.launchArguments += ["-AppleKeyboards", "(\(keyboards))", "-AppleKeyboardsExpanded", "1"]
        }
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

    /// Tap "Long" and wait for the `long` sheet to rest at medium: its
    /// frame.
    private func openLong(_ app: XCUIApplication) throws -> CGRect {
        app.buttons["Long"].tap()
        XCTAssertTrue(app.textFields["Note"].waitForExistence(timeout: 30), app.debugDescription)
        let sheet = try settledSheet(app)
        XCTAssertEqual(try detent(app).identifier, Self.medium, "the sheet does not rest at medium: \(sheet)")
        keep("1-long", app)
        return sheet
    }

    /// The island field labeled `label`'s frame, once two readings a moment
    /// apart agree ([`fieldFrame(_:_:)`]).
    private func settledFieldFrame(_ label: String, _ app: XCUIApplication) throws -> CGRect {
        var last: CGRect?
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            let frame = try fieldFrame(label, app)
            if frame == last { return frame }
            last = frame
            Thread.sleep(forTimeInterval: 0.6)
        }
        throw Unread(what: "a settled \(label)", last: last.map { "\($0)" } ?? "")
    }

    /// The `plans` sheet's detents as the host names them: the one written
    /// `320`, and UIKit's medium and large.
    private static let at320 = "nuxie.points.320.0"
    private static let medium = UISheetPresentationController.Detent.Identifier.medium.rawValue
    private static let large = UISheetPresentationController.Detent.Identifier.large.rawValue
    /// The Japanese Romaji keyboard, as the `AppleKeyboards` default names it.
    private static let japaneseRomaji = "ja_JP-Romaji@sw=QWERTY-Japanese;hw=Automatic"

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

    /// Hold the globe and choose the Japanese keyboard, as
    /// `JapaneseKeyboardTests` does. With Japanese the only keyboard there
    /// is no globe, and nothing to choose.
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
