import UIKit
import Vision
import XCTest

/// The machine suite's `fade-stack-input` in the runtime host app, driven by
/// the Nux machine, with real taps and keys. The host launches with
/// `--nuxie-machine-paywall --nuxie-machine-fade-stack-input`; "Finish
/// onboarding" starts a record with `onboarding_completed`, which opens
/// `paywall`, a cover holding the "Email" field. "Have a promo code?"
/// fades `promo` in inside the cover's page, with its own "Promo code"
/// field, and its "Apply code" applies what was typed and fades it out.
/// SPRING, this season's code, applies itself 800 milliseconds after it is
/// typed, and a task of the Experience fades the row out. Another task
/// fades `team`, a see-through offer, in over the paywall 800 milliseconds
/// after ada@mossbank.com is typed in Email, and its "Not now" fades it out.
///
/// Each Nux `input` is a platform text field found by its label. The
/// oracle is the fixture as written (`Fixtures/fade-stack-input/`): the
/// paywall's button reads "Code FRIEND applied" only once the row's own
/// `code` holds FRIEND, and the paywall's Email is written by its own field
/// alone. For the fields, the machine's header (`nux_machine.h`, ISLANDS):
/// only the top presentation of a native page has platform fields, so a
/// page's field goes as a row begins to fade in over it, and a row's field
/// as the row begins to leave, whatever popped it; the keyboard goes with
/// it. And the coordinator's ruling on UNIV-7573: a field whose page a row
/// covered takes the keyboard back once the row has left. Where the row's field sits is its box in the fixture's layout:
/// padding 120 at the top and 24 at the sides, a header 96 points tall and
/// a gap of 12, so the box is at (24, 228), as wide as the page less 48, and
/// 44 tall, in the page's points. Where the Screen is drawn, and at what
/// scale, come from the host's `nuxie-machine-segment` and
/// `nuxie-machine-surface` lines. Screenshots are kept.
final class FadeStackInputUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    /// Email is typed on the paywall; the promo code fades in, its field on
    /// its own box, and FRIEND typed there; Apply code fades it out. The
    /// paywall's button shows the code the row's field wrote, and Email
    /// still reads what was typed in it. The tap on Apply code ends the
    /// typing, as a tap on a control does.
    ///
    /// The paywall's Email field goes as the promo code begins to fade in,
    /// and the engine draws what was typed in it under the row; it is back
    /// once the row has left.
    func testARowsFieldTypesIntoItsRowAndThePagesFieldKeepsItsText() throws {
        let app = try launch()
        let email = app.textFields["Email"]
        email.tap()
        waitForKeyboard(app)
        waitUntil("Email did not take the focus") { self.isFocused(email) }
        email.typeText("ada@example.com")
        waitUntil("Email does not read ada@example.com: \(String(describing: email.value))") {
            email.value as? String == "ada@example.com"
        }
        keep("1-email", app)

        app.buttons["Have a promo code?"].tap()
        let code = app.textFields["Promo code"]
        XCTAssertTrue(code.waitForExistence(timeout: 10), app.debugDescription)
        _ = try rowSteps(app, containing: ["entering held", "asleep"])
        waitUntilGone(email, "the paywall's Email is still shown over the promo code")
        let cover = try settledSegment(app)
        let bounds = try surfaceBounds(app)
        let scale = cover.width / bounds.width
        let box = CGRect(x: cover.minX + 24 * scale, y: cover.minY + 228 * scale,
                         width: (bounds.width - 48) * scale, height: 44 * scale)
        let field = try fieldFrame("Promo code", app)
        let placed = "Promo code is at \(field), not on its box at \(box), in the cover \(cover) drawn from \(bounds)"
        XCTAssertEqual(field.minX, box.minX, accuracy: 0.5, placed)
        XCTAssertEqual(field.minY, box.minY, accuracy: 0.5, placed)
        XCTAssertEqual(field.width, box.width, accuracy: 0.5, placed)
        XCTAssertEqual(field.height, box.height, accuracy: 0.5, placed)

        code.tap()
        waitForKeyboard(app)
        waitUntil("Promo code did not take the focus") { self.isFocused(code) }
        code.typeText("FRIEND")
        waitUntil("Promo code does not read FRIEND: \(String(describing: code.value))") {
            code.value as? String == "FRIEND"
        }
        keep("2-promo-code", app)

        app.buttons["Apply code"].tap()
        let applied = app.buttons["Code FRIEND applied"]
        XCTAssertTrue(applied.waitForExistence(timeout: 10),
                      "the paywall does not show the code the row's field wrote: \(app.debugDescription)")
        waitUntilGone(code, "Apply code did not take the promo code away")
        _ = try rowSteps(app, containing: ["exiting held", "awake", "left"])
        waitUntil("the keyboard stayed up after Apply code") { !app.keyboards.firstMatch.exists }
        XCTAssertTrue(email.waitForExistence(timeout: 10), app.debugDescription)
        waitUntil("Email no longer reads ada@example.com: \(String(describing: email.value))") {
            email.value as? String == "ada@example.com"
        }
        keep("3-applied", app)
    }

    /// SPRING typed in the Promo code field, with the keyboard up: the
    /// Experience's task applies it 800 milliseconds later and pops the
    /// row, with no tap and no Return. The keyboard goes down once, as the
    /// row begins to fade out: the edge's log, read as UIKit said it will
    /// hide, holds the row's leaving begun (`exiting held`) and not yet the
    /// row told it left (`left`), which comes only at the fade's end, many
    /// frames later. No row leaves before this one in the story, so any
    /// `left` would be its. The frame-exact check is `RowFieldEdgeTests`.
    /// Email then still reads what was typed in it.
    ///
    /// Ending the editing commits any marked text, and that commit is an
    /// edit for the leaving row, which the edge drops like any other edit
    /// for it. `RowFieldEdgeTests` asserts that, since typing here composes
    /// nothing.
    func testATaskClosingTheRowTakesTheKeyboardDownAsItsFadeBegins() throws {
        let app = try launch()
        let email = app.textFields["Email"]
        email.tap()
        waitForKeyboard(app)
        email.typeText("ada@example.com")
        waitUntil("Email does not read ada@example.com: \(String(describing: email.value))") {
            email.value as? String == "ada@example.com"
        }

        app.buttons["Have a promo code?"].tap()
        let code = app.textFields["Promo code"]
        XCTAssertTrue(code.waitForExistence(timeout: 10), app.debugDescription)
        _ = try rowSteps(app, containing: ["entering held", "asleep"])
        code.tap()
        waitForKeyboard(app)
        waitUntil("Promo code did not take the focus") { self.isFocused(code) }
        let hides = try keyboardHides(app)

        code.typeText("SPRING")
        let applied = app.buttons["Code SPRING applied"]
        XCTAssertTrue(applied.waitForExistence(timeout: 10),
                      "the season's code did not apply itself: \(app.debugDescription)")
        waitUntilGone(code, "the task did not take the promo code away")
        waitUntil("the keyboard stayed up after the task closed the row") { !app.keyboards.firstMatch.exists }
        _ = try rowSteps(app, containing: ["exiting held", "awake", "left"])
        XCTAssertEqual(try keyboardHides(app), hides + 1, "the keyboard did not go down exactly once")
        let atHide = try keyboardRowSteps(app, hide: hides + 1)
        XCTAssertTrue(atHide.contains("exiting held"),
                      "the keyboard went down before the row began to leave: \(atHide)")
        XCTAssertFalse(atHide.contains("left "), "the keyboard went down only once the row had left: \(atHide)")
        XCTAssertTrue(email.waitForExistence(timeout: 10), app.debugDescription)
        waitUntil("Email no longer reads ada@example.com: \(String(describing: email.value))") {
            email.value as? String == "ada@example.com"
        }
        keep("4-season-code", app)
    }

    /// The team's offer over a typed address. Email is tapped and
    /// ada@mossbank.com typed, and 800 milliseconds later a task fades the
    /// see-through offer in over the paywall. As it begins to fade in, the
    /// Email field goes, and the keyboard with it, once; the address stays
    /// on screen, the engine's drawing, under the offer's scrim as it fades
    /// in. Not now fades the offer out, and once it has left the Email field
    /// is back, holds the address and has the keyboard again.
    ///
    /// Screenshots are taken one after another from the typing to the
    /// offer's rest, and from Not now to the field's return, and kept: the
    /// swap at the start of the fade and at its end. Text recognition finds
    /// the address in a screenshot that also shows the offer's title, so the
    /// screen showed the address while the offer was over it. At rest the
    /// paywall is asleep and not drawn, so a screenshot showing both is one
    /// of the fade's. That the address is then the engine's drawing, not the
    /// field, frame by frame, is `RowFieldEdgeTests`'
    /// `testAFieldUnderAnArrivingRowIsTheEnginesUntilTheRowHasLeft`.
    func testATeamOfferOverEmailTakesItsFieldAwayAndNotNowGivesItBackWithTheKeyboard() throws {
        let app = try launch()
        let email = app.textFields["Email"]
        email.tap()
        waitForKeyboard(app)
        waitUntil("Email did not take the focus") { self.isFocused(email) }
        let hides = try keyboardHides(app)
        email.typeText(Self.workAddress)
        let arriving = burst(app, seconds: 2.5)
        let notNow = app.buttons["Not now"]
        XCTAssertTrue(notNow.waitForExistence(timeout: 10), app.debugDescription)
        _ = try rowSteps(app, containing: ["entering held", "asleep"])
        XCTAssertFalse(email.exists, "the paywall's Email is still shown under the offer")
        let fields = app.descendants(matching: .any)["nuxie-machine-fields"]
        waitUntil("a field is placed under the offer: \(fields.label)") { fields.label == "none" }
        waitUntil("the keyboard stayed up under the offer") { !app.keyboards.firstMatch.exists }
        XCTAssertEqual(try keyboardHides(app), hides + 1, "the keyboard did not go down exactly once")
        keep(arriving, as: "team-arriving")
        XCTAssertTrue(arriving.contains { Self.recognizes(["Your team is on", "mossbank"], in: $0) },
                      "no screenshot shows the address under the arriving offer")
        keep("5-team-offer", app)

        notNow.tap()
        let leaving = burst(app, seconds: 1.5)
        XCTAssertTrue(email.waitForExistence(timeout: 10), app.debugDescription)
        _ = try rowSteps(app, containing: ["exiting held", "awake", "left"])
        keep(leaving, as: "team-leaving")
        waitUntil("Email no longer reads \(Self.workAddress): \(String(describing: email.value))") {
            email.value as? String == Self.workAddress
        }
        waitUntil("Email did not take the keyboard back once the offer had left") { self.isFocused(email) }
        XCTAssertTrue(app.keyboards.firstMatch.exists, "the keyboard did not come back")
        keep("6-team-not-now", app)
    }

    // MARK: Driving the host

    /// The address at Mossbank, whose team the fixture's task offers.
    private static let workAddress = "ada@mossbank.com"

    /// Screenshots of `app` taken one after another, as fast as the
    /// simulator gives them, for `seconds`. They are all taken first and
    /// read after, so reading slows none down.
    private func burst(_ app: XCUIApplication, seconds: TimeInterval) -> [XCUIScreenshot] {
        var shots: [XCUIScreenshot] = []
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { shots.append(app.screenshot()) }
        return shots
    }

    /// Whether text recognition reads each of `parts` somewhere in `shot`.
    private static func recognizes(_ parts: [String], in shot: XCUIScreenshot) -> Bool {
        guard let image = shot.image.cgImage else { return false }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return false }
        let read = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
        return parts.allSatisfy { read.contains($0) }
    }

    /// Launch the host, tap "Finish onboarding" and wait for the paywall's
    /// "Email".
    private func launch() throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--nuxie-machine-paywall", "--nuxie-machine-fade-stack-input"]
        app.launch()
        let finish = app.buttons["nuxie-machine-finish-onboarding"]
        XCTAssertTrue(finish.waitForExistence(timeout: 20), app.debugDescription)
        finish.tap()
        XCTAssertTrue(app.textFields["Email"].waitForExistence(timeout: 30), app.debugDescription)
        keep("0-paywall", app)
        return app
    }

    /// The host's list of row step calls once it holds every one of
    /// `parts` and two readings a moment apart agree.
    private func rowSteps(_ app: XCUIApplication, containing parts: [String]) throws -> String {
        let shown = app.descendants(matching: .any)["nuxie-machine-row-steps"]
        XCTAssertTrue(shown.waitForExistence(timeout: 10), "the host does not show its row steps")
        let deadline = Date().addingTimeInterval(20)
        var last = ""
        while Date() < deadline {
            let text = shown.label
            if text == last, parts.allSatisfy(text.contains) {
                let note = XCTAttachment(string: text)
                note.name = "row-steps"
                note.lifetime = .keepAlways
                add(note)
                return text
            }
            last = text
            Thread.sleep(forTimeInterval: 0.6)
        }
        throw Unread(what: "row steps holding \(parts)", last: last)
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

    /// The row steps the edge had logged as the keyboard said it will hide
    /// for the `hide`th time, from the host's
    /// `nuxie-machine-keyboard-row-steps` line (`hide N: ...`), once it
    /// names that hide.
    private func keyboardRowSteps(_ app: XCUIApplication, hide: Int) throws -> String {
        let shown = app.descendants(matching: .any)["nuxie-machine-keyboard-row-steps"]
        let prefix = "hide \(hide): "
        let deadline = Date().addingTimeInterval(10)
        var last = ""
        while Date() < deadline {
            last = shown.label
            if last.hasPrefix(prefix) {
                let note = XCTAttachment(string: last)
                note.name = "keyboard-row-steps"
                note.lifetime = .keepAlways
                add(note)
                return String(last.dropFirst(prefix.count))
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw Unread(what: "the row steps at hide \(hide)", last: last)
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
    private func settledSegment(_ app: XCUIApplication) throws -> CGRect {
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

    /// Screenshots, kept in order as `name` and their place.
    private func keep(_ shots: [XCUIScreenshot], as name: String) {
        for (index, shot) in shots.enumerated() {
            let attachment = XCTAttachment(screenshot: shot)
            attachment.name = String(format: "fade-stack-input-%@-%02d", name, index)
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    /// A screenshot of the app, kept as `name`.
    private func keep(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "fade-stack-input-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
