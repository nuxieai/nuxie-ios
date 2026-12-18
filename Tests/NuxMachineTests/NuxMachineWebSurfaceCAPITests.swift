#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import NuxMachine
import NuxMachineTestSupport
import XCTest

/// Verifies the static `nux-machine-v0.13.0` cross-surface web C API wrappers on
/// `NuxMachineSession` and `NuxMachineEdge`:
/// - `starts()` and `startEntrySurface(at:)` distinguishing `event web` (`.web`)
///   from native client starts (`.client`)
/// - Navigating native -> `surface="web"` emitting `.openWebSurface` with route,
///   params, query, and persisted state while setting `isWaitingWebSurface() == true`
/// - `webSurfaceCancel(now:)` rolling back mutated persisted state, clearing
///   `isWaitingWebSurface()`, and preserving the held native route
/// - `webSurfaceResume(route:params:stateJSON:mode:now:)` validating rejections
///   non-fatally, applying updated persisted state, transitioning onto the target
///   native route, and clearing `isWaitingWebSurface()`.
final class NuxMachineWebSurfaceCAPITests: XCTestCase {
    private static let hybridSource = """
    use navigate from "nux/app"

    routes nav
      paywall "/"
      web_checkout "/checkout/:plan"  surface="web"
      thank_you "/thanks"
      detail "/detail/:id"

    event web landed(utm: option<string>)
    event client upgrade_tapped()

    component HybridPaywall
      state selected_plan = "monthly" persist
      state paid = false persist

      on landed
        open_web_direct

      on upgrade_tapped
        open_paywall

      on navigate
        follow

      action open_paywall
        nav = push(nav, path("paywall"))

      action open_web_direct(utm: option<string>)
        nav = push(nav, path("web_checkout", "annual"))

      action follow(to: Location)
        selected_plan = "annual"
        nav = push(nav, to)

      action leave
        exit

      view
        for e in stack(nav) key=e.id
          if e.name == "paywall"
            PaywallView()  presentation="cover"
          if e.name == "web_checkout"
            WebCheckoutView()
          if e.name == "thank_you"
            ThankYouView(paid=paid, close=leave)
          if e.name == "detail"
            DetailView(item_id=e.params.id, close=leave)

    component PaywallView
      view
        column padding=24
          text "Paywall"

    component WebCheckoutView
      view
        column padding=24
          box id="checkout_slot"
            text "Checkout"

    component ThankYouView
      props
        paid: boolean
        close: action
      view
        column padding=24
          text "Thanks"
          button id="done" press=close
            text "Done"

    component DetailView
      props
        item_id: string
        close: action
      view
        column padding=24
          text item_id
          button id="done" press=close
            text "Done"
    """

    private static let hybridPlan = NuxMachinePlanSource(
        files: [NuxMachineSourceFile(path: "main.pr", text: hybridSource)],
        assets: [],
        root: "main",
        app: "app",
        experience: "exp_web_surface_capi",
        version: 1
    )

    private static func openNativeHybridSession() throws -> NuxMachineSession {
        let session = try NuxMachineSession(compiling: hybridPlan)
        let iosEnvironment = NuxMachineEnvironment(
            dark: false,
            textSize: 17,
            locale: "en-US",
            platform: "ios"
        )
        _ = try session.environment(iosEnvironment, now: 100)
        return session
    }

    func testStartsFiltersWebEntriesOutOfNativeClientStarts() throws {
        let session = try Self.openNativeHybridSession()

        let starts = try session.starts()
        XCTAssertEqual(starts.count, 2)
        XCTAssertEqual(starts[0].event, "landed")
        XCTAssertEqual(starts[0].surface, .web)
        XCTAssertEqual(starts[1].event, "upgrade_tapped")
        XCTAssertEqual(starts[1].place, .client)
        XCTAssertEqual(starts[1].surface, .client)

        let nativeClientStartEvents = starts
            .filter { $0.place == .client && $0.surface != .web }
            .map(\.event)
        XCTAssertEqual(nativeClientStartEvents, ["upgrade_tapped"])

        XCTAssertEqual(try session.startEntrySurface(at: 0), .web)
        XCTAssertEqual(try session.startEntrySurface(at: 1), .client)
        XCTAssertThrowsError(try session.startEntrySurface(at: -1)) { error in
            XCTAssertEqual(error as? NuxMachineError, .outOfRange)
        }
        XCTAssertThrowsError(try session.startEntrySurface(at: 2)) { error in
            XCTAssertEqual(error as? NuxMachineError, .outOfRange)
        }
        XCTAssertEqual(try session.startEntryClientReads(for: "landed"), [])

        // Native iOS declines `event web landed` without starting a record.
        XCTAssertThrowsError(try session.start(event: "landed", now: 150)) { error in
            guard case .notStarted = error as? NuxMachineError else {
                return XCTFail("Expected non-fatal .notStarted for web entry on native iOS, got \(error)")
            }
        }
        XCTAssertFalse(try session.recordOpen())
    }

