#if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import CoreGraphics
import Foundation
import UIKit
import XCTest
@testable import NuxEngine
@testable import NuxMachine

final class PrimerOverlayAndFocusTests: XCTestCase {
    @MainActor
    private final class RecordedControls {
        var edits: [NuxMachineControl] = []
    }

    @MainActor
    private static func makeDelivery() -> NuxMachineDelivery {
        NuxMachineDelivery(
            lane: NuxMachineLane(),
            clock: { 1_000 },
            before: { _ in },
            after: {}
        )
    }

    @MainActor
    private static func makeWindow(holding view: UIView) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let root = UIViewController()
        root.view.frame = window.bounds
        root.view.addSubview(view)
        window.rootViewController = root
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        return window
    }

    @MainActor
    private static func makeFrame(
        rect: CGRect,
        visible: Bool = true,
        placeable: Bool = true,
        coveredByOverlay: Bool = false
    ) -> NuxieNativeIslandFrame {
        NuxieNativeIslandFrame(
            renderRevision: 1,
            worldTransform: CGAffineTransform(translationX: rect.minX, y: rect.minY),
            frame: CGRect(origin: .zero, size: rect.size),
            content: CGRect(origin: .zero, size: rect.size),
            visible: visible,
            opacity: 1,
            clips: [],
            placeable: placeable,
            coveredByOverlay: coveredByOverlay
        )
    }

    @MainActor
    func testCoveredByOverlayYieldsHitTestingAndRestoresWhenUncovered() throws {
        let shown = NuxMachineShown(journey: 1, instance: 1)
        let fieldBox = NuxieNativeSceneObject(localID: 10, path: [], rowKeys: [])
        let fieldObj = NuxieNativeSceneObject(localID: 11, path: [], rowKeys: [])
        let buttonBox = NuxieNativeSceneObject(localID: 20, path: [], rowKeys: [])
        let delivery = Self.makeDelivery()
        let recorded = RecordedControls()

        let fieldIsland = NuxMachineIsland(
            box: fieldBox,
            field: fieldObj,
            placeholder: nil,
            kind: .text,
            controlKind: .input
        )
        let field = NuxMachineIslandField(island: fieldIsland, delivery: delivery) { edit, _, _ in
            recorded.edits.append(edit)
        }
        let buttonIsland = NuxMachineIsland(
            box: buttonBox,
            field: buttonBox,
            placeholder: nil,
            kind: .text,
            controlKind: .button
        )
        let button = NuxMachineIslandButton(island: buttonIsland, delivery: delivery) { edit, _, _ in
            recorded.edits.append(edit)
        }
        button.apply(state: NuxMachineIslandState(controlKind: .button, disabled: false, label: "Tap"))

        let islands = NuxMachineIslandsView()
        islands.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let window = Self.makeWindow(holding: islands)
        defer { window.isHidden = true }

        let fieldRect = CGRect(x: 20, y: 100, width: 200, height: 44)
        let buttonRect = CGRect(x: 20, y: 200, width: 200, height: 44)

        // Uncovered: field is a focus target and button takes direct hits.
        islands.place([
            (box: fieldBox, field: field, frame: Self.makeFrame(rect: fieldRect, coveredByOverlay: false), shown: shown),
            (box: buttonBox, field: button, frame: Self.makeFrame(rect: buttonRect, coveredByOverlay: false), shown: shown),
        ])
        XCTAssertTrue(islands.focusTarget(at: CGPoint(x: 50, y: 120)) === field)
        XCTAssertTrue(islands.hitTest(CGPoint(x: 50, y: 220), with: nil) === button)
        XCTAssertEqual(islands.transformWrapper(for: fieldBox)?.isUserInteractionEnabled, true)
        XCTAssertEqual(islands.transformWrapper(for: buttonBox)?.isUserInteractionEnabled, true)

        // Covered by top-layer overlay: both islands yield hit testing and focus target lookup.
        islands.place([
            (box: fieldBox, field: field, frame: Self.makeFrame(rect: fieldRect, coveredByOverlay: true), shown: shown),
            (box: buttonBox, field: button, frame: Self.makeFrame(rect: buttonRect, coveredByOverlay: true), shown: shown),
        ])
        XCTAssertNil(islands.focusTarget(at: CGPoint(x: 50, y: 120)))
        XCTAssertNil(islands.hitTest(CGPoint(x: 50, y: 220), with: nil))
        XCTAssertEqual(islands.transformWrapper(for: fieldBox)?.isUserInteractionEnabled, false)
        XCTAssertEqual(islands.transformWrapper(for: buttonBox)?.isUserInteractionEnabled, false)

        // Overlay dismissed: interaction restores cleanly.
        islands.place([
            (box: fieldBox, field: field, frame: Self.makeFrame(rect: fieldRect, coveredByOverlay: false), shown: shown),
            (box: buttonBox, field: button, frame: Self.makeFrame(rect: buttonRect, coveredByOverlay: false), shown: shown),
        ])
        XCTAssertTrue(islands.focusTarget(at: CGPoint(x: 50, y: 120)) === field)
        XCTAssertTrue(islands.hitTest(CGPoint(x: 50, y: 220), with: nil) === button)
        XCTAssertEqual(islands.transformWrapper(for: buttonBox)?.isUserInteractionEnabled, true)
    }

    @MainActor
    func testDeclarativeFocusTransitionsSuppressProgrammaticBlurAndEmitUserBlur() async {
        let fieldBox = NuxieNativeSceneObject(localID: 30, path: [], rowKeys: [])
        let fieldObj = NuxieNativeSceneObject(localID: 31, path: [], rowKeys: [])
        let delivery = Self.makeDelivery()
        let recorded = RecordedControls()

        let island = NuxMachineIsland(
            box: fieldBox,
            field: fieldObj,
            placeholder: nil,
            kind: .text,
            controlKind: .input
        )
        let field = NuxMachineIslandField(island: island, delivery: delivery) { edit, _, _ in
            recorded.edits.append(edit)
        }
        field.frame = CGRect(x: 20, y: 100, width: 200, height: 44)
        let window = Self.makeWindow(holding: field)
        defer {
            field.resignFirstResponderWithoutBlur()
            window.isHidden = true
        }

        // nil -> true focuses the field without emitting blur.
        field.applyDeclarativeFocus(true, coveredByOverlay: false)
        XCTAssertTrue(field.isFirstResponder)
        await field.editsDelivered()
        XCTAssertEqual(recorded.edits, [])

        // true -> false resigns programmatically WITHOUT emitting `.blur`.
        field.applyDeclarativeFocus(false, coveredByOverlay: false)
        XCTAssertFalse(field.isFirstResponder)
        await field.editsDelivered()
        XCTAssertEqual(recorded.edits, [])

        // Covered by overlay blocks declarative focus on false -> true.
        field.applyDeclarativeFocus(true, coveredByOverlay: true)
        XCTAssertFalse(field.isFirstResponder)

        // Reset edge and focus when uncovered.
        field.applyDeclarativeFocus(false, coveredByOverlay: false)
        field.applyDeclarativeFocus(true, coveredByOverlay: false)
        XCTAssertTrue(field.isFirstResponder)

        // User/OS blur DOES emit `.blur`.
        _ = field.resignFirstResponder()
        XCTAssertFalse(field.isFirstResponder)
        await field.editsDelivered()
        XCTAssertEqual(recorded.edits, [.blur])

        // Re-evaluating the same `focus=true` does not steal focus back after user blur.
        field.applyDeclarativeFocus(true, coveredByOverlay: false)
        XCTAssertFalse(field.isFirstResponder)

        // Host cover/unmount resignation does NOT emit a second `.blur`.
        XCTAssertTrue(field.becomeFirstResponder())
        field.resignFirstResponderWithoutBlur()
        XCTAssertFalse(field.isFirstResponder)
        await field.editsDelivered()
        XCTAssertEqual(recorded.edits, [.blur])
    }

    @MainActor
    func testDrawnFieldEngineFocusSyncSuppressesDuplicateEditsAndEmitsUserBlur() {
        let box = NuxieNativeSceneObject(localID: 40, path: [], rowKeys: [])
        let fieldObj = NuxieNativeSceneObject(localID: 41, path: [], rowKeys: [])
        let descriptor = NuxMachineDrawnFieldDescriptor(box: box, field: fieldObj, placeholder: nil, kind: .text)
        var emittedEdits: [NuxieNativeTextEdit] = []
        let drawn = NuxMachineDrawnField(
            field: descriptor,
            onTextEdit: { edit in
                emittedEdits.append(edit)
                return true
            },
            onFocusInput: { _ in }
        )
        drawn.frame = CGRect(x: 20, y: 100, width: 200, height: 44)
        let window = Self.makeWindow(holding: drawn)
        defer {
            drawn.resignFirstResponderWithoutBlur()
            window.isHidden = true
        }

        // Engine declarative focus raises keyboard without echoing `.focus`.
        drawn.applyEngineFocus(focused: true, coveredByOverlay: false)
        XCTAssertTrue(drawn.isFirstResponder)
        XCTAssertTrue(emittedEdits.isEmpty)

        // Engine declarative blur resigns keyboard without echoing `.blur`.
        drawn.applyEngineFocus(focused: false, coveredByOverlay: false)
        XCTAssertFalse(drawn.isFirstResponder)
        XCTAssertTrue(emittedEdits.isEmpty)

        // User blur DOES emit `.blur` text edit.
        drawn.applyEngineFocus(focused: true, coveredByOverlay: false)
        XCTAssertTrue(drawn.isFirstResponder)
        _ = drawn.resignFirstResponder()
        XCTAssertFalse(drawn.isFirstResponder)
        XCTAssertEqual(emittedEdits, [.blur(fieldObj)])
    }

    func testPressKindsAndStateModelsCarryOverlayAndFocusFields() {
        XCTAssertEqual(NuxieNativePressKind.blur.rawValue, 5)
        XCTAssertEqual(NuxieNativePressKind.dismiss.rawValue, 6)

        let defaultState = NuxMachineIslandState(controlKind: .input)
        XCTAssertNil(defaultState.focusDesired)
        let focusedState = NuxMachineIslandState(controlKind: .input, focusDesired: true)
        XCTAssertEqual(focusedState.focusDesired, true)
        let blurredState = NuxMachineIslandState(controlKind: .input, focusDesired: false)
        XCTAssertEqual(blurredState.focusDesired, false)
    }

    @MainActor
    func testDeclarativeFocusTransferDeferredDuringKeptAndUnreachableSuppressesOutgoingBlur() async {
        let firstBox = NuxieNativeSceneObject(localID: 50, path: [], rowKeys: [])
        let firstObj = NuxieNativeSceneObject(localID: 51, path: [], rowKeys: [])
        let secondBox = NuxieNativeSceneObject(localID: 52, path: [], rowKeys: [])
        let secondObj = NuxieNativeSceneObject(localID: 53, path: [], rowKeys: [])
        let delivery = Self.makeDelivery()
        let recorded = RecordedControls()

        let first = NuxMachineIslandField(
            island: NuxMachineIsland(box: firstBox, field: firstObj, placeholder: nil, kind: .text, controlKind: .input),
            delivery: delivery
        ) { edit, _, _ in recorded.edits.append(edit) }
        let second = NuxMachineIslandField(
            island: NuxMachineIsland(box: secondBox, field: secondObj, placeholder: nil, kind: .text, controlKind: .input),
            delivery: delivery
        ) { edit, _, _ in recorded.edits.append(edit) }
        first.frame = CGRect(x: 20, y: 100, width: 200, height: 44)
        second.frame = CGRect(x: 20, y: 160, width: 200, height: 44)

        let container = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        container.addSubview(first)
        container.addSubview(second)
        let window = Self.makeWindow(holding: container)
        defer {
            first.resignFirstResponderWithoutBlur()
            second.resignFirstResponderWithoutBlur()
            window.isHidden = true
        }

        // 1. Focus blocked while presentationFocus == .kept or canAcquireFocus == false stays pending and lands once open & reachable.
        second.takeFocusPolicy(.kept)
        second.applyDeclarativeFocus(true, coveredByOverlay: false, canAcquireFocus: true)
        XCTAssertFalse(second.isFirstResponder, "focus=true must wait during .kept transition")
        second.takeFocusPolicy(.open)
        second.applyDeclarativeFocus(true, coveredByOverlay: false, canAcquireFocus: false)
        XCTAssertFalse(second.isFirstResponder, "focus=true must wait while unreachable/unplaced")
        second.applyDeclarativeFocus(true, coveredByOverlay: false, canAcquireFocus: true)
        XCTAssertTrue(second.isFirstResponder, "deferred focus=true must apply once open and reachable")

        // 2. Two-phase declarative move from second -> first (even when first precedes second in array order)
        //    must resign second WITHOUT emitting `.blur` and focus first.
        let secondBlurred = second.applyDeclarativeBlur(false)
        XCTAssertTrue(secondBlurred)
        XCTAssertFalse(second.isFirstResponder)
        let firstFocused = first.applyDeclarativeFocusAcquisition(
            true,
            coveredByOverlay: false,
            canAcquireFocus: true,
            beforeBecomingFirstResponder: { second.resignFirstResponderWithoutBlur() }
        )
        XCTAssertTrue(firstFocused)
        XCTAssertTrue(first.isFirstResponder)
        await first.editsDelivered()
        await second.editsDelivered()
        XCTAssertEqual(recorded.edits, [], "declarative focus transfer must not emit user .blur")
    }

    @MainActor
    func testOverlayDismissalTapAndActionDrivenDeclarativeFocusCoordinateWithHeldTap() async {
        let shown = NuxMachineShown(journey: 1, instance: 1)
        let boxA = NuxieNativeSceneObject(localID: 60, path: [], rowKeys: [])
        let fieldObjA = NuxieNativeSceneObject(localID: 61, path: [], rowKeys: [])
        let boxB = NuxieNativeSceneObject(localID: 62, path: [], rowKeys: [])
        let fieldObjB = NuxieNativeSceneObject(localID: 63, path: [], rowKeys: [])
        let delivery = Self.makeDelivery()
        let recorded = RecordedControls()

        let fieldA = NuxMachineIslandField(
            island: NuxMachineIsland(box: boxA, field: fieldObjA, placeholder: nil, kind: .text, controlKind: .input),
            delivery: delivery
        ) { edit, _, _ in recorded.edits.append(edit) }
        let fieldB = NuxMachineIslandField(
            island: NuxMachineIsland(box: boxB, field: fieldObjB, placeholder: nil, kind: .text, controlKind: .input),
            delivery: delivery
        ) { edit, _, _ in recorded.edits.append(edit) }

        let islands = NuxMachineIslandsView()
        islands.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let window = Self.makeWindow(holding: islands)
        defer {
            fieldA.resignFirstResponderWithoutBlur()
            fieldB.resignFirstResponderWithoutBlur()
            window.isHidden = true
        }

        let rectA = CGRect(x: 20, y: 100, width: 200, height: 44)
        let rectB = CGRect(x: 20, y: 200, width: 200, height: 44)
        islands.place([
            (box: boxA, field: fieldA, frame: Self.makeFrame(rect: rectA, coveredByOverlay: false), shown: shown),
            (box: boxB, field: fieldB, frame: Self.makeFrame(rect: rectB, coveredByOverlay: true), shown: shown),
        ])
        XCTAssertTrue(fieldA.becomeFirstResponder())

        // 1. Tap starts on covered fieldB while fieldA is focused, overlay dismisses on pointer-down
        //    (uncovering fieldB before lift), then lift settles -> fieldB MUST NOT gain focus.
        islands.tapped(pointer: 1, at: CGPoint(x: 50, y: 220))
        islands.place([
            (box: boxA, field: fieldA, frame: Self.makeFrame(rect: rectA, coveredByOverlay: false), shown: shown),
            (box: boxB, field: fieldB, frame: Self.makeFrame(rect: rectB, coveredByOverlay: false), shown: shown),
        ])
        islands.heard(
            [NuxieNativePointerEvent(kind: .up, x: 50, y: 220, pointerID: 1, timestamp: 1)],
            taken: [],
            placed: true,
            forwarded: true
        )
        XCTAssertFalse(fieldB.isFirstResponder, "overlay dismissal tap must not focus newly uncovered input underneath")
        XCTAssertFalse(fieldA.isFirstResponder)
        await fieldA.editsDelivered()

        // 2. FieldA focused, user taps off-field button whose action declaratively focuses fieldB
        //    before `heard(...)` runs -> `heard(...)` MUST preserve focus on fieldB.
        XCTAssertTrue(fieldA.becomeFirstResponder())
        recorded.edits.removeAll()
        islands.tapped(pointer: 2, at: CGPoint(x: 50, y: 400))
        fieldA.resignFirstResponderWithoutBlur()
        fieldB.applyDeclarativeFocus(true, coveredByOverlay: false, canAcquireFocus: true)
        islands.noteDeclarativeFocusApplied()
        XCTAssertTrue(fieldB.isFirstResponder)
        islands.heard(
            [NuxieNativePointerEvent(kind: .up, x: 50, y: 400, pointerID: 2, timestamp: 2)],
            taken: [],
            placed: true,
            forwarded: true
        )
        XCTAssertTrue(fieldB.isFirstResponder, "off-field tap whose action moved declarative focus must preserve new focus")
        await fieldA.editsDelivered()
        await fieldB.editsDelivered()
        XCTAssertEqual(recorded.edits, [])
    }
}
#endif
