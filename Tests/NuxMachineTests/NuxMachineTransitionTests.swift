#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import UIKit
import XCTest
@testable import NuxEngine
@testable import NuxMachine

/// Verifies pre-first-frame canvas backgrounds, shell polarity / status-bar
/// legibility, shimmer live-reconfiguration, and inline root-segment transition
/// retention & cleanup in `NuxMachineScreenViewController`,
/// `NuxMachineSheetPresenter`, and `ExperienceShellShimmerView`.
@MainActor
final class NuxMachineTransitionTests: XCTestCase {
    private struct EmptyStore: NuxMachineStore {
        func perform(_ call: NuxMachineCall) -> Task<NuxMachineReply, any Error> {
            Task { throw NuxMachineStoreFault.unknownExtern(call.externName) }
        }
    }

    private struct EmptyByteSource: NuxMachineByteSource {
        func bytes(for path: String) async throws -> Data {
            throw NuxMachineByteSourceFault.noFile(path)
        }
    }

    private static func loadViewsSlice1Plan() throws -> Data {
        if let bundleURL = Bundle(for: NuxMachineTransitionTests.self).url(
            forResource: "plan",
            withExtension: "bin",
            subdirectory: "bytes/views-slice-1"
        ) {
            return try Data(contentsOf: bundleURL)
        }
        let fallbackURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/bytes/views-slice-1/plan.bin")
        return try Data(contentsOf: fallbackURL)
    }

    private func makeLoopAndEdge() throws -> (NuxMachineScreenLoop, NuxMachineEdge) {
        let plan = try Self.loadViewsSlice1Plan()
        let session = try NuxMachineSession(plan: plan)
        let edge = NuxMachineEdge(
            session: session,
            store: EmptyStore(),
            bytes: EmptyByteSource(),
            engineStepDeadline: NuxMachineEdge.defaultEngineStepDeadline,
            onReport: { _ in }
        )
        return (NuxMachineScreenLoop(edge: edge), edge)
    }

    private func makeStartedInlinePresenter(
        presentationMode: NuxMachinePresentationMode = .automatic,
        reducesMotion: Bool = false
    ) async throws -> (container: UIViewController, presenter: NuxMachineSheetPresenter, initialSegment: NuxMachineSegmentController) {
        let plan = try Self.loadViewsSlice1Plan()
        let container = UIViewController()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let presenter = NuxMachineSheetPresenter(
            inlineContainer: container,
            presentationMode: presentationMode,
            onStatus: { _ in }
        )
        presenter.reducesMotion = reducesMotion
        await presenter.start(event: "opened") { onReport in
            let session = try NuxMachineSession(plan: plan)
            let addresses = try NuxMachineSession(plan: plan)
            let edge = NuxMachineEdge(
                session: session,
                store: EmptyStore(),
                bytes: EmptyByteSource(),
                engineStepDeadline: NuxMachineEdge.defaultEngineStepDeadline,
                onReport: onReport
            )
            return (edge: edge, addresses: addresses)
        }
        let initialSegment = try XCTUnwrap(
            container.children.first as? NuxMachineSegmentController,
            "inline presenter must mount initial root segment"
        )
        XCTAssertEqual(container.children.count, 1)
        return (container, presenter, initialSegment)
    }

    private func openDrawableRuntime() async throws -> (edge: NuxMachineEdge, runtime: NuxieNativeRuntime) {
        let (_, edge) = try makeLoopAndEdge()
        await edge.start(event: "opened", now: 1_000)
        await edge.assetsAnswered()
        await edge.frame(elapsedSeconds: 0, now: 1_000)
        let openedScreen = await edge.screen()
        let runtime = try XCTUnwrap(openedScreen, "views-slice-1 must open a live NuxieNativeRuntime")
        try await runtime.setLayoutSize(width: 390, height: 844)
        await edge.frame(elapsedSeconds: 0, now: 1_016)
        return (edge, runtime)
    }

    private static func findView(id: String, in root: UIView) -> UIView? {
        if root.accessibilityIdentifier == id { return root }
        for child in root.subviews {
            if let match = findView(id: id, in: child) { return match }
        }
        return nil
    }