    func testNavigateToWebSurfaceCancelRollbackAndResumeWithState() throws {
        let session = try Self.openNativeHybridSession()

        // Start native client entry -> mounts `paywall`.
        _ = try session.start(event: "upgrade_tapped", now: 200)
        XCTAssertEqual(try session.topRoute()?.route, "paywall")
        XCTAssertFalse(try session.isWaitingWebSurface())
        XCTAssertEqual(try session.slot("selected_plan"), .text("monthly"))
        XCTAssertEqual(try session.slot("paid"), .bool(false))

        // Navigate native -> `surface="web"` emits `.openWebSurface` and enters waiting mode.
        let navResult = try session.navigate(to: "/checkout/annual?coupon=SAVE20", now: 300)
        XCTAssertTrue(navResult.taken)
        XCTAssertTrue(try session.isWaitingWebSurface())
        XCTAssertEqual(try session.topRoute()?.route, "paywall")

        let openRow = try XCTUnwrap(navResult.rows.compactMap { row -> NuxMachineOpenWebSurface? in
            if case .openWebSurface(let surface) = row { return surface }
            return nil
        }.first)
        XCTAssertEqual(openRow.route, "web_checkout")
        XCTAssertEqual(openRow.params, ["plan": "annual"])
        XCTAssertEqual(openRow.query, "coupon=SAVE20")

        let persistedByName = Dictionary(uniqueKeysWithValues: openRow.persistedState.map { ($0.name, $0.value) })
        XCTAssertEqual(persistedByName["selected_plan"], .text("annual"))
        XCTAssertEqual(persistedByName["paid"], .bool(false))

        // Cancel rolls back transition-step mutations, clears waiting state, and keeps `paywall`.
        _ = try session.webSurfaceCancel(now: 400)
        XCTAssertFalse(try session.isWaitingWebSurface())
        XCTAssertEqual(try session.topRoute()?.route, "paywall")
        XCTAssertEqual(try session.slot("selected_plan"), .text("monthly"))
        XCTAssertEqual(try session.slot("paid"), .bool(false))

        // Re-open web surface, verify oversized resume is rejected non-fatally while staying waiting.
        let secondNav = try session.navigate(to: "/checkout/annual?coupon=SAVE20", now: 500)
        XCTAssertTrue(secondNav.taken)
        XCTAssertTrue(try session.isWaitingWebSurface())

        let hugeState = #"{"selected_plan":""# + String(repeating: "x", count: 70_000) + #""}"#
        XCTAssertThrowsError(
            try session.webSurfaceResume(
                route: "thank_you",
                params: [],
                stateJSON: hugeState,
                mode: .replace,
                now: 550
            )
        ) { error in
            if case .faulted = error as? NuxMachineError {
                XCTFail("Oversized resume should be rejected without faulting the session")
            }
        }
        XCTAssertTrue(try session.isWaitingWebSurface())
        XCTAssertEqual(try session.topRoute()?.route, "paywall")

        // Valid `.replace` resume transitions to `thank_you`, applies persisted state, and clears wait.
        let resumeRows = try session.webSurfaceResume(
            route: "thank_you",
            params: [],
            stateJSON: #"{"paid":true}"#,
            mode: .replace,
            now: 600
        )
        XCTAssertTrue(resumeRows.contains { row in
            if case .present(route: "thank_you", _, _) = row { return true }
            return false
        })
        XCTAssertFalse(try session.isWaitingWebSurface())
        XCTAssertEqual(try session.topRoute()?.route, "thank_you")
        XCTAssertEqual(try session.presented().map(\.route), ["thank_you"])
        XCTAssertEqual(try session.slot("paid"), .bool(true))
        XCTAssertEqual(try session.slot("selected_plan"), .text("annual"))
    }

    func testWebSurfaceResumePushWithParamsAndGoReturnModes() throws {
        // `.push` return with positional route parameter keeps held `paywall` underneath.
        let pushSession = try Self.openNativeHybridSession()
        _ = try pushSession.start(event: "upgrade_tapped", now: 200)
        let pushNav = try pushSession.navigate(to: "/checkout/annual", now: 300)
        XCTAssertTrue(pushNav.taken)
        XCTAssertTrue(try pushSession.isWaitingWebSurface())
        let pushOpenRow = try XCTUnwrap(pushNav.rows.compactMap { row -> NuxMachineOpenWebSurface? in
            if case .openWebSurface(let surface) = row { return surface }
            return nil
        }.first)
        XCTAssertEqual(pushOpenRow.route, "web_checkout")
        XCTAssertEqual(pushOpenRow.params, ["plan": "annual"])
        XCTAssertNil(pushOpenRow.query)

        _ = try pushSession.webSurfaceResume(
            route: "detail",
            params: ["order_42"],
            stateJSON: "",
            mode: .push,
            now: 400
        )
        XCTAssertFalse(try pushSession.isWaitingWebSurface())
        XCTAssertEqual(try pushSession.presented().map(\.route), ["paywall", "detail"])
        XCTAssertEqual(try pushSession.topRoute()?.route, "detail")

        // `.go` return lands on `thank_you` with updated persisted state and clears wait.
        let goSession = try Self.openNativeHybridSession()
        _ = try goSession.start(event: "upgrade_tapped", now: 200)
        let goNav = try goSession.navigate(to: "/checkout/annual", now: 300)
        XCTAssertTrue(goNav.taken)
        XCTAssertTrue(try goSession.isWaitingWebSurface())

        _ = try goSession.webSurfaceResume(
            route: "thank_you",
            params: [],
            stateJSON: #"{"paid":true}"#,
            mode: .go,
            now: 400
        )
        XCTAssertFalse(try goSession.isWaitingWebSurface())
        XCTAssertEqual(try goSession.topRoute()?.route, "thank_you")
        XCTAssertEqual(try goSession.slot("paid"), .bool(true))
    }

