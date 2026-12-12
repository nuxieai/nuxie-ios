import StoreKitTest
import XCTest

// FOR A MANUAL RUN ONLY. This target exists only while the Nux machine's
// tests-only library is staged, it is not part of any suite, and its run
// needs a local stack (docs/primer-local-run.md).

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
final class NuxiePrimerProbeUITests: XCTestCase {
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

    /// Stillwater's evening offer, driven end to end with nobody's hands:
    /// the start event, the paywall, closing it, the app closed, 18:00 passing
    /// on the phone's clock while it is closed, the app opened again, the offer
    /// the server held, and its purchase through StoreKit's test environment.
    /// Each step checks the screen before the next and fails with what it
    /// saw. Skipped without `NUXIE_NUX_INGEST`; needs `TZ`, a zone where 18:00
    /// comes soon (docs/primer-local-run.md), and a new `NUXIE_NUX_PERSON`.
    func testScriptedEveningOffer() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["NUXIE_NUX_INGEST"].map({ !$0.isEmpty }) == true else {
            throw XCTSkip("A run against a stack: set TEST_RUNNER_NUXIE_NUX_INGEST and the rest")
        }
        let zoneName = try XCTUnwrap(environment["TZ"], "Set TEST_RUNNER_TZ to a zone where 18:00 comes soon")
        let zone = try XCTUnwrap(TimeZone(identifier: zoneName), "Not a zone: \(zoneName)")
        let session = try XCTUnwrap(session)
        session.clearTransactions()

        // 1. Opened, with the products and the Experience's files on the phone.
        let app = try open()
        step(app, "1-opened")

        // 2. The start event shows the paywall.
        app.buttons["nux-probe-send"].tap()
        let notNow = element(app, labeled: "Not now", "the paywall after the start event", timeout: 60)
        step(app, "2-paywall")

        // 3. Closing it leaves no paywall.
        notNow.tap()
        waitUntil(app, "the paywall gone after Not now", timeout: 30) {
            !self.label(app, "Not now").exists
        }
        step(app, "3-paywall-closed")

        // 4. The app is closed, and 18:00 passes on the phone's clock.
        app.terminate()
        XCTAssertEqual(app.state, .notRunning, "The app did not close")
        let six = nextSix(after: Date(), in: zone)
        let wait = six.timeIntervalSinceNow + 45
        print("NUX-PROBE closed; 18:00 in \(zoneName) is \(six), waiting \(Int(wait)) s")
        XCTAssertLessThan(wait, 3 * 3600, "18:00 in \(zoneName) is too far off; pick a zone where it comes soon")
        // The only wait that is not a check: the evening has to come.
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        print("NUX-PROBE past 18:00 in \(zoneName): \(Date())")

        // 5. Opened again, the offer the server held is shown.
        app.launch()
        let claim = element(app, labeled: "Claim the offer", "the evening offer after reopening", timeout: 120)
        XCTAssertTrue(label(app, "No thanks").exists, "The offer has no \"No thanks\": \(app.debugDescription)")
        step(app, "5-offer")

        // 6. Its purchase completes in StoreKit's test environment.
        let done = buyThroughSheet(app, pressing: claim, "Claim the offer")
        step(app, "6-done")

