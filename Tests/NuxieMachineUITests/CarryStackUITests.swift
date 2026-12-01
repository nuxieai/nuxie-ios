import UIKit
import XCTest

/// The machine suite's `carry-stack` in the runtime host app, driven by the
/// Nux machine, with real taps and keys. The host launches with
/// `--nuxie-machine-paywall --nuxie-machine-carry-stack`; "Finish
/// onboarding" starts a record with `onboarding_completed`, which opens
/// `welcome`, a cover, whose "See family plans" fades `plans` in inside the
/// cover's page. Plans, `checkout` and `confirmed` are `move` rows that
/// each use the `transferable` Progress and Family: Continue carries the one
/// Family into Checkout, its count of people and its typed name with it,
/// while the one Progress bar's fill grows; Checkout's Back carries them
/// home, and its "Start free trial" puts Confirmed in its place, carrying
/// them again.
///
/// The oracle is the fixture as written (`Fixtures/carry-stack/pages.nux`):
/// Family starts at 2 people and "Add a person" adds one; Progress's fill
/// is a box `width=fill`, and Plans gives it 109 points, Checkout 218 and
/// Confirmed 327, thirds of its 327-point track; the fill's color, #e0b45c,
/// is drawn nowhere else. Read with the machine's header: a carried
/// instance's number eases from its value at take-off over the flight
/// (`nux_machine.h`, ROWS INSIDE A PAGE), and the host says each step
/// between two rows began (`begun` in `nuxie-machine-row-steps`).
/// Screenshots are kept: the forward carry and Back
/// (`testTheFamilyFliesKeepingItsCountAndTheBarGrows`), the typed name
/// (`testTheTypedFamilyNameIsKeptForwardAndBack`), Reduce Motion
/// (`testWithReduceMotionTheFamilyArrivesShowingItsCount`) and the replace
/// to Confirmed (`testTheReplaceCarriesTheFamilyToConfirmed`).
final class CarryStackUITests: XCTestCase {
    // Oracle: `Fixtures/carry-stack/pages.nux` as written.
    private static let plansFill: CGFloat = 109
    private static let checkoutFill: CGFloat = 218
    private static let confirmedFill: CGFloat = 327
    private static let familyName = "Family name"
    /// The family's name the checks type.
    private static let typedName = "The Okafors"

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    /// Scenario (c) carried: a person added on Plans, then Continue. The
    /// Progress bar's fill only grows over the flight, from Plans' 109
    /// points to Checkout's 218, with at least one screenshot taken while
    /// it is between the two, and Checkout shows the 3 people. Back: the
    /// fill only shrinks to 109 again, and Plans shows the person added on
    /// Checkout.
    ///
    /// Oracle: the fills and the count as the fixture writes them, the
    /// taps counted by hand; the header's rule that a carried number eases
    /// over the flight. The fill is read by its color in screenshots taken
    /// one after another as fast as the simulator gives them; the flight
    /// is the compiler's default step length, 400 milliseconds.
    func testTheFamilyFliesKeepingItsCountAndTheBarGrows() throws {
        let app = launch(reduceMotion: "off")
        let next = try toPlans(app)
        let top = try safeAreaTop(app)
        let scale = try pixelsPerPoint(app)
        app.buttons["Add a person"].tap()
        XCTAssertTrue(app.staticTexts["3 people"].waitForExistence(timeout: 10), app.debugDescription)
        let atPlans = try XCTUnwrap(Self.fill(in: app.screenshot().image, scale: scale, below: top),
                                    "no bar on Plans")
        XCTAssertEqual(atPlans / scale, Self.plansFill, accuracy: 1.5, "the fill on Plans is not 109 points")
        keep("carry-1-plans", app)

        next.tap()
        let forward = flight(app, scale: scale, below: top)
        let back = app.buttons["Back"]
        XCTAssertTrue(back.waitForExistence(timeout: 10), app.debugDescription)
        let steps = try rowSteps(app, containing: ["between", "begun", "ended between", "asleep"])
        XCTAssertFalse(steps.contains("watchdog"), "the watchdog ended the carry: \(steps)")
        XCTAssertFalse(steps.contains("refused"), "the engine refused the carry: \(steps)")
        note("forward-widths", forward, scale: scale)
        Self.assertOnlyMoves(forward, from: Self.plansFill, to: Self.checkoutFill, scale: scale, way: "forward")
        XCTAssertTrue(forward.contains { Self.strictlyBetween($0 / scale, Self.plansFill, Self.checkoutFill) },
                      "no screenshot caught the fill between 109 and 218: \(forward.map { $0 / scale })")
        XCTAssertTrue(app.staticTexts["3 people"].exists, "the count did not go with Family: \(app.debugDescription)")
        XCTAssertFalse(app.staticTexts["2 people"].exists, "a fresh Family is read: \(app.debugDescription)")
        keep("carry-2-checkout", app)

        app.buttons["Add a person"].tap()
        XCTAssertTrue(app.staticTexts["4 people"].waitForExistence(timeout: 10), app.debugDescription)
        back.tap()
        let backward = flight(app, scale: scale, below: top)
        XCTAssertTrue(next.waitForExistence(timeout: 10), app.debugDescription)
        _ = try rowSteps(app, containing: ["awake", "exiting held", "left"])
        note("back-widths", backward, scale: scale)
        Self.assertOnlyMoves(backward, from: Self.checkoutFill, to: Self.plansFill, scale: scale, way: "back")
        XCTAssertTrue(app.staticTexts["4 people"].exists, "the count did not come back with Family: \(app.debugDescription)")
        keep("carry-3-plans-again", app)
    }

