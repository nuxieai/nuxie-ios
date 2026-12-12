import UIKit
import XCTest

/// The machine suite's `move-stack` in the runtime host app, driven by the
/// Nux machine. The host launches with
/// `--nuxie-machine-paywall --nuxie-machine-move-stack`; "Finish
/// onboarding" starts a record with `onboarding_completed`, which opens
/// `plans`, a cover. Continue moves `checkout` in inside the cover's page:
/// the Yearly card, low on the plans, flies into checkout's header, and the
/// progress bar both pages hold at their top stays where it is. Checkout's
/// Back moves it out again.
///
/// The oracle is the fixture's rows as written, read as the machine's
/// header says a host plays a step inside a page: a `move` row's phase write
/// is held, its step is a step between two rows that ends when the row says
/// it has entered, and the row beneath sleeps; leaving, the row beneath
/// wakes, a step between the two plays the other way, and the leaving row
/// is told left. With Reduce Motion told, the same row plays the plain
/// fade. The host shows each of those calls (`nuxie-machine-row-steps`) and
/// each environment the session took (`nuxie-machine-environments`).
/// Screenshots are kept.
final class MoveStackUITests: XCTestCase {
    // Oracle for the words: `Fixtures/move-stack/pages.pr` as written.
    private static let plansHeading = "Choose your plan"
    private static let checkoutDue = "Due today: $0.00"

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    /// Scenario (b): Checkout moves in over Plans inside the cover's one
    /// Screen, on a step between the two rows, then moves back out on a
    /// step the other way, each ended by the row and not by the watchdog.
    func testACardFliesIntoTheHeaderAndBack() throws {
        let app = launch(reduceMotion: "off")
        let next = app.buttons["Continue"]
        XCTAssertTrue(next.waitForExistence(timeout: 30), app.debugDescription)
        let cover = try settled(screen(holding: "Continue", app))
        XCTAssertEqual(cover.height, app.frame.height, "plans is not a cover: \(cover) in \(app.frame)")
        keep("move-1-plans", app)

        next.tap()
        let back = app.buttons["Back"]
        XCTAssertTrue(back.waitForExistence(timeout: 10), app.debugDescription)
        waitUntilGone(next, "Checkout did not take Plans' place")
        let steps = try rowSteps(app, containing: ["entering held", "ended between", "asleep"])
        XCTAssertFalse(steps.contains("watchdog"), "the watchdog ended the move: \(steps)")
        XCTAssertFalse(steps.contains("refused"), "the engine refused the move: \(steps)")
        let forward = try XCTUnwrap(Self.betweens(steps).first, "no step between two rows: \(steps)")
        XCTAssertEqual(try settled(screen(holding: "Back", app)), cover, "the move row is not drawn in the cover")
        XCTAssertEqual(screens(app), 1, "the move row has a Screen of its own: \(app.debugDescription)")
        XCTAssertTrue(app.staticTexts[Self.checkoutDue].exists, "Checkout is not read: \(app.debugDescription)")
        XCTAssertFalse(app.staticTexts[Self.plansHeading].exists, "Plans is still read: \(app.debugDescription)")
        keep("move-2-checkout", app)

        back.tap()
        XCTAssertTrue(next.waitForExistence(timeout: 10), app.debugDescription)
        waitUntilGone(back, "Back did not move Checkout out")
        let after = try rowSteps(app, containing: ["awake", "exiting held", "left"])
        XCTAssertFalse(after.contains("watchdog"), "the watchdog ended the move: \(after)")
        let both = Self.betweens(after)
        XCTAssertEqual(both, [forward, Way(from: forward.to, to: forward.from)],
                       "the way back is not the step from Checkout to Plans: \(after)")
        XCTAssertTrue(app.staticTexts[Self.plansHeading].exists, "Plans is not read again: \(app.debugDescription)")
        keep("move-3-plans-again", app)
    }

