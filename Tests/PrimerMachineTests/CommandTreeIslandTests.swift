#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import UIKit
import XCTest
@testable import PrimerMachine
import PrimerMachineTestSupport
import NuxieRuntime

/// Stage 4e command-created `input` island tests (`field_created_id` and
/// `placeholder_created_id` in `PrimerMachineIsland`, plus distinct placement and
/// `unplaced` reporting for command-created boxes whose `localID == 0`).
final class CommandTreeIslandTests: XCTestCase {
    private let samplePath = [
        NuxieNativeSceneObject.PathSegment(artboardGlobalID: 7, localID: 12),
    ]
    private let sampleRowKeys = [
        NuxieNativeSceneObject.RowKey(artboardGlobalID: 7, hostLocalID: 3, key: Data("row-a".utf8)),
    ]

    /// Extended `PrimerMachineIsland` layout appends two 8-byte-aligned `UInt64`
    /// fields (`field_created_id`, `placeholder_created_id`) immediately after
    /// `kind` so older and Stage 4e C libraries agree on exact byte offsets.
    func testIslandLayoutAlignsCreatedIDFieldsAfterKind() {
        let layout = PrimerMachineSceneObjects.islandLayout
        XCTAssertEqual(layout.fieldCreatedIDOffset % MemoryLayout<UInt64>.alignment, 0)
        XCTAssertEqual(layout.placeholderCreatedIDOffset, layout.fieldCreatedIDOffset + MemoryLayout<UInt64>.size)
        XCTAssertEqual(layout.extendedSize, layout.placeholderCreatedIDOffset + MemoryLayout<UInt64>.size)
        XCTAssertGreaterThanOrEqual(layout.bufferSize, layout.extendedSize)
    }

    /// Legacy `.riv` loaded islands (`struct_size == minSize`, `objectKind == 0`
    /// or `1`) decode with their `localID`s and preserve `path`, `rowKeys`, and
    /// optional `placeholder`.
    func testLegacyLoadedIslandDecodesFromMinStructSize() throws {
        let layout = PrimerMachineSceneObjects.islandLayout
        let box = NuxieNativeSceneObject(localID: 10, path: samplePath, rowKeys: sampleRowKeys, createdID: 0, objectKind: 1)

        let withPlaceholder = try PrimerMachineSceneObjects.decodeIslandForTesting(
            structSize: layout.minSize,
            box: box,
            fieldLocalID: 11,
            hasPlaceholder: 1,
            placeholderLocalID: 12,
            kind: PrimerMachineFieldKind.email.rawValue,
            fieldCreatedID: 0,
            placeholderCreatedID: 0
        )
        XCTAssertEqual(withPlaceholder.box, box)
        XCTAssertEqual(withPlaceholder.field,
                       NuxieNativeSceneObject(localID: 11, path: samplePath, rowKeys: sampleRowKeys, createdID: 0, objectKind: 1))
        XCTAssertEqual(withPlaceholder.placeholder,
                       NuxieNativeSceneObject(localID: 12, path: samplePath, rowKeys: sampleRowKeys, createdID: 0, objectKind: 1))
        XCTAssertEqual(withPlaceholder.kind, .email)

        let withoutPlaceholder = try PrimerMachineSceneObjects.decodeIslandForTesting(
            structSize: layout.minSize,
            box: box,
            fieldLocalID: 11,
            hasPlaceholder: 0,
            placeholderLocalID: 0,
            kind: PrimerMachineFieldKind.text.rawValue,
            fieldCreatedID: 0,
            placeholderCreatedID: 0
        )
        XCTAssertNil(withoutPlaceholder.placeholder)
        XCTAssertEqual(withoutPlaceholder.kind, .text)
    }

