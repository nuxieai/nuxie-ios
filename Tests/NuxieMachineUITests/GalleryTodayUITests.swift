import XCTest

/// Today's picture as a native sheet in the runtime host app, driven by the
/// Nux machine, with no person. The host launches with
/// `--nuxie-machine-gallery`; "Open the gallery" starts a record with
/// `opened`, and the machine opens the `views-today` page, which presents
/// itself as a sheet whose swipe closes it, with its picture and its font
/// read from the bundled folder.
///
/// The page is found the way a screen reader finds it: each line is a
/// static text, the picture an image read by its label, and each symbol's
/// button a button named by the symbol's label, made from the engine's
/// semantic snapshot. Every string is the page's own, from `today.nux`:
/// the day line, the title, the credit, the picture's label, the two
/// symbols' labels and the two words of the line under the heart. Nothing
/// is read from a screenshot.
///
/// One story: the sheet comes up and the page is revealed; it is read top
/// to bottom; the heart is tapped three times, the line under it following
/// each tap; and the close takes the sheet down, after which the host's
/// record line says the record ended. A screenshot and what a screen
/// reader reads are kept at each beat.
final class GalleryTodayUITests: XCTestCase {
    /// How long the story rests at each beat. A recording of the page is
    /// made from this test, so each beat is held long enough to be seen;
    /// nothing checked depends on it.
    private static let beat: TimeInterval = 1.0

    private static let unliked = "Tap the heart to keep it"
    private static let liked = "You like this"

    /// What the app's accessibility snapshot reads on the sheet, with the
    /// line under the heart as `note` says.
    ///
    /// The close comes before the day line here, though the page writes the
    /// day line first. The snapshot and the Screen's own list of elements,
    /// the one a screen reader walks, agree on this order: the SDK orders
    /// siblings by the index the engine hands it, and the bar's two come
    /// with the close first. It is a known fault, tracked by UNIV-7562, not
    /// what the page says, and when it is fixed these two lines swap back
    /// to the written order. The hosted check
    /// `TodayEdgeTests.testAScreenReaderWalksThePageInItsSourceOrder` holds
    /// the written order as its oracle.
    private static func reading(note: String) -> [String] {
        [
            "button \"Close\"",
            "text \"Today\"",
            "image \"A low sun behind three hills\"",
            "text \"Low sun, three hills\"",
            "text \"Drawn for the first week of spring.\"",
            "button \"Like\"",
            "text \"\(note)\"",
        ]
    }

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testTodaysPictureOpensIsLikedAndUnlikedAndCloses() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--nuxie-machine-gallery"]
        app.launch()
        let open = app.buttons["nuxie-machine-open-gallery"]
        XCTAssertTrue(open.waitForExistence(timeout: 20), app.debugDescription)
        rest()
        keep("0-before", app, nil)
        open.tap()

        // The sheet comes up, and the page is revealed once its picture and
        // its font are in: the loading screen goes and the page's title is
        // read.
        let screen = app.descendants(matching: .any)["nuxie-machine-screen"]
        XCTAssertTrue(screen.waitForExistence(timeout: 30), app.debugDescription)
        let title = app.staticTexts["Low sun, three hills"]
        XCTAssertTrue(title.waitForExistence(timeout: 20), app.debugDescription)
        let loading = app.descendants(matching: .any)["nuxie-experience-loading-shell"]
        XCTAssertFalse(loading.exists, "the loading screen shows over the page: \(app.debugDescription)")
        settle(screen)
        rest()

        // Read as a screen reader reads it, top to bottom.
        let day = app.staticTexts["Today"]
        let credit = app.staticTexts["Drawn for the first week of spring."]
        let picture = app.images["A low sun behind three hills"]
        let close = app.buttons["Close"]
        let like = app.buttons["Like"]
        let note = app.staticTexts[Self.unliked]
        for element in [day, title, credit, picture, close, like, note] {
            XCTAssertTrue(element.exists, "\(element) is not read: \(app.debugDescription)")
        }
        XCTAssertTrue(close.isEnabled, "the close is not enabled")
        XCTAssertTrue(like.isEnabled, "the heart is not enabled")
        XCTAssertLessThan(day.frame.minY, picture.frame.minY)
        XCTAssertLessThan(picture.frame.minY, title.frame.minY)
        XCTAssertLessThan(title.frame.minY, credit.frame.minY)
        XCTAssertLessThan(credit.frame.minY, like.frame.minY)
        keep("1-open", app, screen, expecting: Self.reading(note: Self.unliked))
        rest()