    private static func assertColor(
        _ color: UIColor?,
        matchesARGB argb: UInt32,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let resolved = try XCTUnwrap(color, "expected non-nil UIColor", file: file, line: line)
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        XCTAssertTrue(resolved.getRed(&r, green: &g, blue: &b, alpha: &a), "color must convert to sRGB", file: file, line: line)
        XCTAssertEqual(r, CGFloat((argb >> 16) & 0xff) / 255, accuracy: 0.002, file: file, line: line)
        XCTAssertEqual(g, CGFloat((argb >> 8) & 0xff) / 255, accuracy: 0.002, file: file, line: line)
        XCTAssertEqual(b, CGFloat(argb & 0xff) / 255, accuracy: 0.002, file: file, line: line)
        XCTAssertEqual(a, CGFloat((argb >> 24) & 0xff) / 255, accuracy: 0.002, file: file, line: line)
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 2.0,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting until \(description)", file: file, line: line)
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    // MARK: - Canvas Background & Status Bar Tests

    func testOpaqueCanvasSetsContainerLoadingAndRecoveryBackgroundBeforeFrameOne() async throws {
        let (loop, edge) = try makeLoopAndEdge()
        defer { Task { try? await edge.close() } }

        let opaqueCanvas: UInt32 = 0xFF1A_2B3C
        let presented = NuxMachinePresented(
            shown: NuxMachineShown(journey: 1, instance: 10),
            route: "opaque-cover",
            presentation: .cover,
            canvas: opaqueCanvas
        )
        let screen = NuxMachineScreenViewController(
            presenting: presented,
            loop: loop,
            assets: .waiting(["assets/hero.png"])
        )
        screen.loadViewIfNeeded()

        XCTAssertEqual(screen.framesDrawn, 0)
        try Self.assertColor(screen.view.backgroundColor, matchesARGB: opaqueCanvas)
        let loadingView = try XCTUnwrap(Self.findView(id: "nuxie-experience-loading-shell", in: screen.view))
        try Self.assertColor(loadingView.backgroundColor, matchesARGB: opaqueCanvas)
        let recoveryView = try XCTUnwrap(Self.findView(id: "nuxie-experience-recovery-shell", in: screen.view))
        try Self.assertColor(recoveryView.backgroundColor, matchesARGB: opaqueCanvas)
    }

    func testDefaultWhiteCanvasAdaptsToSystemBarsPolarityAndKeepsAdaptiveShell() async throws {
        let (loop, edge) = try makeLoopAndEdge()
        defer { Task { try? await edge.close() } }

        // 1. Light scene (statusLightInk == false) with compiler default white canvas:
        //    paints `#FFFFFF` pre-frame-1 even inside a dark-mode host, while keeping
        //    loading/recovery shells on adaptive `.systemBackground`.
        let lightScenePresented = NuxMachinePresented(
            shown: NuxMachineShown(journey: 1, instance: 11),
            route: "light-scene",
            presentation: .cover,
            systemBars: NuxMachineSystemBars(
                statusLightInk: false,
                statusVisible: true,
                homeLightInk: false,
                homeAutoHide: false
            ),
            canvas: 0xFFFF_FFFF
        )
        let lightScene = NuxMachineScreenViewController(
            presenting: lightScenePresented,
            loop: loop,
            assets: .waiting(["assets/hero.png"])
        )
        lightScene.overrideUserInterfaceStyle = .dark
        lightScene.loadViewIfNeeded()

        try Self.assertColor(lightScene.view.backgroundColor, matchesARGB: 0xFFFF_FFFF)
        let lightLoading = try XCTUnwrap(Self.findView(id: "nuxie-experience-loading-shell", in: lightScene.view))
        let lightRecovery = try XCTUnwrap(Self.findView(id: "nuxie-experience-recovery-shell", in: lightScene.view))
        XCTAssertEqual(lightLoading.backgroundColor, .systemBackground)
        XCTAssertEqual(lightRecovery.backgroundColor, .systemBackground)
        XCTAssertEqual(lightScene.preferredStatusBarStyle, .default)

        // 2. Dark scene (statusLightInk == true) with compiler default white canvas:
        //    uses dark ground pre-frame-1 so dark experiences do not flash blinding white.
        let darkScenePresented = NuxMachinePresented(
            shown: NuxMachineShown(journey: 1, instance: 12),
            route: "dark-scene",
            presentation: .cover,
            systemBars: NuxMachineSystemBars(
                statusLightInk: true,
                statusVisible: true,
                homeLightInk: true,
                homeAutoHide: false
            ),
            canvas: 0xFFFF_FFFF
        )
        let darkScene = NuxMachineScreenViewController(
            presenting: darkScenePresented,
            loop: loop,
            assets: .waiting(["assets/hero.png"])
        )
        darkScene.overrideUserInterfaceStyle = .light
        darkScene.loadViewIfNeeded()

        let expectedDarkGround = UIColor.systemBackground.resolvedColor(
            with: UITraitCollection(userInterfaceStyle: .dark)
        )
        XCTAssertEqual(darkScene.view.backgroundColor, expectedDarkGround)
        let darkLoading = try XCTUnwrap(Self.findView(id: "nuxie-experience-loading-shell", in: darkScene.view))
        XCTAssertEqual(darkLoading.backgroundColor, .systemBackground)
        XCTAssertEqual(darkScene.preferredStatusBarStyle, .default)

        // Reactive systemBars polarity flip updates container background on default white canvas.
        darkScene.applySystemBars(
            NuxMachineSystemBars(
                statusLightInk: false,
                statusVisible: true,
                homeLightInk: false,
                homeAutoHide: false
            ),
            animated: false
        )
        try Self.assertColor(darkScene.view.backgroundColor, matchesARGB: 0xFFFF_FFFF)

        // 3. No systemBars hint with compiler default white canvas adapts via `.systemBackground`.
        let unknownBarsPresented = NuxMachinePresented(
            shown: NuxMachineShown(journey: 1, instance: 13),
            route: "no-bars-hint",
            presentation: .cover,
            systemBars: nil,
            canvas: 0xFFFF_FFFF
        )
        let unknownBarsScreen = NuxMachineScreenViewController(presenting: unknownBarsPresented, loop: loop)
        unknownBarsScreen.loadViewIfNeeded()
        XCTAssertEqual(unknownBarsScreen.view.backgroundColor, .systemBackground)

        // `follow(_:)` syncs updated canvas values onto an already-loaded Screen.
        unknownBarsScreen.follow(NuxMachinePresented(
            shown: unknownBarsPresented.shown,
            route: "no-bars-hint",
            presentation: .cover,
            canvas: 0xFF12_3456
        ))
        try Self.assertColor(unknownBarsScreen.view.backgroundColor, matchesARGB: 0xFF12_3456)
    }

    func testExplicitOpaqueCanvasSetsStatusBarStyleDuringLoadingAndRecovery() async throws {
        let (loop, edge) = try makeLoopAndEdge()
        defer { Task { try? await edge.close() } }

        // Explicit dark canvas in Light Mode must request `.lightContent` while loading & in recovery.
        let darkPresented = NuxMachinePresented(
            shown: NuxMachineShown(journey: 1, instance: 14),
            route: "explicit-dark",
            presentation: .cover,
            systemBars: NuxMachineSystemBars(
                statusLightInk: false,
                statusVisible: true,
                homeLightInk: false,
                homeAutoHide: false
            ),
            canvas: 0xFF1A_2B3C
        )
        let darkScreen = NuxMachineScreenViewController(
            presenting: darkPresented,
            loop: loop,
            assets: .waiting(["assets/hero.png"])
        )
        darkScreen.overrideUserInterfaceStyle = .light
        darkScreen.loadViewIfNeeded()
        XCTAssertEqual(darkScreen.preferredStatusBarStyle, .lightContent)

        darkScreen.assets = .failed([NuxMachineAssetFailure(path: "assets/hero.png", reason: .offline)])
        XCTAssertEqual(darkScreen.preferredStatusBarStyle, .lightContent)

        // Explicit light non-white canvas in Dark Mode must request `.darkContent` while loading & in recovery.
        let lightPresented = NuxMachinePresented(
            shown: NuxMachineShown(journey: 1, instance: 15),
            route: "explicit-light",
            presentation: .cover,
            canvas: 0xFFF7_F5F2
        )
        let lightScreen = NuxMachineScreenViewController(
            presenting: lightPresented,
            loop: loop,
            assets: .waiting(["assets/hero.png"])
        )
        lightScreen.overrideUserInterfaceStyle = .dark
        lightScreen.loadViewIfNeeded()
        XCTAssertEqual(lightScreen.preferredStatusBarStyle, .darkContent)

        lightScreen.assets = .failed([NuxMachineAssetFailure(path: "assets/hero.png", reason: .unavailable)])
        XCTAssertEqual(lightScreen.preferredStatusBarStyle, .darkContent)
    }

    func testZeroAndTranslucentCanvasPreserveClearContainerAndSystemBackgroundShell() async throws {
        let (loop, edge) = try makeLoopAndEdge()
        defer { Task { try? await edge.close() } }

        for (index, canvas) in [UInt32(0), UInt32(0x801A_2B3C)].enumerated() {
            let presented = NuxMachinePresented(
                shown: NuxMachineShown(journey: 1, instance: UInt64(20 + index)),
                route: "transparent-\(index)",
                presentation: .sheet,
                canvas: canvas
            )
            let screen = NuxMachineScreenViewController(
                presenting: presented,
                loop: loop,
                assets: .waiting(["assets/hero.png"])
            )
            screen.loadViewIfNeeded()

            XCTAssertEqual(screen.framesDrawn, 0)
            XCTAssertEqual(screen.view.backgroundColor, .clear, "canvas 0x\(String(canvas, radix: 16)) must keep container .clear")
            let loadingView = try XCTUnwrap(Self.findView(id: "nuxie-experience-loading-shell", in: screen.view))
            XCTAssertEqual(loadingView.backgroundColor, .systemBackground)
            let recoveryView = try XCTUnwrap(Self.findView(id: "nuxie-experience-recovery-shell", in: screen.view))
            XCTAssertEqual(recoveryView.backgroundColor, .systemBackground)
            XCTAssertEqual(screen.preferredStatusBarStyle, .default)
        }
    }

    func testSessionPresentedPopulatesCanvasForBottomPage() throws {
        let plan = try Self.loadViewsSlice1Plan()
        let session = try NuxMachineSession(plan: plan)
        _ = try session.start(event: "opened", now: 1_000)

        let presented = try session.presented()
        XCTAssertEqual(presented.count, 1)
        let bottom = try XCTUnwrap(presented.first)
        XCTAssertTrue(bottom.isPage)
        XCTAssertEqual(bottom.canvas, session.sceneCanvas(for: bottom))
        XCTAssertEqual(bottom.canvas, 0xFFFF_FFFF)
    }

    func testShimmerRefreshesGradientStopColorsWhileAnimating() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = UIViewController()
        let shimmer = ExperienceShellShimmerView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        host.view.addSubview(shimmer)
        window.rootViewController = host
        window.isHidden = false
        window.layoutIfNeeded()
        defer {
            shimmer.stopAnimating()
            window.isHidden = true
            window.rootViewController = nil
        }

        shimmer.configure(
            backgroundColor: .black,
            palette: ExperienceShellPalette(prefersLightContent: true),
            reduceMotion: false
        )
        XCTAssertTrue(shimmer.hasAttachedSweep)
        let darkStops = shimmer.gradientStopColors
        XCTAssertFalse(darkStops.isEmpty)
        let darkMid = UIColor(cgColor: darkStops[darkStops.count / 2])
        var dr: CGFloat = 0, dg: CGFloat = 0, db: CGFloat = 0, da: CGFloat = 0
        XCTAssertTrue(darkMid.getRed(&dr, green: &dg, blue: &db, alpha: &da))
        XCTAssertGreaterThan(dr, 0.9, "dark-ground shimmer peak stop should be white")

        // Flip to light-ground polarity while the sweep animation is already running.
        shimmer.configure(
            backgroundColor: .white,
            palette: ExperienceShellPalette(prefersLightContent: false),
            reduceMotion: false
        )
        XCTAssertTrue(shimmer.hasAttachedSweep)
        let lightStops = shimmer.gradientStopColors
        XCTAssertEqual(lightStops.count, darkStops.count)
        let lightMid = UIColor(cgColor: lightStops[lightStops.count / 2])
        var lr: CGFloat = 0, lg: CGFloat = 0, lb: CGFloat = 0, la: CGFloat = 0
        XCTAssertTrue(lightMid.getRed(&lr, green: &lg, blue: &lb, alpha: &la))
        XCTAssertLessThan(lr, 0.1, "light-ground shimmer peak stop must refresh to dark while animating")
    }

