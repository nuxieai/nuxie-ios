#if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import Foundation
import Metal
import QuartzCore
import UIKit
import XCTest
@testable import NuxEngine
@testable import NuxMachine

final class PrimerPresentationSettledTests: XCTestCase {
    private typealias State = NuxMachineSheetState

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

    private actor RenderGate {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func open() {
            opened = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending {
                waiter.resume()
            }
        }

        func wait() async {
            if opened { return }
            await withCheckedContinuation { continuation in
                if opened {
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                }
            }
        }
    }

    /// Compiled PRMP v40 standalone plan:
    /// - `pack "/"` (`presentation="cover" presentationend=on_pack_settled`)
    /// - `step "/step"` (`presentation="push" presentationend=on_step_settled`)
    /// - `sheet "/sheet"` (`presentation="sheet" swipe=none presentationend=on_sheet_settled`)
    /// Renders `PACK_RISING` / `STEP_RISING` / `SHEET_RISING` while `e.presented == false`,
    /// flips to `PACK_LIVE` / `STEP_LIVE` / `SHEET_LIVE` when `e.presented == true`,
    /// increments `*_settled_count` in `presentationend=`, and handles `on navigate` via `go(nav, to)`.
    private static let prmpV40PresentationSettledPlanBase64 = """
    UFJNUCwAAQAAAAAAAAABAAAAAAAAAAABDQAAAAEDCAEAAAAHAAAAAAQAAAAACAMAAAAHBAAAAAIA
    AAAAAgcGAAAAAAAAAAAHBgAAAAMAAAAABwkAAAABAAAAAAcKAAAAAAAAAAAHCgAAAAAAAAAABwoA
    AAAAAAAAAAoAAAADAAAAAwAAAAAAAAAAAwAAAAQAAAAAAAAAAAMAAAAFAAAAAgAAAAADAAAABgAA
    AAEAAAAABQAAAAcAAAAEAAAAAAUAAAAIAAAAAAAAAAAIAAAABAAAAAAAAAAACAAAAAUAAAACAAAA
    AAgAAAAGAAAAAQAAAAAJAAAAGgAAAAgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAgAAAAUA
    AAAAAAAAAgAAAAAAAQAACQAAAAAAAAACAAAAAgAAAAAAAQAACgAAAAAAAAAEAAAAAgAAAAAAAQAA
    CwAAAAAAAAAGAAAAAgAAAAAAAQAAAQAAAAwAAAAGAAAACAAAABoAAAADAAAFAAAAGAAAAAcAAAAA
    AAAAAQAAADQAAAAGAAAAAAABGQAAAAkAAAABAAAAAQAAADoAAAAGAAAAAAABGwAAAAoAAAACAAAA
    AQAAAEAAAAAGAAAAAAADHAAAAAsAAAADAAAAAQAAAEYAAAAGAAAAAAADHQAAAAwAAAAEAAAAAQAA
    AEwAAAAGAAAAAAADBQAAAAAAAAAAAAAAAQAAAAAAAAACAAAAAQAAAAMAAAACAAAABAAAAAMAAAAD
    AAAADQAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAEAAAAAAAAAAAAAAAAA
    AAAAAAAABAAAAAAAAAD/////AQEBJxgR/ycYEf8QAAAAAQAAAAEAAAAAAAAAAAAAAAAAAAAAAAAA
    AQAAAAEAAAABAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAP////8BAQE3KR//Nykf/xEA
    AAACAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAACAAAAAQAAAAIAAAABAAAAAAAAAAAAAAAAAAAAAAAA
    AAQAAAAAAAAA/////wEBAScYEf8nGBH/AwAAAAAAAAAOAAAAAQYAAAABAAAADgAAAAEGAAAAAgAA
    AA4AAAABBgAAAAAAAAAAAAAAAwAAAAAAAAAAAAAADwAAACIAAAAEAAAAAAABAQAAAAAAAAAPAAAA
    KAAAAAQAAAAAAAECAAAAAAAAAA8AAAAuAAAABAAAAAAAAQMAAAAAAAAAAQEmAAAAAgAAAAAAAAAB
    AAAAAQAAAAACAAAAAQAAAAAAAQAAAAEBLAAAAAIAAAAAAAAAAQAAAAECAAAAAgAAAAEAAAAAAAIA
    AAABATIAAAACAAAAAAAAAAEAAAABBAAAAAIAAAABAAAAAAAGAAAAAAAAAAIBAgAAAAAAAAAAAAAA
    AAAAAAACAQMAAAAAAAAAAAAAAAABAAAAAgECAAAAAAAAAAAAAAAAAQAAAAIBAwAAAAAAAAAAAAAA
    AAIAAAACAQIAAAAAAAAAAAAAAAACAAAAAgEDAAAAAAAAAAAAAAAAAAAAAAkAAAAAAAAAAgAAAAAA
    AAAAAAAAAAAFAAAAAAAAAAEAAAAABQAAAAsAAAAAAAAAAQEAAAAQAAAACwAAAAEAAAACAAAAAAAA
    AAAAGwAAAAUAAAABAAAAAQIAAAAgAAAACwAAAAEAAAABAwAAACsAAAALAAAAAgAAAAIAAAAAAAAA
    AAA2AAAABQAAAAIAAAABBAAAADsAAAALAAAAAgAAAAEFAAAARgAAAAsAAABRAAAAmQEAAAAAAAIA
    AAABAQAAAEjuAQAAAAACAAAACQAAAAAUAAEAAAAACwAAAAAAAAAAEgABAgAAAAsAAAABAAAAAKQB
    AQAAAAAMAAAAAAAAAACZAQAMAAAAAgAAAAECAAAASO4BAAAAAA4AAAACAAAAAIYAAQAAAAAQAAAA
    AQAAAACHAAECAAAAEQAAAAIAAAAAiQABAgAAABMAAAAEAAAAABQAAQQAAAAXAAAAAAAAAAASAAEF
    AAAAFwAAAAEAAAAAkAABBAAAABgAAAACAAAAAJAAAQQAAAAaAAAAAgAAAACcAgECAAAAHAAAAAAA
    AAAApAEBAAAAABwAAAAAAAAAAJkBABwAAAACAAAAAQMAAABI7gEAAAAAHgAAAAIAAAAAhgABAAAA
    ACAAAAABAAAAAIcAAQIAAAAhAAAAAgAAAACJAAECAAAAIwAAAAQAAAAAFAABBAAAACcAAAAAAAAA
    ABIAAQUAAAAnAAAAAQAAAACQAAEEAAAAKAAAAAIAAAAAkAABBAAAACoAAAACAAAAAJwCAQIAAAAs
    AAAAAAAAAACkAQEAAAAALAAAAAAAAAAAmQEALAAAAAIAAAABAQAAAEjuAQAAAAAuAAAACQAAAAAU
    AAEAAAAANwAAAAAAAAAAEgABAgAAADcAAAABAAAAAKQBAQAAAAA4AAAAAAAAAACZAQA4AAAAAgAA
    AAECAAAASO4BAAAAADoAAAACAAAAAIYAAQAAAAA8AAAAAQAAAACHAAECAAAAPQAAAAIAAAAAiQAB
    AgAAAD8AAAAEAAAAABQAAQQAAABDAAAAAAAAAAASAAEFAAAAQwAAAAEAAAAAkAABBAAAAEQAAAAC
    AAAAAJAAAQQAAABGAAAAAgAAAACcAgECAAAASAAAAAAAAAAApAEBAAAAAEgAAAAAAAAAAJkBAEgA
    AAACAAAAAQMAAABI7gEAAAAASgAAAAIAAAAAhgABAAAAAEwAAAABAAAAAIcAAQIAAABNAAAAAgAA
    AACJAAECAAAATwAAAAQAAAAAFAABBAAAAFMAAAAAAAAAABIAAQUAAABTAAAAAQAAAACQAAEEAAAA
    VAAAAAIAAAAAkAABBAAAAFYAAAACAAAAAJwCAQIAAABYAAAAAAAAAACkAQEAAAAAWAAAAAAAAAAA
    mQEAWAAAAAIAAAABAQAAAEjuAQAAAABaAAAACQAAAAAUAAEAAAAAYwAAAAAAAAAAEgABAgAAAGMA
    AAABAAAAAKQBAQAAAABkAAAAAAAAAACZAQBkAAAAAgAAAAECAAAASO4BAAAAAGYAAAACAAAAAIYA
    AQAAAABoAAAAAQAAAACHAAECAAAAaQAAAAIAAAAAiQABAgAAAGsAAAAEAAAAABQAAQQAAABvAAAA
    AAAAAAASAAEFAAAAbwAAAAEAAAAAkAABBAAAAHAAAAACAAAAAJAAAQQAAAByAAAAAgAAAACcAgEC
    AAAAdAAAAAAAAAAApAEBAAAAAHQAAAAAAAAAAJkBAHQAAAACAAAAAQMAAABI7gEAAAAAdgAAAAIA
    AAAAhgABAAAAAHgAAAABAAAAAIcAAQIAAAB5AAAAAgAAAACJAAECAAAAewAAAAQAAAAAFAABBAAA
    AH8AAAAAAAAAABIAAQUAAAB/AAAAAQAAAACQAAEEAAAAgAAAAAIAAAAAkAABBAAAAIIAAAACAAAA
    AJwCAQIAAACEAAAAAAAAAACkAQEAAAAAhAAAAAAAAAAAhAAAAAQABSAAAADuAQcEAAAASO4CAQAA
    AEnuAgEAAABO7gICAAAAXe4CBwAAAF7uAQAAAABf7gEAAMhCYO4CBwAAAGHuAQAAAABi7gEAAMhC
    JQAEJxgR/wQABSEAAADuAQcKAAAASO4CAAAAAEnuAgEAAAAZAQIAAAAAEAEHBAAAAAwBBSIAAAAX
    AQgjAAAAEgEBAACAQXIBAQAAgL+GAQEAAAAAJQAE/////yEBAnRoZ3cgAQEAAMhDIQECenNwbyAB
    AQAAgEEEAAUkAAAA7gEHCgAAAEjuAgAAAABJ7gIBAAAAGQECAAAAABABBwQAAAAMAQUlAAAAFwEI
    IwAAABIBAQAAgEFyAQEAAIC/hgEBAAAAACUABP////8hAQJ0aGd3IAEBAADIQyEBAnpzcG8gAQEA
    AIBBBAAFIAAAAO4BBwQAAABI7gIBAAAASe4CAQAAAE7uAgIAAABd7gIHAAAAXu4BAAAAAF/uAQAA
    yEJg7gIHAAAAYe4BAAAAAGLuAQAAyEIlAAQ3KR//BAAFJgAAAO4BBwoAAABI7gIAAAAASe4CAQAA
    ABkBAgAAAAAQAQcEAAAADAEFJwAAABcBCCMAAAASAQEAAIBBcgEBAACAv4YBAQAAAAAlAAT/////
    IQECdGhndyABAQAAyEMhAQJ6c3BvIAEBAACAQQQABSgAAADuAQcKAAAASO4CAAAAAEnuAgEAAAAZ
    AQIAAAAAEAEHBAAAAAwBBSkAAAAXAQgjAAAAEgEBAACAQXIBAQAAgL+GAQEAAAAAJQAE/////yEB
    AnRoZ3cgAQEAAMhDIQECenNwbyABAQAAgEEEAAUgAAAA7gEHBAAAAEjuAgEAAABJ7gIBAAAATu4C
    AgAAAF3uAgcAAABe7gEAAAAAX+4BAADIQmDuAgcAAABh7gEAAAAAYu4BAADIQiUABCcYEf8EAAUq
    AAAA7gEHCgAAAEjuAgAAAABJ7gIBAAAAGQECAAAAABABBwQAAAAMAQUrAAAAFwEIIwAAABIBAQAA
    gEFyAQEAAIC/hgEBAAAAACUABP////8hAQJ0aGd3IAEBAADIQyEBAnpzcG8gAQEAAIBBBAAFLAAA
    AO4BBwoAAABI7gIAAAAASe4CAQAAABkBAgAAAAAQAQcEAAAADAEFLQAAABcBCCMAAAASAQEAAIBB
    cgEBAACAv4YBAQAAAAAlAAT/////IQECdGhndyABAQAAyEMhAQJ6c3BvIAEBAACAQQwAAAAAAAAA
    AQAAAAQAAAASAQIAAAAAAQAAAAgAAAAgAQIAAAAAAgAAAAQAAAASAQIAAAAAAgAAAAgAAAAgAQIB
    AAAABAAAAAQAAAASAQIBAAAABAAAAAgAAAAgAQIBAAAABQAAAAQAAAASAQIBAAAABQAAAAgAAAAg
    AQICAAAABwAAAAQAAAASAQICAAAABwAAAAgAAAAgAQICAAAACAAAAAQAAAASAQICAAAACAAAAAgA
    AAAgAQIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
    AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAABCAAA
    AAABAQAAAAMAAAASAAAAEwAAAAAAAAAAAAAAAAAAAAMAAAAAAAAAAAEAAAAAAQAAAAAAAAAAAQIA
    AAAAARQAAAAVAAAAAAAAAAAAAAABAAAAAQAAAAAAAAAAAQEAAAABAAAAAAAAAAABAwAAAAABFgAA
    ABcAAAAAAAAAAAAAAAIAAAACAAAAAAAAAAACAgAAAAEAAAAAAAAAAAEEAAAAAAEAAAAAAAAAAAMA
    AAAAAAAAAVIAAAADAAAAAAABAAAAAVUAAAADAAAAAAACAAAAAVgAAAADAAAAAAAAAAAAAAAAAAAA
    AAAAAAAAAAAAAAAAAAAAAAAAAgAAAAEBHgAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAQEf
    AAAAAAEBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
    AAAAAAAAAAAAAAAAAAIAAAAHAAAAc3RhcnRlZAAAAAAJAAAAJG5hdmlnYXRlAQAAAAIAAAB0bwEA
    AAABAAAAAAAAAAAALgAAAAAAAAASAAAAZml4dHVyZS1wcmVzZW50ZW5kAwAAAG5hdgIAAABpZAUA
    AAByb3V0ZQYAAABwYXJhbXMFAAAAcXVlcnkHAAAAZW50cmllcwQAAABuZXh0EgAAAHBhY2tfc2V0
    dGxlZF9jb3VudBIAAABzdGVwX3NldHRsZWRfY291bnQTAAAAc2hlZXRfc2V0dGxlZF9jb3VudA0A
    AAB0b3BfcHJlc2VudGVkBAAAAFBhY2sJAAAAcHJlc2VudGVkCQAAAGZvbnQtc2l6ZQQAAABTdGVw
    BQAAAFNoZWV0BAAAAHBhY2sBAAAALwQAAABzdGVwBQAAAC9zdGVwBQAAAHNoZWV0BgAAAC9zaGVl
    dAkAAABvcGVuX3BhY2sPAAAAaGFuZGxlX25hdmlnYXRlAgAAAHRvDwAAAG9uX3BhY2tfc2V0dGxl
    ZA8AAABvbl9zdGVwX3NldHRsZWQQAAAAb25fc2hlZXRfc2V0dGxlZAcAAABzdGFydGVkCQAAACRu
    YXZpZ2F0ZQYAAABjb2x1bW4JAAAAcGFja19saXZlCQAAAFBBQ0tfTElWRQYAAABTeXN0ZW0LAAAA
    cGFja19yaXNpbmcLAAAAUEFDS19SSVNJTkcJAAAAc3RlcF9saXZlCQAAAFNURVBfTElWRQsAAABz
    dGVwX3Jpc2luZwsAAABTVEVQX1JJU0lORwoAAABzaGVldF9saXZlCgAAAFNIRUVUX0xJVkUMAAAA
    c2hlZXRfcmlzaW5nDAAAAFNIRUVUX1JJU0lOR1sAAAA1ATABAAAAAAAAAAAwAQAAAAAAAAAAMAEA
    AAAAAAAAADAMAAAAADUIGwEAGgEALggAAAAbAgACACwJAAAAAgEtDAAAAAQsEAAAABoBAC81Dwkb
    AAAaAAAEJC0XAAAAAgAsGQAAABoAAC8wSwIBAAAAAAAA8D8gMBkAADBLAgEAAAAAAADwPyAwGQAA
    MEsCAQAAAAAAAPA/IDAZAAAwDAAAAAA1AgAAAAAAADUDNgAAAAAEMAwAAAAAFwAANQc2AAAAAAQw
    DAEAAAABAAAAAAAA8D8eNgEAAAAEMAwCAAAAAQAAAAAAAPA/HjYCAAAABDAMAwAAAAEAAAAAAADw
    Px42AwAAAAQwFwAANQ8wFwAANQ8wFwAANQ8wAAAAAA==
    """