        // The heart likes the picture, takes the like back, and likes it
        // again, so the story ends liked.
        for (index, words) in [Self.liked, Self.unliked, Self.liked].enumerated() {
            like.tap()
            XCTAssertTrue(app.staticTexts[words].waitForExistence(timeout: 10),
                          "the line under the heart does not read \"\(words)\": \(app.debugDescription)")
            let other = words == Self.liked ? Self.unliked : Self.liked
            XCTAssertFalse(app.staticTexts[other].exists, "\"\(other)\" is still read after the tap")
            keep("\(index + 2)-heart-\(words == Self.liked ? "liked" : "unliked")", app, screen,
                 expecting: Self.reading(note: words))
            rest()
        }

        // The close takes the sheet down: the app is back on its own
        // screen, and its record ended.
        close.tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: screen)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 10), .completed,
                       "the sheet is still up: \(app.debugDescription)")
        let record = app.staticTexts["nuxie-machine-record"]
        let ended = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@", "Record: ended"), object: record)
        XCTAssertEqual(XCTWaiter.wait(for: [ended], timeout: 10), .completed, "the record reads \(record.label)")
        XCTAssertTrue(open.isHittable, "the app's own screen is not back: \(app.debugDescription)")
        rest()
        keep("5-closed", app, nil)
    }

    // MARK: Helpers

    /// Hold the story at a beat, for the recording made from this test.
    private func rest() {
        Thread.sleep(forTimeInterval: Self.beat)
    }

    /// Wait until the sheet's frame stops moving: it has come up.
    private func settle(_ screen: XCUIElement) {
        var last = screen.frame
        let deadline = Date().addingTimeInterval(10)
        repeat {
            Thread.sleep(forTimeInterval: 0.4)
            let now = screen.frame
            if now == last { return }
            last = now
        } while Date() < deadline
    }

    /// A screenshot of the app, kept as `name`, and, while the sheet is up,
    /// what a screen reader reads on it, kept as `name-reading` and printed
    /// to the log one element a line, then each element again with its
    /// frame on screen, from the same snapshot. With `expecting`, the
    /// reading is that, word for word.
    private func keep(_ name: String, _ app: XCUIApplication, _ screen: XCUIElement?,
                      expecting: [String]? = nil) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let screen else { return }
        let found = read(app, on: screen.frame)
        let reading = Self.reading(found)
        let kept = XCTAttachment(string: reading.joined(separator: "\n"))
        kept.name = name + "-reading"
        kept.lifetime = .keepAlways
        add(kept)
        for line in reading { print("READING \(name): \(line)") }
        for line in Self.frames(found) { print("READING-FRAME \(name): \(line)") }
        if let expecting {
            XCTAssertEqual(reading, expecting, "what a screen reader reads at \(name) is not the page's")
        }
    }

    /// Each element as a line: its kind, its words, and whether it is
    /// enabled.
    private static func reading(_ found: [Found]) -> [String] {
        found.map { element in
            "\(element.kind) \"\(element.label)\"" + (element.enabled ? "" : ", not enabled")
        }
    }

    /// The same elements, in the same order, each with its frame on
    /// screen: its left, its top, its width and its height, in points.
    private static func frames(_ found: [Found]) -> [String] {
        found.map { element in
            let frame = element.frame
            return "\(element.kind) \"\(element.label)\" \(frame.minX) \(frame.minY) \(frame.width) \(frame.height)"
        }
    }

    /// One element the app's snapshot reads on the sheet.
    private typealias Found = (kind: String, label: String, enabled: Bool, frame: CGRect)

    /// The elements on the sheet the app's snapshot reads, in its order:
    /// each line of text, each button and each image. The Screen's own
    /// element and the host's are left out.
    private func read(_ app: XCUIApplication, on sheet: CGRect) -> [Found] {
        guard let root = try? app.snapshot() else { return [("(no snapshot of the app)", "", true, .zero)] }
        var found: [Found] = []
        func walk(_ element: XCUIElementSnapshot) {
            let kind: String? = switch element.elementType {
            case .button: "button"
            case .staticText: "text"
            case .image: "image"
            default: nil
            }
            if let kind, sheet.contains(CGPoint(x: element.frame.midX, y: element.frame.midY)),
               !element.identifier.hasPrefix("nuxie-machine-") {
                found.append((kind, element.label, element.isEnabled, element.frame))
            }
            for child in element.children { walk(child) }
        }
        walk(root)
        return found
    }
}