    // MARK: - Inline Root-Segment Replacement Tests

    func testInlineRootReplacementHoldsOutgoingUntilFirstFrameDrawnThenDetaches() async throws {
        let (container, presenter, outgoing) = try await makeStartedInlinePresenter()
        let (drawEdge, runtime) = try await openDrawableRuntime()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        defer {
            presenter.end()
            window.isHidden = true
            window.rootViewController = nil
            Task { try? await drawEdge.close() }
        }

        let replacement = NuxMachinePresented(
            shown: NuxMachineShown(journey: outgoing.id.journey, instance: outgoing.id.instance + 100),
            route: "replacement-cover",
            presentation: .cover,
            canvas: 0xFF10_2030
        )
        presenter.deliverReportForTesting(.delivered(shown: [replacement], rows: []))

        XCTAssertEqual(container.children.count, 2, "outgoing segment must remain mounted underneath replacement before frame 1")
        let incoming = try XCTUnwrap(container.children.last as? NuxMachineSegmentController)
        XCTAssertTrue(outgoing !== incoming)
        XCTAssertTrue(outgoing.parent === container)
        XCTAssertTrue(outgoing.view.superview === container.view)
        XCTAssertTrue(incoming.parent === container)
        XCTAssertTrue(incoming.view.superview === container.view)
        let outgoingIndex = try XCTUnwrap(container.view.subviews.firstIndex(of: outgoing.view))
        let incomingIndex = try XCTUnwrap(container.view.subviews.firstIndex(of: incoming.view))
        XCTAssertLessThan(outgoingIndex, incomingIndex, "outgoing segment must stay underneath incoming replacement")
        XCTAssertFalse(outgoing.view.isUserInteractionEnabled, "outgoing retiring segment must not intercept touches")
        XCTAssertEqual(incoming.view.alpha, 0, accuracy: 0.001, "incoming replacement stays hidden until frame 1 draws")

        let incomingPage = try XCTUnwrap(incoming.pages.last)
        XCTAssertEqual(incomingPage.framesDrawn, 0)
        XCTAssertNotNil(incomingPage.onFirstFrameDrawn)

        window.rootViewController = container
        window.isHidden = false
        container.view.setNeedsLayout()
        window.layoutIfNeeded()

        let drew = try await incomingPage.applySizeAndDrawForTesting(runtime)
        XCTAssertTrue(drew)
        XCTAssertEqual(incomingPage.framesDrawn, 1)
        XCTAssertNil(incomingPage.onFirstFrameDrawn, "onFirstFrameDrawn must clear after firing once")
        XCTAssertEqual(incoming.view.alpha, 1, accuracy: 0.001)
        XCTAssertNil(outgoing.parent, "outgoing segment must detach after frame 1 draws")
        XCTAssertNil(outgoing.view.superview)
        XCTAssertEqual(container.children.count, 1)
        XCTAssertTrue(container.children.first === incoming)
    }