    /// The family's name typed on Plans, with the keyboard, and Return:
    /// Continue carries it, and Checkout's "Family name" field reads it;
    /// Back carries it home, and Plans' field reads it again. Motion is on.
    ///
    /// Oracle: the text typed. The field on each page is made anew for the
    /// row it arrives on; what is kept is the text, which is the machine's.
    func testTheTypedFamilyNameIsKeptForwardAndBack() throws {
        let app = launch(reduceMotion: "off")
        let next = try toPlans(app)
        app.buttons["Name your family"].tap()
        let field = app.textFields[Self.familyName]
        XCTAssertTrue(field.waitForExistence(timeout: 10), app.debugDescription)
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "the keyboard did not come up")
        field.typeText("The Okafors\n")
        waitUntil("the keyboard stayed up after Return") { !app.keyboards.firstMatch.exists }
        waitUntil("Family name does not read The Okafors: \(String(describing: field.value))") {
            field.value as? String == "The Okafors"
        }
        keep("name-1-plans", app)

        next.tap()
        let back = app.buttons["Back"]
        XCTAssertTrue(back.waitForExistence(timeout: 10), app.debugDescription)
        _ = try rowSteps(app, containing: ["begun", "ended between", "asleep"])
        waitUntil("Checkout's Family name does not read The Okafors: \(String(describing: field.value))") {
            field.exists && field.value as? String == "The Okafors"
        }
        keep("name-2-checkout", app)

