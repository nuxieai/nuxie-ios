#if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import Foundation
import XCTest
import NuxMachine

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
}
#endif
