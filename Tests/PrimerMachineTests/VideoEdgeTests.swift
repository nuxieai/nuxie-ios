#if os(iOS) && !targetEnvironment(macCatalyst)
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import CryptoKit
import Foundation
import Nuxie
import PrimerMachine
import PrimerMachineTestSupport
import NuxieRuntime
import XCTest

/// Unit tests for Nux Video playback in `PrimerMachine`:
/// - `PRIMER_MACHINE_ASSET_VIDEO = 6` ABI mapping (`sceneAssets()` -> `.video(path:)`)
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

    // MARK: - 1. Asset ABI (PRIMER_MACHINE_ASSET_VIDEO = 6)

    /// Compiles a `.pr` program referencing `.mp4`, `.mov`, and `.webm` videos
    /// alongside a poster picture and verifies `session.sceneAssets()` maps
    /// `PRIMER_MACHINE_ASSET_VIDEO = 6` to `.video(path:)` without throwing
    /// `PrimerMachineError.unknownAnswer`.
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
        let plan = PrimerMachinePlanSource(
            files: [PrimerMachineSourceFile(path: "main.pr", text: source)],
            assets: [
                PrimerMachineAsset(path: "assets/poster.png", kind: .picture(width: 64, height: 32), byteCount: 149),
                PrimerMachineAsset(path: "assets/intro.mp4", kind: .video(width: 64, height: 32), byteCount: 22_065),
                PrimerMachineAsset(path: "assets/alt.mov", kind: .video(width: 64, height: 32), byteCount: 1024),
                PrimerMachineAsset(path: "assets/alt.webm", kind: .video(width: 64, height: 32), byteCount: 1024),
            ],
            root: "main",
            app: "app",
            experience: "video-abi",
            version: 1
        )
        let session = try PrimerMachineSession(compiling: plan)
        let assets = try session.sceneAssets()
        XCTAssertTrue(assets.contains(.picture(path: "assets/poster.png")), "assets: \(assets)")
        XCTAssertTrue(assets.contains(.video(path: "assets/intro.mp4")), "assets: \(assets)")
        XCTAssertTrue(assets.contains(.video(path: "assets/alt.mov")), "assets: \(assets)")
        XCTAssertTrue(assets.contains(.video(path: "assets/alt.webm")), "assets: \(assets)")
    }

    // MARK: - 2. Manifest Fetching & Validation (`kind: "video"`)

    /// Verifies published `manifest.json` entries with `kind: "video"` and
    /// `video/mp4`, `video/quicktime`, and `video/webm` decode cleanly into
    /// `PrimerPublication`, fetch and SHA-256-verify through `PrimerFiles` +
    /// `PrimerByteSource`, and reject invalid video content types.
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
        let publication = try JSONDecoder().decode(PrimerPublication.self, from: manifestData)
        XCTAssertEqual(publication.assets.count, 4)
        XCTAssertEqual(publication.assets.map(\.kind), ["video", "video", "video", "video"])

        let files = PrimerFiles(directory: filesDir, session: .shared)
        let byteSource = PrimerByteSource(publication: publication, base: serveDir, files: files, asking: { _ in })

        for entry in entries.prefix(3) {
            let fetched = try await byteSource.bytes(for: entry.path)
            XCTAssertEqual(fetched, entry.data, "fetched bytes mismatch for \(entry.path)")
        }

        do {
            _ = try await byteSource.bytes(for: "assets/bad.mp4")
            XCTFail("expected unsupportedMediaType for text/plain video asset")
        } catch let error as PrimerMachineByteSourceFault {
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
            bytes: PrimerMachineFolderByteSource(folder: VideoFolder.url()),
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
        let run = try VideoRun(plan: plan, bytes: PrimerMachineFolderByteSource(folder: VideoFolder.url()))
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
        let run = try VideoRun(bytes: PrimerMachineFolderByteSource(folder: VideoFolder.url()))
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
        let run = try VideoRun(bytes: PrimerMachineFolderByteSource(folder: VideoFolder.url()))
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
        let run = try VideoRun(bytes: PrimerMachineFolderByteSource(folder: VideoFolder.url()))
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

    // MARK: - 6. Round-2 Regression Tests (Pool, Audio, Races, Retry & Orientation)

    /// Releasing `PrimerMachineVideoPlayback` without calling `close()` must
    /// still release its decoder pool reservations, remove its pool capacity
    /// listener, unregister active audio-session claims, and delete temp files.
    func testDeinitWithoutCloseReleasesPoolClaimsCapacityListenerAndAudioSession() async throws {
        let harness = try await DirectVideoRuntime.open()
        defer { Task { try? await harness.runtime.close() } }

        let pool = await MainActor.run {
            ExperienceVideoDecoderPool(budget: { ExperienceVideoDecoderPool.productionBudget })
        }
        let clipBytes = try VideoFolder.clipBytes()

        // Drive playback to active audible state, then drop reference WITHOUT close().
        @MainActor
        func runAndDropWithoutClose() async throws -> (ownerID: UUID, tempFiles: [URL]) {
            let playback = PrimerMachineVideoPlayback(
                runtime: harness.runtime,
                sources: [PrimerMachineVideoSource(assetID: harness.videoAssetID, path: "assets/clip.mp4", bytes: clipBytes)],
                viewport: CGRect(origin: .zero, size: Look.size),
                decoderPool: pool,
                onNeedsFrame: {}
            )
            let ownerID = playback.decoderOwner
            let deadline = Date().addingTimeInterval(6)
            while Date() < deadline {
                _ = await playback.tick()
                if playback.stats.activeDecoderCount == 1 && playback.stats.deliveredFrames > 0 {
                    break
                }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTAssertEqual(playback.stats.activeDecoderCount, 1)
            XCTAssertEqual(pool.claimCount(for: ownerID), 1)
            XCTAssertEqual(pool.capacityListenerCount, 1)
            let tempFiles = playback.stats.activeTempFileURLs
            XCTAssertEqual(tempFiles.count, 1)

            // Make the playing decoder audible so it registers with ExperienceVideoAudioSession.
            let occurrences = try await harness.runtime.videos()
            let occurrence = try XCTUnwrap(occurrences.first)
            await playback.applyActionsForTesting(
                [NuxieNativeVideoAction(kind: 4, value: 1.0, generation: occurrence.generation)],
                componentID: occurrence.componentID
            )
            XCTAssertGreaterThan(ExperienceVideoAudioSession.activePlayerCount, 0,
                                 "expected audible decoder to register in ExperienceVideoAudioSession")
            // Returning releases `playback` on @MainActor WITHOUT calling close().
            return (ownerID, tempFiles)
        }

        let (createdOwner, tempFiles) = try await runAndDropWithoutClose()

        let afterDeinit = await MainActor.run {
            (
                ownerClaims: pool.claimCount(for: createdOwner),
                totalClaims: pool.totalClaimCount,
                listeners: pool.capacityListenerCount,
                audioCount: ExperienceVideoAudioSession.activePlayerCount
            )
        }
        XCTAssertEqual(afterDeinit.ownerClaims, 0, "deinit leaked owner's decoder pool claims")
        XCTAssertEqual(afterDeinit.totalClaims, 0, "deinit leaked total decoder pool claims")
        XCTAssertEqual(afterDeinit.listeners, 0, "deinit leaked pool capacity listener")
        XCTAssertEqual(afterDeinit.audioCount, 0, "deinit leaked ExperienceVideoAudioSession claim")
        for file in tempFiles {
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path),
                           "deinit leaked temp file: \(file.path)")
        }
    }

    /// Even if media preparation completes concurrently while `admit()` is
    /// awaiting, a video must NEVER open an `AVPlayer` without an explicit
    /// reservation from `ExperienceVideoDecoderPool`.
    func testConcurrentPrepareCompletionNeverOpensDecoderWhenPoolIsFull() async throws {
        let harness = try await DirectVideoRuntime.open()
        defer { Task { try? await harness.runtime.close() } }

        let singleSlotPool = await MainActor.run {
            ExperienceVideoDecoderPool(budget: {
                NuxieNativeVideoDecoderBudget(
                    maxPlayers: 1,
                    managedPlayers: 1,
                    hardwarePlayers: 0,
                    managedPixelsPerSecond: 3840 * 2160 * 61,
                    softwarePixelsPerSecond: 0
                )
            })
        }
        let blockerOwner = UUID()
        try await MainActor.run {
            let admitted = try singleSlotPool.update(
                owner: blockerOwner,
                requests: [1: ExperienceVideoDecoderPool.Request(pixelsPerSecond: 64 * 32 * 30, priority: 100, visible: true)]
            )
            XCTAssertEqual(admitted, [1])
            XCTAssertEqual(singleSlotPool.totalClaimCount, 1)
        }
        defer {
            Task { @MainActor in singleSlotPool.remove(owner: blockerOwner) }
        }

        let prepareEntered = AsyncGate()
        let allowPrepareFinish = AsyncGate()
        let clipBytes = try VideoFolder.clipBytes()

        let playback = await MainActor.run {
            PrimerMachineVideoPlayback(
                runtime: harness.runtime,
                sources: [PrimerMachineVideoSource(assetID: harness.videoAssetID, path: "assets/clip.mp4", bytes: clipBytes)],
                viewport: CGRect(origin: .zero, size: Look.size),
                decoderPool: singleSlotPool,
                prepareHook: { _ in
                    await prepareEntered.open()
                    await allowPrepareFinish.wait()
                },
                onNeedsFrame: {}
            )
        }
        defer { Task { @MainActor in playback.close() } }

        // First tick starts async prepare; admit() sees cost == 0 and grants no slot.
        _ = await playback.tick()
        await prepareEntered.wait()

        // Release prepare concurrently with a second tick so preparedMedia arrives mid-admit.
        let tickTask = Task { @MainActor in await playback.tick() }
        await allowPrepareFinish.open()
        _ = await tickTask.value

        // Wait for prepare to finish and run several follow-up ticks while pool stays full.
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            _ = await playback.tick()
            let stats = await MainActor.run { playback.stats }
            if stats.pendingPrepareCount == 0 && stats.resourceBlockedCount == 1 {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let finalState = await MainActor.run {
            (
                stats: playback.stats,
                ownerClaims: singleSlotPool.claimCount(for: playback.decoderOwner),
                totalClaims: singleSlotPool.totalClaimCount
            )
        }
        XCTAssertEqual(finalState.stats.activeDecoderCount, 0, "unadmitted video opened an AVPlayer on a full pool")
        XCTAssertEqual(finalState.ownerClaims, 0, "denied owner must hold zero pool claims")
        XCTAssertEqual(finalState.totalClaims, 1, "pool must remain strictly within maxPlayers = 1")
        XCTAssertEqual(finalState.stats.resourceBlockedCount, 1)
    }

    /// When a prepare task is cancelled and replaced by a newer prepare task
    /// for the same `assetID`, the superseded task's completion must NOT clear
    /// the replacement task from `prepareTasks` or `cleanupBag`.
    func testSupersededPrepareCompletionDoesNotClearReplacementTask() async throws {
        let harness = try await DirectVideoRuntime.open()
        defer { Task { try? await harness.runtime.close() } }

        let firstStarted = AsyncGate()
        let releaseFirst = AsyncGate()
        let secondStarted = AsyncGate()
        let releaseSecond = AsyncGate()
        let callCounter = AtomicCounter()
        let clipBytes = try VideoFolder.clipBytes()

        let playback = await MainActor.run {
            PrimerMachineVideoPlayback(
                runtime: harness.runtime,
                sources: [PrimerMachineVideoSource(assetID: harness.videoAssetID, path: "assets/clip.mp4", bytes: clipBytes)],
                viewport: CGRect(origin: .zero, size: Look.size),
                decoderPool: ExperienceVideoDecoderPool(budget: { ExperienceVideoDecoderPool.productionBudget }),
                prepareHook: { _ in
                    let call = callCounter.increment()
                    if call == 1 {
                        await firstStarted.open()
                        await releaseFirst.wait()
                    } else if call == 2 {
                        await secondStarted.open()
                        await releaseSecond.wait()
                    }
                },
                onNeedsFrame: {}
            )
        }
        defer { Task { @MainActor in playback.close() } }

        // Start prepare #1.
        _ = await playback.tick()
        await firstStarted.wait()
        let pending1 = await MainActor.run { playback.stats.pendingPrepareCount }
        XCTAssertEqual(pending1, 1)

        // Cancel prepare #1 by failing the source, then immediately recover so prepare #2 starts.
        await MainActor.run {
            playback.updateSource(path: "assets/clip.mp4", bytes: nil, failed: true)
            playback.updateSource(path: "assets/clip.mp4", bytes: clipBytes, failed: false)
        }
        _ = await playback.tick()
        await secondStarted.wait()

        // Allow superseded prepare #1 to finish its MainActor.run while prepare #2 is still running.
        await releaseFirst.open()
        try await Task.sleep(nanoseconds: 60_000_000)

        let pendingWhileSecondRunning = await MainActor.run { playback.stats.pendingPrepareCount }
        XCTAssertEqual(pendingWhileSecondRunning, 1,
                       "cancelled prepare #1 cleared replacement prepare #2 from pendingPrepareCount")

        // Now release prepare #2 and verify it completes cleanly and plays frames.
        await releaseSecond.open()
        let deadline = Date().addingTimeInterval(6)
        var played = false
        while Date() < deadline {
            _ = await playback.tick()
            let stats = await MainActor.run { playback.stats }
            if stats.activeDecoderCount == 1 && stats.deliveredFrames > 0 {
                played = true
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(played, "replacement prepare #2 did not produce a playing decoder")
        let activeFiles = await MainActor.run { playback.stats.activeTempFileURLs }
        XCTAssertEqual(activeFiles.count, 1, "expected only prepare #2's temp file to remain")
        await MainActor.run { playback.close() }
        for file in activeFiles {
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
    }

    /// A video whose initial byte fetch fails shows its poster without latching
    /// terminal runtime state 7; when a subsequent `refreshAssets()` delivers
    /// valid bytes, the video prepares, decodes, and presents live frames.
    func testFailedVideoFetchRecoversAndPlaysWhenRetriedBytesArrive() async throws {
        let posterBytes = try VideoFolder.posterBytes()
        let clipBytes = try VideoFolder.clipBytes()
        let source = RetryableByteSource(files: ["assets/poster.png": posterBytes])
        let run = try VideoRun(bytes: source)
        do {
            await run.edge.start(event: "opened", now: run.now)
            let screen = try await run.openSizedScreen()

            // Initial fetch failed: poster renders, zero decoders, loop settles idle.
            await run.edge.frame(elapsedSeconds: Self.tick, now: run.now)
            run.now += 16
            let idleFrame = await run.edge.frame(elapsedSeconds: Self.tick, now: run.now)
            let failedStats = await run.edge.videoStats()
            XCTAssertFalse(failedStats.failedAssetIDs.isEmpty)
            XCTAssertEqual(failedStats.activeDecoderCount, 0)
            XCTAssertFalse(idleFrame.keepGoing)
            let posterLook = try await run.render(screen, name: "retry-poster")
            Self.assertNear(posterLook.color(at: CGPoint(x: 120, y: 70)), Self.posterGreen,
                            message: "poster must render while video fetch is failed")

            // Retry with valid bytes: the occurrence must recover and play live frames.
            source.setFile(clipBytes, for: "assets/clip.mp4")
            await run.edge.refreshAssets()
            await run.edge.assetsAnswered()

            let recovered = try await run.stepUntil("retried video recovers and presents live frames") { stats in
                stats.failedAssetIDs.isEmpty && stats.activeDecoderCount == 1 && stats.deliveredFrames > 0
            }
            XCTAssertTrue(recovered.failedAssetIDs.isEmpty)
            let liveLook = try await run.render(screen, name: "retry-live")
            let liveColor = liveLook.color(at: CGPoint(x: 120, y: 70))
            XCTAssertTrue(Self.isRedOrBlue(liveColor),
                          "expected red or blue live video after retry, got #\(String(format: "%06x", liveColor))")
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// When a resource-blocked host's display loop rests because another owner
    /// holds the sole pool slot, releasing that other owner's capacity wakes
    /// the blocked host via `onNeedsFrame` so it retries admission and plays.
    func testResourceBlockedHostWakesAndPlaysWhenPoolCapacityFrees() async throws {
        let harness = try await DirectVideoRuntime.open()
        defer { Task { try? await harness.runtime.close() } }

        let singleSlotPool = await MainActor.run {
            ExperienceVideoDecoderPool(budget: {
                NuxieNativeVideoDecoderBudget(
                    maxPlayers: 1,
                    managedPlayers: 1,
                    hardwarePlayers: 0,
                    managedPixelsPerSecond: 3840 * 2160 * 61,
                    softwarePixelsPerSecond: 0
                )
            })
        }
        let otherOwner = UUID()
        try await MainActor.run {
            let admitted = try singleSlotPool.update(
                owner: otherOwner,
                requests: [1: ExperienceVideoDecoderPool.Request(pixelsPerSecond: 64 * 32 * 30, priority: 100, visible: true)]
            )
            XCTAssertEqual(admitted, [1])
        }

        let wakeCounter = AtomicCounter()
        let clipBytes = try VideoFolder.clipBytes()
        let playback = await MainActor.run {
            PrimerMachineVideoPlayback(
                runtime: harness.runtime,
                sources: [PrimerMachineVideoSource(assetID: harness.videoAssetID, path: "assets/clip.mp4", bytes: clipBytes)],
                viewport: CGRect(origin: .zero, size: Look.size),
                decoderPool: singleSlotPool,
                onNeedsFrame: { _ = wakeCounter.increment() }
            )
        }
        defer { Task { @MainActor in playback.close() } }

        // Wait until prepare completes and the occurrence settles as resource-blocked + idle.
        let blockDeadline = Date().addingTimeInterval(6)
        var blockedIdle = false
        while Date() < blockDeadline {
            let active = await playback.tick()
            let stats = await MainActor.run { playback.stats }
            if stats.pendingPrepareCount == 0 && stats.resourceBlockedCount == 1 && !active {
                blockedIdle = true
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(blockedIdle, "host never settled into resource-blocked idle state")

        // Reset wake counter, then release the other owner's pool slot.
        wakeCounter.reset()
        await MainActor.run {
            singleSlotPool.remove(owner: otherOwner)
        }
        XCTAssertGreaterThanOrEqual(wakeCounter.value, 1,
                                    "freeing pool capacity did not wake the resource-blocked host")

        // Tick on the woken host and verify it acquires the slot and delivers live frames.
        let resumeDeadline = Date().addingTimeInterval(6)
        var resumed = false
        while Date() < resumeDeadline {
            _ = await playback.tick()
            let stats = await MainActor.run { playback.stats }
            if stats.resourceBlockedCount == 0 && stats.activeDecoderCount == 1 && stats.deliveredFrames > 0 {
                resumed = true
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(resumed, "woken host did not acquire freed slot and start playing")
    }

    /// Unmuting while a playing video is paused for a seek (`player.rate == 0`)
    /// must reacquire `ExperienceVideoAudioSession` on seek completion, and an
    /// activation failure on seek resume must pause playback and send
    /// `observation: 5` (`PlayBlocked`) to the runtime.
    func testSeekResumeReacquiresAudioSessionAndHandlesActivationFailure() async throws {
        let harness = try await DirectVideoRuntime.open()
        defer { Task { try? await harness.runtime.close() } }

        final class AudioRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var events: [Bool] = []
            private var failNextAudible = false

            func record(audible: Bool) throws {
                let shouldFail = lock.withLock { () -> Bool in
                    events.append(audible)
                    if audible && failNextAudible {
                        failNextAudible = false
                        return true
                    }
                    return false
                }
                if shouldFail {
                    throw NSError(domain: "AudioSessionTest", code: 1)
                }
            }

            func setFailNextAudible(_ value: Bool) {
                lock.withLock { failNextAudible = value }
            }

            func resetEvents() {
                lock.withLock { events.removeAll() }
            }

            var recordedEvents: [Bool] {
                lock.withLock { events }
            }
        }

        let recorder = AudioRecorder()
        let clipBytes = try VideoFolder.clipBytes()
        let playback = await MainActor.run {
            PrimerMachineVideoPlayback(
                runtime: harness.runtime,
                sources: [PrimerMachineVideoSource(assetID: harness.videoAssetID, path: "assets/clip.mp4", bytes: clipBytes)],
                viewport: CGRect(origin: .zero, size: Look.size),
                decoderPool: ExperienceVideoDecoderPool(budget: { ExperienceVideoDecoderPool.productionBudget }),
                audioSessionUpdater: { _, _, audible in
                    try recorder.record(audible: audible)
                },
                onNeedsFrame: {}
            )
        }
        defer { Task { @MainActor in playback.close() } }

        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            _ = await playback.tick()
            let stats = await MainActor.run { playback.stats }
            if stats.activeDecoderCount == 1 && stats.deliveredFrames > 0 {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let occurrences = try await harness.runtime.videos()
        let occurrence = try XCTUnwrap(occurrences.first)

        // Part A: seek (pausing AVPlayer so rate == 0) + unmute while seeking.
        // Volume action sees rate == 0 (audible == false); seek completion must
        // reacquire audio session with audible == true before resuming playback.
        recorder.resetEvents()
        await playback.applyActionsForTesting(
            [
                NuxieNativeVideoAction(kind: 2, value: 0.2, generation: occurrence.generation),
                NuxieNativeVideoAction(kind: 4, value: 1.0, generation: occurrence.generation),
            ],
            componentID: occurrence.componentID
        )
        let seekADeadline = Date().addingTimeInterval(5)
        while Date() < seekADeadline {
            let seeking = await MainActor.run { playback.decoderIsSeekingForTesting(componentID: occurrence.componentID) }
            if seeking == false { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let rateAfterSeekA = await MainActor.run { playback.decoderRateForTesting(componentID: occurrence.componentID) }
        XCTAssertEqual(recorder.recordedEvents.last, true,
                       "seek completion did not reacquire audio session with audible=true: \(recorder.recordedEvents)")
        XCTAssertGreaterThan(rateAfterSeekA ?? 0, 0, "decoder did not resume playing after seek")

        // Part B: audio session activation throws on seek resume -> must stay
        // paused, clear audible state, and report observation 5 (PlayBlocked -> state 3 Paused).
        recorder.resetEvents()
        recorder.setFailNextAudible(true)
        await playback.applyActionsForTesting(
            [NuxieNativeVideoAction(kind: 2, value: 0.1, generation: occurrence.generation)],
            componentID: occurrence.componentID
        )
        let seekBDeadline = Date().addingTimeInterval(5)
        while Date() < seekBDeadline {
            let seeking = await MainActor.run { playback.decoderIsSeekingForTesting(componentID: occurrence.componentID) }
            let events = recorder.recordedEvents
            if seeking == false && events.count >= 2 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let rateAfterSeekB = await MainActor.run { playback.decoderRateForTesting(componentID: occurrence.componentID) }
        XCTAssertEqual(rateAfterSeekB, 0, "decoder must stay paused when audio session activation fails on seek resume")
        XCTAssertEqual(recorder.recordedEvents, [true, false],
                       "expected audible activation attempt followed by audible=false rollback")
        let updatedOccurrences = try await harness.runtime.videos()
        let updated = try XCTUnwrap(updatedOccurrences.first)
        XCTAssertEqual(updated.state, 3, "expected runtime state 3 (Paused) after PlayBlocked observation")

        // Part C (Finding 2 / P2): a subsequent seek while paused after
        // audio activation failure must NOT auto-resume playback without a
        // fresh `play` command (decoder.wantsPlay must have been cleared).
        recorder.resetEvents()
        await playback.applyActionsForTesting(
            [NuxieNativeVideoAction(kind: 2, value: 0.25, generation: updated.generation)],
            componentID: updated.componentID
        )
        let seekCDeadline = Date().addingTimeInterval(5)
        while Date() < seekCDeadline {
            let seeking = await MainActor.run { playback.decoderIsSeekingForTesting(componentID: updated.componentID) }
            if seeking == false { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let rateAfterSeekC = await MainActor.run { playback.decoderRateForTesting(componentID: updated.componentID) }
        XCTAssertEqual(rateAfterSeekC, 0,
                       "subsequent seek after PlayBlocked must stay paused without a play command")
        XCTAssertTrue(recorder.recordedEvents.isEmpty,
                      "subsequent seek while paused must not reactivate audio session: \(recorder.recordedEvents)")

        // Part D (Finding 2 / P2): audio activation failure during `volume`
        // (unmuting while playing) must ALSO clear `wantsPlay` so a later seek
        // stays paused.
        recorder.resetEvents()
        await playback.applyActionsForTesting(
            [
                NuxieNativeVideoAction(kind: 4, value: 0.0, generation: updated.generation),
                NuxieNativeVideoAction(kind: 0, value: 0.0, generation: updated.generation),
            ],
            componentID: updated.componentID
        )
        let rateMutedPlay = await MainActor.run { playback.decoderRateForTesting(componentID: updated.componentID) }
        XCTAssertGreaterThan(rateMutedPlay ?? 0, 0, "expected muted playback to resume after explicit play")

        recorder.resetEvents()
        recorder.setFailNextAudible(true)
        await playback.applyActionsForTesting(
            [NuxieNativeVideoAction(kind: 4, value: 1.0, generation: updated.generation)],
            componentID: updated.componentID
        )
        let rateAfterVolumeFail = await MainActor.run { playback.decoderRateForTesting(componentID: updated.componentID) }
        XCTAssertEqual(rateAfterVolumeFail, 0, "decoder must pause when unmuting fails audio activation")
        XCTAssertEqual(recorder.recordedEvents, [true, false])

        recorder.resetEvents()
        await playback.applyActionsForTesting(
            [NuxieNativeVideoAction(kind: 2, value: 0.15, generation: updated.generation)],
            componentID: updated.componentID
        )
        let seekDDeadline = Date().addingTimeInterval(5)
        while Date() < seekDDeadline {
            let seeking = await MainActor.run { playback.decoderIsSeekingForTesting(componentID: updated.componentID) }
            if seeking == false { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let rateAfterSeekD = await MainActor.run { playback.decoderRateForTesting(componentID: updated.componentID) }
        XCTAssertEqual(rateAfterSeekD, 0,
                       "subsequent seek after volume-triggered PlayBlocked must stay paused")
        XCTAssertTrue(recorder.recordedEvents.isEmpty,
                      "subsequent seek after volume-triggered PlayBlocked must not reactivate audio")
    }

    /// If the final `runtime.videos()` refresh in `admit()` throws after
    /// `decoderPool.update(...)` granted reservations, `admit()` must withdraw
    /// both unowned claims AND unowned demand entries from `ExperienceVideoDecoderPool`
    /// so a lower-priority sibling host in a 1-slot pool is notified and can
    /// immediately claim the freed slot without starvation.
    func testAdmitRollsBackUnusedPoolAdmissionsWhenFinalVideosQueryThrows() async throws {
        let harness = try await DirectVideoRuntime.open()
        defer { Task { try? await harness.runtime.close() } }

        let singleSlotPool = await MainActor.run {
            ExperienceVideoDecoderPool(budget: {
                NuxieNativeVideoDecoderBudget(
                    maxPlayers: 1,
                    managedPlayers: 1,
                    hardwarePlayers: 0,
                    managedPixelsPerSecond: 3840 * 2160 * 61,
                    softwarePixelsPerSecond: 0
                )
            })
        }
        let siblingOwner = UUID()
        let siblingWakeCount = AtomicCounter()
        await MainActor.run {
            singleSlotPool.setCapacityListener(owner: siblingOwner) {
                _ = siblingWakeCount.increment()
            }
        }
        defer { Task { @MainActor in singleSlotPool.remove(owner: siblingOwner) } }

        let clipBytes = try VideoFolder.clipBytes()
        let prepareEntered = AsyncGate()
        let allowPrepareFinish = AsyncGate()
        let shouldCloseRuntime = AtomicCounter()
        let sawAdmissionBeforeThrow = AtomicCounter()

        let playback = await MainActor.run {
            PrimerMachineVideoPlayback(
                runtime: harness.runtime,
                sources: [PrimerMachineVideoSource(assetID: harness.videoAssetID, path: "assets/clip.mp4", bytes: clipBytes)],
                viewport: CGRect(origin: .zero, size: Look.size),
                decoderPool: singleSlotPool,
                prepareHook: { _ in
                    await prepareEntered.open()
                    await allowPrepareFinish.wait()
                },
                postAdmitHook: { [weak singleSlotPool] in
                    guard shouldCloseRuntime.value > 0 else { return }
                    if let pool = singleSlotPool, pool.totalClaimCount == 1 {
                        _ = sawAdmissionBeforeThrow.increment()
                    }
                    // Closing the runtime causes the immediately following
                    // `try await runtime.videos()` in `admit()` to throw.
                    try? await harness.runtime.close()
                },
                onNeedsFrame: {}
            )
        }
        defer { Task { @MainActor in playback.close() } }

        // Tick 1 starts async prepare while held behind `prepareHook` so prepare
        // cannot race ahead of arming `shouldCloseRuntime`.
        _ = await playback.tick()
        await prepareEntered.wait()
        await allowPrepareFinish.open()
        let prepareDeadline = Date().addingTimeInterval(6)
        while Date() < prepareDeadline {
            let pending = await MainActor.run { playback.stats.pendingPrepareCount }
            if pending == 0 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        // Arm the post-admit hook and tick: 1-slot pool admits Owner A, then
        // runtime closes right before `try await runtime.videos()` in `admit()`.
        _ = shouldCloseRuntime.increment()
        siblingWakeCount.reset()
        let active = await playback.tick()
        XCTAssertFalse(active)
        XCTAssertEqual(sawAdmissionBeforeThrow.value, 1,
                       "expected pool to grant an admission before runtime.videos() threw")

        let afterThrow = await MainActor.run {
            (
                activeDecoders: playback.stats.activeDecoderCount,
                ownerClaims: singleSlotPool.claimCount(for: playback.decoderOwner),
                ownerEntries: singleSlotPool.entryCount(for: playback.decoderOwner),
                totalClaims: singleSlotPool.totalClaimCount
            )
        }
        XCTAssertEqual(afterThrow.activeDecoders, 0)
        XCTAssertEqual(afterThrow.ownerClaims, 0, "admit() throw leaked owner pool claim")
        XCTAssertEqual(afterThrow.ownerEntries, 0, "admit() throw left stale demand entry in pool")
        XCTAssertEqual(afterThrow.totalClaims, 0, "admit() throw leaked total pool claims")
        XCTAssertGreaterThanOrEqual(siblingWakeCount.value, 1,
                                    "rolling back leaked pool claim must notify waiting sibling hosts")

        // Prove a lower-priority sibling host is NOT starved by a stale entry
        // and immediately acquires the sole slot in the 1-slot pool.
        let siblingAdmitted = try await MainActor.run {
            try singleSlotPool.update(
                owner: siblingOwner,
                requests: [1: ExperienceVideoDecoderPool.Request(pixelsPerSecond: 64 * 32 * 30, priority: 0, visible: true)]
            )
        }
        XCTAssertEqual(siblingAdmitted, [1],
                       "sibling host was starved by leftover demand entry after aborted admit()")
    }

    /// When audio activation fails inside a drained action batch:
    /// 1) A trailing `Play` action in the same batch must NOT override
    ///    `handleAudioActivationBlocked` and resume playback while runtime is `Paused`.
    /// 2) Non-play actions drained during `handleAudioActivationBlocked`'s
    ///    `videoStep(observation: 5)` (such as a queued `Reenter`/`Seek`) must
    ///    still be applied instead of discarded.
    func testAudioActivationBlockedDrainsQueuedActionsAndSuppressesTrailingPlayInBatch() async throws {
        let harness = try await DirectVideoRuntime.open()
        defer { Task { try? await harness.runtime.close() } }

        final class AudioRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var events: [Bool] = []
            private var failNextAudible = false

            func record(audible: Bool) throws {
                let shouldFail = lock.withLock { () -> Bool in
                    events.append(audible)
                    if audible && failNextAudible {
                        failNextAudible = false
                        return true
                    }
                    return false
                }
                if shouldFail {
                    throw NSError(domain: "AudioSessionTest", code: 2)
                }
            }

            func setFailNextAudible(_ value: Bool) {
                lock.withLock { failNextAudible = value }
            }

            func resetEvents() {
                lock.withLock { events.removeAll() }
            }

            var recordedEvents: [Bool] {
                lock.withLock { events }
            }
        }

        let recorder = AudioRecorder()
        let clipBytes = try VideoFolder.clipBytes()
        let playback = await MainActor.run {
            PrimerMachineVideoPlayback(
                runtime: harness.runtime,
                sources: [PrimerMachineVideoSource(assetID: harness.videoAssetID, path: "assets/clip.mp4", bytes: clipBytes)],
                viewport: CGRect(origin: .zero, size: Look.size),
                decoderPool: ExperienceVideoDecoderPool(budget: { ExperienceVideoDecoderPool.productionBudget }),
                audioSessionUpdater: { _, _, audible in
                    try recorder.record(audible: audible)
                },
                onNeedsFrame: {}
            )
        }
        defer { Task { @MainActor in playback.close() } }

        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            _ = await playback.tick()
            let stats = await MainActor.run { playback.stats }
            if stats.activeDecoderCount == 1 && stats.deliveredFrames > 0 {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let initialVideos = try await harness.runtime.videos()
        let occ = try XCTUnwrap(initialVideos.first)

        // Part A: `[Volume(1.0), Play]` in one batch where `Volume` fails audio
        // activation once. Even though a second audible attempt would succeed,
        // the trailing `Play` in the same batch must be skipped.
        recorder.resetEvents()
        recorder.setFailNextAudible(true)
        await playback.applyActionsForTesting(
            [
                NuxieNativeVideoAction(kind: 4, value: 1.0, generation: occ.generation),
                NuxieNativeVideoAction(kind: 0, value: 0.0, generation: occ.generation),
            ],
            componentID: occ.componentID
        )
        let rateAfterBatch = await MainActor.run { playback.decoderRateForTesting(componentID: occ.componentID) }
        XCTAssertEqual(rateAfterBatch, 0,
                       "trailing Play in the same batch overrode audio activation failure")
        XCTAssertEqual(recorder.recordedEvents, [true, false],
                       "trailing Play must not retry audio activation: \(recorder.recordedEvents)")
        let partAVideos = try await harness.runtime.videos()
        let afterPartA = try XCTUnwrap(partAVideos.first)
        XCTAssertEqual(afterPartA.state, 3, "expected runtime state 3 (Paused)")

        // Part B: resume muted playback, then queue `Command::Reenter` (kind 7,
        // which enqueues a `Seek(0.0)` with generation + 1) BEFORE triggering
        // audio activation failure on `Volume(1.0)`. `handleAudioActivationBlocked`'s
        // `videoStep(observation: 5)` drains that `Seek`, which must be applied
        // (updating decoder generation) while staying paused.
        recorder.resetEvents()
        await playback.applyActionsForTesting(
            [
                NuxieNativeVideoAction(kind: 4, value: 0.0, generation: afterPartA.generation),
                NuxieNativeVideoAction(kind: 0, value: 0.0, generation: afterPartA.generation),
            ],
            componentID: afterPartA.componentID
        )
        let rateMuted = await MainActor.run { playback.decoderRateForTesting(componentID: afterPartA.componentID) }
        XCTAssertGreaterThan(rateMuted ?? 0, 0)

        let genBeforeReenter = afterPartA.generation
        try await harness.runtime.videoCommand(componentID: afterPartA.componentID, kind: 7, value: 0)

        recorder.resetEvents()
        recorder.setFailNextAudible(true)
        await playback.applyActionsForTesting(
            [NuxieNativeVideoAction(kind: 4, value: 1.0, generation: genBeforeReenter)],
            componentID: afterPartA.componentID
        )

        let seekDeadline = Date().addingTimeInterval(5)
        while Date() < seekDeadline {
            let seeking = await MainActor.run { playback.decoderIsSeekingForTesting(componentID: afterPartA.componentID) }
            if seeking == false { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let decoderGenAfter = await MainActor.run { playback.decoderGenerationForTesting(componentID: afterPartA.componentID) }
        let rateAfterDrain = await MainActor.run { playback.decoderRateForTesting(componentID: afterPartA.componentID) }
        let partBVideos = try await harness.runtime.videos()
        let runtimeAfterPartB = try XCTUnwrap(partBVideos.first)
        XCTAssertEqual(decoderGenAfter, genBeforeReenter + 1,
                       "queued Seek drained during handleAudioActivationBlocked was discarded")
        XCTAssertEqual(runtimeAfterPartB.generation, genBeforeReenter + 1)
        XCTAssertEqual(rateAfterDrain, 0, "drained Seek must stay paused after audio block")
        XCTAssertEqual(runtimeAfterPartB.state, 3,
                       "runtime must remain Paused (state 3) after drained Seek on audio block")

        // Part C: already-playing muted decoder at generation `g` while runtime
        // has already advanced to `g + 1` (`wants_play == true`) and emitted
        // `[Volume(1.0, gen: g), Seek(0.0, gen: g + 1), Play(gen: g + 1)]`.
        // `Volume(1.0)` fails audio activation while `decoder.generation == g`
        // (so `PlayBlocked(g)` is ignored by the runtime at `g + 1`). When
        // outer `Seek(g + 1)` advances `decoder.generation`, the host must
        // re-send `PlayBlocked(g + 1)` before suppressing trailing `Play`,
        // leaving both runtime (`state == 3`, `wants_play == false`) and
        // decoder (`rate == 0`) synchronized.
        let genBeforePartC = runtimeAfterPartB.generation
        recorder.resetEvents()
        await playback.applyActionsForTesting(
            [
                NuxieNativeVideoAction(kind: 4, value: 0.0, generation: genBeforePartC),
                NuxieNativeVideoAction(kind: 0, value: 0.0, generation: genBeforePartC),
            ],
            componentID: runtimeAfterPartB.componentID
        )
        let rateMutedPartC = await MainActor.run {
            playback.decoderRateForTesting(componentID: runtimeAfterPartB.componentID)
        }
        XCTAssertGreaterThan(rateMutedPartC ?? 0, 0)

        try await harness.runtime.videoCommand(componentID: runtimeAfterPartB.componentID, kind: 7, value: 0)
        _ = try await harness.runtime.videoStep(
            componentID: runtimeAfterPartB.componentID,
            observation: 0,
            generation: genBeforePartC
        )
        let prePartCVideos = try await harness.runtime.videos()
        let runtimePrePartC = try XCTUnwrap(prePartCVideos.first)
        XCTAssertEqual(runtimePrePartC.generation, genBeforePartC + 1)
        XCTAssertEqual(runtimePrePartC.state, 4, "expected runtime Seeking (state 4) with wants_play=true before outer batch")

        recorder.resetEvents()
        recorder.setFailNextAudible(true)
        await playback.applyActionsForTesting(
            [
                NuxieNativeVideoAction(kind: 4, value: 1.0, generation: genBeforePartC),
                NuxieNativeVideoAction(kind: 2, value: 0.0, generation: genBeforePartC + 1),
                NuxieNativeVideoAction(kind: 0, value: 0.0, generation: genBeforePartC + 1),
            ],
            componentID: runtimeAfterPartB.componentID
        )

        let partCSeekDeadline = Date().addingTimeInterval(5)
        while Date() < partCSeekDeadline {
            let seeking = await MainActor.run {
                playback.decoderIsSeekingForTesting(componentID: runtimeAfterPartB.componentID)
            }
            if seeking == false { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        let decoderGenPartC = await MainActor.run {
            playback.decoderGenerationForTesting(componentID: runtimeAfterPartB.componentID)
        }
        let ratePartC = await MainActor.run {
            playback.decoderRateForTesting(componentID: runtimeAfterPartB.componentID)
        }
        let partCVideos = try await harness.runtime.videos()
        let runtimeAfterPartC = try XCTUnwrap(partCVideos.first)
        XCTAssertEqual(decoderGenPartC, genBeforePartC + 1)
        XCTAssertEqual(ratePartC, 0, "decoder must stay paused after outer [Volume, Seek(g+1), Play]")
        XCTAssertEqual(recorder.recordedEvents, [true, false],
                       "trailing Play after outer Seek must not retry audio activation: \(recorder.recordedEvents)")
        XCTAssertEqual(runtimeAfterPartC.generation, genBeforePartC + 1)
        XCTAssertEqual(runtimeAfterPartC.state, 3,
                       "runtime must synchronize to Paused (state 3) via PlayBlocked(g+1)")

        let postSeekActions = try await harness.runtime.videoStep(
            componentID: runtimeAfterPartC.componentID,
            observation: 0,
            generation: runtimeAfterPartC.generation
        )
        XCTAssertFalse(postSeekActions.contains(where: { $0.kind == 0 }),
                       "runtime must have wants_play=false after PlayBlocked(g+1): \(postSeekActions)")
    }

    /// `ExperienceVideoDecoderPool.update` must be atomic when allocation
    /// throws: no partial demand entries are left behind to starve sibling
    /// hosts, and an existing owner's prior entries remain intact.
    func testDecoderPoolUpdateIsAtomicWhenAllocatorThrows() async throws {
        struct SyntheticAllocatorFailure: Error {}

        final class AllocatorToggle: @unchecked Sendable {
            private let lock = NSLock()
            private var shouldThrow = false
            func set(_ value: Bool) { lock.withLock { shouldThrow = value } }
            var fails: Bool { lock.withLock { shouldThrow } }
        }

        let toggle = AllocatorToggle()
        let singleSlotBudget = NuxieNativeVideoDecoderBudget(
            maxPlayers: 1,
            managedPlayers: 1,
            hardwarePlayers: 0,
            managedPixelsPerSecond: 3840 * 2160 * 61,
            softwarePixelsPerSecond: 0
        )
        let pool = await MainActor.run {
            ExperienceVideoDecoderPool(
                budget: { singleSlotBudget },
                allocator: { requests, budget in
                    if toggle.fails {
                        throw SyntheticAllocatorFailure()
                    }
                    return try NuxieNativeRuntime.allocateVideoDecoders(requests, budget: budget)
                }
            )
        }

        let ownerA = UUID()
        let ownerB = UUID()
        let highPriority = ExperienceVideoDecoderPool.Request(
            pixelsPerSecond: 64 * 32 * 30,
            priority: 10,
            visible: true
        )
        let lowPriority = ExperienceVideoDecoderPool.Request(
            pixelsPerSecond: 64 * 32 * 30,
            priority: 0,
            visible: true
        )

        // 1) A throwing update for a new owner leaves zero entries/claims so a
        // lower-priority sibling host is not starved.
        toggle.set(true)
        await MainActor.run {
            do {
                _ = try pool.update(owner: ownerA, requests: [1: highPriority])
                XCTFail("expected pool.update to throw")
            } catch {}
            XCTAssertEqual(pool.entryCount(for: ownerA), 0, "throwing update leaked demand entry")
            XCTAssertEqual(pool.claimCount(for: ownerA), 0, "throwing update leaked claim")
            XCTAssertEqual(pool.totalClaimCount, 0)
        }

        toggle.set(false)
        let siblingAdmitted = try await MainActor.run {
            try pool.update(owner: ownerB, requests: [1: lowPriority])
        }
        XCTAssertEqual(siblingAdmitted, [1],
                       "sibling host was starved by leftover entry after throwing update()")

        // 2) A throwing update for an existing owner restores its prior entries.
        toggle.set(true)
        await MainActor.run {
            do {
                _ = try pool.update(owner: ownerB, requests: [2: lowPriority, 3: lowPriority])
                XCTFail("expected pool.update to throw")
            } catch {}
            XCTAssertEqual(pool.entryCount(for: ownerB), 1,
                           "throwing update must restore existing owner's prior entries")
            XCTAssertEqual(pool.claimCount(for: ownerB), 1)
        }

        toggle.set(false)
        let retained = try await MainActor.run {
            try pool.update(owner: ownerB, requests: [1: lowPriority])
        }
        XCTAssertEqual(retained, [1], "existing claim must stay intact after rolled-back update")
    }

    /// A video track with a 90° clockwise `preferredTransform` (64×32 raw
    /// left=red / right=blue rotated to 32×64 portrait top=red / bottom=blue)
    /// must present an oriented 32×64 pixel buffer with red on top and blue on
    /// the bottom, not sideways.
    func testRotatedTrackAppliesPreferredTransformBeforePresenting() async throws {
        let rotatedMP4 = try await RotatedVideoBuilder.make90DegreeClockwiseLeftRedRightBlueMP4()
        let posterBytes = try VideoFolder.posterBytes()
        let rotatedMain = """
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
              PlayerPage  presentation="cover"

        component PlayerPage
          view
            column width="100%" height="100%" padding=20 background-color=#0d1214
              video "assets/clip.mp4" poster="assets/poster.png" autoplay=true muted=true loop=true fit="fill" width=200 height=200
        """
        let plan = PrimerMachinePlanSource(
            files: [PrimerMachineSourceFile(path: "main.pr", text: rotatedMain)],
            assets: [
                PrimerMachineAsset(path: "assets/poster.png", kind: .picture(width: 64, height: 32),
                                  byteCount: UInt64(posterBytes.count)),
                PrimerMachineAsset(path: "assets/clip.mp4", kind: .video(width: 64, height: 128),
                                  byteCount: UInt64(rotatedMP4.count)),
            ],
            root: "main",
            app: "app",
            experience: "rotated-cinema",
            version: 1
        )
        let source = StaticByteSource(files: [
            "assets/poster.png": posterBytes,
            "assets/clip.mp4": rotatedMP4,
        ])
        let run = try VideoRun(plan: plan, bytes: source)
        do {
            await run.edge.start(event: "opened", now: run.now)
            let screen = try await run.openSizedScreen()
            let stats = try await run.stepUntil("rotated video presents oriented frame") { stats in
                stats.deliveredFrames > 0 && stats.lastPresentedPixelSize != nil
            }
            XCTAssertEqual(stats.lastPresentedPixelSize, CGSize(width: 64, height: 128),
                           "expected 90°-rotated 64x128 display dimensions, got \(String(describing: stats.lastPresentedPixelSize))")

            let look = try await run.render(screen, name: "rotated-90-cw")
            // Video box is width=200 height=200 inside padded column (x starts at 20 or centered around 195).
            // x=120 sits inside both flex-start (20..220) and centered (95..295); y=20..220.
            // 90° clockwise rotates left=red -> top=red, right=blue -> bottom=blue.
            let topColor = look.color(at: CGPoint(x: 120, y: 60))
            let bottomLeftColor = look.color(at: CGPoint(x: 120, y: 180))
            let bottomRightColor = look.color(at: CGPoint(x: 180, y: 180))
            XCTAssertTrue(Self.isRed(topColor),
                          "expected red at top of rotated frame, got #\(String(format: "%06x", topColor))")
            XCTAssertTrue(Self.isBlue(bottomLeftColor),
                          "expected blue at bottom-left of rotated frame (proving rotation, not raw left/right split), got #\(String(format: "%06x", bottomLeftColor))")
            XCTAssertTrue(Self.isBlue(bottomRightColor),
                          "expected blue at bottom-right of rotated frame, got #\(String(format: "%06x", bottomRightColor))")
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    // MARK: - 7. UNIV-8051 Video Follow-Ups (First-Frame Poster, Ended Rewind, Dynamic Replacement)

    /// When `poster=` is omitted on a paused video (`autoplay=false`), the
    /// video box renders blank/transparent while loading, then decodes and
    /// presents frame 0 once ready even while paused, and settles idle
    /// (`keepGoing == false`) without playing.
    func testPausedVideoWithoutPosterPresentsFrameZeroAndSettlesIdle() async throws {
        let pausedNoPosterMain = """
        routes nav
          player "/"

        event client opened()

        component Cinema
          on opened
            open

          action open
            nav = push(nav, path("player"))

          view
            for e in stack(nav) key=e.id
              PlayerPage  presentation="cover"

        component PlayerPage
          view
            column width="100%" height="100%" padding=20 background-color=#0d1214
              video "assets/clip.mp4" autoplay=false muted=true loop=false fit="fill" width=200 height=100
        """
        let clipBytes = try VideoFolder.clipBytes()
        let assets = [
            PrimerMachineAsset(path: "assets/clip.mp4", kind: .video(width: 64, height: 32),
                              byteCount: UInt64(clipBytes.count)),
        ]
        let plan = try VideoFolder.plan(main: pausedNoPosterMain, assets: assets)
        let run = try VideoRun(plan: plan, bytes: StaticByteSource(files: ["assets/clip.mp4": clipBytes]))
        do {
            await run.edge.start(event: "opened", now: run.now)
            let screen = try await run.openSizedScreen()

            // Before async video preparation finishes, omitted poster renders blank (page background).
            await run.edge.frame(elapsedSeconds: Self.tick, now: run.now)
            let initialLook = try await run.render(screen, name: "paused-no-poster-initial")
            Self.assertNear(initialLook.color(at: CGPoint(x: 120, y: 70)), Self.pageBackground,
                            message: "omitted poster must render blank while loading")

            // Once ready while still paused, frame 0 is presented and the display loop settles idle.
            let deadline = Date().addingTimeInterval(6)
            var settledFrameZero = false
            while Date() < deadline {
                let frame = await run.edge.frame(elapsedSeconds: Self.tick, now: run.now)
                let stats = await run.edge.videoStats()
                if stats.activeDecoderCount == 1 && stats.deliveredFrames >= 1 && !frame.keepGoing {
                    settledFrameZero = true
                    break
                }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTAssertTrue(settledFrameZero, "paused video without poster did not present frame 0 and settle idle")

            let frameZeroLook = try await run.render(screen, name: "paused-no-poster-frame-0")
            let color = frameZeroLook.color(at: CGPoint(x: 120, y: 70))
            XCTAssertTrue(Self.isRedOrBlue(color),
                          "expected frame 0 red/blue pixels when poster is omitted, got #\(String(format: "%06x", color))")
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// When an explicit `poster=` is given on a paused video (`autoplay=false`),
    /// the authored poster stays displayed while paused (`deliveredFrames == 0`)
    /// until playback or a seek begins.
    func testPausedVideoWithExplicitPosterPreservesPosterUntilPlayOrSeek() async throws {
        let harness = try await DirectVideoRuntime.open(autoplay: false, loop: false, includePoster: true)
        defer { Task { try? await harness.runtime.close() } }

        let pool = await MainActor.run {
            ExperienceVideoDecoderPool(budget: { ExperienceVideoDecoderPool.productionBudget })
        }
        let clipBytes = try VideoFolder.clipBytes()
        let playback = await MainActor.run {
            PrimerMachineVideoPlayback(
                runtime: harness.runtime,
                sources: [PrimerMachineVideoSource(assetID: harness.videoAssetID, path: "assets/clip.mp4", bytes: clipBytes)],
                viewport: CGRect(origin: .zero, size: Look.size),
                decoderPool: pool,
                onNeedsFrame: {}
            )
        }
        defer { Task { @MainActor in playback.close() } }

        // Wait until decoder is open and paused ready.
        let readyDeadline = Date().addingTimeInterval(6)
        var settledPaused = false
        while Date() < readyDeadline {
            let active = await playback.tick()
            let stats = await MainActor.run { playback.stats }
            if stats.activeDecoderCount == 1 && !active {
                settledPaused = true
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(settledPaused, "paused video with explicit poster did not settle idle")

        let occurrences = try await harness.runtime.videos()
        let occurrence = try XCTUnwrap(occurrences.first)
        let holdsPoster = await MainActor.run {
            playback.decoderHoldsExplicitPosterForTesting(componentID: occurrence.componentID)
        }
        let pausedStats = await MainActor.run { playback.stats }
        XCTAssertEqual(holdsPoster, true, "explicit poster must remain held while paused before play or seek")
        XCTAssertEqual(pausedStats.deliveredFrames, 0, "must not overwrite explicit poster before play or seek")

        let width = Look.scale * Int(Look.size.width)
        let height = Look.scale * Int(Look.size.height)
        _ = try await harness.runtime.step(elapsedSeconds: 0)
        let (posterPixels, _) = try await Pixels.render(
            harness.runtime, width: width, height: height, scale: Float(Look.scale), capturesSemantics: false
        )
        let posterLook = Look(pixels: posterPixels, nodes: [])
        Self.assertNear(posterLook.color(at: CGPoint(x: 120, y: 70)), Self.posterGreen,
                        message: "explicit poster must remain visible while paused")

        // Trigger a seek: explicit poster hold releases and decoded video frame presents.
        await playback.applyActionsForTesting(
            [NuxieNativeVideoAction(kind: 2, value: 0.1, generation: occurrence.generation)],
            componentID: occurrence.componentID
        )
        let seekDeadline = Date().addingTimeInterval(6)
        var framePresentedAfterSeek = false
        while Date() < seekDeadline {
            _ = await playback.tick()
            let stats = await MainActor.run { playback.stats }
            if stats.deliveredFrames > 0 {
                framePresentedAfterSeek = true
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(framePresentedAfterSeek, "seeking must release explicit poster hold and present frame")
        let holdsAfterSeek = await MainActor.run {
            playback.decoderHoldsExplicitPosterForTesting(componentID: occurrence.componentID)
        }
        XCTAssertEqual(holdsAfterSeek, false)
        _ = try await harness.runtime.step(elapsedSeconds: 0)
        let (seekPixels, _) = try await Pixels.render(
            harness.runtime, width: width, height: height, scale: Float(Look.scale), capturesSemantics: false
        )
        let seekLook = Look(pixels: seekPixels, nodes: [])
        let seekColor = seekLook.color(at: CGPoint(x: 120, y: 70))
        XCTAssertTrue(Self.isRedOrBlue(seekColor),
                      "expected decoded video frame after seek, got #\(String(format: "%06x", seekColor))")
    }

    /// Unpausing an ended video (`play` action while `ended == true`)
    /// automatically rewinds to `0` and replays, delivering fresh frames.
    func testUnpauseAfterEndedRewindsToZeroAndReplays() async throws {
        let harness = try await DirectVideoRuntime.open(autoplay: true, loop: false, includePoster: true)
        defer { Task { try? await harness.runtime.close() } }

        let pool = await MainActor.run {
            ExperienceVideoDecoderPool(budget: { ExperienceVideoDecoderPool.productionBudget })
        }
        let clipBytes = try VideoFolder.clipBytes()
        let playback = await MainActor.run {
            PrimerMachineVideoPlayback(
                runtime: harness.runtime,
                sources: [PrimerMachineVideoSource(assetID: harness.videoAssetID, path: "assets/clip.mp4", bytes: clipBytes)],
                viewport: CGRect(origin: .zero, size: Look.size),
                decoderPool: pool,
                onNeedsFrame: {}
            )
        }
        defer { Task { @MainActor in playback.close() } }

        // Play non-looping clip until it reaches ended state.
        let endDeadline = Date().addingTimeInterval(8)
        var componentID: Int?
        var reachedEnd = false
        while Date() < endDeadline {
            _ = await playback.tick()
            let occurrences = try await harness.runtime.videos()
            if let occ = occurrences.first {
                componentID = occ.componentID
                let isEnded = await MainActor.run { playback.decoderEndedForTesting(componentID: occ.componentID) }
                if isEnded == true {
                    reachedEnd = true
                    break
                }
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(reachedEnd, "non-looping clip did not reach ended state")
        let cid = try XCTUnwrap(componentID)
        let framesAtEnd = await MainActor.run { playback.stats.deliveredFrames }
        let rawGenerationAtEnd = await MainActor.run { playback.decoderGenerationForTesting(componentID: cid) }
        let generationAtEnd = try XCTUnwrap(rawGenerationAtEnd)

        // Issue a bare `play` action (kind: 0) with NO preceding seek: playback
        // must rewind to 0 and replay cleanly.
        await playback.applyActionsForTesting(
            [NuxieNativeVideoAction(kind: 0, value: 0, generation: generationAtEnd)],
            componentID: cid
        )

        let replayDeadline = Date().addingTimeInterval(6)
        var replayed = false
        while Date() < replayDeadline {
            _ = await playback.tick()
            let snapshot = await MainActor.run {
                (
                    ended: playback.decoderEndedForTesting(componentID: cid),
                    rate: playback.decoderRateForTesting(componentID: cid),
                    frames: playback.stats.deliveredFrames
                )
            }
            if snapshot.ended == false && (snapshot.rate ?? 0) > 0 && snapshot.frames > framesAtEnd {
                replayed = true
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(replayed, "unpausing an ended video did not rewind to 0 and replay")
    }

    /// Replacing video bytes via `updateSource` invalidates the live decoder
    /// and temp file, resets playback cleanly to `0`, and presents frames from
    /// the replacement clip without leaking temp files.
    func testUpdateSourceWithReplacementBytesResetsDecoderToZero() async throws {
        let harness = try await DirectVideoRuntime.open(autoplay: true, loop: true, includePoster: true)
        defer { Task { try? await harness.runtime.close() } }

        let pool = await MainActor.run {
            ExperienceVideoDecoderPool(budget: { ExperienceVideoDecoderPool.productionBudget })
        }
        let initialBytes = try VideoFolder.clipBytes()
        let replacementBytes = try await RotatedVideoBuilder.make90DegreeClockwiseLeftRedRightBlueMP4()
        XCTAssertNotEqual(initialBytes, replacementBytes)

        let playback = await MainActor.run {
            PrimerMachineVideoPlayback(
                runtime: harness.runtime,
                sources: [PrimerMachineVideoSource(assetID: harness.videoAssetID, path: "assets/clip.mp4", bytes: initialBytes)],
                viewport: CGRect(origin: .zero, size: Look.size),
                decoderPool: pool,
                onNeedsFrame: {}
            )
        }
        defer { Task { @MainActor in playback.close() } }

        // Wait until initial clip delivers frames.
        let startDeadline = Date().addingTimeInterval(6)
        var initialTempFiles: [URL] = []
        while Date() < startDeadline {
            _ = await playback.tick()
            let stats = await MainActor.run { playback.stats }
            if stats.activeDecoderCount == 1 && stats.deliveredFrames > 0 {
                initialTempFiles = stats.activeTempFileURLs
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(initialTempFiles.count, 1)
        let framesBeforeReplace = await MainActor.run { playback.stats.deliveredFrames }

        // Dynamically replace source bytes for the same path.
        await MainActor.run {
            playback.updateSource(path: "assets/clip.mp4", bytes: replacementBytes, failed: false)
        }
        // Old temp file is cleaned up immediately on replacement.
        for oldFile in initialTempFiles {
            XCTAssertFalse(FileManager.default.fileExists(atPath: oldFile.path),
                           "old temp file leaked after source replacement")
        }

        // Wait until replacement decoder opens and presents rotated 64x128 frames.
        let replaceDeadline = Date().addingTimeInterval(6)
        var replaced = false
        while Date() < replaceDeadline {
            _ = await playback.tick()
            let stats = await MainActor.run { playback.stats }
            if stats.activeDecoderCount == 1
                && stats.deliveredFrames > framesBeforeReplace
                && stats.lastPresentedPixelSize == CGSize(width: 64, height: 128) {
                replaced = true
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(replaced, "replacement video bytes did not reset decoder and present new frames")
    }

    /// Dynamically clearing an explicit `poster=` while paused releases the
    /// poster hold and presents frame 0; dynamically attaching an explicit
    /// `poster=` while paused immediately re-engages `holdsExplicitPoster` (UNIV-8369).
    func testDynamicPosterClearAndAttachWhilePausedUpdatesHoldsExplicitPosterAndFrameZero() async throws {
        let harness = try await DirectVideoRuntime.open(autoplay: false, loop: false, includePoster: true)
        defer { Task { try? await harness.runtime.close() } }

        final class PosterStateBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = true
            var hasPoster: Bool {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }
        let posterState = PosterStateBox()

        let pool = await MainActor.run {
            ExperienceVideoDecoderPool(budget: { ExperienceVideoDecoderPool.productionBudget })
        }
        let clipBytes = try VideoFolder.clipBytes()
        let playback = await MainActor.run {
            PrimerMachineVideoPlayback(
                runtime: harness.runtime,
                sources: [PrimerMachineVideoSource(assetID: harness.videoAssetID, path: "assets/clip.mp4", bytes: clipBytes)],
                viewport: CGRect(origin: .zero, size: Look.size),
                decoderPool: pool,
                explicitPosterResolver: { _ in posterState.hasPoster },
                onNeedsFrame: {}
            )
        }
        defer { Task { @MainActor in playback.close() } }

        // 1. Starts paused with explicit poster -> settles idle with 0 delivered frames.
        let initialDeadline = Date().addingTimeInterval(6)
        var settledWithPoster = false
        while Date() < initialDeadline {
            let active = await playback.tick()
            let stats = await MainActor.run { playback.stats }
            if stats.activeDecoderCount == 1 && !active {
                settledWithPoster = true
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(settledWithPoster, "paused video with explicit poster did not settle idle")
        let occurrences = try await harness.runtime.videos()
        let cid = try XCTUnwrap(occurrences.first?.componentID)
        let holdsInitial = await MainActor.run { playback.decoderHoldsExplicitPosterForTesting(componentID: cid) }
        let framesInitial = await MainActor.run { playback.stats.deliveredFrames }
        XCTAssertEqual(holdsInitial, true)
        XCTAssertEqual(framesInitial, 0)

        // 2. Dynamically clear poster while paused -> frame 0 decodes & presents and settles idle.
        posterState.hasPoster = false
        let clearDeadline = Date().addingTimeInterval(6)
        var presentedAfterClear = false
        while Date() < clearDeadline {
            let active = await playback.tick()
            let stats = await MainActor.run { playback.stats }
            if stats.deliveredFrames >= 1 && !active {
                presentedAfterClear = true
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(presentedAfterClear, "clearing explicit poster while paused did not present frame 0")
        let holdsAfterClear = await MainActor.run { playback.decoderHoldsExplicitPosterForTesting(componentID: cid) }
        XCTAssertEqual(holdsAfterClear, false)

        // 3. Dynamically attach poster while paused -> immediately re-engages holdsExplicitPoster.
        posterState.hasPoster = true
        _ = await playback.tick()
        let holdsAfterAttach = await MainActor.run { playback.decoderHoldsExplicitPosterForTesting(componentID: cid) }
        XCTAssertEqual(holdsAfterAttach, true, "attaching explicit poster while paused must re-engage hold")
    }

    /// If a runtime `poster=` finishes decoding while a paused frame-0 decode
    /// is already in flight, `finishPausedFirstFrame` re-queries
    /// `explicitPosterResolver` and holds off presenting frame 0 so the
    /// explicit poster is never overwritten (UNIV-8369).
    func testLateDecodingPosterArrivingBeforeFrameZeroHoldsOffPresentingFrameZero() async throws {
        let harness = try await DirectVideoRuntime.open(autoplay: false, loop: false, includePoster: true)
        defer { Task { try? await harness.runtime.close() } }

        final class GateBox: @unchecked Sendable {
            private let lock = NSLock()
            private var hasPosterValue = false
            private var hookEntered = false
            private var releaseContinuation: CheckedContinuation<Void, Never>?
            private var released = false

            var hasPoster: Bool {
                get { lock.withLock { hasPosterValue } }
                set { lock.withLock { hasPosterValue = newValue } }
            }

            var didEnterHook: Bool {
                lock.withLock { hookEntered }
            }

            func waitInHook() async {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let alreadyReleased: Bool = lock.withLock {
                        hookEntered = true
                        if released {
                            return true
                        }
                        releaseContinuation = continuation
                        return false
                    }
                    if alreadyReleased {
                        continuation.resume()
                    }
                }
            }

            func release() {
                let cont: CheckedContinuation<Void, Never>? = lock.withLock {
                    released = true
                    let c = releaseContinuation
                    releaseContinuation = nil
                    return c
                }
                cont?.resume()
            }
        }
        let gate = GateBox()

        let pool = await MainActor.run {
            ExperienceVideoDecoderPool(budget: { ExperienceVideoDecoderPool.productionBudget })
        }
        let clipBytes = try VideoFolder.clipBytes()
        let playback = await MainActor.run {
            PrimerMachineVideoPlayback(
                runtime: harness.runtime,
                sources: [PrimerMachineVideoSource(assetID: harness.videoAssetID, path: "assets/clip.mp4", bytes: clipBytes)],
                viewport: CGRect(origin: .zero, size: Look.size),
                decoderPool: pool,
                explicitPosterResolver: { _ in gate.hasPoster },
                pausedFirstFrameDecodeHook: { _ in await gate.waitInHook() },
                onNeedsFrame: {}
            )
        }
        defer {
            gate.release()
            Task { @MainActor in playback.close() }
        }

        // Wait until the paused frame-0 background decode task enters the hook.
        let hookDeadline = Date().addingTimeInterval(6)
        while Date() < hookDeadline && !gate.didEnterHook {
            _ = await playback.tick()
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(gate.didEnterHook, "paused frame-0 decode task did not start")

        // Before frame-0 decode finishes, the late-decoding poster becomes ready.
        gate.hasPoster = true
        gate.release()

        // Wait for the background task to finish and settle idle without overwriting the poster.
        let settleDeadline = Date().addingTimeInterval(6)
        var settled = false
        while Date() < settleDeadline {
            let active = await playback.tick()
            let stats = await MainActor.run { playback.stats }
            if stats.activeDecoderCount == 1 && !active {
                settled = true
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(settled, "decoder did not settle idle after late poster arrived")
        let occurrences = try await harness.runtime.videos()
        let cid = try XCTUnwrap(occurrences.first?.componentID)
        let holdsPoster = await MainActor.run { playback.decoderHoldsExplicitPosterForTesting(componentID: cid) }
        let delivered = await MainActor.run { playback.stats.deliveredFrames }
        XCTAssertEqual(holdsPoster, true, "late-decoding poster must be held")
        XCTAssertEqual(delivered, 0, "in-flight frame-0 decode must not overwrite a late-decoding explicit poster")
    }

    /// Deallocating `PrimerMachineVideoPlayback` without calling `close()`
    /// cancels any in-flight `pausedFirstFrameTask` before deleting temp media
    /// files so `AVAssetImageGenerator` cannot read a deleted temp file (UNIV-8369).
    func testDeinitWithoutCloseCancelsInFlightPausedFirstFrameTask() async throws {
        let harness = try await DirectVideoRuntime.open(autoplay: false, loop: false, includePoster: true)
        defer { Task { try? await harness.runtime.close() } }

        final class CancelProbe: @unchecked Sendable {
            private let lock = NSLock()
            private var entered = false
            private var cancelled = false

            var didEnter: Bool { lock.withLock { entered } }
            var wasCancelled: Bool { lock.withLock { cancelled } }

            func markEntered() { lock.withLock { entered = true } }
            func markCancelled() { lock.withLock { cancelled = true } }
        }
        let probe = CancelProbe()

        let pool = await MainActor.run {
            ExperienceVideoDecoderPool(budget: { ExperienceVideoDecoderPool.productionBudget })
        }
        let clipBytes = try VideoFolder.clipBytes()
        var tempFiles: [URL] = []

        do {
            let playback = await MainActor.run {
                PrimerMachineVideoPlayback(
                    runtime: harness.runtime,
                    sources: [PrimerMachineVideoSource(assetID: harness.videoAssetID, path: "assets/clip.mp4", bytes: clipBytes)],
                    viewport: CGRect(origin: .zero, size: Look.size),
                    decoderPool: pool,
                    explicitPosterResolver: { _ in false },
                    pausedFirstFrameDecodeHook: { _ in
                        probe.markEntered()
                        do {
                            try await Task.sleep(nanoseconds: 30_000_000_000)
                        } catch {
                            if Task.isCancelled {
                                probe.markCancelled()
                            }
                        }
                    },
                    onNeedsFrame: {}
                )
            }

            let hookDeadline = Date().addingTimeInterval(6)
            while Date() < hookDeadline && !probe.didEnter {
                _ = await playback.tick()
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTAssertTrue(probe.didEnter, "paused first-frame task did not start before deinit")
            tempFiles = await MainActor.run { playback.stats.activeTempFileURLs }
            XCTAssertEqual(tempFiles.count, 1)
            // Intentionally drop `playback` without calling `close()`.
        }

        let cancelDeadline = Date().addingTimeInterval(5)
        while Date() < cancelDeadline && !probe.wasCancelled {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(probe.wasCancelled, "deinit without close() must cancel in-flight pausedFirstFrameTask")
        for file in tempFiles {
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path),
                           "temp media file leaked after deinit without close()")
        }
    }

    // MARK: - Helpers

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func isRed(_ rgb: UInt32) -> Bool {
        let r = Int((rgb >> 16) & 0xFF)
        let g = Int((rgb >> 8) & 0xFF)
        let b = Int(rgb & 0xFF)
        return r > 150 && g < 80 && b < 80
    }

    private static func isBlue(_ rgb: UInt32) -> Bool {
        let r = Int((rgb >> 16) & 0xFF)
        let g = Int((rgb >> 8) & 0xFF)
        let b = Int(rgb & 0xFF)
        return b > 150 && r < 80 && g < 80
    }

    private static func isRedOrBlue(_ rgb: UInt32) -> Bool {
        isRed(rgb) || isBlue(rgb)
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

private struct StaticByteSource: PrimerMachineByteSource {
    let files: [String: Data]

    func bytes(for path: String) async throws -> Data {
        guard let data = files[path] else {
            throw PrimerMachineByteSourceFault.noFile(path)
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
        try String(contentsOf: url().appendingPathComponent("main.pr"), encoding: .utf8)
    }

    static func rows() throws -> [PrimerMachineAsset] {
        let clip = try clipBytes()
        let poster = try posterBytes()
        return [
            PrimerMachineAsset(path: "assets/poster.png", kind: .picture(width: 64, height: 32),
                              byteCount: UInt64(poster.count)),
            PrimerMachineAsset(path: "assets/clip.mp4", kind: .video(width: 64, height: 32),
                              byteCount: UInt64(clip.count)),
        ]
    }

    static func plan(main: String? = nil, assets: [PrimerMachineAsset]? = nil) throws -> PrimerMachinePlanSource {
        PrimerMachinePlanSource(
            files: [PrimerMachineSourceFile(path: "main.pr", text: try main ?? Self.main())],
            assets: try assets ?? rows(),
            root: "main",
            app: "app",
            experience: "cinema",
            version: 1
        )
    }
}

private final class VideoRun {
    let edge: PrimerMachineEdge
    let owner = CounterOwner()
    var now: Int64 = 9 * 3_600_000

    init(plan: PrimerMachinePlanSource? = nil, bytes: any PrimerMachineByteSource,
         decoderPool: ExperienceVideoDecoderPool? = nil) throws {
        let owner = self.owner
        let session = try PrimerMachineSession(compiling: try plan ?? VideoFolder.plan())
        edge = PrimerMachineEdge(
            session: session,
            store: PrimerMachineStandInStore(),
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
                   where predicate: (PrimerMachineVideoStats) -> Bool) async throws -> PrimerMachineVideoStats {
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

    func tapButton(named label: String, on shown: PrimerMachineShown, player: NuxieNativeRuntime) async throws {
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
            semanticTaps: [PrimerMachineSemanticTap(captureID: capture.id, nodeID: button.id)],
            on: shown,
            elapsedSeconds: 1.0 / 60.0,
            now: now
        )
    }

    func close() async throws {
        try await edge.close()
    }
}

private final class RetryableByteSource: PrimerMachineByteSource, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: Data]

    init(files: [String: Data]) {
        self.files = files
    }

    func setFile(_ data: Data, for path: String) {
        lock.withLock { files[path] = data }
    }

    func bytes(for path: String) async throws -> Data {
        let data = lock.withLock { files[path] }
        guard let data else {
            throw PrimerMachineByteSourceFault.noFile(path)
        }
        return data
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait(timeoutSeconds: Double = 5.0) async {
        if isOpen { return }
        let gate = self
        let timeoutTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            await gate.open()
        }
        await withCheckedContinuation { continuation in
            if isOpen {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
        timeoutTask.cancel()
    }
}

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    @discardableResult
    func increment() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }

    func reset() {
        lock.withLock { count = 0 }
    }

    var value: Int {
        lock.withLock { count }
    }
}

private struct DirectVideoRuntime {
    let runtime: NuxieNativeRuntime
    let videoAssetID: UInt32

    static func open(autoplay: Bool = true, loop: Bool = true, includePoster: Bool = true) async throws -> DirectVideoRuntime {
        let posterAttr = includePoster ? " poster=\"assets/poster.png\"" : ""
        let unconditionalMain = """
        routes nav
          player "/"

        event client opened()

        component Cinema
          on opened
            open

          action open
            nav = push(nav, path("player"))

          view
            for e in stack(nav) key=e.id
              PlayerPage  presentation="cover"

        component PlayerPage
          view
            column width="100%" height="100%" padding=20 background-color=#0d1214
              video "assets/clip.mp4"\(posterAttr) autoplay=\(autoplay) muted=true loop=\(loop) fit="fill" width=200 height=100
        """
        let session = try PrimerMachineSession(compiling: VideoFolder.plan(main: unconditionalMain))
        _ = try session.start(event: "opened", now: 9 * 3_600_000)
        let presentedShown = try XCTUnwrap(try session.presented().first?.shown,
                                           "start produced no presented screen")
        let artboard = try session.sceneArtboard(for: presentedShown)
        let records = try session.sceneRecords()
        let assets = try session.sceneAssets()
        let posterBytes = try VideoFolder.posterBytes()

        var leases: [ExperienceRuntimeSystemFontCache.Lease] = []
        var external: [Int: Data] = [:]
        var videoAssetID: UInt32?
        for (position, asset) in assets.enumerated() {
            switch asset {
            case .platformFont(let style):
                let lease = try ExperienceRuntimeSystemFontCache.shared.prepare(weight: "400", style: style.rawValue)
                leases.append(lease)
                external[position] = lease.candidate.bytes
            case .picture:
                external[position] = posterBytes
            case .video:
                videoAssetID = UInt32(position)
            case .font, .script, .shader, .model3d:
                break
            }
        }
        let runtime: NuxieNativeRuntime
        do {
            if records.isEmpty {
                let surfaceAssets: [NuxieNativeRuntime.EmptySurfaceAsset] = try assets.enumerated().compactMap { pos, asset in
                    let dims = try session.sceneAssetDimensions(at: pos)
                    switch asset {
                    case .platformFont(let style):
                        guard let bytes = external[pos] else { return nil }
                        return .font(name: style == .italic ? "System Italic" : "System", bytes: bytes)
                    case .picture(let path):
                        guard let bytes = external[pos] else { return nil }
                        return .image(name: path, bytes: bytes, width: Float(dims.width), height: Float(dims.height))
                    case .video(let path):
                        return .video(
                            name: path, bytes: Data(), sourceKey: path, contentType: "",
                            width: Float(dims.width), height: Float(dims.height)
                        )
                    case .font, .script, .shader, .model3d:
                        return nil
                    }
                }
                runtime = try await NuxieNativeRuntime.openEmptySurface(
                    width: Float(Look.size.width),
                    height: Float(Look.size.height),
                    assets: surfaceAssets,
                    artboardIndex: artboard,
                    player: .defaultScene,
                    pixelWidth: UInt32(Look.scale) * UInt32(Look.size.width),
                    pixelHeight: UInt32(Look.scale) * UInt32(Look.size.height)
                )
            } else {
                let expected = try await NuxieNativeRuntime.inspectAssets(bytes: records)
                runtime = try await NuxieNativeRuntime.open(
                    bytes: records,
                    artboardIndex: artboard,
                    player: .defaultScene,
                    pixelWidth: UInt32(Look.scale) * UInt32(Look.size.width),
                    pixelHeight: UInt32(Look.scale) * UInt32(Look.size.height),
                    importMode: .configured(
                        moduleName: "nuxie",
                        expectedAssets: expected,
                        externalAssets: external,
                        videoEnabled: true
                    )
                )
            }
            ExperienceRuntimeSystemFontCache.shared.didImport(leases)
        } catch {
            ExperienceRuntimeSystemFontCache.shared.didFailImport(leases)
            throw error
        }
        let driver = try session.sceneDriver(for: presentedShown, writers: .engine)
        try await runtime.setDriver(driver)
        try await runtime.setLayoutSize(width: Float(Look.size.width), height: Float(Look.size.height))
        _ = try await runtime.resize(
            pixelWidth: UInt32(Look.scale) * UInt32(Look.size.width),
            pixelHeight: UInt32(Look.scale) * UInt32(Look.size.height)
        )
        _ = try await runtime.step(elapsedSeconds: 0)
        let resolvedVideoID = try XCTUnwrap(videoAssetID, "no video asset in views-video")
        return DirectVideoRuntime(runtime: runtime, videoAssetID: resolvedVideoID)
    }
}

private enum RotatedVideoBuilder {
    /// Synthesizes a 64×32 H.264 MP4 whose left half is solid red (`#ff0000`)
    /// and right half is solid blue (`#0000ff`), tagged with a 90° clockwise
    /// `preferredTransform` so its display orientation is 32×64 with red on
    /// top and blue on the bottom.
    static func make90DegreeClockwiseLeftRedRightBlueMP4() async throws -> Data {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rotated-video-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("rotated.mp4")
        let width = 128
        let height = 64
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        // 90° clockwise rotation: (x, y) -> (-y, x), normalized by AVVideoComposition to 32×64.
        input.transform = CGAffineTransform(rotationAngle: .pi / 2)

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "RotatedVideoBuilder", code: 1)
        }
        writer.startSession(atSourceTime: .zero)

        for frameIndex in 0..<15 {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                kCVPixelFormatType_32BGRA,
                nil,
                &buffer
            )
            guard status == kCVReturnSuccess, let pixelBuffer = buffer else {
                throw NSError(domain: "RotatedVideoBuilder", code: Int(status))
            }
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
                let ptr = base.assumingMemoryBound(to: UInt8.self)
                for y in 0..<height {
                    let row = ptr.advanced(by: y * bytesPerRow)
                    for x in 0..<width {
                        let px = row.advanced(by: x * 4)
                        if x < width / 2 {
                            // Left half: RED (BGRA: B=0, G=0, R=255, A=255)
                            px[0] = 0
                            px[1] = 0
                            px[2] = 255
                            px[3] = 255
                        } else {
                            // Right half: BLUE (BGRA: B=255, G=0, R=0, A=255)
                            px[0] = 255
                            px[1] = 0
                            px[2] = 0
                            px[3] = 255
                        }
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            let pts = CMTime(value: CMTimeValue(frameIndex), timescale: 30)
            guard adaptor.append(pixelBuffer, withPresentationTime: pts) else {
                throw writer.error ?? NSError(domain: "RotatedVideoBuilder", code: 2)
            }
        }

        input.markAsFinished()
        await withCheckedContinuation { continuation in
            writer.finishWriting {
                continuation.resume()
            }
        }
        guard writer.status == .completed else {
            throw writer.error ?? NSError(domain: "RotatedVideoBuilder", code: 3)
        }
        return try Data(contentsOf: url)
    }
}
#endif
