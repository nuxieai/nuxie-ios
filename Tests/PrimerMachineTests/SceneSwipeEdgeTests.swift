#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import XCTest
import PrimerMachine
import PrimerMachineTestSupport
import NuxieRuntime

/// Committed CSS `DragSource` swipes from the engine (`nux_player_step_result_swipe`)
/// forwarded to the session (`primer_machine_scene_swipe`). The oracles are the
/// parent C API driver tests in `nux-machine-capi-compile/tests/driver.rs`:
/// `capi_scene_swipe_forwards_engine_swipe_report_and_runs_action` and
/// `capi_scene_swipe_on_row_removed_in_same_step_is_passed_over`, and
/// `primer_machine.h` (`primer_machine_scene_swipe` and THE DRIVER PATH step 8).
final class SceneSwipeEdgeTests: XCTestCase {
    private static let tick = CounterDriverEdgeTests.tick

    /// A swipe on a root `DragSource` box and a swipe inside a `for` row each
    /// reach the Experience, run their action, and apply the held scene writes
    /// in the same frame through the edge's `holdsWrites` settling loop.
    func testADragSourceSwipeReachesTheExperienceAndItsWritesApplyInTheSameFrame() async throws {
        let run = try Counter(plan: Self.swipePlan)
        do {
            await run.edge.start(event: "opened", now: run.now)
            try await run.layOut()
            let first = try await run.frame(after: [], name: "swipe-initial")
            let initialAccepted = try await run.edge.slot("accepted")
            let initialSkipped = try await run.edge.slot("skipped")
            XCTAssertEqual(initialAccepted, .text("none"))
            XCTAssertEqual(initialSkipped, .text("none"))
            XCTAssertTrue(first.text.contains("Accepted none"), "initial text: \(first.text)")
            XCTAssertTrue(first.text.contains("Skipped none"), "initial text: \(first.text)")

            // 1. Swipe right on the root card ("Root").
            let rootCenter = try first.center(of: "Root")
            let down = NuxieNativePointerEvent(kind: .down, x: Float(rootCenter.x), y: Float(rootCenter.y), pointerID: 1)
            let moveRight = NuxieNativePointerEvent(kind: .move, x: Float(rootCenter.x + 100), y: Float(rootCenter.y), pointerID: 1)
            let upRight = NuxieNativePointerEvent(kind: .up, x: Float(rootCenter.x + 100), y: Float(rootCenter.y), pointerID: 1)

            _ = try await run.frame(after: [down], name: "swipe-root-down")
            _ = try await run.frame(after: [moveRight], name: "swipe-root-move")
            let afterRoot = try await run.frame(after: [upRight], name: "swipe-root-up")

            let rootAccepted = try await run.edge.slot("accepted")
            let rootSkipped = try await run.edge.slot("skipped")
            XCTAssertEqual(rootAccepted, .text("root"))
            XCTAssertEqual(rootSkipped, .text("none"))
            XCTAssertTrue(afterRoot.text.contains("Accepted root"),
                          "root swiperight writes did not apply in the same frame: \(afterRoot.text)")

            // 2. Swipe left on the second `for` row ("Beta").
            let betaCenter = try afterRoot.center(of: "Beta")
            let betaDown = NuxieNativePointerEvent(kind: .down, x: Float(betaCenter.x), y: Float(betaCenter.y), pointerID: 1)
            let betaMove = NuxieNativePointerEvent(kind: .move, x: Float(betaCenter.x - 100), y: Float(betaCenter.y), pointerID: 1)
            let betaUp = NuxieNativePointerEvent(kind: .up, x: Float(betaCenter.x - 100), y: Float(betaCenter.y), pointerID: 1)

            _ = try await run.frame(after: [betaDown], name: "swipe-beta-down")
            _ = try await run.frame(after: [betaMove], name: "swipe-beta-move")
            let afterBeta = try await run.frame(after: [betaUp], name: "swipe-beta-up")

            let betaAccepted = try await run.edge.slot("accepted")
            let betaSkipped = try await run.edge.slot("skipped")
            XCTAssertEqual(betaAccepted, .text("root"))
            XCTAssertEqual(betaSkipped, .text("beta"))
            XCTAssertTrue(afterBeta.text.contains("Skipped beta"),
                          "for-row swipeleft writes did not apply in the same frame: \(afterBeta.text)")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            let open = try await run.edge.recordOpen()
            XCTAssertTrue(open)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// Popping an in-page row, marking it left (`rowLeft`), and stepping the
    /// engine with a pointer-up that commits a swipe on that row in the same
    /// step removes the row in the round and forwards the swipe to
    /// `sceneSwipe`: the session passes it over with `PRIMER_MACHINE_OK`, runs no
    /// action, and stays open.
    func testASwipeOnARowPoppedAndMarkedLeftInTheSameStepIsPassedOver() async throws {
        var now: Int64 = 1_000
        let size = CGSize(width: 320, height: 500)
        let session = try PrimerMachineSession(compiling: Self.popSwipePlan)
        _ = try session.start(event: "opened", now: now)
        let base = try XCTUnwrap(try session.presented().first?.shown)

        let records = try session.sceneRecords()
        let artboard = try session.sceneArtboard(for: base)
        let assets = try session.sceneAssets()
        var external: [Int: Data] = [:]
        var leases: [ExperienceRuntimeSystemFontCache.Lease] = []
        for (position, asset) in assets.enumerated() {
            if case .platformFont(let style) = asset {
                let lease = try ExperienceRuntimeSystemFontCache.shared.prepare(weight: "400", style: style.rawValue)
                leases.append(lease)
                external[position] = lease.candidate.bytes
            }
        }
        let player: NuxieNativeRuntime
        do {
            if records.isEmpty {
                let surfaceAssets: [NuxieNativeRuntime.EmptySurfaceAsset] = assets.enumerated().compactMap { pos, asset in
                    guard case .platformFont(let style) = asset, let bytes = external[pos] else { return nil }
                    return .font(name: style == .italic ? "System Italic" : "System", bytes: bytes)
                }
                player = try await NuxieNativeRuntime.openEmptySurface(
                    width: Float(size.width), height: Float(size.height),
                    assets: surfaceAssets, artboardIndex: artboard, player: .defaultScene,
                    pixelWidth: UInt32(2 * size.width), pixelHeight: UInt32(2 * size.height)
                )
            } else {
                let expected = try await NuxieNativeRuntime.inspectAssets(bytes: records)
                player = try await NuxieNativeRuntime.open(
                    bytes: records, artboardIndex: artboard, player: .defaultScene,
                    pixelWidth: UInt32(2 * size.width), pixelHeight: UInt32(2 * size.height),
                    importMode: .configured(moduleName: "nuxie", expectedAssets: expected, externalAssets: external))
            }
            ExperienceRuntimeSystemFontCache.shared.didImport(leases)
        } catch {
            ExperienceRuntimeSystemFontCache.shared.didFailImport(leases)
            throw error
        }
        do {
            let driver = try session.sceneDriver(for: base, writers: .engine)
            try await player.setDriver(driver)
            try await player.enableSemantics()
            try await player.setLayoutSize(width: Float(size.width), height: Float(size.height))
            _ = try await player.resize(pixelWidth: UInt32(2 * size.width), pixelHeight: UInt32(2 * size.height))

            try session.setNow(now)
            _ = try await player.step(pointers: [], elapsedSeconds: 0)
            let initial = try await DrawnFrame.read(player, reported: [], name: "pop-swipe-base", size: size)

            // Tap "Open" to push `card` onto `base`'s native page.
            let openCenter = try initial.center(of: "Open")
            now += 16
            try session.setNow(now)
            let openStep = try await player.step(
                pointers: [
                    NuxieNativePointerEvent(kind: .down, x: Float(openCenter.x), y: Float(openCenter.y), pointerID: 1),
                    NuxieNativePointerEvent(kind: .up, x: Float(openCenter.x), y: Float(openCenter.y), pointerID: 1),
                ],
                elapsedSeconds: Self.tick)
            var rows = try session.rows()
            for press in openStep.presses where press.kind == .tap {
                rows += try session.scenePress(press, on: base, now: now)
            }
            let due = try XCTUnwrap(rows.compactMap { row -> Int64? in
                if case .wakeAt(let at?) = row { return at }
                return nil
            }.last, "auto_pop scheduled wake: \(rows)")
            let card = try XCTUnwrap(try session.presented().last?.shown)
            XCTAssertNotEqual(card, base, "card is stacked on base's page")

            // Mount `card` and put it at rest so it draws visibly and accepts pointers.
            _ = try session.rowPhase(.entering, for: card)
            _ = try await player.step(pointers: [], elapsedSeconds: 0)
            _ = try session.rowPhase(.idle, for: card)
            _ = try await player.step(pointers: [], elapsedSeconds: 0)
            let cardFrame = try await DrawnFrame.read(player, reported: [], name: "pop-swipe-card", size: size)

            // Begin dragging `card` past the 64pt swipe threshold without lifting.
            let cardCenter = try cardFrame.center(of: "Card")
            now += 16
            try session.setNow(now)
            _ = try await player.step(
                pointers: [NuxieNativePointerEvent(kind: .down, x: Float(cardCenter.x), y: Float(cardCenter.y), pointerID: 1)],
                elapsedSeconds: Self.tick)
            now += 16
            try session.setNow(now)
            _ = try await player.step(
                pointers: [NuxieNativePointerEvent(kind: .move, x: Float(cardCenter.x + 100), y: Float(cardCenter.y), pointerID: 1)],
                elapsedSeconds: Self.tick)

            // Pop `card` into `leaving` and tell the session the row has left.
            now = due
            _ = try session.wake(now: due)
            XCTAssertEqual(try session.presented().count, 1, "card popped from stack")
            try session.rowLeft(card)

            // Step with pointer-up: commits the swipe on `card` and removes `card`
            // in the step's round.
            try session.setNow(now)
            let step = try await player.step(
                pointers: [NuxieNativePointerEvent(kind: .up, x: Float(cardCenter.x + 100), y: Float(cardCenter.y), pointerID: 1)],
                elapsedSeconds: Self.tick)
            XCTAssertEqual(step.swipes.count, 1, "engine committed the swipe on card in the removal step")

            let swipeRows = try session.sceneSwipe(step.swipes[0].object, direction: step.swipes[0].direction,
                                                   on: base, now: now)
            XCTAssertEqual(swipeRows, [], "swipe on a removed row produces no rows")
            XCTAssertTrue(try session.recordOpen(), "session must stay open")
            XCTAssertEqual(try session.slot("accepted"), .number(0), "no action runs for the removed row")
            try await player.close()
        } catch {
            try? await player.close()
            throw error
        }
    }

    // MARK: Plans

    /// Root and `for`-row `DragSource` swipes modeled on
    /// `capi_scene_swipe_forwards_engine_swipe_report_and_runs_action` in
    /// `nux-machine-capi-compile/tests/driver.rs`, with root slots exposed for
    /// direct verification alongside the rendered frame text.
    private static let swipePlan = PrimerMachinePlanSource(
        files: [PrimerMachineSourceFile(path: "main.pr", text: """
            shape Offer
              id: string
              title: string

            routes nav
              home "/"

            event client opened()

            component App
              state accepted = "none"
              state skipped = "none"

              on opened
                open

              action open
                nav = push(nav, path("home"))

              action accept(id: string)
                accepted = id

              action skip(id: string)
                skipped = id

              view
                for e in stack(nav) key=e.id
                  Home(accepted=accepted, skipped=skipped, on_accept=accept, on_skip=skip)  presentation="cover"

            component Home
              props
                accepted: string
                skipped: string
                on_accept: action(string)
                on_skip: action(string)

              derive offers = [Offer(id="alpha", title="Alpha"), Offer(id="beta", title="Beta")]

              view
                column width="100%" height="100%" padding=24 gap=16 background-color="#111113"
                  text `Accepted ${accepted}` id="accepted" color="#ffffff" font-size=20
                  text `Skipped ${skipped}` id="skipped" color="#ffffff" font-size=20
                  box id="card" width=240 height=64 background-color="#2f7d63" swiperight=on_accept("root")
                    text "Root" color="#ffffff" font-size=20
                  column id="list" width=240 gap=12
                    for offer in offers key=offer.id
                      OfferRow(title=offer.title, on_skip=on_skip(offer.id))

            component OfferRow
              props
                title: string
                on_skip: action

              view
                box id="row_card" width=240 height=56 background-color="#2563eb" swipeleft=on_skip
                  text title color="#ffffff" font-size=20
            """)],
        assets: [], root: "main", app: "app", experience: "swipe-capi", version: 1)

    /// Exact plan from `capi_scene_swipe_on_row_removed_in_same_step_is_passed_over`
    /// in `nux-machine-capi-compile/tests/driver.rs`.
    private static let popSwipePlan = PrimerMachinePlanSource(
        files: [PrimerMachineSourceFile(path: "main.pr", text: """
            routes nav
              base "/"
              card "/card"

            event client opened()

            component App
              on opened
                open

              state accepted = 0
              state armed = false

              task auto_pop  when armed
                after(1000ms, pop_card)

              action open
                nav = push(nav, path("base"))

              action to_card
                nav = push(nav, path("card"))
                armed = true

              action pop_card
                armed = false
                nav = back(nav)

              action accept
                accepted = accepted + 1

              view
                for e in stack(nav) key=e.id
                  if e.name == "base"
                    Base(count=accepted, open_card=to_card)  presentation="cover"
                  if e.name == "card"
                    Card(accept=accept)  presentation="fade"

            component Base
              props
                count: number
                open_card: action

              view
                column width="100%" height="100%" padding=24 gap=16 background-color="#111113"
                  text `${count}` id="status" color="#ffffff" font-size=20
                  button id="open_card" width=180 height=56 background-color="#22c55e" press=open_card
                    text "Open" color="#ffffff" font-size=20

            component Card
              props
                accept: action

              view
                column width="100%" height="100%" padding=24 background-color="#111113"
                  box id="card" width=240 height=80 background-color="#2563eb" swiperight=accept
                    text "Card" color="#ffffff" font-size=20
            """)],
        assets: [], root: "main", app: "app", experience: "pop-swipe-capi", version: 1)
}
#endif