        back.tap()
        XCTAssertTrue(next.waitForExistence(timeout: 10), app.debugDescription)
        _ = try rowSteps(app, containing: ["awake", "exiting held", "left"])
        waitUntil("Plans' Family name does not read The Okafors: \(String(describing: field.value))") {
            field.exists && field.value as? String == "The Okafors"
        }
        keep("name-3-plans-again", app)
    }

    /// With Reduce Motion told on from the launch: the family's name is
    /// typed on Plans, with the keyboard, and Return. Continue carries
    /// Family at once, the step between Plans and Checkout begun, said to
    /// have begun and ended with no other call between them, then the fade
    /// plays, and Checkout arrives showing the 3 people and the name in its
    /// "Family name" field. Back does the same the other way, and Plans
    /// shows the person added on Checkout and the name again.
    ///
    /// While each fade plays, the host's list of placed fields never holds
    /// two "Family name" fields: the row beneath, or the row leaving, has
    /// none over the page on top. During the fade forward the row beneath
    /// shows its fresh Family, at 2 people, which is accepted (UNIV-7593)
    /// and not read here.
    ///
    /// Oracle: the header's Reduce Motion order for a step that carries;
    /// ISLANDS (only the top presentation of a native page has platform
    /// fields); the taps counted by hand, and the name typed.
    func testWithReduceMotionTheFamilyArrivesShowingItsCount() throws {
        let app = launch(reduceMotion: "on")
        _ = try settledLabel("nuxie-machine-environments", app, containing: ["reduced"], kept: "environments")
        let next = try toPlans(app)
        app.buttons["Add a person"].tap()
        XCTAssertTrue(app.staticTexts["3 people"].waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["Name your family"].tap()
        let field = app.textFields[Self.familyName]
        XCTAssertTrue(field.waitForExistence(timeout: 10), app.debugDescription)
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "the keyboard did not come up")
        field.typeText("\(Self.typedName)\n")
        waitUntil("the keyboard stayed up after Return") { !app.keyboards.firstMatch.exists }
        waitUntil("Family name does not read \(Self.typedName): \(String(describing: field.value))") {
            field.value as? String == Self.typedName
        }
        keep("reduce-motion-0-name", app)

        next.tap()
        let forwardFields = placedFields(app, seconds: 1.5)
        let back = app.buttons["Back"]
        XCTAssertTrue(back.waitForExistence(timeout: 10), app.debugDescription)
        let steps = try rowSteps(app, containing: ["between", "begun", "ended between", "began", "asleep"])
        let way = try XCTUnwrap(Self.betweens(steps).first, "no step between two rows: \(steps)")
        XCTAssertTrue(steps.contains(Self.atOnce(way, begun: way.to, fading: way.to)),
                      "the carry did not land at once before the fade: \(steps)")
        XCTAssertFalse(steps.contains("watchdog"), "the watchdog ended a step: \(steps)")
        XCTAssertTrue(app.staticTexts["3 people"].exists, "Checkout did not arrive showing the count: \(app.debugDescription)")
        XCTAssertFalse(app.staticTexts["2 people"].exists, "a fresh Family is read: \(app.debugDescription)")
        Self.assertOneFamilyName(forwardFields, way: "forward")
        waitUntil("Checkout's Family name does not read \(Self.typedName): \(String(describing: field.value))") {
            field.exists && field.value as? String == Self.typedName
        }
        keep("reduce-motion-1-checkout", app)

        app.buttons["Add a person"].tap()
        XCTAssertTrue(app.staticTexts["4 people"].waitForExistence(timeout: 10), app.debugDescription)
        back.tap()
        let backFields = placedFields(app, seconds: 1.5)
        XCTAssertTrue(next.waitForExistence(timeout: 10), app.debugDescription)
        let after = try rowSteps(app, containing: ["awake", "exiting held", "left"])
        let home = Way(from: way.to, to: way.from)
        XCTAssertTrue(after.contains(Self.atOnce(home, begun: way.to, fading: way.from)),
                      "the carry back did not land at once before the fade: \(after)")
        XCTAssertTrue(app.staticTexts["4 people"].exists, "Plans did not get the count back: \(app.debugDescription)")
        Self.assertOneFamilyName(backFields, way: "back")
        waitUntil("Plans' Family name does not read \(Self.typedName): \(String(describing: field.value))") {
            field.exists && field.value as? String == Self.typedName
        }
        keep("reduce-motion-2-plans", app)
    }

    /// A person added on Plans and one on Checkout, then "Start free
    /// trial": Confirmed takes Checkout's place, carrying Family, which
    /// shows the 4 people, and the bar, whose fill rests at 327 points.
    ///
    /// Oracle: the count and the fill as the fixture writes them, the taps
    /// counted by hand; the header's replace inside a page, one forward
    /// step from the replaced row.
    func testTheReplaceCarriesTheFamilyToConfirmed() throws {
        let app = launch(reduceMotion: "off")
        let next = try toPlans(app)
        let top = try safeAreaTop(app)
        let scale = try pixelsPerPoint(app)
        app.buttons["Add a person"].tap()
        XCTAssertTrue(app.staticTexts["3 people"].waitForExistence(timeout: 10), app.debugDescription)
        next.tap()
        let trial = app.buttons["Start free trial"]
        XCTAssertTrue(trial.waitForExistence(timeout: 10), app.debugDescription)
        _ = try rowSteps(app, containing: ["begun", "ended between", "asleep"])
        app.buttons["Add a person"].tap()
        XCTAssertTrue(app.staticTexts["4 people"].waitForExistence(timeout: 10), app.debugDescription)
        keep("replace-1-checkout", app)

        trial.tap()
        XCTAssertTrue(app.buttons["Start listening"].waitForExistence(timeout: 10), app.debugDescription)
        let steps = try rowSteps(app, containing: ["left"])
        XCTAssertEqual(steps.components(separatedBy: "; ").filter { $0.hasPrefix("begun ") }.count, 2,
                       "Continue and the replace were not each said to begin once: \(steps)")
        XCTAssertTrue(app.staticTexts["4 people"].exists, "the replace did not carry Family: \(app.debugDescription)")
        let atConfirmed = try XCTUnwrap(Self.fill(in: app.screenshot().image, scale: scale, below: top),
                                        "no bar on Confirmed")
        XCTAssertEqual(atConfirmed / scale, Self.confirmedFill, accuracy: 1.5, "the fill on Confirmed is not 327 points")
        keep("replace-2-confirmed", app)
    }

    // MARK: Driving the host

    /// Launch the host on carry-stack with Reduce Motion told `on` or
    /// `off`, which stands in for the simulator's own setting either way.
    private func launch(reduceMotion: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--nuxie-machine-paywall", "--nuxie-machine-carry-stack",
                               "--nuxie-machine-reduce-motion", reduceMotion]
        app.launch()
        let finish = app.buttons["nuxie-machine-finish-onboarding"]
        XCTAssertTrue(finish.waitForExistence(timeout: 20), app.debugDescription)
        finish.tap()
        return app
    }

    /// "See family plans" on the welcome, and Plans faded in at rest with
    /// Family at its starting 2 people: its Continue.
    private func toPlans(_ app: XCUIApplication) throws -> XCUIElement {
        let see = app.buttons["See family plans"]
        XCTAssertTrue(see.waitForExistence(timeout: 30), app.debugDescription)
        see.tap()
        let next = app.buttons["Continue"]
        XCTAssertTrue(next.waitForExistence(timeout: 10), app.debugDescription)
        _ = try rowSteps(app, containing: ["entering held", "asleep"])
        XCTAssertTrue(app.staticTexts["2 people"].waitForExistence(timeout: 10), app.debugDescription)
        return next
    }

    /// The fill's width in pixels in each screenshot of `app` taken one
    /// after another, as fast as the simulator gives them, for the second
    /// and a half after a tap, which holds the 400-millisecond step and its
    /// rest after. The screenshots are all taken first and read after, so
    /// reading them slows none down. A screenshot in which the fill is not
    /// found is left out.
    private func flight(_ app: XCUIApplication, scale: CGFloat, below top: CGFloat) -> [CGFloat] {
        var shots: [XCUIScreenshot] = []
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline { shots.append(app.screenshot()) }
        return shots.compactMap { Self.fill(in: $0.image, scale: scale, below: top) }
    }

    /// `widths`, in pixels at `scale`, start no further from `from` than at
    /// take-off allows, end at `to`, and move only toward `to`, within a
    /// pixel and a half of rounding.
    private static func assertOnlyMoves(_ widths: [CGFloat], from: CGFloat, to: CGFloat, scale: CGFloat,
                                        way: String) {
        let points = widths.map { $0 / scale }
        XCTAssertFalse(points.isEmpty, "\(way): no screenshot found the fill")
        let toward = { (a: CGFloat, b: CGFloat) -> Bool in to > from ? b >= a - 1.5 : b <= a + 1.5 }
        XCTAssertTrue(zip(points, points.dropFirst()).allSatisfy(toward),
                      "\(way): the fill did not move only from \(from) toward \(to): \(points)")
        XCTAssertTrue(points.allSatisfy { $0 >= min(from, to) - 1.5 && $0 <= max(from, to) + 1.5 },
                      "\(way): the fill left the range from \(from) to \(to): \(points)")
        XCTAssertEqual(points.last ?? 0, to, accuracy: 1.5, "\(way): the fill did not land at \(to): \(points)")
    }

    private static func strictlyBetween(_ value: CGFloat, _ a: CGFloat, _ b: CGFloat) -> Bool {
        value > min(a, b) + 2 && value < max(a, b) - 2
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

    /// The calls of a carry that lands at once under Reduce Motion, as the
    /// host lists them: the step between the two rows begun, said to have
    /// `begun` for the row whose step it is (the arriving row forward, the
    /// leaving row back) and ended, then the fade's row step on `fading`.
    private static func atOnce(_ way: Way, begun: String, fading: String) -> String {
        "between \(way.from) \(way.to); begun \(begun); ended between \(way.from) \(way.to); began \(fading)"
    }

    /// The pixels of a screenshot of `app` for each point of its width.
    private func pixelsPerPoint(_ app: XCUIApplication) throws -> CGFloat {
        let image = try XCTUnwrap(app.screenshot().image.cgImage)
        return CGFloat(image.width) / app.frame.width
    }

    /// The width, in the image's pixels, of the longest run of pixels of
    /// `image` within a little of the fill's color, #e0b45c, at least 100
    /// points long at `scale` pixels a point, in the rows `below` points or
    /// more from the top; none when no run is. The fill is never less than
    /// 109 points, and nothing else on the pages is drawn in its color. The
    /// status bar draws over the rows above the top inset.
    private static func fill(in image: UIImage, scale: CGFloat, below top: CGFloat) -> CGFloat? {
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
        let shortest = Int((100 * scale).rounded())
        let first = min(height, Int((top * scale).rounded(.down)))
        var longest = 0
        for y in first..<height {
            var start = 0
            for x in 0...width {
                let at = (y * width + x) * 4
                if x < width, abs(Int(pixels[at]) - 0xe0) <= 16, abs(Int(pixels[at + 1]) - 0xb4) <= 16,
                   abs(Int(pixels[at + 2]) - 0x5c) <= 16 { continue }
                if x - start >= shortest { longest = max(longest, x - start) }
                start = x + 1
            }
        }
        return longest > 0 ? CGFloat(longest) : nil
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

    /// The host's list of the top segment's placed fields
    /// (`nuxie-machine-fields`, `LABEL X Y W H` each, `; ` between, or
    /// `none`), read as often as it can be for `seconds`, each reading
    /// kept.
    private func placedFields(_ app: XCUIApplication, seconds: TimeInterval) -> [String] {
        let shown = app.descendants(matching: .any)["nuxie-machine-fields"]
        var readings: [String] = []
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { readings.append(shown.label) }
        let note = XCTAttachment(string: readings.joined(separator: "\n"))
        note.name = "placed-fields"
        note.lifetime = .keepAlways
        add(note)
        return readings
    }

    /// No reading of the placed fields holds two "Family name" fields.
    private static func assertOneFamilyName(_ readings: [String], way: String) {
        for reading in readings {
            let named = reading.components(separatedBy: "; ").filter { $0.hasPrefix(familyName + " ") }
            XCTAssertLessThanOrEqual(named.count, 1, "\(way): two Family name fields were placed at once: \(reading)")
        }
    }

    /// The host's list of row step calls once it holds every one of
    /// `parts` and two readings a moment apart agree.
    private func rowSteps(_ app: XCUIApplication, containing parts: [String]) throws -> String {
        try settledLabel("nuxie-machine-row-steps", app, containing: parts, kept: "row-steps")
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

    /// The widths a flight's screenshots read, in points, kept as `name`.
    private func note(_ name: String, _ widths: [CGFloat], scale: CGFloat) {
        let attachment = XCTAttachment(string: widths.map { "\(Double($0 / scale))" }.joined(separator: " "))
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// A screenshot of the app, kept as `name`.
    private func keep(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "carry-stack-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