    func testInlineRootReplacementWithFadeAnimatesInAndDetachesOutgoing() async throws {
        let (container, presenter, outgoing) = try await makeStartedInlinePresenter()
        let (drawEdge, runtime) = try await openDrawableRuntime()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        defer {
            presenter.end()
            window.isHidden = true
            window.rootViewController = nil
            Task { try? await drawEdge.close() }
        }

        let fadeReplacement = NuxMachinePresented(
            shown: NuxMachineShown(journey: outgoing.id.journey, instance: outgoing.id.instance + 101),
            route: "replacement-fade",
            presentation: .fade,
            canvas: 0xFF10_2030
        )
        presenter.deliverReportForTesting(.delivered(shown: [fadeReplacement], rows: []))

        XCTAssertEqual(container.children.count, 2)
        let incoming = try XCTUnwrap(container.children.last as? NuxMachineSegmentController)
        let incomingPage = try XCTUnwrap(incoming.pages.last)
        XCTAssertEqual(incoming.view.alpha, 0, accuracy: 0.001)

        window.rootViewController = container
        window.isHidden = false
        container.view.setNeedsLayout()
        window.layoutIfNeeded()

        let drew = try await incomingPage.applySizeAndDrawForTesting(runtime)
        XCTAssertTrue(drew)
        try await waitUntil("fade cross-dissolve finishes and detaches outgoing segment") {
            outgoing.parent == nil && container.children.count == 1
        }
        XCTAssertEqual(incoming.view.alpha, 1, accuracy: 0.001)
        XCTAssertNil(outgoing.view.superview)
        XCTAssertTrue(container.children.first === incoming)
    }

