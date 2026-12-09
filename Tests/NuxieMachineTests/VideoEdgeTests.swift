#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import CryptoKit
import Foundation
import Nuxie
import NuxieMachine
import NuxieMachineTestSupport
import NuxieRuntime
import XCTest

/// Unit tests for Nux Video playback in `NuxieMachine`:
/// - `NUX_MACHINE_ASSET_VIDEO = 6` ABI mapping (`sceneAssets()` -> `.video(path:)`)
/// - Published `manifest.json` fetching & validation for `kind: "video"`
///   (`video/mp4`, `video/quicktime`, `video/webm`)
/// - Poster-before-first-frame rendering and live AVFoundation video frame presentation
/// - Idle / display-link hygiene (paused `autoplay=false`, backgrounded, covered)
/// - Deterministic cleanup (zero leaked decoders, temp files, observers, or pool claims)
///   on occurrence removal, route pop, missing/corrupt/unsupported media, and disposal.
final class VideoEdgeTests: XCTestCase {
    private static let tick: Float = 1.0 / 60.0
    private static let videoBox = CGRect(x: 20, y: 20, width: 200, height: 100)
    private static let posterGreen: UInt32 = 0x10_C040
    private static let pageBackground: UInt32 = 0x0D_1214

    // MARK: - 1. Asset ABI (NUX_MACHINE_ASSET_VIDEO = 6)

    /// Compiles a `.nux` program referencing `.mp4`, `.mov`, and `.webm` videos
    /// alongside a poster picture and verifies `session.sceneAssets()` maps
    /// `NUX_MACHINE_ASSET_VIDEO = 6` to `.video(path:)` without throwing
    /// `NuxieMachineError.unknownAnswer`.
    func testSceneAssetsMapsVideoAssetKind6ForMP4MOVAndWebM() throws {
        let source = """
        routes nav
          home "/"

        event client opened()

        component Show
          on opened
            open
          action open
            nav = push(nav, path("home"))
          view
            for e in stack(nav) key=e.id
              Home  presentation="cover"

        component Home
          view
            column width="100%" height="100%"
              video "assets/intro.mp4" poster="assets/poster.png" autoplay=true muted=true loop=true width=64 height=32
              video "assets/alt.mov" width=64 height=32
              video "assets/alt.webm" width=64 height=32
        """
        let plan = NuxieMachinePlanSource(
            files: [NuxieMachineSourceFile(path: "main.nux", text: source)],
            assets: [
                NuxieMachineAsset(path: "assets/poster.png", kind: .picture(width: 64, height: 32), byteCount: 149),
                NuxieMachineAsset(path: "assets/intro.mp4", kind: .video(width: 64, height: 32), byteCount: 22_065),
                NuxieMachineAsset(path: "assets/alt.mov", kind: .video(width: 64, height: 32), byteCount: 1024),
                NuxieMachineAsset(path: "assets/alt.webm", kind: .video(width: 64, height: 32), byteCount: 1024),
            ],
            root: "main",
            app: "app",
            experience: "video-abi",
            version: 1
        )
        let session = try NuxieMachineSession(compiling: plan)
        let assets = try session.sceneAssets()
        XCTAssertTrue(assets.contains(.picture(path: "assets/poster.png")), "assets: \(assets)")
        XCTAssertTrue(assets.contains(.video(path: "assets/intro.mp4")), "assets: \(assets)")
        XCTAssertTrue(assets.contains(.video(path: "assets/alt.mov")), "assets: \(assets)")
        XCTAssertTrue(assets.contains(.video(path: "assets/alt.webm")), "assets: \(assets)")
    }

    // MARK: - 2. Manifest Fetching & Validation (`kind: "video"`)