    func testEdgeDeliversOpenWebSurfaceCancelAndResumeEndToEnd() async throws {
        let recorder = WebSurfaceReportRecorder()
        let edge = try NuxMachineEdge(
            plan: Self.hybridPlan,
            store: NuxMachineStandInStore(),
            bytes: NoFolderFiles(),
            onReport: { recorder.record($0) }
        )
        defer { Task { try? await edge.close() } }

        let starts = try await edge.declaredStarts()
        XCTAssertEqual(starts.map(\.event), ["landed", "upgrade_tapped"])
        XCTAssertEqual(starts.map(\.surface), [.web, .client])

        let nativeClientStarts = starts
            .filter { $0.place == .client && $0.surface != .web }
            .map(\.event)
        XCTAssertEqual(nativeClientStarts, ["upgrade_tapped"])

        let iosEnvironment = NuxMachineEnvironment(
            dark: false,
            textSize: 17,
            locale: "en-US",
            platform: "ios"
        )
        await edge.environment(iosEnvironment, now: 900)

        await edge.start(event: "landed", now: 950)
        let stackAfterWebEvent = await edge.stack
        XCTAssertTrue(stackAfterWebEvent.isEmpty)

        await edge.start(event: "upgrade_tapped", now: 1_000)
        let initialStack = await edge.stack
        XCTAssertEqual(initialStack.map(\.route), ["paywall"])
        let initialWaiting = await edge.isWaitingWebSurface()
        XCTAssertFalse(initialWaiting)

        let taken = await edge.navigate(to: "/checkout/annual?coupon=SAVE20", now: 1_100)
        XCTAssertTrue(taken)
        let waitingAfterNav = await edge.isWaitingWebSurface()
        XCTAssertTrue(waitingAfterNav)

        let openPayload = try XCTUnwrap(recorder.openWebSurfacePayloads.last)
        XCTAssertEqual(openPayload.route, "web_checkout")
        XCTAssertEqual(openPayload.params, ["plan": "annual"])
        XCTAssertEqual(openPayload.query, "coupon=SAVE20")

        let cancelled = await edge.webSurfaceCancel(now: 1_200)
        XCTAssertTrue(cancelled)
        let waitingAfterCancel = await edge.isWaitingWebSurface()
        XCTAssertFalse(waitingAfterCancel)
        let rolledBackPlan = try await edge.slot("selected_plan")
        XCTAssertEqual(rolledBackPlan, .text("monthly"))
        let stackAfterCancel = await edge.stack
        XCTAssertEqual(stackAfterCancel.map(\.route), ["paywall"])

        let secondTaken = await edge.navigate(to: "/checkout/annual?coupon=SAVE20", now: 1_300)
        XCTAssertTrue(secondTaken)
        let waitingBeforeResume = await edge.isWaitingWebSurface()
        XCTAssertTrue(waitingBeforeResume)

        let resumed = await edge.webSurfaceResume(
            route: "thank_you",
            params: [],
            stateJSON: #"{"paid":true}"#,
            mode: .replace,
            now: 1_400
        )
        XCTAssertTrue(resumed)
        let waitingAfterResume = await edge.isWaitingWebSurface()
        XCTAssertFalse(waitingAfterResume)
        let finalStack = await edge.stack
        XCTAssertEqual(finalStack.map(\.route), ["thank_you"])
        let paid = try await edge.slot("paid")
        XCTAssertEqual(paid, .bool(true))
        let fault = await edge.fault
        XCTAssertNil(fault)

        try await edge.close()
    }
}

private final class WebSurfaceReportRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var reports: [NuxMachineEdgeReport] = []

    func record(_ report: NuxMachineEdgeReport) {
        lock.withLock {
            reports.append(report)
        }
    }

    var openWebSurfacePayloads: [NuxMachineOpenWebSurface] {
        lock.withLock {
            reports.flatMap { report -> [NuxMachineOpenWebSurface] in
                guard case .delivered(_, let rows) = report else { return [] }
                return rows.compactMap { row in
                    if case .openWebSurface(let surface) = row { return surface }
                    return nil
                }
            }
        }
    }
}
#endif