    func testInlineRootReplacementWithFadeRespectsReduceMotion() async throws {
        let (container, presenter, outgoing) = try await makeStartedInlinePresenter(reducesMotion: true)
        let (drawEdge, runtime) = try await openDrawableRuntime()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        defer {
            presenter.end()
            window.isHidden = true
            window.rootViewController = nil
            Task { try? await drawEdge.close() }
        }

        let fadeReplacement = NuxMachinePresented(
            shown: NuxMachineShown(journey: outgoing.id.journey, instance: outgoing.id.instance + 111),
            route: "replacement-fade-reduced-motion",
            presentation: .fade,
            canvas: 0xFF10_2030
        )
        presenter.deliverReportForTesting(.delivered(shown: [fadeReplacement], rows: []))

        let incoming = try XCTUnwrap(container.children.last as? NuxMachineSegmentController)
        let incomingPage = try XCTUnwrap(incoming.pages.last)
        XCTAssertEqual(incoming.view.alpha, 0, accuracy: 0.001)

        window.rootViewController = container
        window.isHidden = false
        container.view.setNeedsLayout()
        window.layoutIfNeeded()

        let drew = try await incomingPage.applySizeAndDrawForTesting(runtime)
        XCTAssertTrue(drew)
        // With Reduce Motion enabled, frame 1 reveals immediately with no animation delay.
        XCTAssertEqual(incoming.view.alpha, 1, accuracy: 0.001)
        XCTAssertNil(outgoing.parent)
        XCTAssertNil(outgoing.view.superview)
        XCTAssertEqual(container.children.count, 1)
        XCTAssertTrue(container.children.first === incoming)
    }

