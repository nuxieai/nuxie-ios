#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import UIKit
import XCTest
@testable import PrimerMachine
import PrimerMachineTestSupport
import NuxieRuntime

/// Unit tests for Wave 3 native UIKit platform island controls (`UIButton`,
/// `UISwitch`, `UISlider`, `UIMenu`-backed select), v28 `control_kind` decoding,
/// `PrimerMachineDrawnFieldDescriptor` decoding, and `NUX_PLAYER_PRESS_SLIDE`
/// forwarding in `PrimerMachineEdge`.
final class PrimerMachineIslandControlsTests: XCTestCase {

    // MARK: - Platform Button

    @MainActor
    func test_button_applies_state_measures_intrinsic_size_and_serializes_press() async throws {
        let lane = PrimerMachineLane()
        let delivery = PrimerMachineDelivery(lane: lane, clock: { 1000 })
        var received: [(PrimerMachineControl, NuxieNativeSceneObject, Int64)] = []
        let island = PrimerMachineIsland(
            box: Hand.box(10), field: Hand.box(10), placeholder: nil, kind: .text, controlKind: .button
        )
        let button = PrimerMachineIslandButton(island: island, delivery: delivery) { edit, obj, now in
            received.append((edit, obj, now))
        }

        XCTAssertFalse(button.requiresFirstResponderForHitTest)
        button.apply(state: PrimerMachineIslandState(controlKind: .button, disabled: false, label: "Continue"))
        XCTAssertEqual(button.configuration?.title, "Continue")
        XCTAssertTrue(button.isEnabled)
        let intrinsic = button.measureIntrinsicSize()
        XCTAssertGreaterThan(intrinsic.width, 0)
        XCTAssertGreaterThan(intrinsic.height, 0)

        button.triggerPress()
        await button.editsDelivered()
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received[0].0, .press)
        XCTAssertEqual(received[0].1, island.field)
        XCTAssertEqual(received[0].2, 1000)
        XCTAssertEqual(button.editsWaiting, 0)

        // Disabled button ignores presses and passes through hitTest.
        button.apply(state: PrimerMachineIslandState(controlKind: .button, disabled: true, label: "Continue"))
        XCTAssertFalse(button.isEnabled)
        button.triggerPress()
        await button.editsDelivered()
        XCTAssertEqual(received.count, 1)

