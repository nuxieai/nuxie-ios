import XCTest

/// An app built from the SDK runs a Nux Experience from the plan and views a
/// server compiled. The runtime host app launches with
/// `--nuxie-nux-folder two-starts-first,two-starts-second` and
/// `--nuxie-nux-event opened`: the SDK is set up with the machine's host as
/// its Nux Experience runner, the two `nux build` folders are the profile's
/// publications in that order, and the app triggers `opened` through the
/// SDK. Both Experiences start on it (their `main.pr`), one at a time in
/// that order. The first, a sheet that shows "The first Experience", takes
/// the screen. When the second's turn comes the first's sheet shows, so its
/// session is told the screen is not clear, and its entry, which needs a
/// client and has no `within`, does not start: the cover that shows "The
/// second Experience" never opens, before or after the first is closed.
final class PrimerFolderUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testTheFirstListedExperienceShowsAndTheSecondDoesNotStartUnderIt() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--nuxie-nux-folder", "two-starts-first,two-starts-second",
                               "--nuxie-nux-event", "opened"]
        app.launch()
        XCTAssertTrue(app.staticTexts["The first Experience"].waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertFalse(app.staticTexts["The second Experience"].exists, app.debugDescription)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "nux-folder-first"
        shot.lifetime = .keepAlways
        add(shot)

        app.buttons["Close"].tap()
        XCTAssertTrue(app.staticTexts["The first Experience"].waitForNonExistence(timeout: 15), app.debugDescription)
        XCTAssertFalse(app.staticTexts["The second Experience"].waitForExistence(timeout: 3), app.debugDescription)
    }
}