    func testRapidInlineRootReplacementABCToDetachesUndrawnBAndHoldsAUntilCDraws() async throws {
        let (container, presenter, segA) = try await makeStartedInlinePresenter()
        let (drawEdge, runtime) = try await openDrawableRuntime()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        defer {
            presenter.end()
            window.isHidden = true
            window.rootViewController = nil
            Task { try? await drawEdge.close() }
        }

        let presentedB = NuxMachinePresented(
            shown: NuxMachineShown(journey: segA.id.journey, instance: segA.id.instance + 120),
            route: "replacement-b",
            presentation: .cover,
            canvas: 0xFF11_2233
        )
        presenter.deliverReportForTesting(.delivered(shown: [presentedB], rows: []))
        XCTAssertEqual(container.children.count, 2)
        let segB = try XCTUnwrap(container.children.last as? NuxMachineSegmentController)
        let pageB = try XCTUnwrap(segB.pages.last)
        XCTAssertEqual(segB.view.alpha, 0, accuracy: 0.001)

        // Before B draws frame 1, replace again with C: invisible undrawn B must
        // detach immediately while A remains mounted underneath C until C draws.
        let presentedC = NuxMachinePresented(
            shown: NuxMachineShown(journey: segA.id.journey, instance: segA.id.instance + 121),
            route: "replacement-c",
            presentation: .cover,
            canvas: 0xFF33_4455
        )
        presenter.deliverReportForTesting(.delivered(shown: [presentedC], rows: []))

        XCTAssertNil(segB.parent, "undrawn invisible B must detach immediately on superseded replacement")
        XCTAssertNil(segB.view.superview)
        XCTAssertNil(pageB.onFirstFrameDrawn)
        XCTAssertEqual(container.children.count, 2)
        XCTAssertTrue(container.children.first === segA, "A must stay underneath C until C renders frame 1")
        let segC = try XCTUnwrap(container.children.last as? NuxMachineSegmentController)
        XCTAssertTrue(segC !== segA && segC !== segB)
        XCTAssertEqual(segC.view.alpha, 0, accuracy: 0.001)

        window.rootViewController = container
        window.isHidden = false
        container.view.setNeedsLayout()
        window.layoutIfNeeded()

        let pageC = try XCTUnwrap(segC.pages.last)
        let drew = try await pageC.applySizeAndDrawForTesting(runtime)
        XCTAssertTrue(drew)
        XCTAssertEqual(segC.view.alpha, 1, accuracy: 0.001)
        XCTAssertNil(segA.parent)
        XCTAssertNil(segA.view.superview)
        XCTAssertEqual(container.children.count, 1)
        XCTAssertTrue(container.children.first === segC)
    }

