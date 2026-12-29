#if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import AVFoundation
import Foundation
import XCTest
@testable import NuxEngine
@testable import NuxMachine

/// Integration proof exercising `Scene3dAudioPlayer` against the real default
/// `AVAudioEngine`-backed backend on iOS Simulator (UNIV-8615).
final class Scene3dAudioRealBackendTests: XCTestCase {
    private static func makePCM16MonoWAV(
        sampleRate: Int = 44_100,
        sampleCount: Int,
        frequencyHz: Double = 440.0
    ) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let bytesPerSample = Int(bitsPerSample / 8)
        let dataByteCount = sampleCount * Int(numChannels) * bytesPerSample
        let riffChunkSize = UInt32(36 + dataByteCount)
        let byteRate = UInt32(sampleRate * Int(numChannels) * bytesPerSample)
        let blockAlign = UInt16(Int(numChannels) * bytesPerSample)

        var data = Data(capacity: 44 + dataByteCount)
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: "RIFF".utf8)
        appendLE(riffChunkSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16)) // PCM subchunk size
        appendLE(UInt16(1))  // PCM format
        appendLE(numChannels)
        appendLE(UInt32(sampleRate))
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: "data".utf8)
        appendLE(UInt32(dataByteCount))

        let angularStep = 2.0 * Double.pi * frequencyHz / Double(sampleRate)
        for index in 0..<sampleCount {
            let sample = Int16(sin(angularStep * Double(index)) * 8_000.0)
            appendLE(sample)
        }
        return data
    }

    func test_real_av_audio_engine_decodes_and_plays_looping_wav_with_controls_and_stop() {
        // 120 ms at 44.1 kHz = 5,292 mono 16-bit PCM samples (10,584 PCM bytes + 44-byte header).
        let wavBytes = Self.makePCM16MonoWAV(sampleRate: 44_100, sampleCount: 5_292)
        XCTAssertEqual(wavBytes.count, 44 + 10_584)

        let player = Scene3dAudioPlayer()
        defer { player.dispose() }

        player.registerClip(path: "audio/chime.wav", bytes: wavBytes)
        player.handle(Scene3dAudioCommand(
            action: .play,
            ownerId: 1,
            path: "audio/chime.wav",
            volume: 0.75,
            pitch: 1.15,
            looping: true
        ))

        // Proves AVAudioFile decoded PCM WAV -> AVAudioPCMBuffer, attached
        // AVAudioPlayerNode + AVAudioUnitVarispeed, and started AVAudioEngine.
        XCTAssertEqual(player.activeVoiceCount, 1)

        player.setMuted(true)
        XCTAssertTrue(player.isMuted)
        XCTAssertEqual(player.activeVoiceCount, 1)

        player.setMuted(false)
        XCTAssertFalse(player.isMuted)
        XCTAssertEqual(player.activeVoiceCount, 1)

        player.setPaused(true)
        XCTAssertTrue(player.isPaused)
        XCTAssertEqual(player.activeVoiceCount, 1)

        player.setPaused(false)
        XCTAssertFalse(player.isPaused)
        XCTAssertEqual(player.activeVoiceCount, 1)

        player.stop(key: Scene3dAudioVoiceKey(ownerId: 1, path: "audio/chime.wav"))
        XCTAssertEqual(player.activeVoiceCount, 0)

        player.dispose()
        XCTAssertEqual(player.activeVoiceCount, 0)
    }

    func test_real_av_audio_engine_one_shot_playback_and_dispose() async throws {
        // ~60 ms at 44.1 kHz = 2,646 mono 16-bit PCM samples.
        let wavBytes = Self.makePCM16MonoWAV(sampleRate: 44_100, sampleCount: 2_646, frequencyHz: 880.0)
        let player = Scene3dAudioPlayer()
        defer { player.dispose() }

        player.registerClip(path: "audio/blip.wav", bytes: wavBytes)
        player.handle(Scene3dAudioCommand(
            action: .play,
            ownerId: 2,
            path: "audio/blip.wav",
            volume: 0.6,
            pitch: 1.0,
            looping: false
        ))

        XCTAssertEqual(player.activeVoiceCount, 1)

        // Allow natural .dataPlayedBack completion to fire when the simulator audio
        // graph drains buffers; fall through cleanly to dispose() on headless hosts.
        let deadline = Date().addingTimeInterval(0.4)
        while player.activeVoiceCount > 0 && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        player.dispose()
        XCTAssertEqual(player.activeVoiceCount, 0)
    }

    func test_real_av_audio_engine_rejects_corrupt_and_missing_clips_without_crashing() {
        let player = Scene3dAudioPlayer()
        defer { player.dispose() }

        let corruptBytes = Data([0x00, 0xFF, 0x13, 0x37, 0xDE, 0xAD, 0xBE, 0xEF, 0x42, 0x99])
        player.registerClip(path: "audio/corrupt.wav", bytes: corruptBytes)
        player.handle(Scene3dAudioCommand(
            action: .play,
            ownerId: 3,
            path: "audio/corrupt.wav",
            volume: 1.0,
            pitch: 1.0,
            looping: false
        ))
        XCTAssertEqual(player.activeVoiceCount, 0)

        player.handle(Scene3dAudioCommand(
            action: .play,
            ownerId: 3,
            path: "audio/missing.wav",
            volume: 1.0,
            pitch: 1.0,
            looping: false
        ))
        XCTAssertEqual(player.activeVoiceCount, 0)

        player.dispose()
        XCTAssertEqual(player.activeVoiceCount, 0)
    }

    // MARK: - Non-Blocking <scene3d> Dispatch & Warm Session Idle Grace

    private final class MockAudioSessionBackend: ExperienceVideoAudioSession.Backend, @unchecked Sendable {
        private let lock = NSLock()
        private var _category: AVAudioSession.Category = .soloAmbient
        private var _mode: AVAudioSession.Mode = .default
        private var _categoryOptions: AVAudioSession.CategoryOptions = []
        private var _setActiveCalls: [Bool] = []
        private var _invokedOnMainThread = false

        var category: AVAudioSession.Category { lock.withLock { _category } }
        var mode: AVAudioSession.Mode { lock.withLock { _mode } }
        var categoryOptions: AVAudioSession.CategoryOptions { lock.withLock { _categoryOptions } }
        var setActiveCalls: [Bool] { lock.withLock { _setActiveCalls } }
        var invokedOnMainThread: Bool { lock.withLock { _invokedOnMainThread } }

        func setCategory(
            _ category: AVAudioSession.Category,
            mode: AVAudioSession.Mode,
            options: AVAudioSession.CategoryOptions
        ) throws {
            let onMain = Thread.isMainThread
            lock.withLock {
                if onMain { _invokedOnMainThread = true }
                _category = category
                _mode = mode
                _categoryOptions = options
            }
        }

        func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
            let onMain = Thread.isMainThread
            lock.withLock {
                if onMain { _invokedOnMainThread = true }
                _setActiveCalls.append(active)
            }
        }
    }

    private final class BlockingScene3dAudioBackend: Scene3dAudioBackend, @unchecked Sendable {
        let preclaimEntered = DispatchSemaphore(value: 0)
        let allowPreclaimFinish = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var blockFirstPreclaim = true
        private(set) var events: [String] = []
        private(set) var ranOnMainThread = false
        private(set) var deactivatedIdleCount = 0
        private(set) var disposed = false

        func predecodeClip(path: String, bytes: Data) -> Bool {
            let onMain = Thread.isMainThread
            lock.withLock {
                if onMain { ranOnMainThread = true }
                events.append("predecode:\(path)")
            }
            return true
        }

        func prepareAudioSessionForPlayback(forResume: Bool) -> Bool {
            let onMain = Thread.isMainThread
            let shouldBlock: Bool = lock.withLock {
                if onMain { ranOnMainThread = true }
                events.append("preclaim")
                guard blockFirstPreclaim else { return false }
                blockFirstPreclaim = false
                return true
            }
            if shouldBlock {
                preclaimEntered.signal()
                _ = allowPreclaimFinish.wait(timeout: .now() + 5.0)
            }
            return true
        }

        func startVoice(
            id: UInt64,
            path: String,
            bytes: Data,
            volume: Float,
            pitch: Float,
            looping: Bool,
            muted: Bool,
            paused: Bool,
            onEnded: @escaping @Sendable (UInt64) -> Void
        ) -> Bool {
            let onMain = Thread.isMainThread
            lock.withLock {
                if onMain { ranOnMainThread = true }
                events.append("start:\(id):\(path)")
            }
            return true
        }

        func stopVoice(id: UInt64) {
            let onMain = Thread.isMainThread
            lock.withLock {
                if onMain { ranOnMainThread = true }
                events.append("stop:\(id)")
            }
        }

        func attachProcessorMixer(
            id: UInt64,
            mixer: NuxAudioProcessorMixer,
            muted: Bool,
            paused: Bool
        ) -> Bool {
            let onMain = Thread.isMainThread
            return lock.withLock {
                if onMain { ranOnMainThread = true }
                events.append("attachProc:\(id)")
                return true
            }
        }

        func detachProcessorMixer(id: UInt64) {
            let onMain = Thread.isMainThread
            lock.withLock {
                if onMain { ranOnMainThread = true }
                events.append("detachProc:\(id)")
            }
        }

        func setMuted(_ muted: Bool) {}
        func setPaused(_ paused: Bool) {}
        func invalidateClip(path: String) {}

        func deactivateIdleSession() {
            let onMain = Thread.isMainThread
            lock.withLock {
                if onMain { ranOnMainThread = true }
                deactivatedIdleCount += 1
                events.append("deactivateIdle")
            }
        }

        func dispose() {
            lock.withLock { disposed = true }
        }

        func snapshot() -> (events: [String], ranOnMain: Bool, deactivatedIdleCount: Int, disposed: Bool) {
            lock.withLock { (events, ranOnMainThread, deactivatedIdleCount, disposed) }
        }
    }

    private struct EmptyByteSource: NuxMachineByteSource {
        func bytes(for path: String) async throws -> Data {
            throw NuxMachineByteSourceFault.noFile(path)
        }
    }

    private struct NoopStore: NuxMachineStore {
        func perform(_ call: NuxMachineCall) -> Task<NuxMachineReply, any Error> {
            Task { throw NuxMachineStoreFault.unknownExtern(call.externName) }
        }
    }

    /// Minimal standalone Primer plan (`nux build --standalone`) with one plain screen so
    /// `NuxMachineEdge.handleScene3dAudioCommands` can be exercised end-to-end on a live edge.
    private static let minimalPlanBase64: String = [
        "UFJNUCwAAQAAAAAAAAABAAAAAAAAAAABEQAAAAEDCAEAAAAHAAAAAAQAAAAACAMAAAAHBAAAAAIAAAAACQAAAAACCQcAAAAH",
        "BgAAAAQAAAAABwoAAAAAAAAAAAkBAAAABwoAAAABAAAAAAcLAAAAAQAAAAAHDAAAAAAAAAAABwwAAAAAAAAAAAcMAAAAAwAA",
        "AAAPAAAAAwAAAAMAAAAAAAAAAAMAAAAEAAAAAAAAAAADAAAABQAAAAIAAAAAAwAAAAYAAAABAAAAAAUAAAAHAAAABAAAAAAF",
        "AAAACAAAAAAAAAAACQAAAA4AAAABAAAAAAkAAAAPAAAABgAAAAAJAAAAEAAAAAYAAAAACQAAABEAAAAIAAAAAAwAAAAOAAAA",
        "CwAAAAANAAAAGAAAAAEAAAAAEAAAAAQAAAAAAAAAABAAAAAFAAAAAgAAAAAQAAAABgAAAAEAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAABAAAAAgAAAAUAAAAAAAAAAgAAAAAAAQAAAAAAAAMAAAATAAAACgAAAAAAAAABAAAABgAAAA4AAAAAAAEZAAAADgAA",
        "AAEAAAABAAAAFAAAAGcAAAAAAAEmAAAADwAAAAIAAAAAAAAAiwAAAAIAAAAAAAMCAAAAAAAAAAAAAAABAAAAAAAAAAEAAAAJ",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAP////8B",
        "AQEAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAoAAAACAAAABAAAAAAAAQAAAAAAAAAAAAAAAAIAAAAAAAAAAgAA",
        "AAAAAAAAAAAAAAADAAAAAAAAAAMAAAAAAAAAAAMAAAALAAAADgAAAJkBAAAAAAACAAAAAEjuAQAAAAACAAAACQAAAACkAQEA",
        "AAAACwAAAAAAAAAAmQEACwAAAAIAAAAASO4BAAAAAA0AAAACAAAAAIYAAQAAAAAPAAAAAQAAAACHAAECAAAAEAAAAAIAAAAA",
        "iQABAgAAABIAAAAEAAAAABQAAQQAAAAWAAAAAAAAAAASAAEFAAAAFgAAAAEAAAAAkAABBAAAABcAAAACAAAAAJAAAQQAAAAZ",
        "AAAAAgAAAACcAgECAAAAGwAAAAAAAAAApAEBAAAAABsAAAAAAAAAABsAAAAEAAUnAAAA7gEHAgAAAEjuAgEAAABJ7gIBAAAA",
        "Tu4CAgAAAF3uAgEAAABe7gEAAMNDX+4BAAAAAGDuAgEAAABh7gEAAFNEYu4BAAAAAAQABSgAAADuAQcKAAAASO4CAAAAAEnu",
        "AgEAAAAZAQIAAAAAEAEHBAAAAAwBBSkAAAAXAQgqAAAAEgEBAACAQXIBAQAAgL+GAQEAAAAAJQAEAAAA/yEBAnRoZ3cgAQEA",
        "AMhDIQECenNwbyABAQAAgEECAAAAAAAAAAEAAAAEAAAAEgECAAAAAAEAAAAIAAAAIAECAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAEAAAAAARAAAAAAAAEAAAALAAAADAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIAAAABASUAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AQEFAAABAgAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAwAAAA0AAAAJAAAAAQAAAxIAAAAWAAAADAAAAAEAAAMS",
        "AAAAFwAAAA0AAAABAAABAAAAAAAAAAAAAAAAAAAAAAEAAAAVAAAAAQAAAAEBAQAAAAABAAAAJAAAAHsAAAALAAAAAAABhgAA",
        "AAUAAAAAAAQBAAAAAQEBAAAAAAAAAQAAAAYAAABvcGVuZWQAAAAABAAAAAEACAsAAABzZngvYmVkLm1wMwgNAAAAc2Z4L2No",
        "aW1lLndhdggQAAAAc2Z4L2FtYmllbmNlLndhdgAAAAAAAAAAKwAAAAAAAAAXAAAAY29tLmFjbWUuYXVkaW8uZGlzcGF0Y2gD",
        "AAAAbmF2AgAAAGlkBQAAAHJvdXRlBgAAAHBhcmFtcwUAAABxdWVyeQcAAABlbnRyaWVzBAAAAG5leHQEAAAASG9tZQkAAABm",
        "b250LXNpemUEAAAAaG9tZQEAAAAvCgAAAHBsYXlfYXVkaW8DAAAAc3JjBgAAAHZvbHVtZQUAAABwaXRjaAQAAABsb29wCQAA",
        "AG51eC9hdWRpbwUAAABiZWdpbgsAAABzZngvYmVkLm1wMwMAAABjbWQKAAAAc3RvcF9hdWRpbwsAAABjdXN0b21fcGluZwMA",
        "AAB0YWcHAAAAcnVuX2NtZAUAAABjaGltZQ0AAABzZngvY2hpbWUud2F2CAAAAGFtYmllbmNlEAAAAHNmeC9hbWJpZW5jZS53",
        "YXYIAAAAc3RvcF9iZWQIAAAAc3RvcF9hbGwGAAAAZmluaXNoCwAAAGNsb3NlX3N0YWNrBAAAAHBpbmcCAAAAb2sIAAAAZGlz",
        "cGF0Y2gGAAAAb3BlbmVkBwAAAGF0IHJlc3QGAAAAY29sdW1uBAAAAHRleHQKAAAAQXVkaW8gVGVzdAYAAABTeXN0ZW2NAAAA",
        "NQEwSwIBAAAAAAAA8D8gMAMUAAAAAWZmZmZmZtY/CQQCAQkKBAA9AAAAAAwAAAAANQIAAAAAAAA1AzYAAAAABDBGAAAAAC4D",
        "AAAALAQAAAAHAAAAAAMaAAAAJC0QAAAAAxsAAAABMzMzMzMz6z8JAWZmZmZmZvI/CQQKBAA9AAAAACxlAAAARgAAAAAuEwAA",
        "ACwUAAAABwEAAAADHAAAACQtIQAAAAMdAAAAAQAAAAAAAOA/CQEAAAAAAADwPwkCAQkKBAA9AAAAACxlAAAARgAAAAAuJAAA",
        "ACwlAAAABwIAAAADHgAAACQtLQAAAAMUAAAACQoBAD0BAAAALGUAAABGAAAAAC4wAAAALDEAAAAHAwAAAAMfAAAAJC04AAAA",
        "BAoBAD0BAAAALGUAAABGAAAAAC47AAAALDwAAAAHBAAAAAMgAAAAJC1IAAAAAxsAAAABzczMzMzM7D8JBAQKBAA9AAAAADss",
        "ZQAAAEYAAAAALksAAAAsTAAAAAcFAAAAAyEAAAAkLVoAAAADGwAAAAHNzMzMzMzsPwkEBAoEAD0AAAAADAAAAAA1BDYAAAAA",
        "LGUAAABGAAAAAC5dAAAALF4AAAAHBgAAAAMiAAAAJC1lAAAAAyMAAAAKAQA9AgAAACxlAAAABDBGAAAAAC4DAAAALAQAAAAH",
        "BwAAAAMAAAAAJS0JAAAARCwKAAAAAgAwRgAAAAAuAwAAACwEAAAABwgAAAAwBDAJAAAAAwAAAAADAAAAAAMAAAAAAwAAAAAD",
        "AAAAAAMAAAAAAwAAAAADAAAAAAMAAAAA"
    ].joined()

    private static func makeScene3dCommand(
        action: String,
        path: String,
        ownerId: Double = 1,
        looping: Bool = false
    ) -> NuxieNativeHostCommand {
        NuxieNativeHostCommand(
            name: "scene3d.audio",
            value: .object([
                NuxieNativeHostField(key: "action", value: .string(action)),
                NuxieNativeHostField(key: "path", value: .string(path)),
                NuxieNativeHostField(key: "volume", value: .number(0.8)),
                NuxieNativeHostField(key: "pitch", value: .number(1.0)),
                NuxieNativeHostField(key: "looping", value: .bool(looping)),
                NuxieNativeHostField(key: "ownerId", value: .number(ownerId)),
            ])
        )
    }

    private func waitUntil(
        timeout: TimeInterval = 1.5,
        pollNanos: UInt64 = 10_000_000,
        _ condition: () -> Bool
    ) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try await Task.sleep(nanoseconds: pollNanos)
        }
        return condition()
    }

    func test_scene3d_audio_commands_dispatch_non_blocking_off_caller_and_preserve_ordering() async throws {
        let planBytes = try XCTUnwrap(Data(base64Encoded: Self.minimalPlanBase64))
        let wav = Self.makePCM16MonoWAV(sampleCount: 512)
        let backend = BlockingScene3dAudioBackend()
        let audioPlayer = Scene3dAudioPlayer(backend: backend)
        audioPlayer.registerClip(path: "sfx/breeze.wav", bytes: wav)
        audioPlayer.registerClip(path: "sfx/shimmer.wav", bytes: wav)

        let session = try NuxMachineSession(standalonePlan: planBytes)
        let edge = NuxMachineEdge(
            session: session,
            store: NoopStore(),
            bytes: EmptyByteSource(),
            scene3dAudio: audioPlayer,
            onReport: { _ in }
        )
        defer {
            backend.allowPreclaimFinish.signal()
            audioPlayer.dispose()
        }

        let shown = NuxMachineShown(journey: 1, instance: 1)
        let playBreeze = Self.makeScene3dCommand(action: "play", path: "sfx/breeze.wav", ownerId: 1)
        let stopBreeze = Self.makeScene3dCommand(action: "stop", path: "sfx/breeze.wav", ownerId: 1)
        let playShimmer = Self.makeScene3dCommand(action: "play", path: "sfx/shimmer.wav", ownerId: 1)

        // Dispatching cold <scene3d> play MUST return immediately without blocking on
        // AVAudioSession activation / AVAudioEngine.start().
        let dispatchStart = Date()
        await edge.handleScene3dAudioCommands([playBreeze], on: shown)
        let dispatchElapsed = Date().timeIntervalSince(dispatchStart)
        XCTAssertLessThan(dispatchElapsed, 0.1, "<scene3d> audio dispatch must never block NuxMachineEdge")

        // Confirm reconcilerQueue entered prepareAudioSessionForPlayback while edge remained free.
        XCTAssertEqual(backend.preclaimEntered.wait(timeout: .now() + 2.0), .success)
        let edgeFault = await edge.fault
        XCTAssertNil(edgeFault)

        // Queue stop(breeze) + play(shimmer) while voice 1 is still blocked in preclaim.
        // Voice 1 must be cancelled post-preclaim without starting, and voice 2 (shimmer)
        // must start cleanly in FIFO order.
        await edge.handleScene3dAudioCommands([stopBreeze, playShimmer], on: shown)
        backend.allowPreclaimFinish.signal()
        await audioPlayer.waitForPendingProcessorSyncsForTesting()

        let snap = backend.snapshot()
        XCTAssertFalse(snap.ranOnMain, "All AVAudioSession/AVAudioEngine work must run off the main thread")
        XCTAssertTrue(
            snap.events.contains("start:2:sfx/shimmer.wav"),
            "Second clip must start in order after first clip was cancelled: \(snap.events)"
        )
        XCTAssertFalse(
            snap.events.contains("start:1:sfx/breeze.wav"),
            "Cancelled first clip must not start after stop command: \(snap.events)"
        )
        XCTAssertEqual(audioPlayer.activeVoiceCount, 1)

        // Explicit stopAll while active must trigger idle-session deactivation cleanly.
        audioPlayer.stopAll()
        await audioPlayer.waitForPendingProcessorSyncsForTesting()
        let afterStop = backend.snapshot()
        XCTAssertGreaterThanOrEqual(afterStop.deactivatedIdleCount, 1)
        XCTAssertEqual(audioPlayer.activeVoiceCount, 0)

        try await edge.close(reason: .cancelled)
        await audioPlayer.waitForPendingProcessorSyncsForTesting()
        XCTAssertTrue(backend.snapshot().disposed)
    }

    func test_sequential_one_shot_clips_within_idle_grace_reuse_warm_audio_session_then_deactivate_on_timeout() async throws {
        let mockSession = MockAudioSessionBackend()
        ExperienceVideoAudioSession.setBackendForTesting(mockSession)
        defer { ExperienceVideoAudioSession.setBackendForTesting(nil) }

        // Short ~30 ms first clip so natural completion fires quickly, and a ~180 ms
        // second clip so it remains reliably active across test-task resumption even on
        // loaded simulators while still finishing naturally well within the timeout.
        let breezeWav = Self.makePCM16MonoWAV(sampleRate: 44_100, sampleCount: 1_323, frequencyHz: 440.0)
        let shimmerWav = Self.makePCM16MonoWAV(sampleRate: 44_100, sampleCount: 7_938, frequencyHz: 660.0)

        let player = Scene3dAudioPlayer(idleSessionGraceInterval: 0.25)
        defer { player.dispose() }
        player.registerClip(path: "sfx/breeze.wav", bytes: breezeWav)
        player.registerClip(path: "sfx/shimmer.wav", bytes: shimmerWav)

        // 1. Play first one-shot clip non-blocking -> activates .ambient ONCE off main thread.
        player.handleNonBlocking(Scene3dAudioCommand(
            action: .play, ownerId: 1, path: "sfx/breeze.wav", volume: 0.7, pitch: 1.0, looping: false
        ))
        await player.waitForPendingProcessorSyncsForTesting()
        XCTAssertEqual(ExperienceVideoAudioSession.activePlayerCount, 1)
        XCTAssertEqual(mockSession.category, .ambient)
        XCTAssertEqual(mockSession.setActiveCalls, [true])
        XCTAssertFalse(mockSession.invokedOnMainThread)

        // 2. Wait for first clip to finish naturally (`cleanupFinishedVoice`), or stop it if
        //    running on a headless host whose audio graph never drains buffers.
        let firstFinishedNaturally = try await waitUntil(timeout: 0.8) { player.activeVoiceCount == 0 }
        if !firstFinishedNaturally {
            player.handleNonBlocking(Scene3dAudioCommand(action: .stop, ownerId: 1, path: "sfx/breeze.wav"))
            await player.waitForPendingProcessorSyncsForTesting()
        }
        XCTAssertEqual(player.activeVoiceCount, 0)

        // 3. Stay idle for 60 ms (well inside the 250 ms grace window): session MUST remain warm
        //    with zero deactivation calls!
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(
            ExperienceVideoAudioSession.activePlayerCount,
            1,
            "AVAudioSession must remain warm during the post-clip idle grace window"
        )
        XCTAssertEqual(
            mockSession.setActiveCalls,
            [true],
            "cleanupFinishedVoice must not deactivate AVAudioSession before grace window expires"
        )

        // 4. Play second clip within the idle grace window -> reuses warm session with ZERO
        //    deactivation/re-activation churn!
        player.handleNonBlocking(Scene3dAudioCommand(
            action: .play, ownerId: 1, path: "sfx/shimmer.wav", volume: 0.7, pitch: 1.0, looping: false
        ))
        await player.waitForPendingProcessorSyncsForTesting()
        XCTAssertEqual(player.activeVoiceCount, 1)
        XCTAssertEqual(
            mockSession.setActiveCalls,
            [true],
            "Second sequential clip within grace window must reuse warm AVAudioSession without re-activating"
        )

        // 5. Let second clip finish, then verify the idle grace timer deactivates AVAudioSession
        //    cleanly after ~250 ms with zero leaks.
        let secondFinishedNaturally = try await waitUntil(timeout: 0.8) { player.activeVoiceCount == 0 }
        if !secondFinishedNaturally {
            player.handleNonBlocking(Scene3dAudioCommand(action: .stop, ownerId: 1, path: "sfx/shimmer.wav"))
            await player.waitForPendingProcessorSyncsForTesting()
        }
        XCTAssertEqual(player.activeVoiceCount, 0)

        let deactivatedAfterTimeout = try await waitUntil(timeout: 1.5) {
            ExperienceVideoAudioSession.activePlayerCount == 0
        }
        XCTAssertTrue(deactivatedAfterTimeout, "Idle grace timeout must deactivate AVAudioSession cleanly")
        XCTAssertEqual(mockSession.setActiveCalls, [true, false])
        XCTAssertEqual(mockSession.category, .soloAmbient)
        XCTAssertFalse(mockSession.invokedOnMainThread)
    }

    func test_explicit_teardown_stopAll_deinit_pause_and_screen_stop_immediately_deactivate_warm_session() async throws {
        let wav = Self.makePCM16MonoWAV(sampleRate: 44_100, sampleCount: 1_323, frequencyHz: 520.0)

        func enterWarmIdleGrace(player: Scene3dAudioPlayer) async throws {
            player.registerClip(path: "sfx/clip.wav", bytes: wav)
            player.handleNonBlocking(Scene3dAudioCommand(
                action: .play, ownerId: 1, path: "sfx/clip.wav", volume: 0.6, pitch: 1.0, looping: false
            ))
            await player.waitForPendingProcessorSyncsForTesting()
            let finished = try await waitUntil(timeout: 0.8) { player.activeVoiceCount == 0 }
            if !finished {
                player.handleNonBlocking(Scene3dAudioCommand(action: .stop, ownerId: 1, path: "sfx/clip.wav"))
                await player.waitForPendingProcessorSyncsForTesting()
            }
            XCTAssertEqual(player.activeVoiceCount, 0)
            XCTAssertEqual(ExperienceVideoAudioSession.activePlayerCount, 1)
        }

        // Case 1: stopAll() during a 10s grace window deactivates immediately.
        do {
            let mockSession = MockAudioSessionBackend()
            ExperienceVideoAudioSession.setBackendForTesting(mockSession)
            defer { ExperienceVideoAudioSession.setBackendForTesting(nil) }

            let player = Scene3dAudioPlayer(idleSessionGraceInterval: 10.0)
            defer { player.dispose() }
            try await enterWarmIdleGrace(player: player)

            player.stopAll()
            let deactivated = try await waitUntil(timeout: 0.8) {
                ExperienceVideoAudioSession.activePlayerCount == 0
            }
            XCTAssertTrue(deactivated, "stopAll() must immediately deactivate warm idle AVAudioSession")
            XCTAssertEqual(mockSession.setActiveCalls, [true, false])
            XCTAssertFalse(mockSession.invokedOnMainThread)
        }

        // Case 2: deinit during a 10s grace window deallocates with zero retain cycle and deactivates immediately.
        do {
            let mockSession = MockAudioSessionBackend()
            ExperienceVideoAudioSession.setBackendForTesting(mockSession)
            defer { ExperienceVideoAudioSession.setBackendForTesting(nil) }

            weak var weakPlayer: Scene3dAudioPlayer?
            do {
                let player = Scene3dAudioPlayer(idleSessionGraceInterval: 10.0)
                weakPlayer = player
                try await enterWarmIdleGrace(player: player)
            }
            XCTAssertNil(weakPlayer, "Idle grace timer must not retain Scene3dAudioPlayer")
            let deactivated = try await waitUntil(timeout: 0.8) {
                ExperienceVideoAudioSession.activePlayerCount == 0
            }
            XCTAssertTrue(deactivated, "deinit must immediately deactivate warm idle AVAudioSession")
            XCTAssertEqual(mockSession.setActiveCalls, [true, false])
        }

        // Case 3: app backgrounding (`setPausedAsync(true)`) during a 10s grace window deactivates immediately.
        do {
            let mockSession = MockAudioSessionBackend()
            ExperienceVideoAudioSession.setBackendForTesting(mockSession)
            defer { ExperienceVideoAudioSession.setBackendForTesting(nil) }

            let player = Scene3dAudioPlayer(idleSessionGraceInterval: 10.0)
            defer { player.dispose() }
            try await enterWarmIdleGrace(player: player)

            await player.setPausedAsync(true)
            let deactivated = try await waitUntil(timeout: 0.8) {
                ExperienceVideoAudioSession.activePlayerCount == 0
            }
            XCTAssertTrue(deactivated, "setPausedAsync(true) must immediately deactivate warm idle AVAudioSession")
            XCTAssertEqual(mockSession.setActiveCalls, [true, false])
        }

        // Case 4: scene teardown (`stopNonBlocking(keys:deactivateIfIdle: true)`) during a 10s grace window
        // deactivates immediately without waiting for timer expiry.
        do {
            let mockSession = MockAudioSessionBackend()
            ExperienceVideoAudioSession.setBackendForTesting(mockSession)
            defer { ExperienceVideoAudioSession.setBackendForTesting(nil) }

            let player = Scene3dAudioPlayer(idleSessionGraceInterval: 10.0)
            defer { player.dispose() }
            try await enterWarmIdleGrace(player: player)

            player.stopNonBlocking(
                keys: [Scene3dAudioVoiceKey(ownerId: 1, path: "sfx/clip.wav")],
                deactivateIfIdle: true
            )
            await player.waitForPendingProcessorSyncsForTesting()
            let deactivated = try await waitUntil(timeout: 0.8) {
                ExperienceVideoAudioSession.activePlayerCount == 0
            }
            XCTAssertTrue(deactivated, "Screen teardown stopNonBlocking(deactivateIfIdle: true) must immediately deactivate warm idle AVAudioSession")
            XCTAssertEqual(mockSession.setActiveCalls, [true, false])
        }

        // Case 5: Abandoned processor start during a 10s clip idle grace window must stop
        // the previously warm engine and release AVAudioSession rather than stranding it.
        do {
            let mockSession = MockAudioSessionBackend()
            ExperienceVideoAudioSession.setBackendForTesting(mockSession)
            defer { ExperienceVideoAudioSession.setBackendForTesting(nil) }

            let player = Scene3dAudioPlayer(idleSessionGraceInterval: 10.0)
            defer { player.dispose() }
            try await enterWarmIdleGrace(player: player)

            // Start a processor whose activeCount returns 1 for dispatch + step selection,
            // then drops to 0 right after `prepareAudioSessionForPlayback` cancels the clip
            // grace timer so `reconcileAttachProcessor` abandons via `reconcileAudioSessionClaim()`.
            let activeCountdown = LockedCountdown(2)
            let mixer = NuxAudioProcessorMixer.makeMockForTesting {
                activeCountdown.nextActiveCount()
            }
            player.syncProcessorMixerNonBlocking(id: 99, mixer: mixer)
            await player.waitForPendingProcessorSyncsForTesting()

            let deactivated = try await waitUntil(timeout: 0.8) {
                ExperienceVideoAudioSession.activePlayerCount == 0
            }
            XCTAssertTrue(deactivated, "Abandoned processor start during idle grace must stop engine and release AVAudioSession")
            XCTAssertGreaterThanOrEqual(activeCountdown.calls, 3, "Expected activeCount drop inside reconcileAttachProcessor post-preclaim validation")
            XCTAssertEqual(player.activeProcessorMixerCount, 0)
            XCTAssertEqual(mockSession.setActiveCalls, [true, false])
        }

        // Case 6: Mixed-audio screen teardown stops departing voices BEFORE detaching
        // the departing screen's processor AND BEFORE any subsequent screen's voice starts.
        do {
            let backend = BlockingScene3dAudioBackend()
            backend.allowPreclaimFinish.signal()
            let player = Scene3dAudioPlayer(backend: backend)
            defer { player.dispose() }
            player.registerClip(path: "sfx/loop.wav", bytes: wav)
            player.registerClip(path: "sfx/next.wav", bytes: wav)
            let mixer = NuxAudioProcessorMixer.makeMockForTesting { 1 }

            player.handleNonBlocking(Scene3dAudioCommand(
                action: .play, ownerId: 1, path: "sfx/loop.wav", looping: true
            ))
            player.syncProcessorMixerNonBlocking(id: 77, mixer: mixer)
            await player.waitForPendingProcessorSyncsForTesting()

            player.stopNonBlocking(
                keys: [Scene3dAudioVoiceKey(ownerId: 1, path: "sfx/loop.wav")],
                removingProcessorId: 77,
                deactivateIfIdle: true
            )
            // Next screen starts a clip immediately after teardown; it must wait until
            // departing voice 1 stops AND departing processor 77 detaches.
            player.handleNonBlocking(Scene3dAudioCommand(
                action: .play, ownerId: 2, path: "sfx/next.wav", looping: false
            ))
            await player.waitForPendingProcessorSyncsForTesting()

            let snap = backend.snapshot()
            let stopIndex = try XCTUnwrap(snap.events.firstIndex(of: "stop:1"))
            let detachIndex = try XCTUnwrap(snap.events.firstIndex(of: "detachProc:77"))
            let nextStartIndex = try XCTUnwrap(snap.events.firstIndex(of: "start:2:sfx/next.wav"))
            XCTAssertLessThan(
                stopIndex,
                detachIndex,
                "Departing screen voices must stop before processor detach: \(snap.events)"
            )
            XCTAssertLessThan(
                detachIndex,
                nextStartIndex,
                "Departing screen processor must detach before next screen's voice starts: \(snap.events)"
            )
            XCTAssertFalse(snap.ranOnMain)
            XCTAssertEqual(player.activeVoiceCount, 1)
            XCTAssertEqual(player.activeProcessorMixerCount, 0)
        }
    }

    private final class LockedCountdown: @unchecked Sendable {
        private let lock = NSLock()
        private var remaining: Int
        private var totalCalls = 0
        init(_ count: Int) { self.remaining = count }
        var calls: Int { lock.withLock { totalCalls } }
        func nextActiveCount() -> UInt32 {
            lock.withLock {
                totalCalls += 1
                guard remaining > 0 else { return 0 }
                remaining -= 1
                return 1
            }
        }
    }
}
#endif