    private static func decodePRMPV40Plan() throws -> Data {
        let cleaned = prmpV40PresentationSettledPlanBase64.filter { !$0.isWhitespace }
        return try XCTUnwrap(Data(base64Encoded: cleaned))
    }

    private static func loadViewsSlice1Plan() throws -> Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Tests/NuxMachineTests/Fixtures/bytes/views-slice-1/plan.bin")
        return try Data(contentsOf: url)
    }

    private func shows(_ shown: [NuxMachinePresented], _ rows: [NuxMachineHostRow] = []) -> State.Event {
        .report(.delivered(shown: shown, rows: rows))
    }

    @MainActor
    private final class GatedPresentationViewController: UIViewController {
        var holdNextPresentation = false
        private var pendingPresentCompletion: (() -> Void)?

        var hasPendingPresentation: Bool { pendingPresentCompletion != nil }

        func finishPendingPresentation() {
            let finish = pendingPresentCompletion
            pendingPresentCompletion = nil
            finish?()
        }

        override func present(
            _ viewControllerToPresent: UIViewController,
            animated flag: Bool,
            completion: (() -> Void)? = nil
        ) {
            if holdNextPresentation {
                holdNextPresentation = false
                super.present(viewControllerToPresent, animated: false, completion: nil)
                pendingPresentCompletion = completion
                return
            }
            var completed = false
            let finishOnce: @MainActor () -> Void = {
                guard !completed else { return }
                completed = true
                completion?()
            }
            super.present(viewControllerToPresent, animated: false) {
                finishOnce()
            }
            if !completed {
                DispatchQueue.main.async { finishOnce() }
            }
        }

        override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
            var completed = false
            let finishOnce: @MainActor () -> Void = {
                guard !completed else { return }
                completed = true
                completion?()
            }
            super.dismiss(animated: false) {
                finishOnce()
            }
            if !completed {
                DispatchQueue.main.async { finishOnce() }
            }
        }
    }

    @MainActor
    private func makeTestWindow(root: UIViewController) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = root
        window.isHidden = false
        root.view.setNeedsLayout()
        window.layoutIfNeeded()
        return window
    }

    private static func loadCompatiblePlan() throws -> (data: Data, startEvent: String) {
        if NuxMachineSession.supportsPresentationSettled {
            return (try decodePRMPV40Plan(), "started")
        }
        return (try loadViewsSlice1Plan(), "opened")
    }

    @MainActor
    private func makeLoopAndEdge(
        plan: Data? = nil,
        onReport: @escaping @Sendable (NuxMachineEdgeReport) -> Void = { _ in }
    ) throws -> (NuxMachineScreenLoop, NuxMachineEdge) {
        let bytes = try plan ?? Self.loadCompatiblePlan().data
        let session = try NuxMachineSession(plan: bytes)
        let edge = NuxMachineEdge(
            session: session,
            store: EmptyStore(),
            bytes: EmptyByteSource(),
            engineStepDeadline: NuxMachineEdge.defaultEngineStepDeadline,
            onReport: onReport
        )
        return (NuxMachineScreenLoop(edge: edge), edge)
    }

    @MainActor
    private func openDrawableRuntime() async throws -> (edge: NuxMachineEdge, runtime: NuxieNativeRuntime) {
        let compat = try Self.loadCompatiblePlan()
        let (_, edge) = try makeLoopAndEdge(plan: compat.data)
        await edge.start(event: compat.startEvent, now: 1_000)
        await edge.assetsAnswered()
        await edge.frame(elapsedSeconds: 0, now: 1_000)
        let openedScreen = await edge.screen()
        let runtime = try XCTUnwrap(openedScreen, "compatible plan must open a live NuxieNativeRuntime")
        try await runtime.setLayoutSize(width: 390, height: 844)
        await edge.frame(elapsedSeconds: 0, now: 1_016)
        return (edge, runtime)
    }

    @MainActor
    private final class SettlementRecorder {
        private(set) var settled: [NuxMachineShown] = []

        func attach(to presenter: NuxMachineSheetPresenter) {
            presenter.onPresentationSettledForTesting = { [weak self] pages in
                self?.settled.append(contentsOf: pages)
            }
        }
    }

    @MainActor
    private func makeStartedInlinePresenter(
        presentationMode: NuxMachinePresentationMode = .automatic,
        reducesMotion: Bool = false,
        attachToWindow: Bool = true
    ) async throws -> (
        container: UIViewController,
        window: UIWindow?,
        presenter: NuxMachineSheetPresenter,
        initialSegment: NuxMachineSegmentController,
        recorder: SettlementRecorder
    ) {
        let compat = try Self.loadCompatiblePlan()
        let container = UIViewController()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let window: UIWindow? = attachToWindow ? makeTestWindow(root: container) : nil
        let presenter = NuxMachineSheetPresenter(
            inlineContainer: container,
            presentationMode: presentationMode,
            onStatus: { _ in }
        )
        let recorder = SettlementRecorder()
        recorder.attach(to: presenter)
        presenter.reducesMotion = reducesMotion
        await presenter.start(event: compat.startEvent) { onReport in
            let session = try NuxMachineSession(plan: compat.data)
            let addresses = try NuxMachineSession(plan: compat.data)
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
        return (container, window, presenter, initialSegment, recorder)
    }

    @MainActor
    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 2.5,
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

    private func waitUntilAsync(
        _ description: String,
        timeout: TimeInterval = 3.0,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () async throws -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while try !(await condition()) {
            if Date() >= deadline {
                XCTFail("Timed out waiting until \(description)", file: file, line: line)
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func renderSemanticLabels(of runtime: NuxieNativeRuntime) async throws -> [String] {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice(), "Metal device required for frame rendering")
        let drawableOpt: NuxieNativeDrawable? = await MainActor.run {
            let layer = CAMetalLayer()
            layer.device = device
            layer.pixelFormat = .bgra8Unorm
            layer.framebufferOnly = false
            layer.drawableSize = CGSize(width: 390, height: 844)
            layer.maximumDrawableCount = 2
            layer.allowsNextDrawableTimeout = true
            return layer.nextDrawable().map(NuxieNativeDrawable.init)
        }
        let drawable = try XCTUnwrap(drawableOpt)
        let gate = RenderGate()
        let rendered = try await runtime.renderFrame(
            layoutScaleFactor: 1.0,
            drawable: .available(drawable),
            clearColor: 0xFF11_1827,
            capturesSemantics: true,
            completion: { Task { await gate.open() } }
        )
        await gate.wait()
        let semantics = try XCTUnwrap(rendered.semantics, "Rendered frame must produce semantic capture")
        return semantics.tree.nodes.map(\.label)
    }

    // MARK: - NuxMachineSheetState Unit Tests

    func testSheetStateEmitsPresentationSettledOnceAcrossAllEntryZeroModesAndStackedSheet() {
        for (index, mode) in [NuxMachinePresentation.cover, .sheet, .push, .fade, .custom, .none].enumerated() {
            var state = State()
            let entry0 = NuxMachinePresented(
                shown: NuxMachineShown(journey: 1, instance: UInt64(10 + index)),
                route: "entry-\(mode)",
                presentation: mode
            )
            XCTAssertEqual(state.handle(.started), [])
            XCTAssertEqual(state.handle(shows([entry0])), [.present([entry0], over: nil)], "\(mode)")
            XCTAssertEqual(state.segments.first?.arrivingPages, [entry0.shown], "\(mode)")
            XCTAssertEqual(state.handle(.presented(entry0.shown)), [.presentationSettled([entry0.shown])], "\(mode)")
            XCTAssertEqual(state.segments.first?.arrivingPages, [], "\(mode)")
            // Duplicate completion callback must be a no-op.
            XCTAssertEqual(state.handle(.presented(entry0.shown)), [], "\(mode)")

            // Presenting a sheet over entry0 settles only the sheet.
            let sheet = NuxMachinePresented(
                shown: NuxMachineShown(journey: 1, instance: UInt64(100 + index)),
                route: "sheet-\(mode)",
                presentation: .sheet
            )
            XCTAssertEqual(state.handle(shows([entry0, sheet])), [.present([sheet], over: entry0.shown)], "\(mode)")
            XCTAssertEqual(state.handle(.presented(sheet.shown)), [.presentationSettled([sheet.shown])], "\(mode)")
            XCTAssertEqual(state.handle(.presented(sheet.shown)), [], "\(mode)")
        }
    }

    func testSheetStateMultiPageOpenPushReplaceClearAndPopNonRefire() {
        let home = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 1), route: "home", presentation: .push)
        let step1 = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 2), route: "step1", presentation: .push)
        let step2 = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 3), route: "step2", presentation: .push)
        let replaced = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 4), route: "replaced", presentation: .push)
        let cleared = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 5), route: "cleared", presentation: .push)

        // Multi-page open in a single segment settles bottom-to-top once.
        var state = State()
        _ = state.handle(.started)
        XCTAssertEqual(state.handle(shows([home, step1])), [.present([home, step1], over: nil)])
        XCTAssertEqual(state.segments.first?.arrivingPages, [home.shown, step1.shown])
        XCTAssertEqual(state.handle(.presented(home.shown)), [.presentationSettled([home.shown, step1.shown])])
        XCTAssertEqual(state.segments.first?.arrivingPages, [])

        // Pushing step2 settles only step2.
        XCTAssertEqual(state.handle(shows([home, step1, step2])), [.setPages(home.shown, [home, step1, step2])])
        XCTAssertEqual(state.segments.first?.arrivingPages, [step2.shown])
        XCTAssertEqual(state.handle(.pagesChanged(home.shown, cancelled: false)), [.presentationSettled([step2.shown])])
        // Duplicate pagesChanged never re-fires.
        XCTAssertEqual(state.handle(.pagesChanged(home.shown, cancelled: false)), [])

        // Popping step2 back to [home, step1] has empty arrivingPages and never re-fires parents.
        XCTAssertEqual(state.handle(shows([home, step1])), [.setPages(home.shown, [home, step1])])
        XCTAssertEqual(state.segments.first?.arrivingPages, [])
        XCTAssertEqual(state.handle(.pagesChanged(home.shown, cancelled: false)), [])

        // Replacing top page settles only the new page.
        XCTAssertEqual(state.handle(shows([home, replaced])), [.setPages(home.shown, [home, replaced])])
        XCTAssertEqual(state.segments.first?.arrivingPages, [replaced.shown])
        XCTAssertEqual(state.handle(.pagesChanged(home.shown, cancelled: false)), [.presentationSettled([replaced.shown])])

        // Clearing and pushing a fresh push page on segment 0 settles only the fresh page.
        XCTAssertEqual(state.handle(shows([cleared])), [.setPages(home.shown, [cleared])])
        XCTAssertEqual(state.segments.first?.arrivingPages, [cleared.shown])
        XCTAssertEqual(state.handle(.pagesChanged(home.shown, cancelled: false)), [.presentationSettled([cleared.shown])])
    }

    func testSheetStateMultiSegmentOpenSettlesBottomToTopSequentially() {
        let cover = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 1), route: "cover", presentation: .cover)
        let sheet = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 2), route: "sheet", presentation: .sheet)

        var state = State()
        _ = state.handle(.started)
        XCTAssertEqual(state.handle(shows([cover, sheet])), [.present([cover], over: nil)])
        XCTAssertEqual(
            state.handle(.presented(cover.shown)),
            [.presentationSettled([cover.shown]), .present([sheet], over: cover.shown)]
        )
        XCTAssertEqual(state.handle(.presented(sheet.shown)), [.presentationSettled([sheet.shown])])
    }

    func testSheetStateCancelledPushCancelledSwipesDetentChangeOverlayBlockedAndDismissBeforePresentNeverSettle() {
        let home = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 1), route: "home", presentation: .cover)
        let step = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 2), route: "step", presentation: .push)
        let sheetMedium = NuxMachinePresented(
            shown: NuxMachineShown(journey: 1, instance: 3),
            route: "sheet",
            presentation: .sheet,
            detents: [.medium, .large]
        )
        let sheetLarge = NuxMachinePresented(
            shown: NuxMachineShown(journey: 1, instance: 3),
            route: "sheet",
            presentation: .sheet,
            detents: [.large]
        )
        let overlay = NuxMachinePresented(
            shown: NuxMachineShown(journey: 1, instance: 4),
            route: "overlay",
            presentation: .fade,
            page: home.shown
        )

        // 1. Blocked host defers present & settlement until unblocked.
        var state = State()
        _ = state.handle(.started)
        XCTAssertEqual(state.handle(.blocked(true)), [])
        XCTAssertEqual(state.handle(shows([home])), [])
        XCTAssertEqual(state.handle(.blocked(false)), [.present([home], over: nil)])
        XCTAssertEqual(state.handle(.presented(home.shown)), [.presentationSettled([home.shown])])

        // 2. Cancelled push transition (`cancelled: true`) never reports settlement,
        //    restores the pre-transition stack, and reconciles with `wanted`.
        XCTAssertEqual(state.handle(shows([home, step])), [.setPages(home.shown, [home, step])])
        XCTAssertEqual(
            state.handle(.pagesChanged(home.shown, cancelled: true)),
            [.setPages(home.shown, [home, step])],
            "Cancelled push while still wanted must emit no settlement and retry setPages"
        )
        XCTAssertEqual(state.segments.first?.arrivingPages, [step.shown])
        // Once the retry completes without cancellation, `step` settles once.
        XCTAssertEqual(
            state.handle(.pagesChanged(home.shown, cancelled: false)),
            [.presentationSettled([step.shown])]
        )
        XCTAssertEqual(state.segments.first?.arrivingPages, [])

        // 2b. Cancelled push when `wanted` already reverted back to `[home]` restores `[home]`
        //     with no settlement and no retry.
        var cancelledReverted = State()
        _ = cancelledReverted.handle(.started)
        _ = cancelledReverted.handle(shows([home]))
        XCTAssertEqual(cancelledReverted.handle(.presented(home.shown)), [.presentationSettled([home.shown])])
        XCTAssertEqual(cancelledReverted.handle(shows([home, step])), [.setPages(home.shown, [home, step])])
        XCTAssertEqual(cancelledReverted.handle(shows([home])), [])
        XCTAssertEqual(cancelledReverted.handle(.pagesChanged(home.shown, cancelled: true)), [])
        XCTAssertEqual(cancelledReverted.segments.first?.pages.map(\.shown), [home.shown])
        XCTAssertEqual(cancelledReverted.reachable, home.shown)

        // 3. Cancelled interactive edge pop never reports settlement.
        XCTAssertEqual(state.handle(.edgeSwipeBegan(step.shown)), [])
        XCTAssertEqual(state.handle(.edgeSwipeEnded(step.shown, completed: false)), [])

        // 4. In-scene overlay row (`isPage == false`) never emits native presentationSettled.
        XCTAssertEqual(state.handle(shows([home, step, overlay])), [])

        // 5. Sheet detent change and cancelled swipe-down never re-fire presentationSettled.
        XCTAssertEqual(state.handle(shows([home, step, sheetMedium])), [.present([sheetMedium], over: home.shown)])
        XCTAssertEqual(state.handle(.presented(sheetMedium.shown)), [.presentationSettled([sheetMedium.shown])])
        XCTAssertEqual(state.handle(shows([home, step, sheetLarge])), [])
        XCTAssertEqual(state.handle(.swipeBegan(sheetMedium.shown)), [])
        XCTAssertEqual(state.handle(.swipeEnded(sheetMedium.shown, completed: false)), [])

        // 6. Dismiss-before-present never reports settlement.
        var dismissBeforePresent = State()
        _ = dismissBeforePresent.handle(.started)
        XCTAssertEqual(dismissBeforePresent.handle(shows([sheetMedium])), [.present([sheetMedium], over: nil)])
        XCTAssertEqual(dismissBeforePresent.handle(shows([], [.dismiss(reason: nil)])), [])
        XCTAssertEqual(dismissBeforePresent.handle(.presented(sheetMedium.shown)), [.dismiss(sheetMedium.shown)])

        // 7. Partial pop-before-present on multi-page open settles only the surviving page.
        var partialPopBeforePresent = State()
        _ = partialPopBeforePresent.handle(.started)
        XCTAssertEqual(partialPopBeforePresent.handle(shows([home, step])), [.present([home, step], over: nil)])
        XCTAssertEqual(partialPopBeforePresent.handle(shows([home])), [])
        XCTAssertEqual(
            partialPopBeforePresent.handle(.presented(home.shown)),
            [.presentationSettled([home.shown]), .setPages(home.shown, [home])]
        )

        // 8. End-before-present and fault-before-present never report settlement.
        var endBeforePresent = State()
        _ = endBeforePresent.handle(.started)
        _ = endBeforePresent.handle(shows([sheetMedium]))
        XCTAssertEqual(
            endBeforePresent.handle(shows([], [.end(.exited)])),
            [.schedule(nil), .stop(nil, reason: .finished)]
        )
        XCTAssertEqual(endBeforePresent.handle(.presented(sheetMedium.shown)), [.dismiss(sheetMedium.shown)])

        // 9. Swipe-kept re-present of an already-settled sheet never re-fires settlement.
        var swipeKept = State()
        _ = swipeKept.handle(.started)
        _ = swipeKept.handle(shows([home, sheetMedium]))
        _ = swipeKept.handle(.presented(home.shown))
        XCTAssertEqual(swipeKept.handle(.presented(sheetMedium.shown)), [.presentationSettled([sheetMedium.shown])])
        _ = swipeKept.handle(.swipeBegan(sheetMedium.shown))
        XCTAssertEqual(swipeKept.handle(.swipeEnded(sheetMedium.shown, completed: true)), [.swipe(sheetMedium.shown, .down)])
        XCTAssertEqual(swipeKept.handle(shows([home, sheetMedium])), [])
        XCTAssertEqual(swipeKept.handle(.swipeDelivered(sheetMedium.shown)), [.present([sheetMedium], over: home.shown)])
        XCTAssertEqual(swipeKept.handle(.presented(sheetMedium.shown)), [])
    }

    // MARK: - NuxMachineSegmentController Tests

    @MainActor
    func testSegmentControllerSetPagesPassesCancelledFalseForNonAnimatedAndAnimatedTransitions() async throws {
        let (loop, edge) = try makeLoopAndEdge()
        defer { Task { try? await edge.close() } }

        let home = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 1), route: "home", presentation: .cover)
        let step = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 2), route: "step", presentation: .push)
        let homeVC = NuxMachineScreenViewController(presenting: home, loop: loop)
        let stepVC = NuxMachineScreenViewController(presenting: step, loop: loop)

        // Off-screen (non-animated): completion fires synchronously with cancelled == false.
        let segment = NuxMachineSegmentController(pages: [homeVC])
        var offscreenResults: [Bool] = []
        segment.setPages([homeVC, stepVC]) { offscreenResults.append($0) }
        XCTAssertEqual(offscreenResults, [false])
        XCTAssertEqual(segment.pages.map(\.shown), [home.shown, step.shown])

        // On-screen animated pop back to [homeVC]: completion fires asynchronously with cancelled == false.
        let window = makeTestWindow(root: segment)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        var animatedResults: [Bool] = []
        segment.setPages([homeVC]) { animatedResults.append($0) }
        try await waitUntil("animated setPages completes") { !animatedResults.isEmpty }
        XCTAssertEqual(animatedResults, [false])
        XCTAssertEqual(segment.pages.map(\.shown), [home.shown])
    }

    // MARK: - Inline Replacement Fade & Presenter Lifecycle Tests

    @MainActor
    func testInlineReplacementFadeDefersPresentationSettledUntilFadeCompletion() async throws {
        let (container, window, presenter, outgoing, recorder) = try await makeStartedInlinePresenter(reducesMotion: false)
        let (drawEdge, runtime) = try await openDrawableRuntime()
        defer {
            presenter.end()
            window?.isHidden = true
            window?.rootViewController = nil
            Task { try? await drawEdge.close() }
        }

        // Initial root settled once on embed.
        XCTAssertEqual(recorder.settled, [outgoing.id])

        let fadeReplacement = NuxMachinePresented(
            shown: NuxMachineShown(journey: outgoing.id.journey, instance: outgoing.id.instance + 501),
            route: "fade-replacement",
            presentation: .fade,
            canvas: 0xFF10_2030
        )
        presenter.deliverReportForTesting(.delivered(shown: [fadeReplacement], rows: []))

        let incoming = try XCTUnwrap(container.children.last as? NuxMachineSegmentController)
        let incomingPage = try XCTUnwrap(incoming.pages.last)
        XCTAssertEqual(incoming.view.alpha, 0, accuracy: 0.001)
        // Before frame 1 draws, settlement MUST still be deferred.
        XCTAssertFalse(
            recorder.settled.contains(fadeReplacement.shown),
            "Inline fade replacement must not settle before frame 1 and fade completion"
        )

        container.view.setNeedsLayout()
        window?.layoutIfNeeded()
        incoming.view.layoutIfNeeded()

        let drew = try await incomingPage.applySizeAndDrawForTesting(runtime)
        XCTAssertTrue(drew)
        // While the 180ms UIView.animate cross-dissolve is still running (outgoing still attached),
        // settlement must still be deferred.
        if outgoing.parent != nil {
            XCTAssertFalse(
                recorder.settled.contains(fadeReplacement.shown),
                "Inline fade replacement must defer settlement until fade animation completion"
            )
        }

        try await waitUntil("fade cross-dissolve finishes and delivers presentationSettled") {
            outgoing.parent == nil
                && recorder.settled.contains(fadeReplacement.shown)
        }
        XCTAssertEqual(
            recorder.settled.filter { $0 == fadeReplacement.shown }.count,
            1,
            "Inline fade replacement must settle exactly once"
        )
    }

    @MainActor
    func testInlineReplacementFadeEarlyRevealFlushesOnceAndDismissBeforeFadeNeverSettles() async throws {
        // Subcase 1: Early reveal via assets waiting flushes deferred settlement once.
        do {
            let (container, window, presenter, outgoing, recorder) = try await makeStartedInlinePresenter(reducesMotion: false)
            defer {
                presenter.end()
                window?.isHidden = true
                window?.rootViewController = nil
            }

            let fadeReplacement = NuxMachinePresented(
                shown: NuxMachineShown(journey: outgoing.id.journey, instance: outgoing.id.instance + 502),
                route: "fade-early-reveal",
                presentation: .fade,
                canvas: 0xFF10_2030
            )
            presenter.deliverReportForTesting(.delivered(shown: [fadeReplacement], rows: []))
            XCTAssertFalse(recorder.settled.contains(fadeReplacement.shown))

            presenter.deliverReportForTesting(
                .delivered(shown: [fadeReplacement], rows: [.assets(.waiting(["assets/hero.png"]))])
            )
            XCTAssertEqual(
                recorder.settled.filter { $0 == fadeReplacement.shown }.count,
                1,
                "Early reveal must flush deferred inline fade settlement once"
            )
            withExtendedLifetime(container) {}
        }

        // Subcase 2: Rapid replacement before fade starts drops the replaced segment's deferred settlement,
        // even when the replacement delivery also carries `.assets(.waiting(...))`.
        do {
            let (container, window, presenter, outgoing, recorder) = try await makeStartedInlinePresenter(reducesMotion: false)
            defer {
                presenter.end()
                window?.isHidden = true
                window?.rootViewController = nil
            }

            let abandonedFade = NuxMachinePresented(
                shown: NuxMachineShown(journey: outgoing.id.journey, instance: outgoing.id.instance + 503),
                route: "fade-abandoned",
                presentation: .fade,
                canvas: 0xFF10_2030
            )
            let replacementCover = NuxMachinePresented(
                shown: NuxMachineShown(journey: outgoing.id.journey, instance: outgoing.id.instance + 504),
                route: "cover-replacement",
                presentation: .cover,
                canvas: 0xFF20_3040
            )
            presenter.deliverReportForTesting(.delivered(shown: [abandonedFade], rows: []))
            XCTAssertFalse(recorder.settled.contains(abandonedFade.shown))

            presenter.deliverReportForTesting(
                .delivered(shown: [replacementCover], rows: [.assets(.waiting(["assets/next.png"]))])
            )
            XCTAssertFalse(
                recorder.settled.contains(abandonedFade.shown),
                "Dismissed/replaced awaiting inline fade must never settle, even when the replacement report carries .assets(.waiting)"
            )
            XCTAssertEqual(
                recorder.settled.filter { $0 == replacementCover.shown }.count,
                1
            )
            withExtendedLifetime(container) {}
        }

        // Subcase 3: Stacking second inline segment over awaiting fade flushes parent before child.
        do {
            let (container, window, presenter, outgoing, recorder) = try await makeStartedInlinePresenter(
                presentationMode: .inlineOnly,
                reducesMotion: false
            )
            defer {
                presenter.end()
                window?.isHidden = true
                window?.rootViewController = nil
            }

            let fadeParent = NuxMachinePresented(
                shown: NuxMachineShown(journey: outgoing.id.journey, instance: outgoing.id.instance + 505),
                route: "fade-parent",
                presentation: .fade,
                canvas: 0xFF10_2030
            )
            let sheetChild = NuxMachinePresented(
                shown: NuxMachineShown(journey: outgoing.id.journey, instance: outgoing.id.instance + 506),
                route: "sheet-child",
                presentation: .sheet,
                canvas: 0xFF20_3040
            )
            presenter.deliverReportForTesting(.delivered(shown: [fadeParent, sheetChild], rows: []))
            let tail = Array(recorder.settled.suffix(2))
            XCTAssertEqual(
                tail,
                [fadeParent.shown, sheetChild.shown],
                "Early reveal while stacking over an awaiting fade must settle bottom-to-top"
            )
            withExtendedLifetime(container) {}
        }

        // Subcase 4: Reduce Motion skips the 180ms fade and settles immediately.
        do {
            let (container, window, presenter, outgoing, recorder) = try await makeStartedInlinePresenter(reducesMotion: true)
            defer {
                presenter.end()
                window?.isHidden = true
                window?.rootViewController = nil
            }

            let fadeReduced = NuxMachinePresented(
                shown: NuxMachineShown(journey: outgoing.id.journey, instance: outgoing.id.instance + 507),
                route: "fade-reduced",
                presentation: .fade,
                canvas: 0xFF10_2030
            )
            presenter.deliverReportForTesting(.delivered(shown: [fadeReduced], rows: []))
            XCTAssertEqual(
                recorder.settled.filter { $0 == fadeReduced.shown }.count,
                1,
                "Reduce Motion inline fade must settle without waiting for a 180ms animation"
            )
            withExtendedLifetime(container) {}
        }
    }

    @MainActor
    func testDetachedInlineContainerDefersSettlementUntilWindowAttachmentAndDiscardsIfRemoved() async throws {
        // Subcase 1: Preloaded inline controller (no window yet) defers settlement until attached to a window.
        do {
            let (container, _, presenter, initialSegment, recorder) = try await makeStartedInlinePresenter(
                attachToWindow: false
            )
            defer { presenter.end() }

            XCTAssertNil(container.view.window)
            XCTAssertTrue(
                recorder.settled.isEmpty,
                "Detached inline container must not emit presentationSettled before window attachment"
            )

            let window = makeTestWindow(root: container)
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            XCTAssertEqual(
                recorder.settled,
                [initialSegment.id],
                "Attaching inline container to a window must flush deferred settlement once"
            )
        }

        // Subcase 2: Replacing an inline root while still detached discards the abandoned root's deferred settlement.
        do {
            let (container, _, presenter, initialSegment, recorder) = try await makeStartedInlinePresenter(
                attachToWindow: false
            )
            defer { presenter.end() }

            XCTAssertTrue(recorder.settled.isEmpty)
            let replacement = NuxMachinePresented(
                shown: NuxMachineShown(journey: initialSegment.id.journey, instance: initialSegment.id.instance + 601),
                route: "replacement-detached",
                presentation: .cover,
                canvas: 0xFF10_2030
            )
            presenter.deliverReportForTesting(.delivered(shown: [replacement], rows: []))
            XCTAssertTrue(recorder.settled.isEmpty)

            let window = makeTestWindow(root: container)
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            XCTAssertEqual(
                recorder.settled,
                [replacement.shown],
                "Only the live replacement may settle on window attachment; abandoned root must be discarded"
            )
        }
    }

    @MainActor
    func testModalPresenterBlockedHostDetentChangesAndForegroundingSettleOnce() async throws {
        let compat = try Self.loadCompatiblePlan()
        let host = GatedPresentationViewController()
        let window = makeTestWindow(root: host)
        let presenter = NuxMachineSheetPresenter(host: host, onStatus: { _ in })
        let recorder = SettlementRecorder()
        recorder.attach(to: presenter)
        presenter.blocked = true
        defer {
            presenter.end()
            window.isHidden = true
            window.rootViewController = nil
        }

        await presenter.start(event: compat.startEvent) { onReport in
            let session = try NuxMachineSession(plan: compat.data)
            let addresses = try NuxMachineSession(plan: compat.data)
            let edge = NuxMachineEdge(
                session: session,
                store: EmptyStore(),
                bytes: EmptyByteSource(),
                engineStepDeadline: NuxMachineEdge.defaultEngineStepDeadline,
                onReport: onReport
            )
            return (edge: edge, addresses: addresses)
        }

        // Blocked host must not present or settle yet.
        XCTAssertNil(host.presentedViewController)
        XCTAssertTrue(recorder.settled.isEmpty)

        // Hold UIKit present completion to prove settlement waits for modal completion.
        host.holdNextPresentation = true
        presenter.blocked = false
        XCTAssertTrue(host.hasPendingPresentation, "Unblocking must initiate modal presentation")
        XCTAssertTrue(
            recorder.settled.isEmpty,
            "Settlement must not fire before UIKit present completion"
        )

        host.finishPendingPresentation()
        try await waitUntil("modal presentation completes and settles") {
            !recorder.settled.isEmpty
        }
        let initialSettled = recorder.settled
        XCTAssertEqual(initialSettled.count, 1)
        let rootShown = try XCTUnwrap(initialSettled.first)

        // Detent update on same mounted instance and background/foreground presence must never re-fire.
        let updatedRoot = NuxMachinePresented(
            shown: rootShown,
            route: "home",
            presentation: .sheet,
            detents: [.medium, .large]
        )
        presenter.deliverReportForTesting(.delivered(shown: [updatedRoot], rows: []))
        await presenter.presence(here: false)
        await presenter.presence(here: true)
        XCTAssertEqual(
            recorder.settled,
            initialSettled,
            "Detent changes and foregrounding must never re-fire presentationSettled"
        )
    }

    private final class LockedShownBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: [NuxMachinePresented] = []

        func set(_ next: [NuxMachinePresented]) {
            lock.lock()
            value = next
            lock.unlock()
        }

        func get() -> [NuxMachinePresented] {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private func assertSlot(
        _ name: String,
        equals expected: NuxMachineValue,
        on edge: NuxMachineEdge,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let actual = try await edge.slot(name)
        XCTAssertEqual(actual, expected, "slot '\(name)' mismatch", file: file, line: line)
    }

    // MARK: - End-to-End C-ABI (`nux_machine_presentation_settled` + `e.presented` + `presentationend=`)

    @MainActor
    func testEndToEndEdgeFrame0RendersPresentedFalseThenPresentationSettledFlipsTrueAndFiresOnce() async throws {
        try XCTSkipUnless(
            NuxMachineSession.supportsPresentationSettled,
            "Linked Nux.xcframework predates NUX_MACHINE_PRESENTATION_SETTLED"
        )

        let plan = try Self.decodePRMPV40Plan()
        let shownBox = LockedShownBox()
        let (_, edge) = try makeLoopAndEdge(plan: plan) { report in
            if case .delivered(let shown, _) = report {
                shownBox.set(shown)
            }
        }
        defer { Task { try? await edge.close() } }

        await edge.start(event: "started", now: 1_000)
        await edge.assetsAnswered()
        await edge.frame(elapsedSeconds: 0, now: 1_000)

        let packShown = try XCTUnwrap(shownBox.get().first?.shown, "pack route must be mounted")
        let openedPackRuntime = await edge.screen(for: packShown)
        let packRuntime = try XCTUnwrap(openedPackRuntime, "pack runtime must be open")
        try await packRuntime.setLayoutSize(width: 390, height: 844)
        await edge.frame(elapsedSeconds: 0, now: 1_016)

        // Frame 0 renders with e.presented == false and presentationend= not yet fired.
        let frame0Labels = try await renderSemanticLabels(of: packRuntime)
        XCTAssertTrue(frame0Labels.contains("PACK_RISING"), "Frame 0 must render e.presented == false; labels=\(frame0Labels)")
        XCTAssertFalse(frame0Labels.contains("PACK_LIVE"), "Frame 0 must not render settled state; labels=\(frame0Labels)")
        try await assertSlot("pack_settled_count", equals: .number(0), on: edge)

        // Reporting native presentation settlement flips e.presented == true and fires presentationend= once.
        await edge.presentationSettled(for: packShown, now: 1_200)
        try await assertSlot("pack_settled_count", equals: .number(1), on: edge)
        let waitingAfterSettle = await edge.waitingForFrame()
        XCTAssertTrue(waitingAfterSettle, "presentationSettled must mark edge waiting for a frame so e.presented lands immediately")

        await edge.frame(elapsedSeconds: 0, now: 1_216)
        let settledLabels = try await renderSemanticLabels(of: packRuntime)
        XCTAssertTrue(settledLabels.contains("PACK_LIVE"), "Settled frame must render e.presented == true; labels=\(settledLabels)")
        XCTAssertFalse(settledLabels.contains("PACK_RISING"), "Settled frame must replace rising label; labels=\(settledLabels)")

        // Duplicate settlement callback is an idempotent no-op.
        await edge.presentationSettled(for: packShown, now: 1_250)
        try await assertSlot("pack_settled_count", equals: .number(1), on: edge)

        // Pushing a child route mounts it with e.presented == false while parent stays settled.
        let navigatedToStep = await edge.navigate(to: "/step", now: 1_300)
        XCTAssertTrue(navigatedToStep)
        await edge.assetsAnswered()
        await edge.frame(elapsedSeconds: 0, now: 1_300)
        let stackAfterPush = shownBox.get()
        XCTAssertEqual(stackAfterPush.count, 2)
        let stepShown = try XCTUnwrap(stackAfterPush.last?.shown)
        let openedStepRuntime = await edge.screen(for: stepShown)
        let stepRuntime = try XCTUnwrap(openedStepRuntime)
        try await stepRuntime.setLayoutSize(width: 390, height: 844)
        await edge.frame(elapsedSeconds: 0, now: 1_316)

        let stepFrame0Labels = try await renderSemanticLabels(of: stepRuntime)
        XCTAssertTrue(stepFrame0Labels.contains("STEP_RISING"), "Pushed child frame 0 must render e.presented == false; labels=\(stepFrame0Labels)")
        XCTAssertFalse(stepFrame0Labels.contains("STEP_LIVE"), "Pushed child frame 0 must not render settled state; labels=\(stepFrame0Labels)")
        try await assertSlot("step_settled_count", equals: .number(0), on: edge)
        try await assertSlot("pack_settled_count", equals: .number(1), on: edge)

        // Settling the pushed child flips child e.presented == true and fires its presentationend= once.
        await edge.presentationSettled(for: stepShown, now: 1_400)
        try await assertSlot("step_settled_count", equals: .number(1), on: edge)
        await edge.frame(elapsedSeconds: 0, now: 1_416)
        let stepSettledLabels = try await renderSemanticLabels(of: stepRuntime)
        XCTAssertTrue(stepSettledLabels.contains("STEP_LIVE"), "Settled child frame must render e.presented == true; labels=\(stepSettledLabels)")
        XCTAssertFalse(stepSettledLabels.contains("STEP_RISING"), "Settled child frame must replace rising label; labels=\(stepSettledLabels)")

        // Popping child back to parent never re-fires parent's presentationend= or resets parent's e.presented.
        let navigatedBack = await edge.navigate(to: "/", now: 1_500)
        XCTAssertTrue(navigatedBack)
        await edge.frame(elapsedSeconds: 0, now: 1_516)
        try await assertSlot("pack_settled_count", equals: .number(1), on: edge)
        try await assertSlot("step_settled_count", equals: .number(1), on: edge)
        let packAfterPopLabels = try await renderSemanticLabels(of: packRuntime)
        XCTAssertTrue(packAfterPopLabels.contains("PACK_LIVE"), "Popping child must never reset parent e.presented; labels=\(packAfterPopLabels)")
    }

    @MainActor
    func testEndToEndModalPresenterSettlesCoverPushAndDoesNotRefireOnPop() async throws {
        try XCTSkipUnless(
            NuxMachineSession.supportsPresentationSettled,
            "Linked Nux.xcframework predates NUX_MACHINE_PRESENTATION_SETTLED"
        )

        let plan = try Self.decodePRMPV40Plan()
        let host = GatedPresentationViewController()
        host.holdNextPresentation = true
        let window = makeTestWindow(root: host)
        let presenter = NuxMachineSheetPresenter(host: host, onStatus: { _ in })
        let recorder = SettlementRecorder()
        recorder.attach(to: presenter)
        defer {
            presenter.end()
            window.isHidden = true
            window.rootViewController = nil
        }

        await presenter.start(event: "started") { onReport in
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

        let edge = try XCTUnwrap(presenter.edge)
        XCTAssertTrue(host.hasPendingPresentation, "Initial cover modal must be in flight")
        try await assertSlot("pack_settled_count", equals: .number(0), on: edge)

        // Finish UIKit modal presentation -> e.presented flips to true and presentationend= fires once.
        host.finishPendingPresentation()
        try await waitUntilAsync("UIKit cover presentation settles into Rust machine") {
            try await edge.slot("pack_settled_count") == .number(1)
        }
        XCTAssertEqual(recorder.settled.count, 1)

        // Push `/step` through the live presenter and wait for UIKit push settlement.
        XCTAssertTrue(presenter.navigate(to: "/step"))
        try await waitUntilAsync("UIKit push transition settles into Rust machine") {
            try await edge.slot("step_settled_count") == .number(1)
        }
        try await assertSlot("pack_settled_count", equals: .number(1), on: edge)
        XCTAssertEqual(recorder.settled.count, 2)

        // Pop back to `/` and wait for UIKit navigation transition + `.pagesChanged` + delivery lane
        // to complete before verifying parent never re-fires and stays settled.
        let segmentController = try XCTUnwrap(host.presentedViewController as? NuxMachineSegmentController)
        XCTAssertTrue(presenter.navigate(to: "/"))
        try await waitUntilAsync("UIKit pop returns to root pack route and completes segment transition") {
            let routeIsPack = try await edge.topRoute()?.route == "pack"
            let navSettled = await MainActor.run {
                segmentController.viewControllers.count == 1
                    && segmentController.pages.count == 1
                    && !presenter.hasInFlightSegmentTransitionForTesting
            }
            return routeIsPack && navSettled
        }
        await presenter.screenLoop?.lane.inLane {}
        try await assertSlot("pack_settled_count", equals: .number(1), on: edge)
        try await assertSlot("step_settled_count", equals: .number(1), on: edge)
        XCTAssertEqual(recorder.settled.count, 2)
    }

    @MainActor
    func testQueuedSettlementSkipsEdgeDispatchIfPresenterEndsWhileLaneIsBusy() async throws {
        try XCTSkipUnless(
            NuxMachineSession.supportsPresentationSettled,
            "Linked Nux.xcframework predates NUX_MACHINE_PRESENTATION_SETTLED"
        )

        let plan = try Self.decodePRMPV40Plan()
        let host = GatedPresentationViewController()
        host.holdNextPresentation = true
        let window = makeTestWindow(root: host)
        let presenter = NuxMachineSheetPresenter(host: host, onStatus: { _ in })
        defer {
            presenter.end()
            window.isHidden = true
            window.rootViewController = nil
        }

        await presenter.start(event: "started") { onReport in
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

        let edge = try XCTUnwrap(presenter.edge)
        let loop = try XCTUnwrap(presenter.screenLoop)
        XCTAssertTrue(host.hasPendingPresentation)

        // Hold the delivery lane busy, complete UIKit present (queueing presentationSettled behind
        // the gate), then call presenter.end() BEFORE releasing the lane. The queued settlement
        // must see `ended == true` and skip dispatching to `edge` before `edge.close()` runs.
        let gate = RenderGate()
        let laneBlocked = RenderGate()
        let holder = Task { @MainActor in
            await loop.lane.inLane {
                await laneBlocked.open()
                await gate.wait()
            }
        }
        await laneBlocked.wait()

        host.finishPendingPresentation()
        presenter.end()
        await gate.open()
        await holder.value

        // Wait for the lane's queued close to finish; pack_settled_count must remain 0.
        await loop.lane.inLane {}
        try await assertSlot("pack_settled_count", equals: .number(0), on: edge)
    }
}
#endif
