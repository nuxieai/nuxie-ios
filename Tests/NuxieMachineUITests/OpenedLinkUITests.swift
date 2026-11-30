import XCTest

/// A link the app opens while the machine's Experience shows, in the runtime
/// host app. The host launches with
/// `--nuxie-machine-paywall --nuxie-machine-navigate`: it sets the SDK up,
/// and "Finish onboarding" starts the machine suite's `router-navigate` with
/// `onboarding_completed`, which opens `home`. The app registers the
/// `nuxie-machine-host` scheme, and its open-URL hook hands each link to
/// `NuxieSDK.navigate(to:)`.
///
/// The link is opened through the system's default handler for its URL, as
/// another app or a web page would open it, once home's first frame is
/// drawn. `XCUIApplication.open(_:)` is not used: it launches the app with
/// the URL, as `launch()` does, so it can bring up a fresh app and never
/// reach the one showing. The app's process id and its scene's id, which
/// the host shows on hidden labels, must be the same after the open as
/// before it: the link reaches the scene already showing the Experience.
/// The oracle is
/// `Fixtures/router-navigate/main.test.nux`, "an address with a query
/// shows the code it carries": `/plans?code=FRIEND` pushes `plans`, which
/// shows `Code: FRIEND`. The pages are found the way a screen reader finds
/// them. Screenshots are kept.
final class OpenedLinkUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testALinkOpenedAfterTheFirstFrameShowsTheMatchedPage() throws {
        guard #available(iOS 16.4, *) else {
            throw XCTSkip("the system opens a URL for a UI test from iOS 16.4")
        }
        let app = XCUIApplication()
        app.launchArguments = ["--nuxie-machine-paywall", "--nuxie-machine-navigate"]
        app.launch()
        let finish = app.buttons["nuxie-machine-finish-onboarding"]
        XCTAssertTrue(finish.waitForExistence(timeout: 20), app.debugDescription)
        finish.tap()

        // Home's first frame is drawn: its lines are read.
        XCTAssertTrue(app.staticTexts["Home"].waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertFalse(app.staticTexts["Code: FRIEND"].exists, "home shows a code before any link")
        keep("link-1-home", app)

        let process = probe("nuxie-machine-process", app)
        let scene = probe("nuxie-machine-scene", app)

        let link = try XCTUnwrap(URL(string: "nuxie-machine-host://plans?code=FRIEND"))
        XCUIDevice.shared.system.open(link)

        // The link is the record's: plans is pushed over home and shows the
        // code the link carries. The app and its scene are the ones that
        // showed home, checked first so a failure says which one changed.
        let showsPlans = app.staticTexts["Plans"].waitForExistence(timeout: 20)
        XCTAssertEqual(probe("nuxie-machine-process", app), process,
                       "the link relaunched the app instead of reaching the one showing")
        XCTAssertEqual(probe("nuxie-machine-scene", app), scene,
                       "the link opened a new scene instead of reaching the one showing")
        XCTAssertTrue(showsPlans,
                      "the link did not show plans: \(app.debugDescription)\nSpringBoard: "
                          + XCUIApplication(bundleIdentifier: "com.apple.springboard").debugDescription)
        XCTAssertTrue(app.staticTexts["Code: FRIEND"].waitForExistence(timeout: 10),
                      "plans does not show the link's code: \(app.debugDescription)")
        waitUntilGone(app.staticTexts["Home"], "plans did not cover home")
        keep("link-2-plans", app)
    }

    /// The label of one of the host's hidden probes, once it is there.
    private func probe(_ identifier: String, _ app: XCUIApplication) -> String {
        let element = app.descendants(matching: .any)[identifier]
        XCTAssertTrue(element.waitForExistence(timeout: 10), "no \(identifier): \(app.debugDescription)")
        let label = element.label
        XCTAssertFalse(label.isEmpty, "\(identifier) is empty")
        return label
    }

    private func waitUntilGone(_ element: XCUIElement, _ what: String) {
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: element)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 10), .completed, "\(what): \(element)")
    }

    private func keep(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
