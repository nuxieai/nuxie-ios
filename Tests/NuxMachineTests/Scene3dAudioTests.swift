#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import XCTest
@testable import NuxEngine
import NuxMachine
import NuxMachineTestSupport

final class Scene3dAudioTests: XCTestCase {
    private final class MockBackend: Scene3dAudioBackend, @unchecked Sendable {
        struct StartedVoice: Equatable {
            let id: UInt64
            let path: String
            let byteCount: Int
            let volume: Float
            let pitch: Float
            let looping: Bool
            let muted: Bool
            let paused: Bool
        }

        private let lock = NSLock()
        private(set) var started: [StartedVoice] = []
        private(set) var stoppedIds: [UInt64] = []
        private(set) var mutedHistory: [Bool] = []
        private(set) var pausedHistory: [Bool] = []
        private(set) var invalidatedPaths: [String] = []
        private(set) var disposed = false
        private var endCallbacks: [UInt64: @Sendable (UInt64) -> Void] = [:]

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
            lock.withLock {
                started.append(StartedVoice(
                    id: id,
                    path: path,
                    byteCount: bytes.count,
                    volume: volume,
                    pitch: pitch,
                    looping: looping,
                    muted: muted,
                    paused: paused
                ))
                endCallbacks[id] = onEnded
                return true
            }
        }

        func stopVoice(id: UInt64) {
            lock.withLock {
                stoppedIds.append(id)
                endCallbacks.removeValue(forKey: id)
            }
        }

        func setMuted(_ muted: Bool) {
            lock.withLock { mutedHistory.append(muted) }
        }

        func setPaused(_ paused: Bool) {
            lock.withLock { pausedHistory.append(paused) }
        }

        func invalidateClip(path: String) {
            lock.withLock { invalidatedPaths.append(path) }
        }

        func dispose() {
            lock.withLock {
                disposed = true
                endCallbacks.removeAll()
            }
        }

        func snapshotStarted() -> [StartedVoice] {
            lock.withLock { started }
        }

        var isDisposed: Bool {
            lock.withLock { disposed }
        }

