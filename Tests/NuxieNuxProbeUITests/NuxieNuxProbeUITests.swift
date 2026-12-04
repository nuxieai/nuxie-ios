import StoreKitTest
import XCTest

// FOR A MANUAL RUN ONLY. This target exists only while the Nux machine's
// tests-only library is staged, it is not part of any suite, and its run
// needs a local stack (docs/nux-local-run.md).

/// The runtime host app in its `--nuxie-nux-ingest` mode, launched from a UI
/// test so that StoreKit's test environment answers it from
/// `Stillwater.storekit`.
///
/// Xcode hands a scheme's StoreKit configuration to an app only when it
/// launches the app itself, so an app a UI test launches, or one launched with
/// `simctl`, sees no products. A session this test makes before it launches
/// the app does reach it: the configuration is the app's (its bundle ID's) on
/// that simulator, and stays so after the test ends, so a later
/// `simctl launch` of the app sees the products too.
///
/// The settings come from the runner's environment and are handed to the app
/// as its own: `NUXIE_NUX_INGEST`, `NUXIE_NUX_API_KEY`, `NUXIE_NUX_PERSON`,
/// `NUXIE_NUX_EVENT`, `NUXIE_NUX_PRODUCTS` and `TZ`. `xcodebuild` passes a
/// variable to the runner when it is set as `TEST_RUNNER_<name>`.
final class NuxieNuxProbeUITests: XCTestCase {
    private static let forwarded = ["NUXIE_NUX_INGEST", "NUXIE_NUX_API_KEY", "NUXIE_NUX_PERSON",
                                    "NUXIE_NUX_EVENT", "NUXIE_NUX_PRODUCTS", "TZ"]
    private static let stillwater = ["stillwater.pro.yearly", "stillwater.pro.monthly", "stillwater.pro.yearly.offer"]

    private var session: SKTestSession?

    override func setUpWithError() throws {
        continueAfterFailure = false
        let session = try SKTestSession(configurationFileNamed: "Stillwater")
        // The purchase sheet shows, as a person sees it; the test taps it.
        session.disableDialogs = false
        self.session = session
    }

    /// Stillwater's three subscriptions load in the app, with their prices,
    /// and the app reads the time zone it was launched in.
    func testStillwaterProductsLoad() throws {
        let app = launch()
        let products = try waitForProducts(app)
        print("NUX-PROBE \(products.label.replacingOccurrences(of: "\n", with: "; "))")
        for id in Self.stillwater {
            XCTAssertTrue(products.label.contains("\(id): "), products.label)
        }
        XCTAssertFalse(products.label.contains("not in the store"), products.label)

        let clock = app.staticTexts["nux-probe-clock"]
        print("NUX-PROBE \(clock.label)")
        if let zone = ProcessInfo.processInfo.environment["TZ"], !zone.isEmpty {
            XCTAssertTrue(clock.label.hasPrefix("Time zone: \(zone) "), clock.label)
        }
        attach(app, "products")
    }

    /// A purchase made straight through StoreKit returns once the sheet is
    /// tapped: Subscribe, then OK. The transaction is cleared after, so the
    /// simulator owns nothing for a run that follows.
    func testPurchaseSheetReturns() throws {
        let session = try XCTUnwrap(session)
        session.clearTransactions()
        addTeardownBlock { session.clearTransactions() }
        let app = launch()
        _ = try waitForProducts(app)
        let log = app.textViews["nux-probe-log"]
        app.buttons["nux-probe-buy"].tap()

        let deadline = Date().addingTimeInterval(90)
        while Date() < deadline {
            let text = log.value as? String ?? ""
            if let line = text.split(separator: "\n").last(where: { $0.contains("StoreKit sheet: stillwater") }) {
                print("NUX-PROBE \(line)")
                attach(app, "purchase")
                // Only a verified transaction passes: the probe writes an
                // unverified one as "unverified transaction".
                XCTAssertTrue(line.contains("StoreKit sheet: stillwater.pro.yearly verified transaction "),
                              String(line))
                return
            }
            tapPurchaseSheet(app)
            sleep(1)
        }
        attach(app, "purchase-timeout")
        XCTFail("The purchase did not return in 90 s: \(log.value ?? "")")
    }

    /// The manual run: the app launched against the ingest, held for
    /// `NUXIE_NUX_RUN_MINUTES` minutes (skipped when that is not set) while
    /// whoever runs it drives the screen. Each purchase sheet that shows is
    /// tapped through (Subscribe, then OK). Closing the app (`simctl
    /// terminate`) and opening it again (`simctl launch`) do not end the run.
    /// Not `testRun`: that is XCTest's own `testRun` property, and XCTest
    /// calls its getter for a test of that name, so the body never ran.
    func testManualRun() throws {
        guard let minutes = Double(ProcessInfo.processInfo.environment["NUXIE_NUX_RUN_MINUTES"] ?? "") else {
            throw XCTSkip("A manual run: set TEST_RUNNER_NUXIE_NUX_RUN_MINUTES to hold the app for that long")
        }
        let app = launch()
        let products = try waitForProducts(app)
        print("NUX-PROBE \(products.label.replacingOccurrences(of: "\n", with: "; "))")
        print("NUX-PROBE run for \(minutes) minutes")
        let deadline = Date().addingTimeInterval(minutes * 60)
        while Date() < deadline {
            tapPurchaseSheet(app)
            sleep(2)
        }
        attach(app, "run-end")
    }

    /// The products label once StoreKit has answered with every product. On a
    /// Simulator where no session was made before, the first session's
    /// configuration does not reach the app it launches: StoreKit finds none
    /// of the products. Each miss makes a new session and launches the app
    /// again.
    private func waitForProducts(_ app: XCUIApplication) throws -> XCUIElement {
        let answered = NSPredicate(format: "NOT (label BEGINSWITH 'Products: loading')")
        let started = Date()
        for attempt in 1...8 {
            let products = app.staticTexts["nux-probe-products"]
            XCTAssertTrue(products.waitForExistence(timeout: 60), app.debugDescription)
            wait(for: [expectation(for: answered, evaluatedWith: products)], timeout: 60)
            let seconds = Int(Date().timeIntervalSince(started))
            if !products.label.contains("not in the store") && !products.label.contains("failed") {
                print("NUX-PROBE products answered at attempt \(attempt), \(seconds) s")
                return products
            }
            print("NUX-PROBE attempt \(attempt), \(seconds) s: "
                  + products.label.replacingOccurrences(of: "\n", with: "; "))
            app.terminate()
            let session = try SKTestSession(configurationFileNamed: "Stillwater")
            session.disableDialogs = false
            self.session = session
            sleep(5)
            app.launch()
        }
        let products = app.staticTexts["nux-probe-products"]
        XCTFail("StoreKit did not answer with the products: \(products.label)")
        return products
    }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--nuxie-nux-ingest"]
        let environment = ProcessInfo.processInfo.environment
        for name in Self.forwarded {
            if let value = environment[name], !value.isEmpty {
                app.launchEnvironment[name] = value
            }
        }
        app.launch()
        return app
    }

    /// The sheet StoreKit draws over the app, and its confirmation: drawn by
    /// the system, so looked for there as well as in the app.
    private func tapPurchaseSheet(_ app: XCUIApplication) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for name in ["Subscribe", "OK"] {
            for owner in [springboard, app] {
                let button = owner.buttons[name]
                if button.exists, button.isHittable {
                    print("NUX-PROBE tapped \(name)")
                    button.tap()
                }
            }
        }
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