    func testInlineOnlyStackingSecondSegmentOverAwaitingReplacementRevealsPriorSegment() async throws {
        let (container, presenter, segA) = try await makeStartedInlinePresenter(presentationMode: .inlineOnly)
        defer { presenter.end() }

        let presentedB = NuxMachinePresented(
            shown: NuxMachineShown(journey: segA.id.journey, instance: segA.id.instance + 130),
            route: "root-b",
            presentation: .cover,
            canvas: 0xFF10_2030
        )
        let presentedC = NuxMachinePresented(
            shown: NuxMachineShown(journey: segA.id.journey, instance: segA.id.instance + 131),
            route: "sheet-c",
            presentation: .sheet,
            canvas: 0xFF20_3040
        )

        // Transition [A] -> [B, C] in one delivery before B draws frame 1:
        // stacking C over awaiting B must reveal B (alpha == 1) and detach A.
        presenter.deliverReportForTesting(.delivered(shown: [presentedB, presentedC], rows: []))

        XCTAssertNil(segA.parent, "retired A must detach when C stacks over awaiting B")
        XCTAssertNil(segA.view.superview)
        XCTAssertEqual(container.children.count, 2)
        let segB = try XCTUnwrap(container.children[0] as? NuxMachineSegmentController)
        let segC = try XCTUnwrap(container.children[1] as? NuxMachineSegmentController)
        XCTAssertEqual(segB.id, presentedB.shown)
        XCTAssertEqual(segC.id, presentedC.shown)
        XCTAssertEqual(segB.view.alpha, 1, accuracy: 0.001, "B must not remain stranded at alpha = 0")
        XCTAssertEqual(segC.view.alpha, 1, accuracy: 0.001)
        XCTAssertNil(segB.pages.last?.onFirstFrameDrawn)

        // Dismissing C back to [B] must leave B visible at alpha = 1.
        presenter.deliverReportForTesting(.delivered(shown: [presentedB], rows: []))
        XCTAssertNil(segC.parent)
        XCTAssertNil(segC.view.superview)
        XCTAssertEqual(container.children.count, 1)
        XCTAssertTrue(container.children.first === segB)
        XCTAssertEqual(segB.view.alpha, 1, accuracy: 0.001)
    }

    func testModalPresentationOverAwaitingInlineReplacementDetachesRetiringAndRevealsRoot() async throws {
        let (container, presenter, segA) = try await makeStartedInlinePresenter(presentationMode: .automatic)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = container
        window.isHidden = false
        container.view.setNeedsLayout()
        window.layoutIfNeeded()
        defer {
            presenter.end()
            window.isHidden = true
            window.rootViewController = nil
        }

        let presentedB = NuxMachinePresented(
            shown: NuxMachineShown(journey: segA.id.journey, instance: segA.id.instance + 140),
            route: "root-b",
            presentation: .cover,
            canvas: 0xFF10_2030
        )
        let presentedM = NuxMachinePresented(
            shown: NuxMachineShown(journey: segA.id.journey, instance: segA.id.instance + 141),
            route: "modal-m",
            presentation: .cover,
            canvas: 0xFF20_3040
        )

        // Under `.automatic`, [A] -> [B, M] presents modal M over B before B draws
        // frame 1: A must detach and B must reveal (alpha == 1) before modal M presents.
        presenter.deliverReportForTesting(.delivered(shown: [presentedB, presentedM], rows: []))

        XCTAssertNil(segA.parent, "retired A must detach before modal M presents over B")
        XCTAssertNil(segA.view.superview)
        XCTAssertEqual(container.children.count, 1)
        let segB = try XCTUnwrap(container.children.first as? NuxMachineSegmentController)
        XCTAssertEqual(segB.id, presentedB.shown)
        XCTAssertEqual(segB.view.alpha, 1, accuracy: 0.001, "B must reveal before modal M covers it")
        XCTAssertNil(segB.pages.last?.onFirstFrameDrawn)
        XCTAssertNotNil(segB.presentedViewController, "modal M must be presented over B")
    }

    func testInlineRootReplacementDetachesRetiringSegmentWhenEndFiresBeforeFrameOne() async throws {
        let (container, presenter, outgoing) = try await makeStartedInlinePresenter()

        let replacement = NuxMachinePresented(
            shown: NuxMachineShown(journey: outgoing.id.journey, instance: outgoing.id.instance + 102),
            route: "replacement-end-before-frame-1",
            presentation: .cover,
            canvas: 0xFFFF_FFFF
        )
        presenter.deliverReportForTesting(.delivered(shown: [replacement], rows: []))

        XCTAssertEqual(container.children.count, 2)
        let incoming = try XCTUnwrap(container.children.last as? NuxMachineSegmentController)
        let incomingPage = try XCTUnwrap(incoming.pages.last)
        XCTAssertEqual(incomingPage.framesDrawn, 0)

        presenter.end()

        XCTAssertNil(outgoing.parent)
        XCTAssertNil(outgoing.view.superview)
        XCTAssertNil(incoming.parent)
        XCTAssertNil(incoming.view.superview)
        XCTAssertNil(incomingPage.onFirstFrameDrawn)
        XCTAssertTrue(container.children.isEmpty)
        XCTAssertTrue(container.view.subviews.isEmpty)
    }

