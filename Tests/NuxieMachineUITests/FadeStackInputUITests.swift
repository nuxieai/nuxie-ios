import UIKit
import XCTest

/// The machine suite's `fade-stack-input` in the runtime host app, driven by
/// the Nux machine, with real taps and keys. The host launches with
/// `--nuxie-machine-paywall --nuxie-machine-fade-stack-input`; "Finish
/// onboarding" starts a record with `onboarding_completed`, which opens
/// `paywall`, a cover holding the "Email" field. "Have a promo code?"
/// fades `promo` in inside the cover's page, with its own "Promo code"
/// field, and its "Apply code" applies what was typed and fades it out.
///
/// Each Nux `input` is a platform text field found by its label. The
/// oracle is the fixture as written (`Fixtures/fade-stack-input/`): the
/// paywall's button reads "Code SPRING applied" only once the row's own
/// `code` holds SPRING, and the paywall's Email is written by its own field
/// alone. Where the row's field sits is its box in the fixture's layout:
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
    /// its own box, and SPRING typed there; Apply code fades it out. The
    /// paywall's button shows the code the row's field wrote, and Email
    /// still reads what was typed in it. The tap on Apply code ends the
    /// typing, as a tap on a control does.
    ///
    /// While the row fades in, the paywall's Email field stays above it
    /// until the fade ends; what it shows then is UNIV-7573, so nothing here
    /// reads the screen during the fade.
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
        code.typeText("SPRING")
        waitUntil("Promo code does not read SPRING: \(String(describing: code.value))") {
            code.value as? String == "SPRING"
        }
        keep("2-promo-code", app)

        app.buttons["Apply code"].tap()
        let applied = app.buttons["Code SPRING applied"]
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

    // MARK: Driving the host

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

    /// A screenshot of the app, kept as `name`.
    private func keep(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "fade-stack-input-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