    /// Stage 4e command-created `input` islands (`box.objectKind == 2`,
    /// `field == 0`, `placeholder == 0`, `struct_size == extendedSize`) decode
    /// `field_created_id` and `placeholder_created_id` into `NuxieNativeSceneObject`
    /// addresses sharing `box`'s `path`, `rowKeys`, and `objectKind == 2`.
    func testStage4eCommandCreatedIslandDecodesFieldAndPlaceholderCreatedIDs() throws {
        let layout = PrimerMachineSceneObjects.islandLayout
        let box = NuxieNativeSceneObject(
            localID: 0,
            path: samplePath,
            rowKeys: sampleRowKeys,
            createdID: 501,
            objectKind: NuxieNativeCommandObject.createdID
        )

        let island = try PrimerMachineSceneObjects.decodeIslandForTesting(
            structSize: layout.extendedSize,
            box: box,
            fieldLocalID: 0,
            hasPlaceholder: 1,
            placeholderLocalID: 0,
            kind: PrimerMachineFieldKind.password.rawValue,
            fieldCreatedID: 502,
            placeholderCreatedID: 503
        )
        XCTAssertEqual(island.box, box)
        XCTAssertEqual(island.field, NuxieNativeSceneObject(
            localID: 0,
            path: samplePath,
            rowKeys: sampleRowKeys,
            createdID: 502,
            objectKind: NuxieNativeCommandObject.createdID
        ))
        XCTAssertEqual(island.placeholder, NuxieNativeSceneObject(
            localID: 0,
            path: samplePath,
            rowKeys: sampleRowKeys,
            createdID: 503,
            objectKind: NuxieNativeCommandObject.createdID
        ))
        XCTAssertEqual(island.kind, .password)

        // Lending `island.field` back to `primer_machine_control` preserves object_kind == 2 & created_id == 502.
        let roundTripped = try PrimerMachineSceneObjects.roundTripLendForTesting(island.field)
        XCTAssertEqual(roundTripped, island.field)
    }

    /// Command-created islands without a placeholder (`has_placeholder == 0`)
    /// leave `placeholder == nil` even when `placeholder_created_id == 0`.
    func testStage4eCommandCreatedIslandWithoutPlaceholderDecodesNilPlaceholder() throws {
        let layout = PrimerMachineSceneObjects.islandLayout
        let box = NuxieNativeSceneObject(
            localID: 0,
            path: samplePath,
            rowKeys: sampleRowKeys,
            createdID: 601,
            objectKind: NuxieNativeCommandObject.createdID
        )
        let island = try PrimerMachineSceneObjects.decodeIslandForTesting(
            structSize: layout.extendedSize,
            box: box,
            fieldLocalID: 0,
            hasPlaceholder: 0,
            placeholderLocalID: 0,
            kind: PrimerMachineFieldKind.search.rawValue,
            fieldCreatedID: 602,
            placeholderCreatedID: 0
        )
        XCTAssertEqual(island.field.createdID, 602)
        XCTAssertEqual(island.field.objectKind, NuxieNativeCommandObject.createdID)
        XCTAssertNil(island.placeholder)
    }

    /// Command-created islands must be rejected with `islandDoesNotFit` when
    /// `struct_size` did not include the extended fields, when
    /// `field_created_id == 0`, or when `has_placeholder == 1` with
    /// `placeholder_created_id == 0`.
    func testStage4eCommandCreatedIslandRejectsMissingOrZeroCreatedIDs() {
        let layout = PrimerMachineSceneObjects.islandLayout
        let box = NuxieNativeSceneObject(
            localID: 0,
            path: samplePath,
            rowKeys: sampleRowKeys,
            createdID: 701,
            objectKind: NuxieNativeCommandObject.createdID
        )

        XCTAssertThrowsError(try PrimerMachineSceneObjects.decodeIslandForTesting(
            structSize: layout.minSize,
            box: box,
            fieldLocalID: 0,
            hasPlaceholder: 0,
            placeholderLocalID: 0,
            kind: 0,
            fieldCreatedID: 702,
            placeholderCreatedID: 0
        )) { error in
            XCTAssertEqual(error as? PrimerMachineError, .islandDoesNotFit)
        }

        XCTAssertThrowsError(try PrimerMachineSceneObjects.decodeIslandForTesting(
            structSize: layout.extendedSize,
            box: box,
            fieldLocalID: 0,
            hasPlaceholder: 0,
            placeholderLocalID: 0,
            kind: 0,
            fieldCreatedID: 0,
            placeholderCreatedID: 0
        )) { error in
            XCTAssertEqual(error as? PrimerMachineError, .islandDoesNotFit)
        }

        XCTAssertThrowsError(try PrimerMachineSceneObjects.decodeIslandForTesting(
            structSize: layout.extendedSize,
            box: box,
            fieldLocalID: 0,
            hasPlaceholder: 1,
            placeholderLocalID: 0,
            kind: 0,
            fieldCreatedID: 702,
            placeholderCreatedID: 0
        )) { error in
            XCTAssertEqual(error as? PrimerMachineError, .islandDoesNotFit)
        }
    }