        func simulateEnded(id: UInt64) {
            let callback: (@Sendable (UInt64) -> Void)? = lock.withLock {
                endCallbacks.removeValue(forKey: id)
            }
            callback?(id)
        }
    }

    func test_parse_scene3d_audio_host_command_and_clamps_ranges() {
        let rawPlay = NuxieNativeHostCommand(
            name: "scene3d.audio",
            value: .object([
                NuxieNativeHostField(key: "action", value: .string("play")),
                NuxieNativeHostField(key: "path", value: .string("sfx/chime.wav")),
                NuxieNativeHostField(key: "volume", value: .number(3.5)),
                NuxieNativeHostField(key: "pitch", value: .number(0.01)),
                NuxieNativeHostField(key: "looping", value: .bool(true)),
                NuxieNativeHostField(key: "ownerId", value: .number(42)),
            ])
        )
        let parsed = Scene3dAudioCommand.parse(rawPlay)
        XCTAssertEqual(parsed, Scene3dAudioCommand(
            action: .play,
            ownerId: 42,
            path: "sfx/chime.wav",
            volume: 2.0,
            pitch: 0.1,
            looping: true
        ))

        let rawStop = NuxieNativeHostCommand(
            name: "scene3d.audio",
            value: .object([
                NuxieNativeHostField(key: "action", value: .string("stop")),
                NuxieNativeHostField(key: "path", value: .string("sfx/chime.wav")),
                NuxieNativeHostField(key: "ownerId", value: .number(42)),
            ])
        )
        XCTAssertEqual(Scene3dAudioCommand.parse(rawStop)?.action, .stop)

        // Unrelated command or missing path returns nil.
        let other = NuxieNativeHostCommand(name: "other.cmd", value: .object([]))
        XCTAssertNil(Scene3dAudioCommand.parse(other))
        let missingPath = NuxieNativeHostCommand(
            name: "scene3d.audio",
            value: .object([NuxieNativeHostField(key: "action", value: .string("play"))])
        )
        XCTAssertNil(Scene3dAudioCommand.parse(missingPath))
    }

    func test_owner_isolation_loop_dedup_voice_stealing_and_lifecycle() {
        let backend = MockBackend()
        let player = Scene3dAudioPlayer(maxVoices: 3, backend: backend)
        let wav = Data([0x52, 0x49, 0x46, 0x46, 0x01, 0x02])
        player.registerClip(path: "sfx/loop.wav", bytes: wav)
        player.registerClip(path: "sfx/hit.wav", bytes: wav)

        // Start a loop on owner 1 and a one-shot on owner 1 and owner 2.
        player.handle(Scene3dAudioCommand(action: .play, ownerId: 1, path: "sfx/loop.wav", volume: 0.8, pitch: 1.0, looping: true))
        player.handle(Scene3dAudioCommand(action: .play, ownerId: 1, path: "sfx/hit.wav", volume: 1.0, pitch: 1.2, looping: false))
        player.handle(Scene3dAudioCommand(action: .play, ownerId: 2, path: "sfx/hit.wav", volume: 0.6, pitch: 0.9, looping: false))
        XCTAssertEqual(player.activeVoiceCount, 3)

        // Playing a 4th voice steals the oldest non-looping voice (id=2), keeping the loop (id=1).
        player.handle(Scene3dAudioCommand(action: .play, ownerId: 2, path: "sfx/hit.wav", volume: 0.5, pitch: 1.1, looping: false))
        XCTAssertEqual(player.activeVoiceCount, 3)
        XCTAssertEqual(backend.stoppedIds, [2])

        // Re-playing the loop for the same (ownerId=1, path="sfx/loop.wav") replaces the previous loop (id=1).
        player.handle(Scene3dAudioCommand(action: .play, ownerId: 1, path: "sfx/loop.wav", volume: 0.5, pitch: 1.0, looping: true))
        XCTAssertEqual(player.activeVoiceCount, 3)
        XCTAssertEqual(backend.stoppedIds, [2, 1])

        // Stopping owner 1 leaves owner 2's voices untouched.
        player.stop(key: Scene3dAudioVoiceKey(ownerId: 1, path: "sfx/loop.wav"))
        XCTAssertEqual(player.activeVoiceCount, 2)

        // Natural completion decrements active voice count.
        backend.simulateEnded(id: 3)
        XCTAssertEqual(player.activeVoiceCount, 1)

        // Mute and background pause forward to backend.
        player.setMuted(true)
        player.setPaused(true)
        player.setPaused(false)
        XCTAssertEqual(backend.mutedHistory, [true])
        XCTAssertEqual(backend.pausedHistory, [true, false])

        // Dispose tears down remaining voices and backend cleanly.
        player.dispose()
        XCTAssertEqual(player.activeVoiceCount, 0)
        XCTAssertTrue(backend.disposed)
    }

    func test_scene_asset_audio_case_preserves_path() {
        let asset = NuxMachineSceneAsset.audio(path: "sfx/chime.wav")
        XCTAssertEqual(asset, .audio(path: "sfx/chime.wav"))
        XCTAssertNotEqual(asset, .model3d(path: "sfx/chime.wav"))
    }

    func test_compiled_primer_scene3d_audio_decodes_kind_10_asset() throws {
        let wav = Data([
            0x52, 0x49, 0x46, 0x46, 0x24, 0x00, 0x00, 0x00,
            0x57, 0x41, 0x56, 0x45, 0x66, 0x6D, 0x74, 0x20,
            0x10, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00,
            0x44, 0xAC, 0x00, 0x00, 0x88, 0x58, 0x01, 0x00,
            0x02, 0x00, 0x10, 0x00, 0x64, 0x61, 0x74, 0x61,
            0x00, 0x00, 0x00, 0x00,
        ])
        let script = """
        type Inputs = {}

        return function(scene: Scene3D<Inputs>)
          local chime = scene:audio("audio/chime.wav")
          local box = Mesh3D.box(1, 1, 1)
          scene:spawn(box, {})
          local played = false
          return {
            advance = function(self: Inputs, dt: number): boolean
              if not played then
                played = true
                chime:play({ volume = 0.8, pitch = 1.1 })
              end
              return false
            end,
          }
        end
        """
        let program = """
        use scene3d from "nux/graphics"

        routes nav
          home "/"

        event client opened()

        component App
          on opened
            begin
          action begin
            nav = push(nav, path("home"))
          view
            for e in stack(nav) key=e.id
              Home()

        component Home
          view
            column width=390 height=844
              scene3d "scripts/audio.luau" id="arena" width=240 height=240
        """
        let plan = NuxMachinePlanSource(
            files: [
                NuxMachineSourceFile(path: "main.pr", text: program),
                NuxMachineSourceFile(path: "scripts/audio.luau", text: script),
            ],
            assets: [
                NuxMachineAsset(path: "audio/chime.wav", kind: .audio, byteCount: UInt64(wav.count)),
            ],
            root: "main",
            app: "app",
            experience: "scene3d-audio-test",
            version: 1
        )
        let session = try NuxMachineSession(compiling: plan)
        let sceneAssets = try session.sceneAssets()
        XCTAssertTrue(sceneAssets.contains(.audio(path: "audio/chime.wav")), "expected .audio asset, got \(sceneAssets)")
        XCTAssertTrue(sceneAssets.contains(.script(path: "scripts/audio.luau")), "expected .script asset, got \(sceneAssets)")
    }

    private struct StaticByteSource: NuxMachineByteSource {
        let payloads: [String: Data]

        func bytes(for path: String) async throws -> Data {
            guard let data = payloads[path] else {
                throw NSError(
                    domain: "Scene3dAudioTests",
                    code: 404,
                    userInfo: [NSLocalizedDescriptionKey: "missing test payload for \(path)"]
                )
            }
            return data
        }
    }

    func test_scene3d_edge_renders_metal_frame_and_delivers_audio_host_command_end_to_end() async throws {
        let wav = Data([
            0x52, 0x49, 0x46, 0x46, 0x24, 0x00, 0x00, 0x00,
            0x57, 0x41, 0x56, 0x45, 0x66, 0x6D, 0x74, 0x20,
            0x10, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00,
            0x44, 0xAC, 0x00, 0x00, 0x88, 0x58, 0x01, 0x00,
            0x02, 0x00, 0x10, 0x00, 0x64, 0x61, 0x74, 0x61,
            0x00, 0x00, 0x00, 0x00,
        ])
        let script = """
        type Inputs = {}

        return function(scene: Scene3D<Inputs>)
          scene.camera:setPosition(0, 0.8, 3.2)
          scene.camera:lookAt(0, 0, 0)
          scene:setEnvironment("studio")
          local chime = scene:audio("audio/chime.wav")
          local box = Mesh3D.box(1.5, 1.5, 1.5)
          local node = scene:spawn(box, { color = Color.rgb(240, 110, 40) })
          local played = false
          return {
            advance = function(self: Inputs, dt: number): boolean
              node:setEuler(0.3, 0.6, 0)
              if not played then
                played = true
                chime:play({ volume = 0.8, pitch = 1.1 })
              end
              return false
            end,
          }
        end
        """
        let program = """
        use scene3d from "nux/graphics"

        routes nav
          home "/"

        event client opened()

        component App
          on opened
            begin
          action begin
            nav = push(nav, path("home"))
          view
            for e in stack(nav) key=e.id
              Home()

        component Home
          view
            column width=390 height=844 background-color=#080c10 padding=16
              scene3d "scripts/audio.luau" id="arena" width=240 height=240
        """
        let scriptBytecodeBase64 = """
        AAcDEghzZXRFdWxlcgZ2b2x1bWUFcGl0Y2gEcGxheQdhZHZhbmNlBmNhbWVyYQtzZXRQb3NpdGlvbgZsb29rQXQGc3R1ZGlvDnNldEVudmlyb25tZW50D2F1ZGlvL2NoaW1lLndhdgVhdWRpbwZNZXNoM0QDYm94BWNvbG9yBUNvbG9yA3JnYgVzcGF3bgADBwIDAAAAEgkCAAAFBAAABQUBAAQGAAAUAgJHAgAAABUCBQEJAgEAGQIHAAMCAQAKAgEACQICADYEBwAUAgKOCAAAABUCAwEDAgAAFgICAAkCMzMzMzMz0z8CMzMzMzMz4z8DAQMCApqZmZmZmek/AwMCmpmZmZmZ8T8IAgMEAAAABQYAAAADBAAMBQEYAAAAAAAAAAEAAQABAAAAAAIADQAAAAALAQAAAAA1DwEAeQAAAAAEAwAABQQBAAUFAgAUAQHIAwAAABUBBQEPAQB5AAAAAAQDAAAEBAAABAUAABQBAS0EAAAAFQEFAQUDBQAUAQALBgAAABUBAwEFAwcAFAEA8ggAAAAVAQMCDAILAAAokIAFAwwABQQMAAUFDAAVAgQCBgUCADYGDgAMBxEAAEDwgAQI8AAECW4ABAooABUHBAIQBwZEDQAAABQDAD8SAAAAFQMEAgMEAAA2BRQAEwYAAEYAAwBGAQQARgABABAGBdITAAAACwQAABYFAgAVAwYCmpmZmZmZ6T8CmpmZmZmZCUADBwMIAwkDCgMLAwwDDQMOBAAokIACAAAAAAAA+D8DDwUBDQMQAxEEAEDwgAMSAwUFARMBAAMAARgAAAAAAAAAAAEAAAAAAAAAAQAAAAEAAAABAAAAAAABAAAAAAAAAAAAAAAAAQEBAAAAAAAAAAQAAAAAAQAAAQIAA0EAAABAAAAAFgACAAEGAQEBAQABGAACAAEAAAAAAg==
        """.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: " ", with: "")
        let scriptBytecode = try XCTUnwrap(Data(base64Encoded: scriptBytecodeBase64))
        let plan = NuxMachinePlanSource(
            files: [
                NuxMachineSourceFile(path: "main.pr", text: program),
                NuxMachineSourceFile(path: "scripts/audio.luau", text: script),
            ],
            assets: [
                NuxMachineAsset(path: "audio/chime.wav", kind: .audio, byteCount: UInt64(wav.count)),
            ],
            root: "main",
            app: "app",
            experience: "scene3d-audio-metal-e2e",
            version: 1
        )
        let backend = MockBackend()
        let audioPlayer = Scene3dAudioPlayer(backend: backend)
        let owner = CounterOwner()
        let session = try NuxMachineSession(compiling: plan)
        let edge = NuxMachineEdge(
            session: session,
            store: NuxMachineStandInStore(),
            bytes: StaticByteSource(payloads: [
                "scripts/audio.luau": scriptBytecode,
                "audio/chime.wav": wav,
            ]),
            scene3dAudio: audioPlayer,
            onReport: { owner.heard($0) }
        )
        let now: Int64 = 9 * 3_600_000
        do {
            await edge.start(event: "opened", now: now)
            await edge.assetsAnswered()
            await edge.frame(elapsedSeconds: 0, now: now)

            let presented = await edge.screen()
            let screen = try XCTUnwrap(presented, "scene3d screen was not presented")
            try await screen.setLayoutSize(width: Float(Look.size.width), height: Float(Look.size.height))
            _ = try await screen.resize(
                pixelWidth: UInt32(Look.scale) * UInt32(Look.size.width),
                pixelHeight: UInt32(Look.scale) * UInt32(Look.size.height)
            )
            for step in 1...3 {
                await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + Int64(step) * 16)
            }
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            let fault = await edge.fault
            XCTAssertNil(fault, "scene3d edge faulted: \(String(describing: fault))")

            // Verify `"scene3d.audio"` command flowed end-to-end from Luau -> nux-capi -> NuxMachineEdge -> Scene3dAudioPlayer.
            let startedVoices = backend.snapshotStarted()
            XCTAssertEqual(startedVoices.count, 1, "expected 1 audio playback started, got \(startedVoices)")
            if let started = startedVoices.first {
                XCTAssertEqual(started.path, "audio/chime.wav")
                XCTAssertEqual(started.byteCount, wav.count)
                XCTAssertEqual(started.volume, 0.8, accuracy: 0.001)
                XCTAssertEqual(started.pitch, 1.1, accuracy: 0.001)
                XCTAssertFalse(started.looping)
            }

            // Render on real iOS Simulator Metal and assert the 3D box drew non-background pixels.
            let width = Look.scale * Int(Look.size.width)
            let height = Look.scale * Int(Look.size.height)
            let (pixels, semantics) = try await Pixels.render(
                screen,
                width: width,
                height: height,
                scale: Float(Look.scale),
                capturesSemantics: true
            )
            let capture = try XCTUnwrap(semantics)
            let look = Look(pixels: pixels, nodes: capture.tree.visibleReadingOrder)
            var litPixels = 0
            for y in stride(from: 36, to: 236, by: 4) {
                for x in stride(from: 36, to: 236, by: 4) {
                    let hex = look.color(at: CGPoint(x: x, y: y))
                    let r = Int((hex >> 16) & 0xFF)
                    let g = Int((hex >> 8) & 0xFF)
                    let b = Int(hex & 0xFF)
                    if r > 40 || g > 40 || b > 40 {
                        litPixels += 1
                    }
                }
            }
            XCTAssertGreaterThan(litPixels, 50, "expected lit 3D box pixels in Metal render, got \(litPixels)")

            try await edge.close()
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertTrue(backend.isDisposed)
            XCTAssertEqual(audioPlayer.activeVoiceCount, 0)
        } catch {
            try? await edge.close()
            throw error
        }
    }

    func test_scene3d_edge_frame_does_not_block_on_slow_audio_start() async throws {
        final class BlockingStartBackend: Scene3dAudioBackend, @unchecked Sendable {
            let startEntered = DispatchSemaphore(value: 0)
            let allowStartFinish = DispatchSemaphore(value: 0)
            private let lock = NSLock()
            private(set) var startedPaths: [String] = []
            private(set) var disposed = false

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
                startEntered.signal()
                _ = allowStartFinish.wait(timeout: .now() + 5.0)
                lock.withLock { startedPaths.append(path) }
                return true
            }

            func stopVoice(id: UInt64) {}
            func setMuted(_ muted: Bool) {}
            func setPaused(_ paused: Bool) {}
            func invalidateClip(path: String) {}
            func dispose() { lock.withLock { disposed = true } }
            var isDisposed: Bool { lock.withLock { disposed } }
            func snapshotStartedPaths() -> [String] { lock.withLock { startedPaths } }
        }

        let wav = Data([
            0x52, 0x49, 0x46, 0x46, 0x24, 0x00, 0x00, 0x00,
            0x57, 0x41, 0x56, 0x45, 0x66, 0x6D, 0x74, 0x20,
            0x10, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00,
            0x44, 0xAC, 0x00, 0x00, 0x88, 0x58, 0x01, 0x00,
            0x02, 0x00, 0x10, 0x00, 0x64, 0x61, 0x74, 0x61,
            0x00, 0x00, 0x00, 0x00,
        ])
        let script = """
        type Inputs = {}
        return function(scene: Scene3D<Inputs>)
          local chime = scene:audio("audio/chime.wav")
          local box = Mesh3D.box(1.5, 1.5, 1.5)
          local node = scene:spawn(box, { color = Color.rgb(240, 110, 40) })
          local played = false
          return {
            advance = function(self: Inputs, dt: number): boolean
              node:setEuler(0.3, 0.6, 0)
              if not played then
                played = true
                chime:play({ volume = 0.8, pitch = 1.1 })
              end
              return false
            end,
          }
        end
        """
        let program = """
        use scene3d from "nux/graphics"
        routes nav
          home "/"
        event client opened()
        component App
          on opened
            begin
          action begin
            nav = push(nav, path("home"))
          view
            for e in stack(nav) key=e.id
              Home()
        component Home
          view
            column width=390 height=844 background-color=#080c10 padding=16
              scene3d "scripts/audio.luau" id="arena" width=240 height=240
        """
        let scriptBytecodeBase64 = """
        AAcDEghzZXRFdWxlcgZ2b2x1bWUFcGl0Y2gEcGxheQdhZHZhbmNlBmNhbWVyYQtzZXRQb3NpdGlvbgZsb29rQXQGc3R1ZGlvDnNldEVudmlyb25tZW50D2F1ZGlvL2NoaW1lLndhdgVhdWRpbwZNZXNoM0QDYm94BWNvbG9yBUNvbG9yA3JnYgVzcGF3bgADBwIDAAAAEgkCAAAFBAAABQUBAAQGAAAUAgJHAgAAABUCBQEJAgEAGQIHAAMCAQAKAgEACQICADYEBwAUAgKOCAAAABUCAwEDAgAAFgICAAkCMzMzMzMz0z8CMzMzMzMz4z8DAQMCApqZmZmZmek/AwMCmpmZmZmZ8T8IAgMEAAAABQYAAAADBAAMBQEYAAAAAAAAAAEAAQABAAAAAAIADQAAAAALAQAAAAA1DwEAeQAAAAAEAwAABQQBAAUFAgAUAQHIAwAAABUBBQEPAQB5AAAAAAQDAAAEBAAABAUAABQBAS0EAAAAFQEFAQUDBQAUAQALBgAAABUBAwEFAwcAFAEA8ggAAAAVAQMCDAILAAAokIAFAwwABQQMAAUFDAAVAgQCBgUCADYGDgAMBxEAAEDwgAQI8AAECW4ABAooABUHBAIQBwZEDQAAABQDAD8SAAAAFQMEAgMEAAA2BRQAEwYAAEYAAwBGAQQARgABABAGBdITAAAACwQAABYFAgAVAwYCmpmZmZmZ6T8CmpmZmZmZCUADBwMIAwkDCgMLAwwDDQMOBAAokIACAAAAAAAA+D8DDwUBDQMQAxEEAEDwgAMSAwUFARMBAAMAARgAAAAAAAAAAAEAAAAAAAAAAQAAAAEAAAABAAAAAAABAAAAAAAAAAAAAAAAAQEBAAAAAAAAAAQAAAAAAQAAAQIAA0EAAABAAAAAFgACAAEGAQEBAQABGAACAAEAAAAAAg==
        """.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: " ", with: "")
        let scriptBytecode = try XCTUnwrap(Data(base64Encoded: scriptBytecodeBase64))
        let plan = NuxMachinePlanSource(
            files: [
                NuxMachineSourceFile(path: "main.pr", text: program),
                NuxMachineSourceFile(path: "scripts/audio.luau", text: script),
            ],
            assets: [
                NuxMachineAsset(path: "audio/chime.wav", kind: .audio, byteCount: UInt64(wav.count)),
            ],
            root: "main",
            app: "app",
            experience: "scene3d-audio-nonblocking",
            version: 1
        )
        let backend = BlockingStartBackend()
        let audioPlayer = Scene3dAudioPlayer(backend: backend)
        let owner = CounterOwner()
        let session = try NuxMachineSession(compiling: plan)
        let edge = NuxMachineEdge(
            session: session,
            store: NuxMachineStandInStore(),
            bytes: StaticByteSource(payloads: [
                "scripts/audio.luau": scriptBytecode,
                "audio/chime.wav": wav,
            ]),
            scene3dAudio: audioPlayer,
            onReport: { owner.heard($0) }
        )
        defer { backend.allowStartFinish.signal() }
        let now: Int64 = 10 * 3_600_000
        await edge.start(event: "opened", now: now)
        await edge.assetsAnswered()
        let frameStart = Date()
        await edge.frame(elapsedSeconds: 0, now: now)
        await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + 16)
        XCTAssertLessThan(Date().timeIntervalSince(frameStart), 0.5, "frame() must not block on cold <scene3d> audio startup")
        XCTAssertEqual(backend.startEntered.wait(timeout: .now() + 2.0), .success)
        backend.allowStartFinish.signal()
        await audioPlayer.waitForPendingProcessorSyncsForTesting()
        XCTAssertEqual(backend.snapshotStartedPaths(), ["audio/chime.wav"])
        try await edge.close()
        await audioPlayer.waitForPendingProcessorSyncsForTesting()
        XCTAssertTrue(backend.isDisposed)
    }
}
#endif
