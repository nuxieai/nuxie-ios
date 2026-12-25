import Foundation
import XCTest
#if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
@testable import NuxMachine
import UIKit

final class InteractiveNativeSwipeTests: XCTestCase {
    func testSwipeWouldDecodesAllCABICodesAndClassifiesRunsNatively() throws {
        XCTAssertEqual(try NuxMachineSwipeWould(0), .stays)
        XCTAssertEqual(try NuxMachineSwipeWould(1), .presses)
        XCTAssertEqual(try NuxMachineSwipeWould(2), .closes)
        XCTAssertEqual(try NuxMachineSwipeWould(3), .pressesInteractive)

        XCTAssertFalse(NuxMachineSwipeWould.stays.runsNatively)
        XCTAssertFalse(NuxMachineSwipeWould.presses.runsNatively)
        XCTAssertTrue(NuxMachineSwipeWould.pressesInteractive.runsNatively)
        XCTAssertTrue(NuxMachineSwipeWould.closes.runsNatively)

        XCTAssertThrowsError(try NuxMachineSwipeWould(99))
    }

    @MainActor
    func testSegmentControllerAllowsInteractivePopAndSheetDragForPressesInteractiveAndRefusesPresses() throws {
        let loop = try makeLoop()
        let home = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 1), route: "home", presentation: .cover)

        // 1. Push route popMayBegin: .pressesInteractive and .closes begin natively;
        //    .presses and .stays veto UIKit interactive pop and fire onHeldSwipe once.
        for (answer, expectsBegin) in [
            (NuxMachineSwipeWould.pressesInteractive, true),
            (.closes, true),
            (.presses, false),
            (.stays, false),
        ] {
            let step = NuxMachinePresented(
                shown: NuxMachineShown(journey: 1, instance: 2),
                route: "step",
                presentation: .push,
                swipeBack: answer
            )
            let segment = NuxMachineSegmentController(pages: [
                NuxMachineScreenViewController(presenting: home, loop: loop),
                NuxMachineScreenViewController(presenting: step, loop: loop),
            ])
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = segment
            window.isHidden = false
            window.layoutIfNeeded()

            var held: [(NuxMachineSwipeGesture, NuxMachineShown)] = []
            segment.onHeldSwipe = { held.append(($0, $1)) }

            let pop = try XCTUnwrap(segment.interactivePopGestureRecognizer)
            let delegate = try XCTUnwrap(pop.delegate)
            XCTAssertEqual(delegate.gestureRecognizerShouldBegin?(pop), expectsBegin, "\(answer)")
            XCTAssertEqual(held.map(\.0), expectsBegin ? [] : [.back], "\(answer)")
            XCTAssertEqual(held.map(\.1), expectsBegin ? [] : [step.shown], "\(answer)")
            withExtendedLifetime(window) {}
        }

        // 2. Sheet route holdSwipe: .pressesInteractive and .closes leave isModalInPresentation = false;
        //    .presses and .stays set isModalInPresentation = true (.swipeRefused).
        let sheetShown = NuxMachineShown(journey: 1, instance: 3)
        let initialSheet = NuxMachinePresented(
            shown: sheetShown,
            route: "sheet",
            presentation: .sheet,
            swipeDown: .pressesInteractive
        )
        let sheetScreen = NuxMachineScreenViewController(presenting: initialSheet, loop: loop)
        let sheetSegment = NuxMachineSegmentController(pages: [sheetScreen])
        let sheetWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        sheetWindow.rootViewController = sheetSegment
        sheetWindow.isHidden = false
        sheetWindow.layoutIfNeeded()

        XCTAssertFalse(sheetSegment.isModalInPresentation)
        XCTAssertEqual(sheetSegment.modalReasons, [])

        for (answer, expectsModal) in [
            (NuxMachineSwipeWould.presses, true),
            (.pressesInteractive, false),
            (.stays, true),
            (.closes, false),
        ] {
            sheetSegment.follow(NuxMachinePresented(
                shown: sheetShown,
                route: "sheet",
                presentation: .sheet,
                swipeDown: answer
            ))
            XCTAssertEqual(sheetSegment.isModalInPresentation, expectsModal, "\(answer)")
            XCTAssertEqual(sheetSegment.modalReasons, expectsModal ? [.swipeRefused] : [], "\(answer)")
        }

        // 3. VoiceOver escape still triggers down swipe on .pressesInteractive sheets.
        sheetSegment.follow(NuxMachinePresented(
            shown: sheetShown,
            route: "sheet",
            presentation: .sheet,
            swipeDown: .pressesInteractive
        ))
        var escaped: [(NuxMachineSwipeGesture, NuxMachineShown)] = []
        sheetSegment.onHeldSwipe = { escaped.append(($0, $1)) }
        XCTAssertTrue(sheetSegment.escape(from: sheetScreen))
        XCTAssertEqual(escaped.map(\.0), [.down])
        XCTAssertEqual(escaped.map(\.1), [sheetShown])
        withExtendedLifetime(sheetWindow) {}
    }

    func testSheetStateInteractivePressPopAndSheetCancelCommitAndMidDragChange() {
        let home = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 1), route: "home", presentation: .cover)
        let step = NuxMachinePresented(
            shown: NuxMachineShown(journey: 1, instance: 2),
            route: "step",
            presentation: .push,
            swipeBack: .pressesInteractive
        )
        let sheet = NuxMachinePresented(
            shown: NuxMachineShown(journey: 1, instance: 3),
            route: "sheet",
            presentation: .sheet,
            swipeDown: .pressesInteractive
        )
        let confirm = NuxMachinePresented(
            shown: NuxMachineShown(journey: 1, instance: 4),
            route: "confirm",
            presentation: .sheet,
            swipeDown: .stays
        )

        // Push cancel: sends nothing, keeps page.
        var pushCancel = NuxMachineSheetState()
        _ = pushCancel.handle(.started)
        _ = pushCancel.handle(.report(.delivered(shown: [home, step], rows: [])))
        _ = pushCancel.handle(.presented(home.shown))
        XCTAssertEqual(pushCancel.handle(.edgeSwipeBegan(step.shown)), [])
        XCTAssertEqual(pushCancel.handle(.edgeSwipeEnded(step.shown, completed: false)), [])
        XCTAssertEqual(pushCancel.segments.first?.pages.map(\.shown), [home.shown, step.shown])

        // Push commit: delivers `.back` once and reconciles cleanly with zero re-push.
        var pushCommit = NuxMachineSheetState()
        _ = pushCommit.handle(.started)
        _ = pushCommit.handle(.report(.delivered(shown: [home, step], rows: [])))
        _ = pushCommit.handle(.presented(home.shown))
        _ = pushCommit.handle(.edgeSwipeBegan(step.shown))
        XCTAssertEqual(pushCommit.handle(.edgeSwipeEnded(step.shown, completed: true)), [.swipe(step.shown, .back)])
        XCTAssertEqual(pushCommit.handle(.report(.delivered(shown: [home], rows: []))), [])
        XCTAssertEqual(pushCommit.handle(.swipeDelivered(step.shown)), [])
        XCTAssertEqual(pushCommit.segments.first?.pages.map(\.shown), [home.shown])

        // Sheet cancel: sends nothing, leaves sheet up.
        var sheetCancel = NuxMachineSheetState()
        _ = sheetCancel.handle(.started)
        _ = sheetCancel.handle(.report(.delivered(shown: [home, sheet], rows: [])))
        _ = sheetCancel.handle(.presented(home.shown))
        _ = sheetCancel.handle(.presented(sheet.shown))
        XCTAssertEqual(sheetCancel.handle(.swipeBegan(sheet.shown)), [])
        XCTAssertEqual(sheetCancel.handle(.swipeEnded(sheet.shown, completed: false)), [])
        XCTAssertEqual(sheetCancel.segments.map(\.id), [home.shown, sheet.shown])

        // Sheet commit: delivers `.down` once and reconciles cleanly with zero re-present.
        var sheetCommit = NuxMachineSheetState()
        _ = sheetCommit.handle(.started)
        _ = sheetCommit.handle(.report(.delivered(shown: [home, sheet], rows: [])))
        _ = sheetCommit.handle(.presented(home.shown))
        _ = sheetCommit.handle(.presented(sheet.shown))
        _ = sheetCommit.handle(.swipeBegan(sheet.shown))
        XCTAssertEqual(sheetCommit.handle(.swipeEnded(sheet.shown, completed: true)), [.swipe(sheet.shown, .down)])
        XCTAssertEqual(sheetCommit.handle(.report(.delivered(shown: [home], rows: []))), [])
        XCTAssertEqual(sheetCommit.handle(.swipeDelivered(sheet.shown)), [])
        XCTAssertEqual(sheetCommit.segments.map(\.id), [home.shown])

        // Sheet mid-drag change to non-interactive `.presses` (keeps sheet + pushes confirm modal):
        // re-presents sheet and then presents confirm modal once swipeDelivered arrives.
        var sheetChanged = NuxMachineSheetState()
        _ = sheetChanged.handle(.started)
        _ = sheetChanged.handle(.report(.delivered(shown: [home, sheet], rows: [])))
        _ = sheetChanged.handle(.presented(home.shown))
        _ = sheetChanged.handle(.presented(sheet.shown))
        _ = sheetChanged.handle(.swipeBegan(sheet.shown))
        XCTAssertEqual(sheetChanged.handle(.swipeEnded(sheet.shown, completed: true)), [.swipe(sheet.shown, .down)])
        let keptSheet = NuxMachinePresented(
            shown: sheet.shown, route: sheet.route, presentation: .sheet, swipeDown: .presses
        )
        XCTAssertEqual(sheetChanged.handle(.report(.delivered(shown: [home, keptSheet, confirm], rows: []))), [])
        XCTAssertEqual(sheetChanged.handle(.swipeDelivered(sheet.shown)), [.present([keptSheet], over: home.shown)])
        XCTAssertEqual(sheetChanged.handle(.presented(sheet.shown)), [.present([confirm], over: sheet.shown)])
    }

    @MainActor
    private func makeLoop() throws -> NuxMachineScreenLoop {
        let planURL = try locateViewsSlice1Plan()
        let session = try NuxMachineSession(plan: try Data(contentsOf: planURL))
        let edge = NuxMachineEdge(
            session: session,
            store: InteractiveSwipeEmptyStore(),
            bytes: InteractiveSwipeEmptyByteSource(),
            engineStepDeadline: NuxMachineEdge.defaultEngineStepDeadline,
            onReport: { _ in }
        )
        return NuxMachineScreenLoop(edge: edge)
    }

    private func locateViewsSlice1Plan() throws -> URL {
        let file = URL(fileURLWithPath: #filePath)
        let repoRoot = file
            .deletingLastPathComponent() // Primer
            .deletingLastPathComponent() // NuxieUnitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // sdks/nuxie-ios
        let candidate = repoRoot.appendingPathComponent("Tests/NuxMachineTests/Fixtures/bytes/views-slice-1/plan.bin")
        guard FileManager.default.fileExists(atPath: candidate.path) else {
            throw XCTSkip("Fixture not found at \(candidate.path)")
        }
        return candidate
    }
}

private struct InteractiveSwipeEmptyStore: NuxMachineStore {
    func perform(_ call: NuxMachineCall) -> Task<NuxMachineReply, any Error> {
        Task { throw NuxMachineStoreFault.unknownExtern(call.externName) }
    }
}

private struct InteractiveSwipeEmptyByteSource: NuxMachineByteSource {
    func bytes(for path: String) async throws -> Data {
        throw NuxMachineByteSourceFault.noFile(path)
    }
}
#endif