    /// Verifies published `manifest.json` entries with `kind: "video"` and
    /// `video/mp4`, `video/quicktime`, and `video/webm` decode cleanly into
    /// `NuxPublication`, fetch and SHA-256-verify through `NuxFiles` +
    /// `NuxByteSource`, and reject invalid video content types.
    func testManifestVideoAssetsFetchAndValidateSupportedContentTypes() async throws {
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("video-manifest-test-\(UUID().uuidString)", isDirectory: true)
        let serveDir = workDir.appendingPathComponent("serve", isDirectory: true)
        let filesDir = workDir.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: serveDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let mp4Bytes = try VideoFolder.clipBytes()
        let movBytes = Data([0x00, 0x00, 0x00, 0x14, 0x66, 0x74, 0x79, 0x70, 0x71, 0x74, 0x20, 0x20])
        let webmBytes = Data([0x1A, 0x45, 0xDF, 0xA3, 0x9F, 0x42, 0x86, 0x81, 0x01])
        let badBytes = Data("not-a-video".utf8)
        let stubPlan = Data([0x01, 0x02, 0x03])
        let stubViews = Data([0x04, 0x05, 0x06])

        let entries: [(path: String, key: String, contentType: String, data: Data)] = [
            ("assets/clip.mp4", "video-pub/assets/clip.mp4", "video/mp4", mp4Bytes),
            ("assets/clip.mov", "video-pub/assets/clip.mov", "video/quicktime", movBytes),
            ("assets/clip.webm", "video-pub/assets/clip.webm", "video/webm", webmBytes),
            ("assets/bad.mp4", "video-pub/assets/bad.mp4", "text/plain", badBytes),
        ]
        for entry in entries {
            let dest = serveDir.appendingPathComponent(entry.key)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try entry.data.write(to: dest)
        }

        let assetJSON: [[String: Any]] = entries.map { entry in
            [
                "path": entry.path,
                "kind": "video",
                "key": entry.key,
                "sha256": Self.sha256Hex(entry.data),
                "sizeBytes": entry.data.count,
                "contentType": entry.contentType,
            ]
        }
        let manifest: [String: Any] = [
            "schema": "nuxie.nux-publication.v1",
            "experienceId": "exp_video",
            "experienceVersionId": "ver_1",
            "versionNumber": 1,
            "environment": "test",
            "appPlatformId": "ios",
            "buildId": "build_1",
            "plan": ["key": "video-pub/plan.bin", "sha256": Self.sha256Hex(stubPlan), "sizeBytes": stubPlan.count],
            "views": ["key": "video-pub/views.bin", "sha256": Self.sha256Hex(stubViews), "sizeBytes": stubViews.count],
            "assets": assetJSON,
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifest)
        let publication = try JSONDecoder().decode(NuxPublication.self, from: manifestData)
        XCTAssertEqual(publication.assets.count, 4)
        XCTAssertEqual(publication.assets.map(\.kind), ["video", "video", "video", "video"])

        let files = NuxFiles(directory: filesDir, session: .shared)
        let byteSource = NuxByteSource(publication: publication, base: serveDir, files: files, asking: { _ in })

        for entry in entries.prefix(3) {
            let fetched = try await byteSource.bytes(for: entry.path)
            XCTAssertEqual(fetched, entry.data, "fetched bytes mismatch for \(entry.path)")
        }

        do {
            _ = try await byteSource.bytes(for: "assets/bad.mp4")
            XCTFail("expected unsupportedMediaType for text/plain video asset")
        } catch let error as NuxieMachineByteSourceFault {
            XCTAssertEqual(error, .unsupportedMediaType(path: "assets/bad.mp4", contentType: "text/plain"))
        }

        await files.close()
    }

    // MARK: - 3. Live Playback, Poster-Before-First-Frame & Idle Hygiene