    /// Scenario (c): the progress bar Plans and Checkout both hold at their
    /// top is drawn at the same place on each page at rest, the screen's top
    /// inset plus 24 points down. Its rectangle is found by its color in a
    /// screenshot of each, below the top inset, and is the two lit segments
    /// of the bar, 225 points wide and 4 high.
    ///
    /// Oracle: `Fixtures/move-stack/pages.pr`: each page's column pads its
    /// top by `calc(env(safe-area-inset-top) + 24)` and its sides by 24, and
    /// `Progress` is the first thing in it; its first two segments,
    /// #8fb8a8, are 108 points wide with 9 between, 4 high. The top inset is
    /// UIKit's, as the host shows it (`nuxie-machine-safe-area`); the cover
    /// and the row drawn in its page are told that inset (`primer_machine.h`,
    /// `primer_machine_place`). No other thing on either page has the bar's
    /// color, only the edges of the cards' light words come near it, and the
    /// status bar, which draws over the inset, is not searched. That the bar
    /// holds still between the two frames is the engine's to prove; this
    /// reads both ends.
    func testTheProgressBarHoldsStill() throws {
        let app = launch(reduceMotion: "off")
        let next = app.buttons["Continue"]
        XCTAssertTrue(next.waitForExistence(timeout: 30), app.debugDescription)
        _ = try settled(screen(holding: "Continue", app))
        let top = try safeAreaTop(app)
        XCTAssertGreaterThan(top, 0, "UIKit gives the screen no top inset")
        let onPlans = app.screenshot()
        keep("bar-1-plans", app)
        // The screenshot's pixels for each point of the app's width.
        let scale = CGFloat(try XCTUnwrap(onPlans.image.cgImage).width) / app.frame.width
        let plansBar = try XCTUnwrap(Self.bar(in: onPlans.image, scale: scale, below: top), "no bar on Plans")

        next.tap()
        XCTAssertTrue(app.buttons["Back"].waitForExistence(timeout: 10), app.debugDescription)
        _ = try rowSteps(app, containing: ["ended between", "asleep"])
        let onCheckout = app.screenshot()
        keep("bar-2-checkout", app)
        let checkoutBar = try XCTUnwrap(Self.bar(in: onCheckout.image, scale: scale, below: top),
                                        "no bar on Checkout")

        XCTAssertEqual(plansBar.minY / scale, top + 24, accuracy: 1.5,
                       "the bar on Plans is not the top inset plus 24 below the top")
        XCTAssertEqual(plansBar.minX / scale, 24, accuracy: 1.5, "the bar on Plans is not 24 from the left")
        XCTAssertEqual(plansBar.width / scale, 225, accuracy: 1.5, "the bar on Plans is not two segments wide")
        XCTAssertEqual(plansBar.height / scale, 4, accuracy: 1.5, "the bar on Plans is not 4 points high")
        for (got, want) in [(checkoutBar.minX, plansBar.minX), (checkoutBar.minY, plansBar.minY),
                            (checkoutBar.width, plansBar.width), (checkoutBar.height, plansBar.height)] {
            XCTAssertEqual(got, want, accuracy: 1, "the bar moved between the pages: \(plansBar) then \(checkoutBar)")
        }
    }

    /// Scenario (b) with Reduce Motion told on from the launch: Checkout
    /// plays the plain fade both ways, a row step each way, and never a step
    /// between two rows.
    ///
    /// Oracle: the header's rule that a `move` row plays the plain fade when
    /// the environment says to reduce motion; the session is told it, as
    /// `nuxie-machine-environments` shows, and chooses.
    func testWithReduceMotionTheCardPageFades() throws {
        let app = launch(reduceMotion: "on")
        _ = try environments(app, containing: "reduced")
        let next = app.buttons["Continue"]
        XCTAssertTrue(next.waitForExistence(timeout: 30), app.debugDescription)
        next.tap()
        let back = app.buttons["Back"]
        XCTAssertTrue(back.waitForExistence(timeout: 10), app.debugDescription)
        let steps = try rowSteps(app, containing: ["entering held", "began", "asleep"])
        XCTAssertFalse(steps.contains("between"), "a step between two rows played with Reduce Motion on: \(steps)")
        XCTAssertFalse(steps.contains("watchdog"), "the watchdog ended the fade: \(steps)")
        keep("move-reduce-motion-checkout", app)

        back.tap()
        XCTAssertTrue(next.waitForExistence(timeout: 10), app.debugDescription)
        let after = try rowSteps(app, containing: ["awake", "exiting held", "left"])
        XCTAssertFalse(after.contains("between"), "a step between two rows played with Reduce Motion on: \(after)")
        keep("move-reduce-motion-plans", app)
    }

    // MARK: Driving the host