    func testInlineRootReplacementDetachesRetiringSegmentWhenReleaseFiresBeforeFrameOne() async throws {
        let (container, presenter, outgoing) = try await makeStartedInlinePresenter()

        let replacement = NuxMachinePresented(
            shown: NuxMachineShown(journey: outgoing.id.journey, instance: outgoing.id.instance + 103),
            route: "replacement-release-before-frame-1",
            presentation: .cover,
            canvas: 0xFFFF_FFFF
        )
        presenter.deliverReportForTesting(.delivered(shown: [replacement], rows: []))

        XCTAssertEqual(container.children.count, 2)
        let incoming = try XCTUnwrap(container.children.last as? NuxMachineSegmentController)
        XCTAssertEqual(incoming.pages.last?.framesDrawn, 0)

        presenter.deliverReportForTesting(.delivered(shown: [], rows: [.end(.exited)]))

        XCTAssertEqual(presenter.status.record, .ended)
        XCTAssertNil(outgoing.parent)
        XCTAssertNil(outgoing.view.superview)
        XCTAssertNil(incoming.parent)
        XCTAssertNil(incoming.view.superview)
        XCTAssertTrue(container.children.isEmpty)
        XCTAssertTrue(container.view.subviews.isEmpty)
    }

    func testInlineRootReplacementRevealsIncomingAndDetachesRetiringWhenAssetsWaitBeforeFrameOne() async throws {
        let (container, presenter, outgoing) = try await makeStartedInlinePresenter()
        defer { presenter.end() }

        let replacement = NuxMachinePresented(
            shown: NuxMachineShown(journey: outgoing.id.journey, instance: outgoing.id.instance + 104),
            route: "replacement-assets-wait",
            presentation: .cover,
            canvas: 0xFFFF_FFFF
        )
        presenter.deliverReportForTesting(.delivered(shown: [replacement], rows: []))
        let incoming = try XCTUnwrap(container.children.last as? NuxMachineSegmentController)
        XCTAssertEqual(incoming.view.alpha, 0, accuracy: 0.001)
        XCTAssertEqual(container.children.count, 2)

        presenter.deliverReportForTesting(.delivered(shown: [replacement], rows: [.assets(.waiting(["assets/hero.png"]))]))

        XCTAssertEqual(incoming.view.alpha, 1, accuracy: 0.001, "loading shimmer must become visible when assets transition to waiting")
        XCTAssertNil(outgoing.parent)
        XCTAssertNil(outgoing.view.superview)
        XCTAssertEqual(container.children.count, 1)
        XCTAssertTrue(container.children.first === incoming)
    }

    func testInlineOnlyDismissalOfUpperSegmentBackToKeptRootDetachesImmediately() async throws {
        let (container, presenter, rootSegment) = try await makeStartedInlinePresenter(presentationMode: .inlineOnly)
        defer { presenter.end() }

        let rootPresented = rootSegment.bottom
        let upperSheet = NuxMachinePresented(
            shown: NuxMachineShown(journey: rootPresented.shown.journey, instance: rootPresented.shown.instance + 200),
            route: "upper-inline-sheet",
            presentation: .sheet,
            canvas: 0xFFFF_FFFF
        )
        presenter.deliverReportForTesting(.delivered(shown: [rootPresented, upperSheet], rows: []))
        XCTAssertEqual(container.children.count, 2)
        let upperSegment = try XCTUnwrap(container.children.last as? NuxMachineSegmentController)
        XCTAssertTrue(upperSegment !== rootSegment)

        presenter.deliverReportForTesting(.delivered(shown: [rootPresented], rows: []))

        XCTAssertNil(upperSegment.parent)
        XCTAssertNil(upperSegment.view.superview)
        XCTAssertEqual(container.children.count, 1)
        XCTAssertTrue(container.children.first === rootSegment)
    }
}
#endif