        let islands = Hand.islands()
        islands.place([(island.box, button, Hand.frame(world: CGAffineTransform(translationX: 20, y: 100)), Hand.page)])
        XCTAssertNil(islands.hitTest(CGPoint(x: 60, y: 120), with: nil))
        button.apply(state: PrimerMachineIslandState(controlKind: .button, disabled: false, label: "Continue"))
        XCTAssertTrue(islands.hitTest(CGPoint(x: 60, y: 120), with: nil) === button)
    }

    // MARK: - Platform Toggle

    @MainActor
    func test_toggle_sends_value_suppresses_echo_and_blocks_ancestor_pan() async throws {
        let lane = PrimerMachineLane()
        let delivery = PrimerMachineDelivery(lane: lane, clock: { 2000 })
        var releaseGate: CheckedContinuation<Void, Never>?
        var received: [PrimerMachineControl] = []
        let island = PrimerMachineIsland(
            box: Hand.box(20), field: Hand.box(20), placeholder: nil, kind: .text, controlKind: .toggle
        )
        let toggle = PrimerMachineIslandToggle(island: island, delivery: delivery) { edit, _, _ in
            received.append(edit)
            await withCheckedContinuation { continuation in
                releaseGate = continuation
            }
        }

        XCTAssertFalse(toggle.requiresFirstResponderForHitTest)
        toggle.apply(state: PrimerMachineIslandState(controlKind: .toggle, disabled: false, checked: false, label: "Alerts"))
        XCTAssertFalse(toggle.isOn)
        XCTAssertGreaterThan(toggle.measureIntrinsicSize().width, 0)
        XCTAssertGreaterThan(toggle.measureIntrinsicSize().height, 0)

        // User flips toggle ON -> edit is in flight.
        toggle.setOn(true, animated: false)
        toggle.valueDidChange()
        XCTAssertEqual(toggle.editsWaiting, 1)

        // Stale frame with checked=false must NOT overwrite while edit is waiting.
        toggle.apply(state: PrimerMachineIslandState(controlKind: .toggle, disabled: false, checked: false, label: "Alerts"))
        XCTAssertTrue(toggle.isOn, "echo suppression must keep user toggle state while edit is in flight")

        // Let delivery complete; subsequent authoritative frame applies cleanly.
        while releaseGate == nil { await Task.yield() }
        releaseGate?.resume()
        releaseGate = nil
        await toggle.editsDelivered()
        XCTAssertEqual(received, [.toggle(true)])
        XCTAssertEqual(toggle.editsWaiting, 0)

        toggle.apply(state: PrimerMachineIslandState(controlKind: .toggle, disabled: false, checked: false, label: "Alerts"))
        XCTAssertFalse(toggle.isOn)

        // Ancestor pan is blocked; screen-edge pan is allowed.
        let container = UIView()
        container.addSubview(toggle)
        let ancestorPan = UIPanGestureRecognizer()
        container.addGestureRecognizer(ancestorPan)
        XCTAssertFalse(toggle.gestureRecognizerShouldBegin(ancestorPan))

        let edgePan = UIScreenEdgePanGestureRecognizer()
        container.addGestureRecognizer(edgePan)
        XCTAssertTrue(toggle.gestureRecognizerShouldBegin(edgePan))
    }

    // MARK: - Platform Slider

    @MainActor
    func test_slider_snaps_step_suppresses_drag_echo_and_blocks_ancestor_pan() async throws {
        XCTAssertEqual(PrimerMachineIslandSlider.snapped(2.6, min: 0, max: 10, step: 0.5), 2.5, accuracy: 1e-6)
        XCTAssertEqual(PrimerMachineIslandSlider.snapped(99, min: 0, max: 10, step: 1), 10, accuracy: 1e-6)
        XCTAssertEqual(PrimerMachineIslandSlider.snapped(-5, min: 0, max: 10, step: 1), 0, accuracy: 1e-6)
        XCTAssertEqual(PrimerMachineIslandSlider.snapped(.nan, min: 2, max: 8, step: 1), 2, accuracy: 1e-6)

        let lane = PrimerMachineLane()
        let delivery = PrimerMachineDelivery(lane: lane, clock: { 3000 })
        var received: [PrimerMachineControl] = []
        let island = PrimerMachineIsland(
            box: Hand.box(30), field: Hand.box(30), placeholder: nil, kind: .text, controlKind: .slider
        )
        let slider = PrimerMachineIslandSlider(island: island, delivery: delivery) { edit, _, _ in
            received.append(edit)
        }

        XCTAssertFalse(slider.requiresFirstResponderForHitTest)
        slider.apply(state: PrimerMachineIslandState(
            controlKind: .slider, disabled: false, sliderValue: 20, sliderMin: 0, sliderMax: 100,
            sliderStep: 5, label: "Volume"
        ))
        XCTAssertEqual(slider.minimumValue, 0)
        XCTAssertEqual(slider.maximumValue, 100)
        XCTAssertEqual(slider.value, 20, accuracy: 1e-3)

        // Active drag: thumb moves to 47.2 -> snaps to 45, and stale frame value=20 must not snap thumb back.
        slider.dragBegan()
        slider.value = 47.2
        slider.valueDidChange()
        XCTAssertEqual(slider.value, 45, accuracy: 1e-3)
        await slider.editsDelivered()
        XCTAssertEqual(received, [.slide(45)])

        slider.apply(state: PrimerMachineIslandState(
            controlKind: .slider, disabled: false, sliderValue: 20, sliderMin: 0, sliderMax: 100,
            sliderStep: 5, label: "Volume"
        ))
        XCTAssertEqual(slider.value, 45, accuracy: 1e-3, "active drag must suppress thumb jump")

        // After drag ends, authoritative value from machine applies.
        slider.dragEnded()
        slider.apply(state: PrimerMachineIslandState(
            controlKind: .slider, disabled: false, sliderValue: 60, sliderMin: 0, sliderMax: 100,
            sliderStep: 5, label: "Volume"
        ))
        XCTAssertEqual(slider.value, 60, accuracy: 1e-3)

        // Ancestor pan is blocked while sliding.
        let container = UIView()
        container.addSubview(slider)
        let pan = UIPanGestureRecognizer()
        container.addGestureRecognizer(pan)
        XCTAssertFalse(slider.gestureRecognizerShouldBegin(pan))
    }

    // MARK: - Platform Select

    @MainActor
    func test_select_builds_uimenu_respects_placeholder_disabled_options_and_delivers_select() async throws {
        let lane = PrimerMachineLane()
        let delivery = PrimerMachineDelivery(lane: lane, clock: { 4000 })
        var received: [PrimerMachineControl] = []
        let island = PrimerMachineIsland(
            box: Hand.box(40), field: Hand.box(40), placeholder: nil, kind: .text, controlKind: .select
        )
        let select = PrimerMachineIslandSelect(island: island, delivery: delivery) { edit, _, _ in
            received.append(edit)
        }

        XCTAssertFalse(select.requiresFirstResponderForHitTest)
        XCTAssertTrue(select.showsMenuAsPrimaryAction)

        let options = [
            PrimerMachineIslandOption(value: "free", label: "Free"),
            PrimerMachineIslandOption(value: "pro", label: "Pro"),
            PrimerMachineIslandOption(value: "enterprise", label: "Enterprise", disabled: true),
        ]
        // No value selected -> placeholder shown, no menu action is .on, disabled option carries .disabled.
        select.apply(state: PrimerMachineIslandState(
            controlKind: .select, disabled: false, label: "Plan", placeholder: "Choose a plan",
            selectValue: nil, options: options
        ))
        XCTAssertEqual(select.configuration?.title, "Choose a plan")
        let menuActions = (select.menu?.children ?? []).compactMap { $0 as? UIAction }
        XCTAssertEqual(menuActions.map(\.title), ["Free", "Pro", "Enterprise"])
        XCTAssertEqual(menuActions.map(\.state), [.off, .off, .off])
        XCTAssertTrue(menuActions[2].attributes.contains(.disabled))

        // Disabled option cannot be chosen.
        select.selectOption(value: "enterprise")
        await select.editsDelivered()
        XCTAssertTrue(received.isEmpty)

        // Choosing enabled option updates title, selection state, and sends .select("pro").
        select.selectOption(value: "pro")
        await select.editsDelivered()
        XCTAssertEqual(received, [.select("pro")])
        XCTAssertEqual(select.configuration?.title, "Pro")
        let updatedActions = (select.menu?.children ?? []).compactMap { $0 as? UIAction }
        XCTAssertEqual(updatedActions.map(\.state), [.off, .on, .off])
    }

    // MARK: - ScreenViewController Placement, Intrinsic Sizing & VoiceOver

    @MainActor
    func test_screen_controller_mounts_controls_reports_natural_size_and_substitutes_voiceover() throws {
        let run = try FieldRun(folder: "one-input")
        let loop = PrimerMachineScreenLoop(edge: run.edge, clock: { 5000 })
        let shown = PrimerMachineShown(journey: 1, instance: 1)
        let presented = PrimerMachinePresented(shown: shown, route: "main", presentation: .cover)
        let controller = PrimerMachineScreenViewController(presenting: presented, loop: loop)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.isHidden = false
        defer {
            loop.stop()
            window.isHidden = true
        }
        controller.view.setNeedsLayout()
        window.layoutIfNeeded()

        var naturalSizes: [(NuxieNativeSceneObject, CGSize)] = []
        controller.onIslandNaturalSize = { box, size in
            naturalSizes.append((box, size))
        }

        let buttonBox = Hand.box(101)
        let toggleBox = Hand.box(102)
        let sliderBox = Hand.box(103)
        let selectBox = Hand.box(104)

        let reads: [PrimerMachineIslandRead] = [
            PrimerMachineIslandRead(
                shown: shown, focus: .open,
                island: PrimerMachineIsland(box: buttonBox, field: buttonBox, placeholder: nil, kind: .text, controlKind: .button),
                frame: Hand.frame(world: CGAffineTransform(translationX: 20, y: 80)),
                state: PrimerMachineIslandState(controlKind: .button, label: "Save")
            ),
            PrimerMachineIslandRead(
                shown: shown, focus: .open,
                island: PrimerMachineIsland(box: toggleBox, field: toggleBox, placeholder: nil, kind: .text, controlKind: .toggle),
                frame: Hand.frame(world: CGAffineTransform(translationX: 20, y: 140)),
                state: PrimerMachineIslandState(controlKind: .toggle, checked: true, label: "Dark Mode")
            ),
            PrimerMachineIslandRead(
                shown: shown, focus: .open,
                island: PrimerMachineIsland(box: sliderBox, field: sliderBox, placeholder: nil, kind: .text, controlKind: .slider),
                frame: Hand.frame(world: CGAffineTransform(translationX: 20, y: 200)),
                state: PrimerMachineIslandState(controlKind: .slider, sliderValue: 50, sliderMin: 0, sliderMax: 100, label: "Speed")
            ),
            PrimerMachineIslandRead(
                shown: shown, focus: .open,
                island: PrimerMachineIsland(box: selectBox, field: selectBox, placeholder: nil, kind: .text, controlKind: .select),
                frame: Hand.frame(world: CGAffineTransform(translationX: 20, y: 260)),
                state: PrimerMachineIslandState(
                    controlKind: .select, label: "Tier", selectValue: "a",
                    options: [PrimerMachineIslandOption(value: "a", label: "Alpha")]
                )
            ),
        ]

        controller.placeIslands(reads, covered: [])
        XCTAssertTrue(controller.platformControl(for: buttonBox) is PrimerMachineIslandButton)
        XCTAssertTrue(controller.platformControl(for: toggleBox) is PrimerMachineIslandToggle)
        XCTAssertTrue(controller.platformControl(for: sliderBox) is PrimerMachineIslandSlider)
        XCTAssertTrue(controller.platformControl(for: selectBox) is PrimerMachineIslandSelect)
        XCTAssertEqual(naturalSizes.count, 4, "each mounted platform control reports its initial intrinsic size once")

        // Second identical frame must not spam natural size updates.
        controller.placeIslands(reads, covered: [])
        XCTAssertEqual(naturalSizes.count, 4)

        // VoiceOver semantic substitution puts all 4 native controls in reading order.
        let nodes = [
            NuxieNativeSemanticNode(
                id: 1, parentID: nil, siblingIndex: 0, role: NuxieNativeSemanticRole.button.rawValue,
                stateFlags: 0, traitFlags: 0, headingLevel: 0, actions: 1 << NuxieNativeSemanticAction.tap.rawValue,
                bounds: CGRect(x: 20, y: 80, width: 120, height: 44), label: "Save", value: "", hint: "", scrollRegion: nil
            ),
            NuxieNativeSemanticNode(
                id: 2, parentID: nil, siblingIndex: 1, role: NuxieNativeSemanticRole.switchControl.rawValue,
                stateFlags: 0, traitFlags: 0, headingLevel: 0, actions: 1 << NuxieNativeSemanticAction.tap.rawValue,
                bounds: CGRect(x: 20, y: 140, width: 60, height: 32), label: "Dark Mode", value: "", hint: "", scrollRegion: nil
            ),
            NuxieNativeSemanticNode(
                id: 3, parentID: nil, siblingIndex: 2, role: NuxieNativeSemanticRole.slider.rawValue,
                stateFlags: 0, traitFlags: 0, headingLevel: 0, actions: 0,
                bounds: CGRect(x: 20, y: 200, width: 200, height: 32), label: "Speed", value: "50", hint: "", scrollRegion: nil
            ),
            NuxieNativeSemanticNode(
                id: 4, parentID: nil, siblingIndex: 3, role: NuxieNativeSemanticRole.button.rawValue,
                stateFlags: 0, traitFlags: 0, headingLevel: 0, actions: 1 << NuxieNativeSemanticAction.tap.rawValue,
                bounds: CGRect(x: 20, y: 260, width: 140, height: 44), label: "Tier", value: "Alpha", hint: "", scrollRegion: nil
            ),
        ]
        let capture = NuxieNativeSemanticCapture(
            id: UUID(),
            tree: try NuxieNativeSemanticTree(renderRevision: 1, treeVersion: 1, nodes: nodes),
            fieldsByTextRun: [:],
            scrollRegions: [],
            islandNodes: [buttonBox: 1, toggleBox: 2, sliderBox: 3, selectBox: 4]
        )
        controller.show(capture)
        let content = try XCTUnwrap(controller.view.subviews.first)
        let elements = content.accessibilityElements ?? []
        XCTAssertEqual(elements.count, 4)
        XCTAssertTrue((elements[0] as AnyObject) === controller.platformControl(for: buttonBox))
        XCTAssertTrue((elements[1] as AnyObject) === controller.platformControl(for: toggleBox))
        XCTAssertTrue((elements[2] as AnyObject) === controller.platformControl(for: sliderBox))
        XCTAssertTrue((elements[3] as AnyObject) === controller.platformControl(for: selectBox))

        // Removing all islands cleans up every platform control.
        controller.placeIslands([], covered: [])
        XCTAssertNil(controller.platformControl(for: buttonBox))
        XCTAssertNil(controller.platformControl(for: toggleBox))
        XCTAssertNil(controller.platformControl(for: sliderBox))
        XCTAssertNil(controller.platformControl(for: selectBox))
    }

    // MARK: - C ABI Decoding & Slide Forwarding

    func test_island_control_kind_decoding_supports_all_kinds_and_legacy_size() throws {
        let layout = PrimerMachineSceneObjects.islandLayout
        let box = NuxieNativeSceneObject(
            localID: 0, path: [], rowKeys: [], createdID: 777, objectKind: NuxieNativeCommandObject.createdID
        )

        // Legacy Stage 4e struct_size (before control_kind) defaults to .input.
        let legacy = try PrimerMachineSceneObjects.decodeIslandForTesting(
            structSize: layout.extendedSize, box: box, fieldLocalID: 0, hasPlaceholder: 0,
            placeholderLocalID: 0, kind: PrimerMachineFieldKind.email.rawValue,
            fieldCreatedID: 778, placeholderCreatedID: 0, controlKind: 3
        )
        XCTAssertEqual(legacy.controlKind, .input)
        XCTAssertEqual(legacy.field.createdID, 778)

        // v28 struct_size decodes every control kind and resolves field == box for non-inputs.
        for kind in [PrimerMachineIslandControlKind.input, .button, .toggle, .slider, .select] {
            let decoded = try PrimerMachineSceneObjects.decodeIslandForTesting(
                structSize: layout.bufferSize, box: box, fieldLocalID: 0, hasPlaceholder: 0,
                placeholderLocalID: 0, kind: 0, fieldCreatedID: kind == .input ? 778 : 777,
                placeholderCreatedID: 0, controlKind: kind.rawValue
            )
            XCTAssertEqual(decoded.controlKind, kind)
        }
    }

    func test_edge_forwards_slide_presses_to_scene_slide_with_normalized_value() async throws {
        let session = try PrimerMachineSession(compiling: Self.minimalPlan())
        let recorded = SlideRecorder()
        let edge = PrimerMachineEdge(
            session: session,
            store: PrimerMachineStandInStore(),
            bytes: NoFolderFiles(),
            deliverPress: { press, _, _ in
                recorded.add("tap:\(press.object.value)")
                return []
            },
            deliverSlide: { press, _, _ in
                recorded.add(String(format: "slide:%llu:%.2f", press.object.value, press.value))
                return []
            },
            onReport: { _ in }
        )
        do {
            let page = PrimerMachineShown(journey: 1, instance: 1)
            let presses = [
                NuxieNativePress(
                    kind: .tap,
                    object: NuxieNativeCommandObject(kind: NuxieNativeCommandObject.createdID, value: 11)
                ),
                NuxieNativePress(
                    kind: .slide,
                    object: NuxieNativeCommandObject(kind: NuxieNativeCommandObject.createdID, value: 22),
                    value: 0.75
                ),
                NuxieNativePress(
                    kind: .change,
                    object: NuxieNativeCommandObject(kind: NuxieNativeCommandObject.loaded, value: 33),
                    text: "ignored"
                ),
            ]
            await edge.forwardStepPresses(presses, on: page, now: 1234)
            let fault = await edge.fault
            XCTAssertNil(fault)
            XCTAssertEqual(recorded.snapshot(), ["tap:11", "slide:22:0.75"])
            try await edge.close()
        } catch {
            try? await edge.close()
            throw error
        }
    }

    // MARK: - Codex Review Regressions (P2-1, P2-2, P2-6)

    @MainActor
    func test_button_and_select_intrinsic_size_invariant_across_content_insets_and_reset_on_zero() throws {
        let lane = PrimerMachineLane()
        let delivery = PrimerMachineDelivery(lane: lane, clock: { 9000 })

        let buttonIsland = PrimerMachineIsland(
            box: Hand.box(501), field: Hand.box(501), placeholder: nil, kind: .text, controlKind: .button
        )
        let button = PrimerMachineIslandButton(island: buttonIsland, delivery: delivery) { _, _, _ in }
        button.apply(state: PrimerMachineIslandState(controlKind: .button, label: "Continue"))
        let defaultButtonInsets = try XCTUnwrap(button.configuration?.contentInsets)
        let baseButtonSize = button.measureIntrinsicSize()

        button.applyContentInset(UIEdgeInsets(top: 12, left: 28, bottom: 12, right: 28))
        XCTAssertEqual(button.measureIntrinsicSize(), baseButtonSize,
                       "button intrinsic size must stay invariant when CSS content insets change")
        XCTAssertEqual(button.configuration?.contentInsets.leading, 28)

        button.applyContentInset(.zero)
        XCTAssertEqual(button.configuration?.contentInsets, defaultButtonInsets,
                       "button content insets must reset to configuration defaults on .zero")
        XCTAssertEqual(button.measureIntrinsicSize(), baseButtonSize)

        let selectIsland = PrimerMachineIsland(
            box: Hand.box(502), field: Hand.box(502), placeholder: nil, kind: .text, controlKind: .select
        )
        let select = PrimerMachineIslandSelect(island: selectIsland, delivery: delivery) { _, _, _ in }
        select.apply(state: PrimerMachineIslandState(
            controlKind: .select, label: "Plan", selectValue: "pro",
            options: [PrimerMachineIslandOption(value: "pro", label: "Pro")]
        ))
        let defaultSelectInsets = try XCTUnwrap(select.configuration?.contentInsets)
        let baseSelectSize = select.measureIntrinsicSize()

        select.applyContentInset(UIEdgeInsets(top: 10, left: 24, bottom: 10, right: 24))
        XCTAssertEqual(select.measureIntrinsicSize(), baseSelectSize,
                       "select intrinsic size must stay invariant when CSS content insets change")
        XCTAssertEqual(select.configuration?.contentInsets.leading, 24)

        select.applyContentInset(.zero)
        XCTAssertEqual(select.configuration?.contentInsets, defaultSelectInsets,
                       "select content insets must reset to configuration defaults on .zero")
        XCTAssertEqual(select.measureIntrinsicSize(), baseSelectSize)
    }

    @MainActor
    func test_platform_control_interaction_blurs_focused_text_field_and_slider_disabling_mid_drag_clears_drag() throws {
        let run = try FieldRun(folder: "one-input")
        let loop = PrimerMachineScreenLoop(edge: run.edge, clock: { 9100 })
        let shown = PrimerMachineShown(journey: 1, instance: 1)
        let presented = PrimerMachinePresented(shown: shown, route: "main", presentation: .cover)
        let controller = PrimerMachineScreenViewController(presenting: presented, loop: loop)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.isHidden = false
        defer {
            loop.stop()
            window.isHidden = true
        }
        controller.view.setNeedsLayout()
        window.layoutIfNeeded()

        let inputBox = Hand.box(510)
        let buttonBox = Hand.box(511)
        let toggleBox = Hand.box(512)
        let sliderBox = Hand.box(513)
        let selectBox = Hand.box(514)

        let reads: [PrimerMachineIslandRead] = [
            Hand.read(Hand.island(510), of: shown, frame: Hand.frame(world: CGAffineTransform(translationX: 20, y: 40))),
            PrimerMachineIslandRead(
                shown: shown, focus: .open,
                island: PrimerMachineIsland(box: buttonBox, field: buttonBox, placeholder: nil, kind: .text, controlKind: .button),
                frame: Hand.frame(world: CGAffineTransform(translationX: 20, y: 100)),
                state: PrimerMachineIslandState(controlKind: .button, label: "Go")
            ),
            PrimerMachineIslandRead(
                shown: shown, focus: .open,
                island: PrimerMachineIsland(box: toggleBox, field: toggleBox, placeholder: nil, kind: .text, controlKind: .toggle),
                frame: Hand.frame(world: CGAffineTransform(translationX: 20, y: 160)),
                state: PrimerMachineIslandState(controlKind: .toggle, checked: false, label: "Sync")
            ),
            PrimerMachineIslandRead(
                shown: shown, focus: .open,
                island: PrimerMachineIsland(box: sliderBox, field: sliderBox, placeholder: nil, kind: .text, controlKind: .slider),
                frame: Hand.frame(world: CGAffineTransform(translationX: 20, y: 220)),
                state: PrimerMachineIslandState(controlKind: .slider, sliderValue: 10, sliderMin: 0, sliderMax: 100, label: "Level")
            ),
            PrimerMachineIslandRead(
                shown: shown, focus: .open,
                island: PrimerMachineIsland(box: selectBox, field: selectBox, placeholder: nil, kind: .text, controlKind: .select),
                frame: Hand.frame(world: CGAffineTransform(translationX: 20, y: 280)),
                state: PrimerMachineIslandState(
                    controlKind: .select, label: "Role", selectValue: "a",
                    options: [
                        PrimerMachineIslandOption(value: "a", label: "A"),
                        PrimerMachineIslandOption(value: "b", label: "B"),
                    ]
                )
            ),
        ]
        controller.placeIslands(reads, covered: [])

        let field = try XCTUnwrap(controller.field(for: inputBox))
        let button = try XCTUnwrap(controller.platformControl(for: buttonBox) as? PrimerMachineIslandButton)
        let toggle = try XCTUnwrap(controller.platformControl(for: toggleBox) as? PrimerMachineIslandToggle)
        let slider = try XCTUnwrap(controller.platformControl(for: sliderBox) as? PrimerMachineIslandSlider)
        let select = try XCTUnwrap(controller.platformControl(for: selectBox) as? PrimerMachineIslandSelect)

        // Interacting with each platform control blurs the focused text field.
        try Typing.focus(field)
        XCTAssertTrue(field.isFirstResponder)
        button.triggerPress()
        XCTAssertFalse(field.isFirstResponder, "pressing platform button must blur focused field")

        try Typing.focus(field)
        toggle.setOn(true, animated: false)
        toggle.valueDidChange()
        XCTAssertFalse(field.isFirstResponder, "toggling platform switch must blur focused field")

        try Typing.focus(field)
        slider.dragBegan()
        XCTAssertFalse(field.isFirstResponder, "dragging platform slider must blur focused field")

        // Disabling slider mid-drag clears active dragging so authoritative machine value applies.
        XCTAssertTrue(slider.isActivelyDragging)
        slider.apply(state: PrimerMachineIslandState(
            controlKind: .slider, disabled: true, sliderValue: 80, sliderMin: 0, sliderMax: 100, label: "Level"
        ))
        XCTAssertFalse(slider.isActivelyDragging)
        XCTAssertFalse(slider.isEnabled)
        XCTAssertEqual(slider.value, 80, accuracy: 1e-3)

        try Typing.focus(field)
        select.selectOption(value: "b")
        XCTAssertFalse(field.isFirstResponder, "selecting option in platform select must blur focused field")
    }

    // MARK: Helpers

    private static func minimalPlan() -> PrimerMachinePlanSource {
        let main = """
        routes nav
          home "/"

        event client opened()

        component Root
          on opened
            open

          action open
            nav = push(nav, path("home"))

          view
            for e in stack(nav) key=e.id
              Page()  presentation="cover"

        component Page
          view
            text "Hello" color=#111111 font-size=16
        """
        return PrimerMachinePlanSource(
            files: [
                PrimerMachineSourceFile(path: "main.pr", text: main + "\n"),
            ],
            assets: [],
            root: "main",
            app: "controls-test",
            experience: "controls-test",
            version: 1
        )
    }
}

private final class SlideRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func add(_ entry: String) {
        lock.withLock { entries.append(entry) }
    }

    func snapshot() -> [String] {
        lock.withLock { entries }
    }
}
#endif
