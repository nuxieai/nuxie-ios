#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import Nuxie
import UIKit
import XCTest
import PrimerMachine
import PrimerMachineTestSupport
import NuxieRuntime

/// The islands a frame reads and the edits the edge sends, on a simulator
/// with no window, laid out at a phone's 390 by 844 points.
///
/// `Fixtures/one-input` is one `input` 280 by 44 at (20, 120), padding 12,
/// with nothing above it that clips. `Fixtures/inputs-in-and-out-of-scroll`
/// holds `name` in a `scroll` 390 by 300 at (0, 100), at (20, 120), and
/// `mail` below the scroll, at (20, 100 + 300 + 20) = (20, 420). Inputs are
/// sized border-box, so each one's content box is 12 in from every side:
/// (12, 12) to (268, 32) in its own space.
///
/// Oracle: the fixtures' sizes, worked out by hand; the clips by the
/// compiler writing no clip on its artboards and a `scroll` clipping both
/// axes at its own box.
final class IslandEdgeTests: XCTestCase {
    static let tick: Float = 1.0 / 60.0

    /// The one input's island, read after the frame's last step: its box at
    /// (20, 120), its content box (32, 132, 256, 20) in the page, no clip
    /// over it, its look and its empty text.
    func test_island_reads_after_the_last_settling_pass() async throws {
        let run = try IslandRun(folder: "one-input")
        do {
            let frame = try await run.begin()
            let shown = try await run.shown()
            let islands = try XCTUnwrap(frame.islands[shown], "the frame read no islands: \(frame.islands)")
            XCTAssertEqual(islands.count, 1)
            let read = try XCTUnwrap(islands.first)
            XCTAssertEqual(read.island.kind, .text)
            XCTAssertNil(read.island.placeholder)
            Self.assertTransform(read.frame.worldTransform, CGAffineTransform(translationX: 20, y: 120))
            Self.assertRect(read.frame.frame, CGRect(x: 0, y: 0, width: 280, height: 44))
            Self.assertRect(read.frame.content, CGRect(x: 12, y: 12, width: 256, height: 20))
            Self.assertRect(read.frame.content.applying(read.frame.worldTransform),
                            CGRect(x: 32, y: 132, width: 256, height: 20))
            XCTAssertTrue(read.frame.visible)
            XCTAssertEqual(read.frame.opacity, 1)
            XCTAssertTrue(read.frame.placeable)
            XCTAssertEqual(read.frame.clips, [], "a clip over the field: \(read.frame.clips)")
            XCTAssertEqual(read.text, "")
            XCTAssertNil(read.placeholder)
            XCTAssertFalse(read.look.obscured)
            XCTAssertEqual(read.look.maxCharacters, 20, "the fixture's maxlength=20")
            XCTAssertFalse(read.look.disabled)
            XCTAssertFalse(read.look.hasPlaceholder)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// `name` reads the scroll's clip, in the scroll's own space; `mail`,
    /// below the scroll, reads none.
    func test_a_field_under_a_scroll_reads_the_scroll_s_clip() async throws {
        let run = try IslandRun(folder: "inputs-in-and-out-of-scroll")
        do {
            let frame = try await run.begin()
            let shown = try await run.shown()
            let islands = try XCTUnwrap(frame.islands[shown], "the frame read no islands: \(frame.islands)")
            XCTAssertEqual(islands.count, 2)
            let name = try Self.island(at: 120, in: islands)
            Self.assertTransform(name.frame.worldTransform, CGAffineTransform(translationX: 20, y: 120))
            Self.assertRect(name.frame.frame, CGRect(x: 0, y: 0, width: 280, height: 44))
            Self.assertRect(name.frame.content, CGRect(x: 12, y: 12, width: 256, height: 20))
            XCTAssertTrue(name.frame.visible)
            XCTAssertTrue(name.frame.placeable)
            Self.assertClips(name.frame.clips, [Self.scrollClip])

            let mail = try Self.island(at: 420, in: islands)
            XCTAssertEqual(mail.island.kind, .email)
            Self.assertTransform(mail.frame.worldTransform, CGAffineTransform(translationX: 20, y: 420))
            Self.assertRect(mail.frame.frame, CGRect(x: 0, y: 0, width: 280, height: 44))
            Self.assertRect(mail.frame.content, CGRect(x: 12, y: 12, width: 256, height: 20))
            XCTAssertTrue(mail.frame.visible)
            XCTAssertTrue(mail.frame.placeable)
            XCTAssertEqual(mail.frame.clips, [])
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// The player's clip buffer keeps `name`'s clip in its first place
    /// after the frame's read. A later read of `mail` alone, which has no
    /// clip, reads none of it; and a read of `mail` then `name` gives each
    /// its own: none for `mail`, the scroll's for `name`.
    func test_a_read_with_fewer_clips_keeps_none_from_the_one_before() async throws {
        let run = try IslandRun(folder: "inputs-in-and-out-of-scroll")
        do {
            let first = try await run.begin()
            let shown = try await run.shown()
            let islands = try XCTUnwrap(first.islands[shown], "the frame read no islands: \(first.islands)")
            let name = try Self.island(at: 120, in: islands).island.box
            let mail = try Self.island(at: 420, in: islands).island.box
            let player = try await run.player()

            let alone = try await player.islandFrames([name])
            XCTAssertEqual(alone.count, 1)
            Self.assertClips(try XCTUnwrap(alone.first).clips, [Self.scrollClip])

            _ = try await run.frame()
            let fewer = try await player.islandFrames([mail])
            XCTAssertEqual(fewer.count, 1)
            let mailFrame = try XCTUnwrap(fewer.first)
            Self.assertTransform(mailFrame.worldTransform, CGAffineTransform(translationX: 20, y: 420))
            XCTAssertEqual(mailFrame.clips, [], "a clip left from the read before: \(mailFrame.clips)")

            let both = try await player.islandFrames([mail, name])
            XCTAssertEqual(both.count, 2)
            XCTAssertEqual(both.first?.clips, [])
            Self.assertClips(try XCTUnwrap(both.last).clips, [Self.scrollClip])
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// Two edits before a frame reach the machine in order, each whole: the
    /// root's `name` is the second's text and `edits` counts two. The log
    /// records each as a change and holds no text, and the next frame reads
    /// the field's text as the machine wrote it.
    func test_two_edits_in_one_frame_reach_the_door_in_order() async throws {
        let run = try IslandRun(folder: "one-input")
        do {
            let first = try await run.begin()
            let shown = try await run.shown()
            let field = try XCTUnwrap(first.islands[shown]?.first).island.field

            let a = await run.edge.control(.change("a"), field: field, on: shown, now: run.advance())
            let ab = await run.edge.control(.change("ab"), field: field, on: shown, now: run.advance())
            XCTAssertEqual(a, .delivered)
            XCTAssertEqual(ab, .delivered)
            let log = await run.edge.log
            let controls = log.compactMap { entry -> PrimerMachineControlEvent? in
                if case .control(let on, let event) = entry, on == shown { return event }
                return nil
            }
            XCTAssertEqual(controls, [.change, .change])
            XCTAssertFalse("\(log)".contains("\"ab\""), "the log holds the field's text: \(log)")

            let next = try await run.frame()
            let name = try await run.edge.slot("name")
            let edits = try await run.edge.slot("edits")
            XCTAssertEqual(name, .text("ab"))
            XCTAssertEqual(edits, .number(2))
            XCTAssertEqual(next.islands[shown]?.first?.text, "ab")
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// An edit for an address that is no island's field (the box's own
    /// local id, with the field's path) is answered `not_an_island` by the
    /// machine: the edge drops it and records that, with no fault and
    /// nothing told to its owner, and the next frame runs.
    func test_a_field_that_is_no_island_is_dropped_quietly() async throws {
        let run = try IslandRun(folder: "one-input")
        do {
            let first = try await run.begin()
            let shown = try await run.shown()
            let island = try XCTUnwrap(first.islands[shown]?.first).island
            let notAField = NuxieNativeSceneObject(localID: island.box.localID, path: island.field.path,
                                                   rowKeys: island.field.rowKeys)
            let reportsBefore = run.owner.reports.count

            let did = await run.edge.control(.change("x"), field: notAField, on: shown, now: run.advance())
            XCTAssertEqual(did, .dropped)
            let log = await run.edge.log
            XCTAssertTrue(log.contains(.droppedControl(shown)), "the drop is not recorded: \(log)")
            XCTAssertFalse(log.contains { if case .control = $0 { true } else { false } },
                           "the edit was recorded as sent: \(log)")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            XCTAssertEqual(run.owner.reports.count, reportsBefore, "the owner was told: \(run.owner.reports)")

            let next = try await run.frame()
            XCTAssertEqual(next.islands[shown]?.first?.text, "")
            let name = try await run.edge.slot("name")
            XCTAssertEqual(name, .text(""))
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// UNIV-7301: An unplaceable island reported by `PrimerMachineScreenViewController`
    /// flows through `onIslandUnplaced` into `PrimerTracks` -> `PrimerTrackService`
    /// as a non-fatal `island.unplaced` event once per `(showing, island)`,
    /// resets on a new showing, never carries field text, and ends/dismisses nothing.
    @MainActor
    func test_unplaced_island_emits_non_fatal_track_once_per_showing_and_dismisses_nothing() async throws {
        final class RecordingTracks: PrimerTrackService, @unchecked Sendable {
            private let lock = NSLock()
            private var captured: [PrimerTrack] = []
            var all: [PrimerTrack] { lock.withLock { captured } }
            func capture(_ track: PrimerTrack) async -> Bool {
                lock.withLock { captured.append(track) }
                return true
            }
        }

        let run = try FieldRun(folder: "one-input")
        let loop = PrimerMachineScreenLoop(edge: run.edge, clock: { run.advance() })
        var window: UIWindow?
        do {
            let first = try await run.begin(platformControls: true)
            let presented = try await run.presented()
            let read = try XCTUnwrap(first.islands[presented.shown]?.first)
            let controller = PrimerMachineScreenViewController(presenting: presented, loop: loop)
            let shownWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window = shownWindow
            shownWindow.rootViewController = controller
            shownWindow.isHidden = false
            controller.view.setNeedsLayout()
            shownWindow.layoutIfNeeded()

            let service = RecordingTracks()
            let tracks = PrimerTracks(service: service, install: UUID())
            controller.onIslandUnplaced = { event in
                tracks.capture(PrimerTrack(
                    name: "island.unplaced",
                    properties: PrimerHost.unplacedIslandProperties(event),
                    experienceId: "typing",
                    eventId: UUID(),
                    at: Date(),
                    person: 42
                ))
            }

            let secretText = "private-token-xyz"
            let unplaceableFrame = Hand.frame(placeable: false)
            let firstShowing = presented.shown
            let secondShowing = PrimerMachineShown(journey: firstShowing.journey, instance: firstShowing.instance + 1)

            // Repeated unplaceable frames for the same (showing, island) emit once.
            for _ in 0..<3 {
                controller.placeFields([
                    Hand.read(read.island, of: firstShowing, frame: unplaceableFrame, look: read.look, text: secretText),
                ], covered: [])
            }
            // A new showing for the same box emits again.
            controller.placeFields([
                Hand.read(read.island, of: secondShowing, frame: unplaceableFrame, look: read.look, text: secretText),
            ], covered: [])
            await tracks.drain()

            XCTAssertEqual(service.all.count, 2)
            XCTAssertEqual(service.all.map(\.name), ["island.unplaced", "island.unplaced"])
            XCTAssertEqual(service.all.map(\.experienceId), ["typing", "typing"])
            XCTAssertEqual(service.all.map(\.person), [42, 42])
            XCTAssertNotEqual(service.all[0].eventId, service.all[1].eventId)

            let expectedPath = PrimerMachineIslandsView.boxPath(read.island.box)
            for (index, showing) in [firstShowing, secondShowing].enumerated() {
                let raw = service.all[index].properties
                XCTAssertFalse(raw.contains(secretText), "island.unplaced leaked field text: \(raw)")
                let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
                XCTAssertEqual(json["journey"] as? Int, Int(showing.journey))
                XCTAssertEqual(json["instance"] as? Int, Int(showing.instance))
                XCTAssertEqual(json["island"] as? String, expectedPath)
            }

            // Non-fatal: loop is still running, screen stays presented, edge has no fault.
            XCTAssertFalse(loop.stopped)
            XCTAssertTrue(shownWindow.rootViewController === controller)
            let fault = await run.edge.fault
            XCTAssertNil(fault)

            loop.stop()
            shownWindow.isHidden = true
            try await run.close()
        } catch {
            loop.stop()
            window?.isHidden = true
            try? await run.close()
            throw error
        }
    }

    // MARK: Helpers

    /// The scroll's one clip: its own box, 390 by 300, which its place at
    /// (0, 100) takes to the page; both axes bounded, square corners.
    static let scrollClip = NuxieNativeIslandClip(
        transform: CGAffineTransform(translationX: 0, y: 100), boundedX: true, boundedY: true,
        rect: CGRect(x: 0, y: 0, width: 390, height: 300), radii: Array(repeating: .zero, count: 4))

    /// The island whose box sits at `top` in the page. The header orders
    /// islands by the machine's first write, so they are found by place.
    static func island(at top: CGFloat, in islands: [PrimerMachineIslandRead]) throws -> PrimerMachineIslandRead {
        try XCTUnwrap(islands.first { abs($0.frame.worldTransform.ty - top) < 0.01 },
                      "no island at \(top): \(islands.map(\.frame.worldTransform))")
    }

    static func assertRect(_ actual: CGRect, _ expected: CGRect, file: StaticString = #filePath, line: UInt = #line) {
        for (got, want) in [(actual.minX, expected.minX), (actual.minY, expected.minY),
                            (actual.width, expected.width), (actual.height, expected.height)] {
            XCTAssertEqual(got, want, accuracy: 0.01, "\(actual) is not \(expected)", file: file, line: line)
        }
    }

    static func assertTransform(_ actual: CGAffineTransform, _ expected: CGAffineTransform,
                                file: StaticString = #filePath, line: UInt = #line) {
        for (got, want) in [(actual.a, expected.a), (actual.b, expected.b), (actual.c, expected.c),
                            (actual.d, expected.d), (actual.tx, expected.tx), (actual.ty, expected.ty)] {
            XCTAssertEqual(got, want, accuracy: 0.01, "\(actual) is not \(expected)", file: file, line: line)
        }
    }

    static func assertClips(_ actual: [NuxieNativeIslandClip], _ expected: [NuxieNativeIslandClip],
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.count, expected.count, "clips \(actual), expected \(expected)", file: file, line: line)
        for (got, want) in zip(actual, expected) {
            assertTransform(got.transform, want.transform, file: file, line: line)
            XCTAssertEqual(got.boundedX, want.boundedX, file: file, line: line)
            XCTAssertEqual(got.boundedY, want.boundedY, file: file, line: line)
            assertRect(got.rect, want.rect, file: file, line: line)
            XCTAssertEqual(got.radii, want.radii, file: file, line: line)
        }
    }
}

/// One run of a fixture folder's plan on an edge with no window: the
/// stand-in store, no files but the sources, and a clock moved by hand.
private final class IslandRun: @unchecked Sendable {
    let owner = CounterOwner()
    let edge: PrimerMachineEdge
    private(set) var now: Int64 = 1_000

    init(folder: String) throws {
        let owner = self.owner
        edge = try PrimerMachineEdge(plan: IslandFolder.plan(folder), store: PrimerMachineStandInStore(),
                                    bytes: NoFolderFiles(), onReport: { owner.heard($0) })
    }

    func advance() -> Int64 {
        now += 1000
        return now
    }

    /// Start on "opened", lay the presented page out at 390 by 844 points,
    /// and run its first frame.
    func begin() async throws -> PrimerMachineFrame {
        await edge.start(event: "opened", now: now)
        let screen = try await player()
        try await screen.setLayoutSize(width: 390, height: 844)
        _ = try await screen.resize(pixelWidth: 780, pixelHeight: 1688)
        return try await frame()
    }

    /// One frame with no touch. It must not fault.
    func frame() async throws -> PrimerMachineFrame {
        let frame = await edge.frame(elapsedSeconds: IslandEdgeTests.tick, now: advance())
        let fault = await edge.fault
        XCTAssertNil(fault, "the frame faulted")
        return frame
    }

    func shown() async throws -> PrimerMachineShown {
        let shown = await edge.shown
        return try XCTUnwrap(shown, "nothing is presented")
    }

    func player() async throws -> NuxieNativeRuntime {
        let screen = await edge.screen()
        return try XCTUnwrap(screen, "nothing is presented")
    }

    func close() async throws {
        try await edge.close()
    }
}

/// A fixture folder the test bundle carries, with its `main.pr` as the
/// plan's one source file.
private enum IslandFolder {
    private final class Anchor {}

    static func plan(_ folder: String) throws -> PrimerMachinePlanSource {
        let url = try XCTUnwrap(Bundle(for: Anchor.self).url(forResource: folder, withExtension: nil),
                                "the test bundle carries \(folder)/")
        let text = try String(contentsOf: url.appendingPathComponent("main.pr"), encoding: .utf8)
        return PrimerMachinePlanSource(files: [PrimerMachineSourceFile(path: "main.pr", text: text)],
                                      assets: [], root: "main", app: "app", experience: "typing", version: 1)
    }
}
#endif