    /// Launch the host on move-stack with Reduce Motion told `on` or
    /// `off`, which stands in for the simulator's own setting either way, so
    /// no test plays what that setting happens to say.
    private func launch(reduceMotion: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--nuxie-machine-paywall", "--nuxie-machine-move-stack",
                               "--nuxie-machine-reduce-motion", reduceMotion]
        app.launch()
        let finish = app.buttons["nuxie-machine-finish-onboarding"]
        XCTAssertTrue(finish.waitForExistence(timeout: 20), app.debugDescription)
        finish.tap()
        return app
    }

    /// One step between two rows, by their instances, as the host shows it.
    private struct Way: Equatable {
        let from: String
        let to: String
    }

    /// Each `between <from> <to>` the host's row step calls show, in order.
    private static func betweens(_ steps: String) -> [Way] {
        steps.components(separatedBy: "; ").compactMap { call in
            let words = call.split(separator: " ").map(String.init)
            guard words.count == 3, words[0] == "between" else { return nil }
            return Way(from: words[1], to: words[2])
        }
    }

    /// The host's list of row step calls once it holds every one of
    /// `parts` and two readings a moment apart agree.
    private func rowSteps(_ app: XCUIApplication, containing parts: [String]) throws -> String {
        try settledLabel("nuxie-machine-row-steps", app, containing: parts, kept: "row-steps")
    }

    /// The host's list of environments the session took, once it holds
    /// `part` and two readings a moment apart agree.
    private func environments(_ app: XCUIApplication, containing part: String) throws -> String {
        try settledLabel("nuxie-machine-environments", app, containing: [part], kept: "environments")
    }

    private func settledLabel(_ identifier: String, _ app: XCUIApplication, containing parts: [String],
                              kept name: String) throws -> String {
        let shown = app.descendants(matching: .any)[identifier]
        XCTAssertTrue(shown.waitForExistence(timeout: 10), "the host does not show \(identifier)")
        let deadline = Date().addingTimeInterval(20)
        var last = ""
        while Date() < deadline {
            let text = shown.label
            if text == last, parts.allSatisfy(text.contains) {
                let note = XCTAttachment(string: text)
                note.name = name
                note.lifetime = .keepAlways
                add(note)
                return text
            }
            last = text
            Thread.sleep(forTimeInterval: 0.6)
        }
        throw Unread(what: "\(identifier) holding \(parts)", last: last)
    }

    private struct Unread: Error {
        let what: String
        let last: String
    }

    /// The bounds, in the image's pixels, of every run of pixels of `image`
    /// within a little of the bar's lit color, #8fb8a8, that is at least 90
    /// points long at `scale` pixels a point, in the rows `below` points or
    /// more from the top; none when no run is. A lit segment is 108 points
    /// long. The edges of the cards' light words are drawn half over the
    /// card's green, which comes within the same little of that color, but
    /// no edge of a word runs 90 points. The status bar draws over the rows
    /// above the top inset, and its clock can cut a segment there.
    private static func bar(in image: UIImage, scale: CGFloat, below top: CGFloat) -> CGRect? {
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width
        let height = cgImage.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        let want: [Int] = [0x8f, 0xb8, 0xa8]
        let shortest = Int((90 * scale).rounded())
        let first = min(height, Int((top * scale).rounded(.down)))
        var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
        for y in first..<height {
            var start = 0
            for x in 0...width {
                let at = (y * width + x) * 4
                let lit = x < width && (0..<3).allSatisfy({ abs(Int(pixels[at + $0]) - want[$0]) <= 16 })
                if lit { continue }
                if x - start >= shortest {
                    minX = min(minX, start)
                    minY = min(minY, y)
                    maxX = max(maxX, x - 1)
                    maxY = max(maxY, y)
                }
                start = x + 1
            }
        }
        guard maxX >= 0 else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }

    /// UIKit's top safe-area inset for the screen, as the host shows it
    /// (`nuxie-machine-safe-area`, `top right bottom left`).
    private func safeAreaTop(_ app: XCUIApplication) throws -> CGFloat {
        let shown = app.descendants(matching: .any)["nuxie-machine-safe-area"]
        XCTAssertTrue(shown.waitForExistence(timeout: 10), "the host does not show the safe area")
        let words = shown.label.split(separator: " ").compactMap { Double($0) }
        XCTAssertEqual(words.count, 4, "the safe area reads \(shown.label)")
        return CGFloat(try XCTUnwrap(words.first))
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