    /// Verifies the video renders its green poster before decoded frames arrive,
    /// then decodes and presents live red/blue frames from `clip.mp4`, and
    /// releases all decoders, temp files, observers, and pool claims on close.
    func testVideoRendersPosterThenDecodesLiveFramesAndCleansUpOnDispose() async throws {
        let pool = await MainActor.run {
            ExperienceVideoDecoderPool(budget: { ExperienceVideoDecoderPool.productionBudget })
        }
        let run = try VideoRun(
            bytes: NuxieMachineFolderByteSource(folder: VideoFolder.url()),
            decoderPool: pool
        )
        var createdTempFiles: [URL] = []
        do {
            await run.edge.start(event: "opened", now: run.now)
            let fault = await run.edge.fault
            XCTAssertNil(fault, "edge faulted on start: \(String(describing: fault))")

            let screen = try await run.openSizedScreen()
            // Step once: poster renders before async video preparation completes.
            await run.edge.frame(elapsedSeconds: Self.tick, now: run.now)
            let posterLook = try await run.render(screen, name: "poster")
            let posterColor = posterLook.color(at: CGPoint(x: 120, y: 70))
            Self.assertNear(posterColor, Self.posterGreen, message: "poster before first decoded frame")

            // Step frames until AVFoundation prepares, decodes, and presents live frames.
            let stats = try await run.stepUntil("decoded video frames are presented") { stats in
                stats.deliveredFrames > 0 && stats.activeDecoderCount == 1
            }
            createdTempFiles = stats.activeTempFileURLs
            XCTAssertEqual(createdTempFiles.count, 1, "expected 1 temp file while video is live")
            let firstTempFile = try XCTUnwrap(createdTempFiles.first)
            XCTAssertTrue(FileManager.default.fileExists(atPath: firstTempFile.path))
            XCTAssertGreaterThan(stats.observerCount, 0)

            // Verify live Metal output changed from green poster to video frame (red or blue).
            let liveLook = try await run.render(screen, name: "live-frame")
            let liveColor = liveLook.color(at: CGPoint(x: 120, y: 70))
            XCTAssertTrue(Self.isRedOrBlue(liveColor),
                          "expected red or blue decoded video frame, got #\(String(format: "%06x", liveColor))")

            // Close edge: all decoders, temp files, and pool claims must be released immediately.
            try await run.close()
            let afterClose = await run.edge.videoStats()
            XCTAssertEqual(afterClose.activeDecoderCount, 0)
            XCTAssertEqual(afterClose.activeTempFileURLs, [])
            XCTAssertEqual(afterClose.pendingPrepareCount, 0)
            for file in createdTempFiles {
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path),
                               "temp file leaked after edge close: \(file.path)")
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path),
                               "temp directory leaked after edge close")
            }
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// A paused video (`autoplay=false`) settles once ready and does NOT keep
    /// `frame.keepGoing` spinning infinitely.
    func testPausedVideoDoesNotSpinDisplayLoop() async throws {
        let pausedMain = try VideoFolder.main()
            .replacingOccurrences(of: "autoplay=true muted=true loop=true", with: "autoplay=false muted=true loop=false")
        let plan = try VideoFolder.plan(main: pausedMain)
        let run = try VideoRun(plan: plan, bytes: NuxieMachineFolderByteSource(folder: VideoFolder.url()))
        do {
            await run.edge.start(event: "opened", now: run.now)
            _ = try await run.openSizedScreen()

            // Wait for decoder to be created and settle into paused ready state.
            let deadline = Date().addingTimeInterval(5)
            var settledIdle = false
            while Date() < deadline {
                let frame = await run.edge.frame(elapsedSeconds: Self.tick, now: run.now)
                let stats = await run.edge.videoStats()
                if stats.activeDecoderCount == 1 && !frame.keepGoing {
                    settledIdle = true
                    break
                }
                try await Task.sleep(nanoseconds: 15_000_000)
            }
            XCTAssertTrue(settledIdle, "paused video kept frame.keepGoing == true indefinitely")
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    // MARK: - 4. Background / Foreground & Route Cover Suspension

    /// Backgrounding (`presence(here: false)`) immediately suspends decoders
    /// and stops `keepGoing`; foregrounding (`presence(here: true)`) resumes
    /// playback and delivers fresh frames.
    func testBackgroundSuspendsDecodersAndForegroundResumes() async throws {
        let run = try VideoRun(bytes: NuxieMachineFolderByteSource(folder: VideoFolder.url()))
        do {
            await run.edge.start(event: "opened", now: run.now)
            _ = try await run.openSizedScreen()

            let playing = try await run.stepUntil("video starts playing") { stats in
                stats.deliveredFrames > 0 && stats.activeDecoderCount == 1
            }
            let framesBeforeBackground = playing.deliveredFrames

            // Background the app. One step settles the suspension property flush;
            // the subsequent frame must report keepGoing == false.
            run.now += 100
            await run.edge.presence(here: false, now: run.now)
            await run.edge.frame(elapsedSeconds: Self.tick, now: run.now)
            run.now += 16
            let frameWhileAway = await run.edge.frame(elapsedSeconds: Self.tick, now: run.now)
            let statsWhileAway = await run.edge.videoStats()
            XCTAssertTrue(statsWhileAway.suspensionReasons.contains(2), "missing background suspension reason 2")
            XCTAssertEqual(statsWhileAway.activeDecoderCount, 0, "decoder must pause and yield slot while backgrounded")
            XCTAssertFalse(frameWhileAway.keepGoing, "backgrounded video must not keep display loop spinning")

            // Return to foreground.
            run.now += 500
            await run.edge.presence(here: true, now: run.now)
            let resumed = try await run.stepUntil("video resumes delivering frames after foreground") { stats in
                stats.suspensionReasons.isEmpty
                    && stats.activeDecoderCount == 1
                    && stats.deliveredFrames > framesBeforeBackground
            }
            XCTAssertGreaterThan(resumed.deliveredFrames, framesBeforeBackground)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// Pushing a covering route suspends the covered route's decoder with
    /// reason 1, and popping the covering route immediately cleans up the
    /// popped route's decoder and temp files while resuming the route beneath.
    func testCoveringRouteSuspendsBeneathAndPopCleansUpPoppedRoute() async throws {
        let run = try VideoRun(bytes: NuxieMachineFolderByteSource(folder: VideoFolder.url()))
        do {
            await run.edge.start(event: "opened", now: run.now)
            let firstScreen = try await run.openSizedScreen()
            let firstShownValue = await run.edge.shown
            let firstShown = try XCTUnwrap(firstShownValue)

            _ = try await run.stepUntil("first route plays video") { stats in
                stats.deliveredFrames > 0 && stats.activeDecoderCount == 1
            }

            // Tap "Detail" button to push DetailPage over PlayerPage.
            try await run.tapButton(named: "Detail", on: firstShown, player: firstScreen)
            let secondShownValue = await run.edge.shown
            let secondShown = try XCTUnwrap(secondShownValue)
            XCTAssertNotEqual(secondShown, firstShown, "Detail route did not push")

            let secondScreenValue = await run.edge.screen(for: secondShown)
            let secondScreen = try XCTUnwrap(secondScreenValue)
            try await run.size(secondScreen)

            // Wait until second route is playing and first route is suspended (reason 1).
            let deadline = Date().addingTimeInterval(6)
            var detailTempFiles: [URL] = []
            while Date() < deadline {
                await run.edge.frame(elapsedSeconds: Self.tick, now: run.now)
                let firstStats = await run.edge.videoStats(for: firstShown)
                let secondStats = await run.edge.videoStats(for: secondShown)
                if firstStats?.suspensionReasons.contains(1) == true,
                   firstStats?.activeDecoderCount == 0,
                   secondStats?.activeDecoderCount == 1,
                   (secondStats?.deliveredFrames ?? 0) > 0 {
                    detailTempFiles = secondStats?.activeTempFileURLs ?? []
                    break
                }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTAssertEqual(detailTempFiles.count, 1, "Detail route never became active with temp file")

            // Tap "Back" to pop DetailPage.
            try await run.tapButton(named: "Back", on: secondShown, player: secondScreen)
            let topAfterPop = await run.edge.shown
            XCTAssertEqual(topAfterPop, firstShown, "Detail route did not pop")
            let poppedStats = await run.edge.videoStats(for: secondShown)
            XCTAssertNil(poppedStats, "popped route still has video playback")
            for file in detailTempFiles {
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path),
                               "popped route leaked temp file: \(file.path)")
            }

            // First route resumes cleanly.
            _ = try await run.stepUntil("first route resumes after pop") { stats in
                stats.suspensionReasons.isEmpty && stats.activeDecoderCount == 1
            }
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    // MARK: - 5. Deterministic Cleanup on Occurrence Removal & Failure Resilience

    /// Toggling an `if` branch to hide the `Video` occurrence immediately
    /// releases its decoder and deletes its temporary disk file.
    func testOccurrenceRemovalReleasesDecoderAndTempFile() async throws {
        let run = try VideoRun(bytes: NuxieMachineFolderByteSource(folder: VideoFolder.url()))
        do {
            await run.edge.start(event: "opened", now: run.now)
            let screen = try await run.openSizedScreen()
            let shownValue = await run.edge.shown
            let shown = try XCTUnwrap(shownValue)

            let playing = try await run.stepUntil("video starts playing") { stats in
                stats.activeDecoderCount == 1 && stats.activeTempFileURLs.count == 1
            }
            let tempFiles = playing.activeTempFileURLs
            let firstTempFile = try XCTUnwrap(tempFiles.first, "expected active temp file before toggle")
            XCTAssertTrue(FileManager.default.fileExists(atPath: firstTempFile.path))

            // Tap "Toggle" to remove the `video` occurrence from the `if` branch.
            try await run.tapButton(named: "Toggle", on: shown, player: screen)
            let frameAfterToggle = await run.edge.frame(elapsedSeconds: Self.tick, now: run.now)
            let afterRemoval = await run.edge.videoStats()
            XCTAssertEqual(afterRemoval.activeDecoderCount, 0, "decoder leaked after occurrence disappeared")
            XCTAssertEqual(afterRemoval.activeTempFileURLs, [], "temp file still registered after occurrence disappeared")
            XCTAssertEqual(afterRemoval.pendingPrepareCount, 0)
            XCTAssertFalse(frameAfterToggle.keepGoing, "removed video kept display loop spinning")
            for file in tempFiles {
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path),
                               "temp file leaked on disk after occurrence disappeared: \(file.path)")
            }
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// Missing video bytes never crash or fault the edge: the page still opens,
    /// renders its green poster cleanly, holds zero decoders/temp files, and
    /// does not spin the display loop.
    func testMissingVideoBytesShowPosterWithoutCrashingOrLeaking() async throws {
        let posterBytes = try VideoFolder.posterBytes()
        let source = StaticByteSource(files: ["assets/poster.png": posterBytes])
        let run = try VideoRun(bytes: source)
        do {
            await run.edge.start(event: "opened", now: run.now)
            let screen = try await run.openSizedScreen()
            // Frame 1 mounts the scene and reports the missing video failure;
            // frame 2 verifies the settled screen does not spin the loop.
            await run.edge.frame(elapsedSeconds: Self.tick, now: run.now)
            run.now += 16
            let frame = await run.edge.frame(elapsedSeconds: Self.tick, now: run.now)

            let fault = await run.edge.fault
            XCTAssertNil(fault, "missing video faulted the edge: \(String(describing: fault))")
            let stats = await run.edge.videoStats()
            XCTAssertEqual(stats.activeDecoderCount, 0)
            XCTAssertEqual(stats.activeTempFileURLs, [])
            XCTAssertEqual(stats.pendingPrepareCount, 0)
            XCTAssertFalse(stats.failedAssetIDs.isEmpty)
            XCTAssertFalse(frame.keepGoing, "failed video must not spin display loop")

            let look = try await run.render(screen, name: "missing-video-poster")
            Self.assertNear(look.color(at: CGPoint(x: 120, y: 70)), Self.posterGreen,
                            message: "poster must render cleanly when video is missing")
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// Corrupt video bytes never crash or leak temp files or stale decoders:
    /// AVFoundation rejects them, the temp file is deleted immediately, the
    /// poster stays rendered cleanly, and `keepGoing` becomes `false`.
    func testCorruptVideoBytesShowPosterAndCleanUpTempFiles() async throws {
        let posterBytes = try VideoFolder.posterBytes()
        let corruptBytes = Data("not a valid mp4 container at all 1234567890".utf8)
        let source = StaticByteSource(files: [
            "assets/poster.png": posterBytes,
            "assets/clip.mp4": corruptBytes,
        ])
        let run = try VideoRun(bytes: source)
        do {
            await run.edge.start(event: "opened", now: run.now)
            let screen = try await run.openSizedScreen()

            let failedStats = try await run.stepUntil("corrupt video settles as failed") { stats in
                !stats.failedAssetIDs.isEmpty && stats.pendingPrepareCount == 0
            }
            let frameAfterFailure = await run.edge.frame(elapsedSeconds: Self.tick, now: run.now)
            let faultAfterFailure = await run.edge.fault
            XCTAssertNil(faultAfterFailure, "corrupt video must not fault the edge")
            XCTAssertEqual(failedStats.activeDecoderCount, 0)
            XCTAssertEqual(failedStats.activeTempFileURLs, [])
            XCTAssertEqual(failedStats.deliveredFrames, 0)
            XCTAssertFalse(frameAfterFailure.keepGoing, "corrupt video must not spin display loop")

            let look = try await run.render(screen, name: "corrupt-video-poster")
            Self.assertNear(look.color(at: CGPoint(x: 120, y: 70)), Self.posterGreen,
                            message: "poster must remain visible for corrupt video")
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    // MARK: - Helpers

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func isRedOrBlue(_ rgb: UInt32) -> Bool {
        let r = Int((rgb >> 16) & 0xFF)
        let g = Int((rgb >> 8) & 0xFF)
        let b = Int(rgb & 0xFF)
        let isRed = r > 150 && g < 80 && b < 80
        let isBlue = b > 150 && r < 80 && g < 80
        return isRed || isBlue
    }

    private static func assertNear(_ got: UInt32, _ want: UInt32, message: String,
                                   file: StaticString = #filePath, line: UInt = #line) {
        let near = [16, 8, 0].allSatisfy { shift in
            abs(Int((got >> UInt32(shift)) & 0xFF) - Int((want >> UInt32(shift)) & 0xFF)) <= 8
        }
        XCTAssertTrue(near, "\(message): got #\(String(format: "%06x", got)), expected #\(String(format: "%06x", want))",
                      file: file, line: line)
    }
}

// MARK: - Test Support

private struct StaticByteSource: NuxieMachineByteSource {
    let files: [String: Data]

    func bytes(for path: String) async throws -> Data {
        guard let data = files[path] else {
            throw NuxieMachineByteSourceFault.noFile(path)
        }
        return data
    }
}

enum VideoFolder {
    private final class Anchor {}

    static func url() throws -> URL {
        try XCTUnwrap(Bundle(for: Anchor.self).url(forResource: "views-video", withExtension: nil),
                      "the test bundle carries views-video/")
    }

    static func clipBytes() throws -> Data {
        try Data(contentsOf: url().appendingPathComponent("assets/clip.mp4"))
    }

    static func posterBytes() throws -> Data {
        try Data(contentsOf: url().appendingPathComponent("assets/poster.png"))
    }

    static func main() throws -> String {
        try String(contentsOf: url().appendingPathComponent("main.nux"), encoding: .utf8)
    }

    static func rows() throws -> [NuxieMachineAsset] {
        let clip = try clipBytes()
        let poster = try posterBytes()
        return [
            NuxieMachineAsset(path: "assets/poster.png", kind: .picture(width: 64, height: 32),
                              byteCount: UInt64(poster.count)),
            NuxieMachineAsset(path: "assets/clip.mp4", kind: .video(width: 64, height: 32),
                              byteCount: UInt64(clip.count)),
        ]
    }

    static func plan(main: String? = nil, assets: [NuxieMachineAsset]? = nil) throws -> NuxieMachinePlanSource {
        NuxieMachinePlanSource(
            files: [NuxieMachineSourceFile(path: "main.nux", text: try main ?? Self.main())],
            assets: try assets ?? rows(),
            root: "main",
            app: "app",
            experience: "cinema",
            version: 1
        )
    }
}

private final class VideoRun {
    let edge: NuxieMachineEdge
    let owner = CounterOwner()
    var now: Int64 = 9 * 3_600_000

    init(plan: NuxieMachinePlanSource? = nil, bytes: any NuxieMachineByteSource,
         decoderPool: ExperienceVideoDecoderPool? = nil) throws {
        let owner = self.owner
        let session = try NuxieMachineSession(compiling: try plan ?? VideoFolder.plan())
        edge = NuxieMachineEdge(
            session: session,
            store: NuxieMachineStandInStore(),
            bytes: bytes,
            videoDecoderPool: decoderPool,
            onReport: { owner.heard($0) }
        )
    }

    func openSizedScreen() async throws -> NuxieNativeRuntime {
        await edge.assetsAnswered()
        await edge.frame(elapsedSeconds: 0, now: now)
        let screenValue = await edge.screen()
        let screen = try XCTUnwrap(screenValue, "no player opened")
        try await size(screen)
        return screen
    }

    func size(_ screen: NuxieNativeRuntime) async throws {
        try await screen.setLayoutSize(width: Float(Look.size.width), height: Float(Look.size.height))
        _ = try await screen.resize(
            pixelWidth: UInt32(Look.scale) * UInt32(Look.size.width),
            pixelHeight: UInt32(Look.scale) * UInt32(Look.size.height)
        )
    }

    func stepUntil(_ description: String, timeoutSeconds: Double = 6.0,
                   where predicate: (NuxieMachineVideoStats) -> Bool) async throws -> NuxieMachineVideoStats {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var last = await edge.videoStats()
        while Date() < deadline {
            now += 16
            await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now)
            last = await edge.videoStats()
            if predicate(last) {
                return last
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("timed out waiting for \(description); last stats: \(last)")
        return last
    }

    func render(_ screen: NuxieNativeRuntime, name: String) async throws -> Look {
        let width = Look.scale * Int(Look.size.width)
        let height = Look.scale * Int(Look.size.height)
        let (pixels, semantics) = try await Pixels.render(
            screen, width: width, height: height, scale: Float(Look.scale), capturesSemantics: true
        )
        try await Pixels.attach(pixels, width: width, height: height, name: "video-\(name)")
        let capture = try XCTUnwrap(semantics)
        return Look(pixels: pixels, nodes: capture.tree.visibleReadingOrder)
    }

    func tapButton(named label: String, on shown: NuxieMachineShown, player: NuxieNativeRuntime) async throws {
        let width = Look.scale * Int(Look.size.width)
        let height = Look.scale * Int(Look.size.height)
        let (_, semantics) = try await Pixels.render(
            player, width: width, height: height, scale: Float(Look.scale), capturesSemantics: true
        )
        let capture = try XCTUnwrap(semantics, "no semantics for tap")
        let button = try XCTUnwrap(
            capture.tree.visibleReadingOrder.first { $0.label == label },
            "button '\(label)' not found in \(capture.tree.visibleReadingOrder.map(\.label))"
        )
        now += 16
        await edge.frame(
            semanticTaps: [NuxieMachineSemanticTap(captureID: capture.id, nodeID: button.id)],
            on: shown,
            elapsedSeconds: 1.0 / 60.0,
            now: now
        )
    }

    func close() async throws {
        try await edge.close()
    }
}
#endif
