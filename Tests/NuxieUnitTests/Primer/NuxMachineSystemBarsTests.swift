import Foundation
import XCTest
#if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
@testable import NuxMachine
import UIKit

@MainActor
final class NuxMachineSystemBarsTests: XCTestCase {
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

    private func makeQuietLoop() throws -> NuxMachineScreenLoop {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Primer
            .deletingLastPathComponent() // NuxieUnitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let candidate = repoRoot.appendingPathComponent("Tests/NuxMachineTests/Fixtures/bytes/views-slice-1/plan.bin")
        guard FileManager.default.fileExists(atPath: candidate.path) else {
            throw XCTSkip("views-slice-1/plan.bin fixture not found at \(candidate.path)")
        }
        let session = try NuxMachineSession(plan: Data(contentsOf: candidate))
        let edge = NuxMachineEdge(
            session: session,
            store: EmptyStore(),
            bytes: EmptyByteSource(),
            onReport: { _ in }
        )
        return NuxMachineScreenLoop(edge: edge)
    }

    func testSystemBarsDelegationAcrossCoverSheetPushAndReactiveUpdates() throws {
        let loop = try makeQuietLoop()
        let lightCover = NuxMachinePresented(
            shown: NuxMachineShown(journey: 1, instance: 1),
            route: "cover",
            presentation: .cover,
            systemBars: NuxMachineSystemBars(
                statusLightInk: true,
                statusVisible: true,
                homeLightInk: true,
                homeAutoHide: false
            )
        )
        let darkHiddenPush = NuxMachinePresented(
            shown: NuxMachineShown(journey: 1, instance: 2),
            route: "video",
            presentation: .push,
            systemBars: NuxMachineSystemBars(
                statusLightInk: false,
                statusVisible: false,
                homeLightInk: false,
                homeAutoHide: true
            )
        )
        let firstPage = NuxMachineScreenViewController(presenting: lightCover, loop: loop)
        let secondPage = NuxMachineScreenViewController(presenting: darkHiddenPush, loop: loop)

        XCTAssertEqual(firstPage.preferredStatusBarStyle, UIStatusBarStyle.lightContent)
        XCTAssertFalse(firstPage.prefersStatusBarHidden)
        XCTAssertEqual(firstPage.preferredStatusBarUpdateAnimation, UIStatusBarAnimation.fade)
        XCTAssertFalse(firstPage.prefersHomeIndicatorAutoHidden)

        XCTAssertEqual(secondPage.preferredStatusBarStyle, UIStatusBarStyle.darkContent)
        XCTAssertTrue(secondPage.prefersStatusBarHidden)
        XCTAssertTrue(secondPage.prefersHomeIndicatorAutoHidden)

        // Cover segment captures status bar appearance and delegates to topViewController.
        let coverSegment = NuxMachineSegmentController(pages: [firstPage])
        XCTAssertFalse(coverSegment.isSheet)
        XCTAssertTrue(coverSegment.modalPresentationCapturesStatusBarAppearance)
        XCTAssertTrue(coverSegment.childForStatusBarStyle === firstPage)
        XCTAssertTrue(coverSegment.childForStatusBarHidden === firstPage)
        XCTAssertTrue(coverSegment.childForHomeIndicatorAutoHidden === firstPage)

        // Pushing a second page updates delegation to the new top page.
        coverSegment.setPages([firstPage, secondPage]) {}
        XCTAssertTrue(coverSegment.childForStatusBarStyle === secondPage)
        XCTAssertTrue(coverSegment.childForStatusBarHidden === secondPage)
        XCTAssertTrue(coverSegment.childForHomeIndicatorAutoHidden === secondPage)

        // Reactive update on the page updates preferred status bar & home indicator state.
        secondPage.applySystemBars(
            NuxMachineSystemBars(
                statusLightInk: true,
                statusVisible: true,
                homeLightInk: false,
                homeAutoHide: false
            ),
            animated: false
        )
        XCTAssertEqual(secondPage.preferredStatusBarStyle, UIStatusBarStyle.lightContent)
        XCTAssertFalse(secondPage.prefersStatusBarHidden)
        XCTAssertFalse(secondPage.prefersHomeIndicatorAutoHidden)

        // When resolved system bars are absent, fall back to UIKit defaults.
        secondPage.applySystemBars(nil, animated: false)
        XCTAssertEqual(secondPage.preferredStatusBarStyle, UIStatusBarStyle.default)
        XCTAssertFalse(secondPage.prefersStatusBarHidden)
        XCTAssertFalse(secondPage.prefersHomeIndicatorAutoHidden)

        // Sheet segments do NOT capture status bar appearance (system keeps host/dimmed backdrop styling),
        // while still delegating home indicator auto-hide to topViewController.
        let sheetPresented = NuxMachinePresented(
            shown: NuxMachineShown(journey: 1, instance: 3),
            route: "sheet",
            presentation: .sheet,
            systemBars: NuxMachineSystemBars(
                statusLightInk: true,
                statusVisible: false,
                homeLightInk: false,
                homeAutoHide: true
            )
        )
        let sheetPage = NuxMachineScreenViewController(presenting: sheetPresented, loop: loop)
        let sheetSegment = NuxMachineSegmentController(pages: [sheetPage])
        XCTAssertTrue(sheetSegment.isSheet)
        XCTAssertFalse(sheetSegment.modalPresentationCapturesStatusBarAppearance)
        XCTAssertNil(sheetSegment.childForStatusBarStyle)
        XCTAssertNil(sheetSegment.childForStatusBarHidden)
        XCTAssertTrue(sheetSegment.childForHomeIndicatorAutoHidden === sheetPage)
    }

    func testLoadingAndRecoveryShellOverridesAuthoredSystemBarsUntilRevealed() throws {
        let loop = try makeQuietLoop()
        let darkHidden = NuxMachinePresented(
            shown: NuxMachineShown(journey: 1, instance: 10),
            route: "dark-paywall",
            presentation: .cover,
            systemBars: NuxMachineSystemBars(
                statusLightInk: true,
                statusVisible: false,
                homeLightInk: true,
                homeAutoHide: true
            )
        )
        let page = NuxMachineScreenViewController(
            presenting: darkHidden,
            loop: loop,
            assets: .waiting(["hero.png"])
        )
        page.loadViewIfNeeded()

        // While the full-screen `.systemBackground` loading shell covers the scene,
        // use system defaults so status-bar text stays legible on light/dark backgrounds.
        XCTAssertEqual(page.preferredStatusBarStyle, UIStatusBarStyle.default)
        XCTAssertFalse(page.prefersStatusBarHidden)
        XCTAssertFalse(page.prefersHomeIndicatorAutoHidden)

        // Same when asset loading fails and shows the recovery screen.
        page.assets = NuxMachineAssets.failed([NuxMachineAssetFailure(path: "hero.png", reason: .offline)])
        XCTAssertEqual(page.preferredStatusBarStyle, UIStatusBarStyle.default)
        XCTAssertFalse(page.prefersStatusBarHidden)
        XCTAssertFalse(page.prefersHomeIndicatorAutoHidden)
    }
}
#endif