    /// Two command-created island boxes on the same presentation (both with
    /// `localID == 0`, differing only by `createdID`) remain distinct in
    /// `PrimerMachineIslandsView` placement and emit distinct `c<createdID>`
    /// unplaced diagnostics.
    @MainActor
    func testIslandsViewDistinguishesCommandCreatedBoxesInPlacementAndUnplacedReports() {
        let view = PrimerMachineIslandsView()
        var reported: [String] = []
        view.report = { reported.append($0) }

        let shown = PrimerMachineShown(journey: 1, instance: 2)
        let boxA = NuxieNativeSceneObject(
            localID: 0,
            path: samplePath,
            rowKeys: sampleRowKeys,
            createdID: 101,
            objectKind: NuxieNativeCommandObject.createdID
        )
        let boxB = NuxieNativeSceneObject(
            localID: 0,
            path: samplePath,
            rowKeys: sampleRowKeys,
            createdID: 202,
            objectKind: NuxieNativeCommandObject.createdID
        )
        let unplaceable = NuxieNativeIslandFrame(
            renderRevision: 1,
            worldTransform: .identity,
            frame: CGRect(x: 10, y: 10, width: 200, height: 40),
            content: CGRect(x: 10, y: 10, width: 200, height: 40),
            visible: true,
            opacity: 1,
            clips: [],
            placeable: false
        )
        let fieldA = UIView()
        let fieldB = UIView()

        view.place([
            (box: boxA, field: fieldA, frame: unplaceable, shown: shown),
            (box: boxB, field: fieldB, frame: unplaceable, shown: shown),
        ])

        XCTAssertEqual(reported, [
            "machine.island.unplaced 1.2 7:12/c101",
            "machine.island.unplaced 1.2 7:12/c202",
        ])

        let placeable = NuxieNativeIslandFrame(
            renderRevision: 2,
            worldTransform: .identity,
            frame: CGRect(x: 10, y: 10, width: 200, height: 40),
            content: CGRect(x: 10, y: 10, width: 200, height: 40),
            visible: true,
            opacity: 1,
            clips: [],
            placeable: true
        )
        view.place([
            (box: boxA, field: fieldA, frame: placeable, shown: shown),
            (box: boxB, field: fieldB, frame: placeable, shown: shown),
        ])
        XCTAssertTrue(fieldA.superview === view.transformWrapper(for: boxA))
        XCTAssertTrue(view.transformWrapper(for: boxA)?.superview === view)
        XCTAssertTrue(fieldB.superview === view.transformWrapper(for: boxB))
        XCTAssertTrue(view.transformWrapper(for: boxB)?.superview === view)
        XCTAssertFalse(fieldA.isHidden)
        XCTAssertFalse(fieldB.isHidden)
    }

    /// Live end-to-end check against the staged `PrimerMachine.xcframework`:
    /// calling `session.island(at:for:)` with the extended `PrimerMachineIsland`
    /// buffer succeeds cleanly for a compiled `.pr` screen containing an
    /// `input` with a placeholder.
    func testLiveSessionIslandReadWorksWithExtendedStructBuffer() async throws {
        let source = """
        routes nav
          home "/"

        event client opened()

        component Form
          on opened
            open
          action open
            nav = push(nav, path("home"))
          view
            for e in stack(nav) key=e.id
              FormPage  presentation="cover"

        component FormPage
          state email = ""
          action set_email(v: string)
            email = v
          view
            column width="100%" height="100%" padding=20
              input value=email placeholder="you@example.com" label="Email" type="email" change=set_email width=240 height=44
        """
        let plan = PrimerMachinePlanSource(
            files: [PrimerMachineSourceFile(path: "main.pr", text: source)],
            assets: [],
            root: "main",
            app: "app",
            experience: "stage4e-island-compat",
            version: 1
        )
        let session = try PrimerMachineSession(compiling: plan)
        let owner = CounterOwner()
        let edge = PrimerMachineEdge(
            session: session,
            store: PrimerMachineStandInStore(),
            bytes: NoFolderFiles(),
            onReport: { owner.heard($0) }
        )
        do {
            var now: Int64 = 9 * 3_600_000
            await edge.start(event: "opened", now: now)
            await edge.assetsAnswered()
            await edge.frame(elapsedSeconds: 0, now: now)
            let screenValue = await edge.screen()
            let screen = try XCTUnwrap(screenValue, "no player opened")
            try await screen.setLayoutSize(width: 390, height: 844)
            _ = try await screen.resize(pixelWidth: 780, pixelHeight: 1688)
            now += 16
            let frame = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now)
            let fault = await edge.fault
            XCTAssertNil(fault, "edge faulted reading island with extended struct_size: \(String(describing: fault))")

            let shownValue = await edge.shown
            let shown = try XCTUnwrap(shownValue)
            let reads = frame.islands[shown] ?? []
            XCTAssertEqual(reads.count, 1, "expected 1 island read")
            let read = try XCTUnwrap(reads.first)
            XCTAssertEqual(read.island.kind, .email)
            XCTAssertNotNil(read.island.placeholder)
            XCTAssertEqual(read.placeholder, "you@example.com")
            try await edge.close()
        } catch {
            try? await edge.close()
            throw error
        }
    }
}
#endif