        // 7. Finishing closes the Experience, and the server took the purchase.
        finish(app, done)
        step(app, "7-finished")
        waitForPurchaseAccepted(app)
        print("NUX-PROBE log at the end:\n\(probeLog(app))")
    }

    /// Stillwater's paywall bought at once: the start event, the paywall,
    /// Continue, the StoreKit sheet, and the done screen, which only the
    /// Experience's `purchased` branch shows. The server must take the
    /// purchase: the probe logs `POST /purchase 200`. Skipped without
    /// `NUXIE_NUX_INGEST`; needs a new `NUXIE_NUX_PERSON` whose plan is free.
    func testScriptedPurchase() throws {
        guard ProcessInfo.processInfo.environment["NUXIE_NUX_INGEST"].map({ !$0.isEmpty }) == true else {
            throw XCTSkip("A run against a stack: set TEST_RUNNER_NUXIE_NUX_INGEST and the rest")
        }
        let session = try XCTUnwrap(session)
        session.clearTransactions()

        // 1. Opened, with the products and the Experience's files on the phone.
        let app = try open()
        step(app, "1-opened")

        // 2. The start event shows the paywall.
        app.buttons["nux-probe-send"].tap()
        let buy = element(app, labeled: "Continue", "the paywall after the start event", timeout: 60)
        step(app, "2-paywall")

        // 3. Its purchase completes in StoreKit's test environment.
        let done = buyThroughSheet(app, pressing: buy, "Continue")
        step(app, "3-done")

        // 4. Finishing closes the Experience, and the server took the purchase.
        finish(app, done)
        step(app, "4-finished")
        waitForPurchaseAccepted(app)
        print("NUX-PROBE log at the end:\n\(probeLog(app))")
    }

    /// The app launched against the ingest, with the products and the
    /// Experience's files on the phone. The plan and views are fetched only
    /// when the phone lacks them; the session has opened once it has asked
    /// and taken its copy.
    private func open() throws -> XCUIApplication {
        let app = launch()
        _ = try waitForProducts(app)
        let log = app.textViews["nux-probe-log"]
        waitUntil(app, "the Experience's session opened via Sync or Nux transport", timeout: 60) {
            let text = log.value as? String ?? ""
            let legacyReady = text.contains("/nux ask_if_current 200") && text.contains("/nux take_copy 200")
            let syncReady = text.split(separator: "\n").contains { line in
                line.contains("/v1/sync") && line.contains("word") && line.contains(" 200")
            }
            return legacyReady || syncReady
        }
        return app
    }

    /// Presses `button` and taps the StoreKit sheet through until the done
    /// screen shows; answers its "Start listening" button.
    private func buyThroughSheet(_ app: XCUIApplication, pressing button: XCUIElement,
                                 _ name: String) -> XCUIElement {
        button.tap()
        let done = label(app, "Start listening")
        let deadline = Date().addingTimeInterval(120)
        while !done.exists && Date() < deadline {
            tapPurchaseSheet(app)
            sleep(1)
        }
        if !done.exists {
            attach(app, "purchase-timeout")
            XCTFail("No done screen 120 s after \(name). Log:\n\(probeLog(app))\nScreen:\n\(app.debugDescription)")
        }
        XCTAssertTrue(label(app, "Welcome to Stillwater Pro.").exists, app.debugDescription)
        return done
    }

    /// Taps the done screen's "Start listening", which closes the Experience.
    /// The done screen fills the window; when XCUITest finds no hit point on
    /// the button, the tap goes to the button's own frame.
    private func finish(_ app: XCUIApplication, _ done: XCUIElement) {
        if done.isHittable {
            done.tap()
        } else {
            print("NUX-PROBE Start listening is not hittable at \(done.frame); tapping its frame")
            done.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        waitUntil(app, "the done screen gone after Start listening", timeout: 30) {
            !self.label(app, "Start listening").exists
        }
    }

    /// The server took the purchase: the probe logs `POST /purchase 200`.
    /// Reporting a purchase is background work the SDK retries, and the store
    /// answers the Experience before it ends, so this waits for the line
    /// instead of ordering it against the screen.
    private func waitForPurchaseAccepted(_ app: XCUIApplication) {
        // The probe's log names a request by its host and path, the host
        // being NUXIE_NUX_INGEST's, such as localhost or 127.0.0.1.
        let host = ProcessInfo.processInfo.environment["NUXIE_NUX_INGEST"]
            .flatMap { URL(string: $0)?.host } ?? "localhost"
        let legacyReport = "POST \(host)/purchase "
        let syncReport = "POST \(host)/v1/purchase "
        waitUntil(app, "the purchase taken by the server (POST /v1/purchase 200)", timeout: 120) {
            let text = self.probeLog(app)
            return text.contains(syncReport + "200") || text.contains(legacyReport + "200")
        }
        let line = probeLog(app).split(separator: "\n").last {
            $0.contains(syncReport) || $0.contains(legacyReport)
        }
        print("NUX-PROBE purchase report: \(line.map(String.init) ?? "none")")
    }

    /// The probe's log, or a note when an Experience's screen covers it.
    private func probeLog(_ app: XCUIApplication) -> String {
        let log = app.textViews["nux-probe-log"]
        guard log.exists else { return "(the probe's log is covered by the Experience)" }
        return log.value as? String ?? ""
    }

    private func label(_ app: XCUIApplication, _ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", text)).firstMatch
    }

    private func element(_ app: XCUIApplication, labeled text: String, _ what: String,
                         timeout: TimeInterval) -> XCUIElement {
        let found = label(app, text)
        if !found.waitForExistence(timeout: timeout) {
            attach(app, "missing-\(text)")
            XCTFail("No \(what) (\"\(text)\") in \(Int(timeout)) s. Log:\n"
                    + "\(probeLog(app))\nScreen:\n\(app.debugDescription)")
        }
        return found
    }

    private func waitUntil(_ app: XCUIApplication, _ what: String, timeout: TimeInterval,
                           _ condition: @escaping () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                attach(app, "timeout")
                XCTFail("Not \(what) in \(Int(timeout)) s. Log:\n"
                        + "\(probeLog(app))\nScreen:\n\(app.debugDescription)")
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
    }

    private func step(_ app: XCUIApplication, _ name: String) {
        print("NUX-PROBE step \(name) at \(Date())")
        attach(app, name)
    }

    private func nextSix(after now: Date, in zone: TimeZone) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.nextDate(after: now, matching: DateComponents(hour: 18, minute: 0, second: 0),
                                 matchingPolicy: .nextTime)!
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
