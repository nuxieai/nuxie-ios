import UIKit
import XCTest

/// A Nux Experience with CSS `DragSource` swipe cards (`swiperight`,
/// `swipeleft`, and `-primer-drag-timeline`) played in the runtime host app on a
/// live iOS simulator with real finger gestures.
///
/// The host launches with `--nuxie-machine-paywall --nuxie-machine-swipe-card`;
/// "Finish onboarding" starts a record with `onboarding_completed`, which opens
/// `Home` as a cover containing:
/// - a root card `"Offer Card"` (`swiperight=on_accept("root")`,
///   `swipeleft=on_skip("root")`, `-primer-drag-timeline="--swipe x"`) driving a
///   green drag-timeline indicator bar;
/// - two `for`-row cards `"Alpha"` and `"Beta"`, each supporting
///   `swiperight` and `swipeleft`;
/// - live state readouts `"Accepted <id>"` and `"Skipped <id>"`, and a
///   `"Close"` button that exits the Experience.
final class SwipeCardUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    /// Real simulator finger swipes on the root card (right, then left) and on
    /// a `for`-row card (`Beta`, left) each commit through the live Metal
    /// surface and update rendered text in place, before `"Close"` ends the
    /// record cleanly.
    func testRealSwipeRightOnRootCardAndSwipeLeftOnForRowAdvanceState() throws {
        let app = launch()
        XCTAssertTrue(app.staticTexts["Accepted none"].waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Skipped none"].exists, app.debugDescription)

        let card = app.staticTexts["Offer Card"]
        XCTAssertTrue(card.waitForExistence(timeout: 10), app.debugDescription)
        let beta = app.staticTexts["Beta"]
        XCTAssertTrue(beta.waitForExistence(timeout: 10), app.debugDescription)
        keep("swipe-0-initial", app)

        // 1. Real swipe right on the root card -> Accepted root.
        let cardFrame = card.frame
        let startRight = CGPoint(x: cardFrame.minX + 16, y: cardFrame.midY)
        let endRight = CGPoint(x: min(app.frame.maxX - 16, startRight.x + 180), y: cardFrame.midY)
        drag(app, from: startRight, to: endRight)
        XCTAssertTrue(app.staticTexts["Accepted root"].waitForExistence(timeout: 10),
                      "root swiperight did not advance state: \(app.debugDescription)")
        XCTAssertTrue(app.staticTexts["Skipped none"].exists, app.debugDescription)
        keep("swipe-1-after-root-right", app)

        // 2. Real swipe left on the second `for` row ("Beta") -> Skipped beta.
        let betaFrame = beta.frame
        let startLeft = CGPoint(x: min(app.frame.maxX - 24, betaFrame.minX + 200), y: betaFrame.midY)
        let endLeft = CGPoint(x: max(16, startLeft.x - 180), y: betaFrame.midY)
        drag(app, from: startLeft, to: endLeft)
        XCTAssertTrue(app.staticTexts["Skipped beta"].waitForExistence(timeout: 10),
                      "for-row swipeleft did not advance state: \(app.debugDescription)")
        XCTAssertTrue(app.staticTexts["Accepted root"].exists, app.debugDescription)
        keep("swipe-2-after-beta-left", app)

        // 3. Real swipe left on the root card -> Skipped root (bidirectional).
        let cardLeftStart = CGPoint(x: min(app.frame.maxX - 24, cardFrame.minX + 200), y: cardFrame.midY)
        let cardLeftEnd = CGPoint(x: max(16, cardLeftStart.x - 180), y: cardFrame.midY)
        drag(app, from: cardLeftStart, to: cardLeftEnd)
        XCTAssertTrue(app.staticTexts["Skipped root"].waitForExistence(timeout: 10),
                      "root swipeleft did not advance state: \(app.debugDescription)")
        keep("swipe-3-after-root-left", app)

        // 4. Close ends the Experience cleanly.
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10), app.debugDescription)
        close.tap()
        let record = app.staticTexts["nuxie-machine-record"]
        XCTAssertTrue(record.waitForExistence(timeout: 15), app.debugDescription)
        let ended = NSPredicate(format: "label CONTAINS %@", "Record: ended")
        expectation(for: ended, evaluatedWith: record)
        waitForExpectations(timeout: 15)
        keep("swipe-4-closed", app)
    }

    /// A short sub-threshold horizontal drag on `"Offer Card"` does not commit
    /// a swipe, while a subsequent full swipe right commits `"Accepted root"`.
    func testShortSubThresholdDragDoesNotCommitSwipe() throws {
        let app = launch()
        XCTAssertTrue(app.staticTexts["Accepted none"].waitForExistence(timeout: 20), app.debugDescription)
        let card = app.staticTexts["Offer Card"]
        XCTAssertTrue(card.waitForExistence(timeout: 10), app.debugDescription)

        let cardFrame = card.frame
        let start = CGPoint(x: cardFrame.minX + 24, y: cardFrame.midY)
        // 18pt horizontal nudge is well below the 64pt swipe commit threshold.
        drag(app, from: start, to: CGPoint(x: start.x + 18, y: start.y))
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        XCTAssertTrue(app.staticTexts["Accepted none"].exists,
                      "sub-threshold drag committed a swipe: \(app.debugDescription)")
        XCTAssertTrue(app.staticTexts["Skipped none"].exists, app.debugDescription)
        keep("swipe-threshold-0-uncommitted", app)

        // Full swipe right commits.
        let endRight = CGPoint(x: min(app.frame.maxX - 16, start.x + 180), y: start.y)
        drag(app, from: start, to: endRight)
        XCTAssertTrue(app.staticTexts["Accepted root"].waitForExistence(timeout: 10),
                      "full swipe after sub-threshold drag did not commit: \(app.debugDescription)")
        keep("swipe-threshold-1-committed", app)
    }

    // MARK: Helpers

    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--nuxie-machine-paywall", "--nuxie-machine-swipe-card"]
        app.launch()
        let finish = app.buttons["nuxie-machine-finish-onboarding"]
        XCTAssertTrue(finish.waitForExistence(timeout: 20), app.debugDescription)
        finish.tap()
        return app
    }

    private func drag(_ app: XCUIApplication, from: CGPoint, to: CGPoint) {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        origin.withOffset(CGVector(dx: from.x, dy: from.y))
            .press(forDuration: 0.08, thenDragTo: origin.withOffset(CGVector(dx: to.x, dy: to.y)),
                   withVelocity: .default, thenHoldForDuration: 0.1)
    }

    private func keep(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
