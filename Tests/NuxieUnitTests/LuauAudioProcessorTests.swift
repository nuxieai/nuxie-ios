#if (os(iOS) || os(macOS)) && !targetEnvironment(macCatalyst)
import AVFoundation
import Foundation
import XCTest
@testable import NuxEngine
#if os(iOS) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import NuxMachine
#endif

/// Cross-platform (iOS Simulator + macOS) unit tests for `NuxAudioProcessorMixer`
/// and `NuxAudioProcessorRawHandle` real-time planar rendering.
final class LuauAudioProcessorRuntimeTests: XCTestCase {
    func test_empty_surface_mixer_retain_copy_configure_and_manual_engine_silence() async throws {
        try XCTSkipUnless(
            NuxAudioProcessorMixer.isSupported,
            "Linked Nux.xcframework predates NUX_AUDIO_PROCESSOR_CAPI"
        )

        let runtime = try await NuxieNativeRuntime.openEmptySurface(
            width: 390,
            height: 844,
            assets: [],
            pixelWidth: 390,
            pixelHeight: 844,
            sharedRenderer: nil
        )
        defer {
            let target = runtime
            Task { try? await target.close() }
        }

        try await runtime.configureAudioProcessor(sampleRate: 48_000, channels: 2, maxFrames: 512)
        let retainedMixer = try await runtime.retainAudioProcessorMixer()
        let mixer = try XCTUnwrap(retainedMixer)
        let copy = try XCTUnwrap(mixer.retainCopy())
        let rawHandle = try XCTUnwrap(mixer.retainRawHandle())

        XCTAssertEqual(mixer.activeCount, 0)
        XCTAssertEqual(copy.activeCount, 0)
        XCTAssertEqual(rawHandle.activeCount, 0)

        // Direct planar pull must overwrite sentinel buffer with exact 0.0 silence.
        var left = [Float](repeating: 0.75, count: 256)
        var right = [Float](repeating: -0.75, count: 256)
        let written: UInt32 = left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                mixer.renderPlanar(
                    left: lBuf.baseAddress!,
                    right: rBuf.baseAddress!,
                    frameCount: 256,
                    sampleRate: 48_000
                )
            }
        }
        XCTAssertEqual(written, 256)
        XCTAssertTrue(left.allSatisfy { $0 == 0.0 })
        XCTAssertTrue(right.allSatisfy { $0 == 0.0 })

        // Pull through real AVAudioEngine offline manual rendering mode.
        let engine = AVAudioEngine()
        let format = try XCTUnwrap(
            AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 48_000,
                channels: 2,
                interleaved: false
            )
        )
        let sourceNode = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            _ = rawHandle.renderAudioBufferList(
                audioBufferList,
                frameCount: frameCount,
                sampleRate: 48_000
            )
            return noErr
        }
        engine.attach(sourceNode)
        engine.connect(sourceNode, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        try engine.start()

        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
        let status = try engine.renderOffline(512, to: buffer)
        XCTAssertEqual(status, .success)
        XCTAssertEqual(buffer.frameLength, 512)
        let channelData = try XCTUnwrap(buffer.floatChannelData)
        for ch in 0..<2 {
            for i in 0..<512 {
                XCTAssertEqual(channelData[ch][i], 0.0)
            }
        }

        // Always stop & detach BEFORE releasing the raw C NuxAudioMixer handle.
        engine.stop()
        engine.disconnectNodeOutput(sourceNode)
        engine.detach(sourceNode)
        rawHandle.release()

        try await runtime.close()
    }
}

#if os(iOS) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
/// End-to-end iOS Simulator tests proving real compiled Primer singing-bowl
/// Luau audio processors flow from `NuxMachineEdge` -> `NuxAudioProcessorMixer`
/// -> `Scene3dAudioPlayer` -> real-time-safe `AVAudioSourceNode` -> CoreAudio
/// `AVAudioEngine` with auto-idle hysteresis, multi-screen isolation, and zero
/// overhead when unused.
final class LuauAudioProcessorIntegrationTests: XCTestCase {
    private enum SingingBowlBundle {
        static let planBase64 = """
        UFJNUCQAAQAAAAAAAAABAAAAAAAAAAABFQAAAAEDCAEAAAAHAAAAAAQAAAAACAMAAAAHBAAAAAIAAAAABwYAAAAAAAAAAAcG
        AAAAAAAAAAAHBgAAAAAAAAAABwYAAAAAAAAAAAcGAAAAAAAAAAAHBgAAAAAAAAAABwYAAAAAAAAAAAcGAAAAAAAAAAAHBgAA
        AAAAAAAABwYAAAAAAAAAAAcGAAAAAAAAAAAHBgAAAAAAAAAABwYAAAAAAAAAAAcGAAAAAAAAAAAHBgAAAAMAAAAACQAAAAMA
        AAADAAAAAAAAAAADAAAABAAAAAAAAAAAAwAAAAUAAAACAAAAAAMAAAAGAAAAAQAAAAAFAAAABwAAAAQAAAAABQAAAAgAAAAA
        AAAAABQAAAAEAAAAAAAAAAAUAAAABQAAAAIAAAAAFAAAAAYAAAABAAAAAAAAAAAAAAAAAAAAAAIAAAACAAAABQAAAAAAAAAC
        AAAAAAABAAAJAAAAAAAAAAIAAAACAAAAAAABAAAAAAAABgAAABkAAAAOAAAAAAAAAAIAAAAOAAAACAAAAAAAARoAAAAPAAAA
        AgAAAAEAAAAWAAAABgAAAAAAARsAAAAQAAAAAwAAAAEAAAAcAAAABAAAAAAAAxwAAAARAAAABAAAAAEAAAAgAAAABAAAAAAA
        Ax0AAAASAAAABQAAAAEAAAAkAAAABgAAAAAAAR4AAAATAAAABgAAAAEAAAAqAAAABQAAAAAAAwcAAAAAAAAAAAAAAAAAAAAB
        AAAAAQAAAAAAAAACAAAAAQAAAAMAAAABAAAABAAAAAAAAAAFAAAAAAAAAAMAAAAKAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAFAAAAAAAAAP////8BAQESDQr/Eg0K/xAAAAAEAAAAAQAAAAAA
        AAAAAAAAAAAAAAAAAAACAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAMAAAAAAAAA/////wEBARINCv8SDQr/EgAA
        AAUAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAMAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAAAAAAD/////AQEB
        Eg0K/xINCv8FAAAAAAAAAAkAAAABAAAAAAAAAAALAAAAAgYAAAAAAAAADAAAAAIHAAAAAAAAAA0AAAACCAAAAAEAAAARAAAA
        AgwAAAAAAAAAAAAAAAMAAAAAAAAAAAAAAA4AAAAEAAAABAAAAAAAAQAAAAABAAAACQAAAAgAAAACAAAAAAABAQAAAAAAAAAO
        AAAACgAAAAQAAAAAAAEAAAAAAAAAAAAAAAAOAAAAAAAAAAIAAAAAAAAAAAAAAAAABQAAAAAAAAADAAAAAAAAAAAFAAAABQAA
        AAAAAAADAAAAAAAAAAAKAAAABAAAAAAAAAADAgAAAAAAAAAOAAAACwAAAAAAAAADAAAAAAAAAAAZAAAABAAAAAAAAAADBAAA
        AAAAAAAdAAAACwAAAAAAAAADAAAAAAAAAAAoAAAABAAAAAAAAAADBgAAAAAAAAAsAAAACwAAAAEAAAACAAAAAAAAAAAANwAA
        AAUAAAABAAAAAwgAAAAAAAAAPAAAAAUAAAABAAAAAwgAAAAAAAAAQQAAAAQAAAABAAAAAwoAAAAAAAAARQAAAAsAAAACAAAA
        AgAAAAAAAAAAAFAAAAAFAAAAAgAAAAMMAAAAAAAAAFUAAAAEAAAAWQAAAJkBAAAAAAACAAAAAEjuAQAAAAACAAAACQAAAAAU
        AAEAAAAACwAAAAAAAAAAEgABAgAAAAsAAAABAAAAAKQBAQAAAAAMAAAAAAAAAACZAQAMAAAAAgAAAAEBAAAASO4BAAAAAA4A
        AAAKAAAAAFsCAQAAAAAYAAAAAgAAAABjAgECAAAAGgAAAAEAAAAApAEBAAAAABsAAAAAAAAAAJkBABsAAAADAAAAAQIAAABI
        7gEAAAAAHgAAAAoAAAAAnAIBAAAAACgAAAACAAAAAKQBAQAAAAAqAAAAAAAAAACZAQAqAAAAAgAAAABI7gEAAAAALAAAAAIA
        AAAAhgABAAAAAC4AAAABAAAAAIcAAQIAAAAvAAAAAgAAAACJAAECAAAAMQAAAAQAAAAAFAABBAAAADUAAAAAAAAAABIAAQUA
        AAA1AAAAAQAAAACQAAEEAAAANgAAAAIAAAAAkAABBAAAADgAAAACAAAAAJwCAQIAAAA6AAAAAAAAAACkAQEAAAAAOgAAAAAA
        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
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAABFAAAAAAAAwAAABMAAAAUAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAQAAAAAE
        AAAAAAAAAAAAAAEVAAAAFgAAAAAAAAAAAAAAAQAAAAEAAAAAAAAAAAEEAAAAAQAAAAAAAAAAAAABFwAAABgAAAAAAAAAAAAA
        AAIAAAABAAAAAAAAAAABBQAAAAAAAAAAAAAAAAAAAQAAAAAAAAAABQAAAAAAAAABLwAAAAIAAAAAAAAAAAACAgAAAAAAAAAA
        AAAAAAAAAAIDAAAAAAAAAAAAAAAAAAAAAgQAAAAAAAAAAAAAAAEAAAACBQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAA
        AAACAAAADwAAAAkAAAACAQAAAAAAAAAAAAAAAAADAAAADwAAAAoAAAACAgAAAAAAAAAAAAAAAAAEAAAADwAAAAsAAAACAwAA
        AAAAAAAAAAEAAAACAAAADwAAAA0AAAACAAAAAAAAAAAAAAAAAAACAAAAAQEfAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAEBASAAAAAAAQEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAgAAAAcAAABzdGFydGVkAAAAAA8AAABvcGVuX3F1aWV0X29ubHkAAAAABAAAAAEABQ8AAABhdWRpby9ib3dsLmx1YXUF
        GAAAAHNjcmlwdHMvYm93bF9jYW52YXMubHVhdQUZAAAAc2NyaXB0cy9xdWlldF9jYW52YXMubHVhdQAAAAAAAAAALgAAAAAA
        AAAUAAAAc2luZ2luZy1ib3dsLWZpeHR1cmUDAAAAbmF2AgAAAGlkBQAAAHJvdXRlBgAAAHBhcmFtcwUAAABxdWVyeQcAAABl
        bnRyaWVzBAAAAG5leHQKAAAAYm93bEFjdGl2ZQoAAABCb3dsU2NyZWVuBgAAAG9uU3RvcAcAAABvblN0YXJ0DAAAAG9uT3Bl
        blNlY29uZAkAAABmb250LXNpemUDAAAAdGFwEAAAAEJvd2xTZWNvbmRTY3JlZW4HAAAAb25DbG9zZQsAAABRdWlldFNjcmVl
        bgQAAABib3dsAQAAAC8FAAAAYm93bDIGAAAAL2Jvd2wyBQAAAHF1aWV0BgAAAC9xdWlldAoAAABiZWdpbl9ib3dsCwAAAGJl
        Z2luX3F1aWV0BwAAAHNpbGVuY2UEAAAAcmluZxAAAABvcGVuX3NlY29uZF9ib3dsCQAAAGNsb3NlX3RvcAcAAABzdGFydGVk
        DwAAAG9wZW5fcXVpZXRfb25seQYAAABjb2x1bW4YAAAAc2NyaXB0cy9ib3dsX2NhbnZhcy5sdWF1CAAAAHN0b3AtYnRuBAAA
        AHRleHQEAAAAU3RvcAYAAABTeXN0ZW0JAAAAc3RhcnQtYnRuBQAAAFN0YXJ0CgAAAHNlY29uZC1idG4GAAAAU2Vjb25kCQAA
        AGNsb3NlLWJ0bgUAAABDbG9zZRkAAABzY3JpcHRzL3F1aWV0X2NhbnZhcy5sdWF1MQAAADUBMAEAAAAAAADwPzBLAgEAAAAA
        AADwPyAwGQAAMEsCAQAAAAAAAPA/IDABAAAAAAAA8D82AQAAAAwAAAAANQIAAAAAAAA1AzYAAAAABDAMAAAAADUCAgAAAAAA
        NQM2AAAAAAQwAQAAAAAAAAAANgEAAAAEMAEAAAAAAADwPzYBAAAABDAMAAAAADUCAQAAAAAANQM2AAAAAAQwDAAAAAA1BDYA
        AAAABDAMAQAAADAAAAAA
        """

        static let bowlProcessorBase64 = """
        AAcDDAJzcgJjaAZwaGFzZUwGcGhhc2VSBGZyZXEEaW5pdARtYXRoAnBpA3NpbgZidWZmZXIId3JpdGVmMzIHcHJvY2VzcwAD
        BgUAAAAAEhABAC8AAAAAEAMAZwEAAAAEBQAAEAUAwAIAAAAEBQAAEAUA8AMAAAAaBAMADwUEVQQAAAAZBQEABAWwARAFAFUE
        AAAAFgABAAUDAQMCAwMDBAMFAAIGARgAAAEAAQAAAQAAAQAAAAAAAAEDAAAAABADAAAAAG4EBgIADAcCAAAEAIAjBQYHDwYA
        VQMAAAAjBAUGDwUALwQAAAAkAwQFBAcCAAwIAgAABACAIwYHCA8IAFUDAAAAKQcIBSMFBgcPBgAvBAAAACQEBQYEBwAAKAUC
        BgQGAQA4BVQADwsAwAgAAABJGAsCDAoKAAAkAIAVCgICKQkKBw8NAMAIAAAAKQwNDEkYDAIMCwoAACQAgBULAgIpCgsLIQgJ
        Cg8MAPANAAAASRgMAgwLCgAAJACAFQsCAikKCwcPDgDwDQAAACkNDgxJGA0CDAwKAAAkAIAVDAICKQsMCyEJCgsPCwDACAAA
        ACEKCwMQCgDACAAAAA8LAPANAAAAIQoLBBAKAPANAAAADwoAZw4AAAAECwIAHwsZAAoAAAAPDgBnDgAAACMNBw4pDA0PPEsB
        BQwIAAAGCwEABg0IAAwKEgAARACBFQoEAQ8PAGcOAAAAIw4HDycNDgYpDA0PPEsBBQwJAAAGCwEABg0JAAwKEgAARACBFQoE
        ARcADAAPCgBnDgAAAE8KCQAGAACAKQwHDzxLAQUMCAAABgsBAAYNCAAMChIAAEQAgRUKBAE5Baz/FgABABMDBwMIBAAEAIAD
        BQMBAj81XrpJDPA/AgAAAAAAAPA/AmZmZmZmZtY/AwMDCQQAJACAArgehetRuL4/AgAAAAAAAABAAwQDAgIAAAAAAAAQQAMK
        AwsEAEQAgQAJDAEYAAAAAAAAAAAAAAEAAAAAAAAAAAAAAQAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAQAA
        AAABAAAAAAEAAAAAAQAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAQAAAAEAAAAAAAAA9wwKAAAAAAIAAAECAAlBAAAANgACAEAB
        AwAQAQATAAAAAEABBAAQAQDrAQAAABYAAgAFAwYDDAUCAAEGAAYBAgABAQABGAAAAQAABwAAAAEAAAAAAg==
        """

        static let bowlCanvasBase64 = """
        AAcDDApib3dsQWN0aXZlB3N0YXJ0ZWQFQXVkaW8Fc3RhcnQPYXVkaW8vYm93bC5sdWF1BGZyZXEEYm93bARzdG9wCHN5bmNC
        b3dsBGluaXQHYWR2YW5jZQRkcmF3AAYFAQAAAAAqDwIAeQAAAAAFAwEAHQMCAAIAAAADAQABAwEBABoBDgAPAgDTAgAAABkC
        CwAMAgUAABAwgAUDBgA2BAkAFQIDAhACAGYKAAAAAwIBABACANMCAAAAFgABABkBEgAPAgDTAgAAABoCDwAPAgBmCgAAAE0C
        CQAAAAAADwIAZgoAAAAUAgLaCwAAABUCAgECAgAAEAIAZgoAAAADAgAAEAIA0wIAAAAWAAEADAMBAgAAAAAAAOA/AwIDAwME
        BAAQMIADBQMGAgAAAAAAAHtACAEHCAAAAAMHAwgABwkBGAAAAAAAAAABAAAAAQAAAAAAAAEAAAABAAAAAQAAAAEAAAAAAQAA
        AgAAAggAAAAAAwEBAAAABQkBAAAGAgAAFQECAQMBAQAWAQIAAAAaCgEYAAAAAQAbAAAAAAQCAQAAAAUJAgAABgMAABUCAgED
        AgAAFgICAAAAHgsBGAAAAAEAHwAAAAACAgAAAAABFgABAAAAIgwBGAAjAAAAAAIAAQAAAA02AAkAQAEKAEYCAAAQAQATBgAA
        AEABCwBGAgAAEAEA0gcAAABAAQwAEAEAtAgAAAAWAAIADQMBAgAAAAAAAPA/AwcAAwIBAAMKAwsDDAgGAAEAAAACAwAAAAQF
        AAAABv////8H/////wj/////BgEGAgYDAwECAxUAARgABAAAAAQAAAAEAAAAFgAAAAACAAABAgAFQQAAAEAAAABAAQEARgAA
        ABYBAgACBgAGBAIABAEAARgABg4AAAEAAAAABQ==
        """

        static let quietCanvasBase64 = """
        AAcDAwRpbml0B2FkdmFuY2UEZHJhdwAFAgEAAAAAAgMBAQAWAQIAAAAFAQEYAAAGAAAAAAMCAAAAAAIDAgAAFgICAAAACAIB
        GAAACQAAAAACAgAAAAABFgABAAAACwMBGAAMAAAAAAIAAAAAAAs2AAMAQAEEABABABMAAAAAQAEFABABANIBAAAAQAEGABAB
        ALQCAAAAFgACAAcDAQMCAwMFAwABAgYABgEGAgMAAQIDAAEYAAEAAAMAAAMAAAAEAAAAAAEAAAECAANBAAAAQAAAABYAAgAB
        BgMBAwEAARgAAgABAAAAAAQ=
        """

        static func decode(_ base64: String) throws -> Data {
            let compact = base64.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: " ", with: "")
            return try XCTUnwrap(Data(base64Encoded: compact))
        }

        static func planData() throws -> Data {
            try decode(planBase64)
        }

        static func byteSource() throws -> StaticByteSource {
            StaticByteSource(payloads: [
                "audio/bowl.luau": try decode(bowlProcessorBase64),
                "scripts/bowl_canvas.luau": try decode(bowlCanvasBase64),
                "scripts/quiet_canvas.luau": try decode(quietCanvasBase64),
            ])
        }
    }

    private struct StaticByteSource: NuxMachineByteSource {
        let payloads: [String: Data]

        func bytes(for path: String) async throws -> Data {
            guard let data = payloads[path] else {
                throw NSError(
                    domain: "LuauAudioProcessorIntegrationTests",
                    code: 404,
                    userInfo: [NSLocalizedDescriptionKey: "missing test asset \(path)"]
                )
            }
            return data
        }
    }

    private struct NoopStore: NuxMachineStore {
        func perform(_ call: NuxMachineCall) -> Task<NuxMachineReply, any Error> {
            Task { throw NuxMachineStoreFault.unknownExtern("\(call)") }
        }
    }

    private final class RecordingAudioBackend: Scene3dAudioBackend, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var attachedIds: [UInt64] = []
        private(set) var detachedIds: [UInt64] = []
        private(set) var preclaimCount = 0
        private(set) var resumePreclaimCount = 0
        private(set) var mutedHistory: [Bool] = []
        private(set) var pausedHistory: [Bool] = []
        private(set) var disposed = false
        private var simulatedNeedsRestart = false
        private var failNextAttach = false

        var currentAttachedIds: [UInt64] { lock.withLock { attachedIds } }
        var currentDetachedIds: [UInt64] { lock.withLock { detachedIds } }
        var currentPreclaimCount: Int { lock.withLock { preclaimCount } }
        var currentResumePreclaimCount: Int { lock.withLock { resumePreclaimCount } }
        var isDisposed: Bool { lock.withLock { disposed } }

        func setSimulatedNeedsRestart(_ value: Bool) {
            lock.withLock { simulatedNeedsRestart = value }
        }

        func setFailNextAttach(_ value: Bool) {
            lock.withLock { failNextAttach = value }
        }

        var needsEngineRestart: Bool {
            lock.withLock { simulatedNeedsRestart }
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
            true
        }

        func stopVoice(id: UInt64) {}

        func setMuted(_ muted: Bool) {
            lock.withLock { mutedHistory.append(muted) }
        }

        func setPaused(_ paused: Bool) {
            lock.withLock { pausedHistory.append(paused) }
        }

        func invalidateClip(path: String) {}

        func prepareAudioSessionForPlayback(forResume: Bool) async -> Bool {
            lock.withLock {
                preclaimCount += 1
                if forResume { resumePreclaimCount += 1 }
            }
            return true
        }

        func attachProcessorMixer(
            id: UInt64,
            mixer: NuxAudioProcessorMixer,
            muted: Bool,
            paused: Bool
        ) -> Bool {
            lock.withLock {
                if failNextAttach {
                    failNextAttach = false
                    return false
                }
                simulatedNeedsRestart = false
                attachedIds.append(id)
                return true
            }
        }

        func detachProcessorMixer(id: UInt64) {
            lock.withLock { detachedIds.append(id) }
        }

        func dispose() {
            lock.withLock { disposed = true }
        }
    }

    @MainActor
    private final class MockAudioSessionBackend: ExperienceVideoAudioSession.Backend {
        struct ActivationError: Error {}

        var category: AVAudioSession.Category = .soloAmbient
        var mode: AVAudioSession.Mode = .default
        var categoryOptions: AVAudioSession.CategoryOptions = []
        var failActivation = false
        var setCategoryCalls: [(AVAudioSession.Category, AVAudioSession.CategoryOptions)] = []
        var setActiveCalls: [Bool] = []

        func setCategory(
            _ category: AVAudioSession.Category,
            mode: AVAudioSession.Mode,
            options: AVAudioSession.CategoryOptions
        ) throws {
            self.category = category
            self.mode = mode
            self.categoryOptions = options
            setCategoryCalls.append((category, options))
        }

        func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
            setActiveCalls.append(active)
            if active && failActivation {
                throw ActivationError()
            }
        }
    }

    private func tap(
        edge: NuxMachineEdge,
        on shown: NuxMachineShown,
        x: Float,
        y: Float,
        now: Int64
    ) async {
        let down = NuxieNativePointerEvent(kind: .down, x: x, y: y, pointerID: 1, timestamp: Float(now) / 1000.0)
        let up = NuxieNativePointerEvent(kind: .up, x: x, y: y, pointerID: 1, timestamp: Float(now + 16) / 1000.0)
        await edge.frame(pointers: [down], on: shown, elapsedSeconds: 1.0 / 60.0, now: now)
        await edge.frame(pointers: [up], on: shown, elapsedSeconds: 1.0 / 60.0, now: now + 16)
        await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + 32)
    }

    func test_singing_bowl_plan_renders_nonzero_finite_pcm_direct_and_via_av_audio_engine_manual_rendering() async throws {
        try XCTSkipUnless(
            NuxAudioProcessorMixer.isSupported,
            "Linked Nux.xcframework predates NUX_AUDIO_PROCESSOR_CAPI"
        )

        let backend = RecordingAudioBackend()
        let audioPlayer = Scene3dAudioPlayer(backend: backend)
        let session = try NuxMachineSession(plan: try SingingBowlBundle.planData())
        let edge = NuxMachineEdge(
            session: session,
            store: NoopStore(),
            bytes: try SingingBowlBundle.byteSource(),
            scene3dAudio: audioPlayer,
            onReport: { _ in }
        )
        let now: Int64 = 1_000_000

        do {
            await edge.start(event: "started", now: now)
            await edge.assetsAnswered()
            await edge.frame(elapsedSeconds: 0, now: now)
            await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + 16)

            let fault = await edge.fault
            XCTAssertNil(fault, "singing bowl edge faulted: \(String(describing: fault))")

            let mountedScreen = await edge.screen()
            let screen = try XCTUnwrap(mountedScreen, "bowl screen should be mounted")
            let retainedMixer = try await screen.retainAudioProcessorMixer()
            let mixer = try XCTUnwrap(retainedMixer)
            XCTAssertEqual(mixer.activeCount, 1, "bowl canvas should start exactly 1 Luau audio processor")
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 1)

            // 1. Direct planar pull through NuxAudioProcessorMixer.renderPlanar:
            // allow brief startup for the Luau processor VM worker thread to become ready.
            var left = [Float](repeating: 0, count: 256)
            var right = [Float](repeating: 0, count: 256)
            var peakLeft: Float = 0
            var peakRight: Float = 0
            var maxStereoDelta: Float = 0
            for _ in 0..<80 {
                let written: UInt32 = left.withUnsafeMutableBufferPointer { lBuf in
                    right.withUnsafeMutableBufferPointer { rBuf in
                        mixer.renderPlanar(
                            left: lBuf.baseAddress!,
                            right: rBuf.baseAddress!,
                            frameCount: 256,
                            sampleRate: 48_000
                        )
                    }
                }
                XCTAssertEqual(written, 256)
                for i in 0..<256 {
                    let l = left[i]
                    let r = right[i]
                    XCTAssertTrue(l.isFinite && l >= -1.0 && l <= 1.0)
                    XCTAssertTrue(r.isFinite && r >= -1.0 && r <= 1.0)
                    peakLeft = max(peakLeft, abs(l))
                    peakRight = max(peakRight, abs(r))
                    maxStereoDelta = max(maxStereoDelta, abs(l - r))
                }
                if peakLeft > 0.05 && peakRight > 0.05 && maxStereoDelta > 1e-4 {
                    break
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertGreaterThan(peakLeft, 0.05, "expected non-zero left channel PCM from singing bowl")
            XCTAssertGreaterThan(peakRight, 0.05, "expected non-zero right channel PCM from singing bowl")
            XCTAssertGreaterThan(maxStereoDelta, 1e-4, "expected distinct stereo L/R detuned channels")

            // 2. Real CoreAudio AVAudioEngine offline manual rendering mode through the
            // exact production `Scene3dAudioPlayer.makeAudioProcessorSourceNode(...)`.
            let rawHandle = try XCTUnwrap(mixer.retainRawHandle())
            let engine = AVAudioEngine()
            let masterMixer = AVAudioMixerNode()
            let format = try XCTUnwrap(
                AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: 48_000,
                    channels: 2,
                    interleaved: false
                )
            )
            let sourceNode = Scene3dAudioPlayer.makeAudioProcessorSourceNode(
                rawHandle: rawHandle,
                sampleRate: 48_000,
                format: format
            )
            engine.attach(masterMixer)
            engine.attach(sourceNode)
            engine.connect(sourceNode, to: masterMixer, format: format)
            engine.connect(masterMixer, to: engine.mainMixerNode, format: format)
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
            try engine.start()

            let pcmBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
            var enginePeakL: Float = 0
            var enginePeakR: Float = 0
            for _ in 0..<8 {
                let status = try engine.renderOffline(512, to: pcmBuffer)
                XCTAssertEqual(status, .success)
                XCTAssertEqual(pcmBuffer.frameLength, 512)
                let channels = try XCTUnwrap(pcmBuffer.floatChannelData)
                for i in 0..<512 {
                    let l = channels[0][i]
                    let r = channels[1][i]
                    XCTAssertTrue(l.isFinite && l >= -1.0 && l <= 1.0)
                    XCTAssertTrue(r.isFinite && r >= -1.0 && r <= 1.0)
                    enginePeakL = max(enginePeakL, abs(l))
                    enginePeakR = max(enginePeakR, abs(r))
                }
            }
            XCTAssertGreaterThan(enginePeakL, 0.05, "AVAudioEngine manual render must pull real non-zero left PCM")
            XCTAssertGreaterThan(enginePeakR, 0.05, "AVAudioEngine manual render must pull real non-zero right PCM")

            // 3. Close edge -> player frees -> retained mixer drops to activeCount == 0 and emits pure 0.0 silence!
            try await edge.close()
            XCTAssertEqual(mixer.activeCount, 0)
            XCTAssertEqual(rawHandle.activeCount, 0)
            XCTAssertTrue(backend.isDisposed)

            left = [Float](repeating: 0.5, count: 256)
            right = [Float](repeating: -0.5, count: 256)
            let postWritten: UInt32 = left.withUnsafeMutableBufferPointer { lBuf in
                right.withUnsafeMutableBufferPointer { rBuf in
                    mixer.renderPlanar(
                        left: lBuf.baseAddress!,
                        right: rBuf.baseAddress!,
                        frameCount: 256,
                        sampleRate: 48_000
                    )
                }
            }
            XCTAssertEqual(postWritten, 256)
            XCTAssertTrue(left.allSatisfy { $0 == 0.0 }, "retained mixer must emit exact silence after close")
            XCTAssertTrue(right.allSatisfy { $0 == 0.0 }, "retained mixer must emit exact silence after close")

            let postStatus = try engine.renderOffline(512, to: pcmBuffer)
            XCTAssertEqual(postStatus, .success)
            let postChannels = try XCTUnwrap(pcmBuffer.floatChannelData)
            for ch in 0..<2 {
                for i in 0..<512 {
                    XCTAssertEqual(postChannels[ch][i], 0.0, "AVAudioEngine output must be exact 0.0 after close")
                }
            }

            // Stop & detach before releasing the C NuxAudioMixer reference.
            engine.stop()
            engine.disconnectNodeOutput(sourceNode)
            engine.detach(sourceNode)
            engine.detach(masterMixer)
            rawHandle.release()
        } catch {
            try? await edge.close()
            throw error
        }
    }

    func test_singing_bowl_auto_idle_hysteresis_and_retrigger() async throws {
        try XCTSkipUnless(
            NuxAudioProcessorMixer.isSupported,
            "Linked Nux.xcframework predates NUX_AUDIO_PROCESSOR_CAPI"
        )

        let backend = RecordingAudioBackend()
        let audioPlayer = Scene3dAudioPlayer(processorIdleHysteresis: 0.08, backend: backend)
        let session = try NuxMachineSession(plan: try SingingBowlBundle.planData())
        let edge = NuxMachineEdge(
            session: session,
            store: NoopStore(),
            bytes: try SingingBowlBundle.byteSource(),
            scene3dAudio: audioPlayer,
            onReport: { _ in }
        )
        let now: Int64 = 2_000_000

        do {
            await edge.start(event: "started", now: now)
            await edge.assetsAnswered()
            // Frame 0 settles assets and opens the screen player; frame 1 runs its
            // first step, laying out buttons and invoking BowlCanvas.init().
            await edge.frame(elapsedSeconds: 0, now: now)
            await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + 16)
            let currentShown = await edge.shown
            let shown = try XCTUnwrap(currentShown)
            let mountedScreen = await edge.screen()
            let screen = try XCTUnwrap(mountedScreen)
            let retainedMixer = try await screen.retainAudioProcessorMixer()
            let mixer = try XCTUnwrap(retainedMixer)
            XCTAssertEqual(mixer.activeCount, 1)
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 1)
            XCTAssertEqual(backend.currentAttachedIds, [1])
            XCTAssertEqual(backend.currentPreclaimCount, 1)

            // Tap Stop button (y = 240..300 below the 240pt canvas).
            await tap(edge: edge, on: shown, x: 100, y: 270, now: now + 50)
            XCTAssertEqual(mixer.activeCount, 0, "tapping Stop must stop the Luau audio processor")
            // Immediately after stop, hysteresis keeps the node warm briefly.
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 1)

            // Wait past the 80ms idle hysteresis for automatic detach.
            let deadline = Date().addingTimeInterval(1.5)
            while audioPlayer.activeProcessorMixerCount > 0 && Date() < deadline {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 0, "idle hysteresis must detach inactive mixer")
            XCTAssertEqual(audioPlayer.registeredProcessorMixerCount, 0, "idle detach must release mixer registration")
            XCTAssertEqual(backend.currentDetachedIds, [1])

            // Tap Start button (y = 300..360) -> must immediately re-attach!
            await tap(edge: edge, on: shown, x: 100, y: 330, now: now + 500)
            XCTAssertEqual(mixer.activeCount, 1, "tapping Start must re-start the singing bowl processor")
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 1)
            XCTAssertEqual(backend.currentAttachedIds, [1, 1])

            try await edge.close()
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 0)
            XCTAssertTrue(backend.isDisposed)
        } catch {
            try? await edge.close()
            throw error
        }
    }

    func test_quiet_script_screen_never_attaches_audio_source_or_touches_audio_session() async throws {
        try XCTSkipUnless(
            NuxAudioProcessorMixer.isSupported,
            "Linked Nux.xcframework predates NUX_AUDIO_PROCESSOR_CAPI"
        )

        let mockSession = await MainActor.run { () -> MockAudioSessionBackend in
            let mock = MockAudioSessionBackend()
            ExperienceVideoAudioSession.setBackendForTesting(mock)
            return mock
        }
        defer {
            Task { @MainActor in
                ExperienceVideoAudioSession.setBackendForTesting(nil)
            }
        }

        let audioPlayer = Scene3dAudioPlayer()
        let session = try NuxMachineSession(plan: try SingingBowlBundle.planData())
        let edge = NuxMachineEdge(
            session: session,
            store: NoopStore(),
            bytes: try SingingBowlBundle.byteSource(),
            scene3dAudio: audioPlayer,
            onReport: { _ in }
        )
        let now: Int64 = 3_000_000

        do {
            await edge.start(event: "open_quiet_only", now: now)
            await edge.assetsAnswered()
            for step in 0..<8 {
                await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + Int64(step) * 16)
            }
            let fault = await edge.fault
            XCTAssertNil(fault)
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 0)

            let (activePlayers, setCategoryCount, setActiveCount) = await MainActor.run {
                (
                    ExperienceVideoAudioSession.activePlayerCount,
                    mockSession.setCategoryCalls.count,
                    mockSession.setActiveCalls.count
                )
            }
            XCTAssertEqual(activePlayers, 0)
            XCTAssertEqual(setCategoryCount, 0, "quiet script screen must never configure AVAudioSession")
            XCTAssertEqual(setActiveCount, 0, "quiet script screen must never activate AVAudioSession")

            try await edge.close()
        } catch {
            try? await edge.close()
            throw error
        }
    }

    func test_multi_screen_push_pop_isolates_mixers_and_detaches_popped_screen_immediately() async throws {
        try XCTSkipUnless(
            NuxAudioProcessorMixer.isSupported,
            "Linked Nux.xcframework predates NUX_AUDIO_PROCESSOR_CAPI"
        )

        let backend = RecordingAudioBackend()
        let audioPlayer = Scene3dAudioPlayer(processorIdleHysteresis: 5.0, backend: backend)
        let session = try NuxMachineSession(plan: try SingingBowlBundle.planData())
        let edge = NuxMachineEdge(
            session: session,
            store: NoopStore(),
            bytes: try SingingBowlBundle.byteSource(),
            scene3dAudio: audioPlayer,
            onReport: { _ in }
        )
        let now: Int64 = 4_000_000

        do {
            await edge.start(event: "started", now: now)
            await edge.assetsAnswered()
            await edge.frame(elapsedSeconds: 0, now: now)
            await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + 16)

            let currentScreen1Shown = await edge.shown
            let screen1Shown = try XCTUnwrap(currentScreen1Shown)
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 1)
            XCTAssertEqual(backend.currentAttachedIds, [1])

            // Tap Second button (y = 360..420) to push BowlSecondScreen.
            await tap(edge: edge, on: screen1Shown, x: 100, y: 390, now: now + 50)
            await edge.assetsAnswered()
            await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + 100)
            await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + 116)

            let stackAfterPush = await edge.stack
            XCTAssertEqual(stackAfterPush.count, 2, "expected 2 screens on stack after push")
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 2)
            XCTAssertEqual(backend.currentAttachedIds, [1, 2])

            // Tap Close button on Screen 2 (y = 240..300) to pop Screen 2.
            let currentScreen2Shown = await edge.shown
            let screen2Shown = try XCTUnwrap(currentScreen2Shown)
            XCTAssertNotEqual(screen2Shown, screen1Shown)
            await tap(edge: edge, on: screen2Shown, x: 100, y: 270, now: now + 200)

            let stackAfterPop = await edge.stack
            XCTAssertEqual(stackAfterPop.count, 1, "expected Screen 2 popped")
            // Screen 2 detaches IMMEDIATELY (not waiting for the 5.0s hysteresis!),
            // while Screen 1 remains attached and playing.
            XCTAssertEqual(backend.currentDetachedIds, [2])
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 1)

            try await edge.close()
            XCTAssertEqual(backend.currentDetachedIds, [2, 1])
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 0)
            XCTAssertTrue(backend.isDisposed)
        } catch {
            try? await edge.close()
            throw error
        }
    }

    func test_real_av_audio_engine_singing_bowl_session_claim_and_rapid_attach_detach_reconfigure() async throws {
        try XCTSkipUnless(
            NuxAudioProcessorMixer.isSupported,
            "Linked Nux.xcframework predates NUX_AUDIO_PROCESSOR_CAPI"
        )

        let mockSession = await MainActor.run { () -> MockAudioSessionBackend in
            let mock = MockAudioSessionBackend()
            ExperienceVideoAudioSession.setBackendForTesting(mock)
            return mock
        }
        defer {
            Task { @MainActor in
                ExperienceVideoAudioSession.setBackendForTesting(nil)
            }
        }

        let audioPlayer = Scene3dAudioPlayer(processorIdleHysteresis: 0.1)
        let session = try NuxMachineSession(plan: try SingingBowlBundle.planData())
        let edge = NuxMachineEdge(
            session: session,
            store: NoopStore(),
            bytes: try SingingBowlBundle.byteSource(),
            scene3dAudio: audioPlayer,
            onReport: { _ in }
        )
        let now: Int64 = 5_000_000

        do {
            await edge.start(event: "started", now: now)
            await edge.assetsAnswered()
            await edge.frame(elapsedSeconds: 0, now: now)
            await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + 16)

            let mountedScreen = await edge.screen()
            let screen = try XCTUnwrap(mountedScreen)
            let retainedMixer = try await screen.retainAudioProcessorMixer()
            let mixer = try XCTUnwrap(retainedMixer)
            XCTAssertEqual(mixer.activeCount, 1)
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 1)

            // Confirm .ambient (options: []) audio session claim landed on MainActor.
            let (claimedCategory, claimedOptions, activePlayers) = await MainActor.run {
                (
                    mockSession.category,
                    mockSession.categoryOptions,
                    ExperienceVideoAudioSession.activePlayerCount
                )
            }
            XCTAssertEqual(claimedCategory, .ambient)
            XCTAssertEqual(claimedOptions, [])
            XCTAssertEqual(activePlayers, 1)

            // Exercise mute, background pause/resume, and rapid attach/detach/reconfigure
            // while a concurrent reader pulls planar PCM from a retained copy.
            let readerMixer = try XCTUnwrap(mixer.retainCopy())
            let readerDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                var l = [Float](repeating: 0, count: 128)
                var r = [Float](repeating: 0, count: 128)
                for _ in 0..<40 {
                    _ = l.withUnsafeMutableBufferPointer { lBuf in
                        r.withUnsafeMutableBufferPointer { rBuf in
                            readerMixer.renderPlanar(
                                left: lBuf.baseAddress!,
                                right: rBuf.baseAddress!,
                                frameCount: 128,
                                sampleRate: 48_000
                            )
                        }
                    }
                }
                readerDone.signal()
            }

            for iteration in 0..<12 {
                audioPlayer.setMuted(iteration % 2 == 1)
                audioPlayer.setPaused(iteration % 3 == 1)
                if iteration % 4 == 0 {
                    audioPlayer.triggerConfigurationChangeForTesting()
                }
                audioPlayer.removeProcessorMixer(id: 1)
                _ = audioPlayer.syncProcessorMixer(id: 1, mixer: mixer)
            }
            audioPlayer.setMuted(false)
            audioPlayer.setPaused(false)
            audioPlayer.triggerConfigurationChangeForTesting()
            XCTAssertEqual(readerDone.wait(timeout: .now() + 5.0), .success)

            try await edge.close()
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 0)

            // Allow the asynchronous @MainActor release task to settle and verify
            // ExperienceVideoAudioSession returned to 0 active claims.
            let deadline = Date().addingTimeInterval(1.0)
            while Date() < deadline {
                let count = await MainActor.run { ExperienceVideoAudioSession.activePlayerCount }
                if count == 0 { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let finalActivePlayers = await MainActor.run { ExperienceVideoAudioSession.activePlayerCount }
            XCTAssertEqual(finalActivePlayers, 0, "dispose must release ExperienceVideoAudioSession claim")
        } catch {
            try? await edge.close()
            throw error
        }
    }

    func test_failed_audio_session_preclaim_blocks_start_and_recovers_on_next_frame() async throws {
        try XCTSkipUnless(
            NuxAudioProcessorMixer.isSupported,
            "Linked Nux.xcframework predates NUX_AUDIO_PROCESSOR_CAPI"
        )

        let mockSession = await MainActor.run { () -> MockAudioSessionBackend in
            let mock = MockAudioSessionBackend()
            mock.failActivation = true
            ExperienceVideoAudioSession.setBackendForTesting(mock)
            return mock
        }
        defer {
            Task { @MainActor in
                ExperienceVideoAudioSession.setBackendForTesting(nil)
            }
        }

        let audioPlayer = Scene3dAudioPlayer(processorIdleHysteresis: 0.2)
        let session = try NuxMachineSession(plan: try SingingBowlBundle.planData())
        let edge = NuxMachineEdge(
            session: session,
            store: NoopStore(),
            bytes: try SingingBowlBundle.byteSource(),
            scene3dAudio: audioPlayer,
            onReport: { _ in }
        )
        let now: Int64 = 6_000_000

        do {
            await edge.start(event: "started", now: now)
            await edge.assetsAnswered()
            await edge.frame(elapsedSeconds: 0, now: now)
            await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + 16)

            // Preclaim threw: must not attach or start AVAudioEngine without .ambient,
            // and must not leak a stale registration.
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 0)
            XCTAssertEqual(audioPlayer.registeredProcessorMixerCount, 0)
            let activeWhileFailing = await MainActor.run { ExperienceVideoAudioSession.activePlayerCount }
            XCTAssertEqual(activeWhileFailing, 0)

            // Once activation succeeds again, the very next active frame must claim .ambient and attach.
            await MainActor.run { mockSession.failActivation = false }
            await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + 32)
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 1)
            let (recoveredActive, recoveredCategory) = await MainActor.run {
                (ExperienceVideoAudioSession.activePlayerCount, mockSession.category)
            }
            XCTAssertEqual(recoveredActive, 1)
            XCTAssertEqual(recoveredCategory, .ambient)

            try await edge.close()
        } catch {
            try? await edge.close()
            throw error
        }
    }

    func test_presence_background_pause_and_resume_reclaims_ambient_session_before_restarting() async throws {
        try XCTSkipUnless(
            NuxAudioProcessorMixer.isSupported,
            "Linked Nux.xcframework predates NUX_AUDIO_PROCESSOR_CAPI"
        )

        let mockSession = await MainActor.run { () -> MockAudioSessionBackend in
            let mock = MockAudioSessionBackend()
            ExperienceVideoAudioSession.setBackendForTesting(mock)
            return mock
        }
        defer {
            Task { @MainActor in
                ExperienceVideoAudioSession.setBackendForTesting(nil)
            }
        }

        let audioPlayer = Scene3dAudioPlayer(processorIdleHysteresis: 0.5)
        let session = try NuxMachineSession(plan: try SingingBowlBundle.planData())
        let edge = NuxMachineEdge(
            session: session,
            store: NoopStore(),
            bytes: try SingingBowlBundle.byteSource(),
            scene3dAudio: audioPlayer,
            onReport: { _ in }
        )
        let now: Int64 = 7_000_000

        do {
            await edge.start(event: "started", now: now)
            await edge.assetsAnswered()
            await edge.frame(elapsedSeconds: 0, now: now)
            await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + 16)
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 1)

            // Background pauses engine and releases ambient audio session claim.
            await edge.presence(here: false, now: now + 50)
            let pauseDeadline = Date().addingTimeInterval(1.0)
            while Date() < pauseDeadline {
                let count = await MainActor.run { ExperienceVideoAudioSession.activePlayerCount }
                if count == 0 { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let (pausedActive, pausedCategory) = await MainActor.run {
                (ExperienceVideoAudioSession.activePlayerCount, mockSession.category)
            }
            XCTAssertEqual(pausedActive, 0)
            XCTAssertEqual(pausedCategory, .soloAmbient)

            // Returning to foreground awaits ambient session claim BEFORE restarting engine.
            await edge.presence(here: true, now: now + 100)
            let (resumedActive, resumedCategory) = await MainActor.run {
                (ExperienceVideoAudioSession.activePlayerCount, mockSession.category)
            }
            XCTAssertEqual(resumedActive, 1, "ambient session must already be active when presence(here: true) resumes playback")
            XCTAssertEqual(resumedCategory, .ambient)

            try await edge.close()
        } catch {
            try? await edge.close()
            throw error
        }
    }

    func test_failed_engine_restart_retries_on_subsequent_active_sync() async throws {
        try XCTSkipUnless(
            NuxAudioProcessorMixer.isSupported,
            "Linked Nux.xcframework predates NUX_AUDIO_PROCESSOR_CAPI"
        )

        let backend = RecordingAudioBackend()
        let audioPlayer = Scene3dAudioPlayer(processorIdleHysteresis: 1.0, backend: backend)
        let session = try NuxMachineSession(plan: try SingingBowlBundle.planData())
        let edge = NuxMachineEdge(
            session: session,
            store: NoopStore(),
            bytes: try SingingBowlBundle.byteSource(),
            scene3dAudio: audioPlayer,
            onReport: { _ in }
        )
        let now: Int64 = 8_000_000

        do {
            await edge.start(event: "started", now: now)
            await edge.assetsAnswered()
            await edge.frame(elapsedSeconds: 0, now: now)
            await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + 16)
            XCTAssertEqual(backend.currentAttachedIds, [1])
            XCTAssertEqual(backend.currentPreclaimCount, 1)

            // Simulate engine.start() failing during a route configuration change.
            backend.setSimulatedNeedsRestart(true)
            await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + 32)
            XCTAssertEqual(backend.currentPreclaimCount, 2, "failed engine restart must re-preclaim ambient session")
            XCTAssertEqual(backend.currentAttachedIds, [1, 1], "failed engine restart must retry attach/start on next active sync")
            XCTAssertFalse(backend.needsEngineRestart)

            try await edge.close()
        } catch {
            try? await edge.close()
            throw error
        }
    }

    func test_audio_interruption_suppresses_restart_retries_until_ended() async throws {
        try XCTSkipUnless(
            NuxAudioProcessorMixer.isSupported,
            "Linked Nux.xcframework predates NUX_AUDIO_PROCESSOR_CAPI"
        )

        let mockSession = await MainActor.run { () -> MockAudioSessionBackend in
            let mock = MockAudioSessionBackend()
            ExperienceVideoAudioSession.setBackendForTesting(mock)
            return mock
        }
        defer {
            Task { @MainActor in
                ExperienceVideoAudioSession.setBackendForTesting(nil)
            }
        }

        let audioPlayer = Scene3dAudioPlayer(processorIdleHysteresis: 0.5)
        let session = try NuxMachineSession(plan: try SingingBowlBundle.planData())
        let edge = NuxMachineEdge(
            session: session,
            store: NoopStore(),
            bytes: try SingingBowlBundle.byteSource(),
            scene3dAudio: audioPlayer,
            onReport: { _ in }
        )
        let now: Int64 = 9_000_000

        do {
            await edge.start(event: "started", now: now)
            await edge.assetsAnswered()
            await edge.frame(elapsedSeconds: 0, now: now)
            await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + 16)
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 1)

            // Begin audio interruption -> must suppress restart retries and release claim.
            audioPlayer.triggerAudioInterruptionForTesting(began: true)
            XCTAssertFalse(audioPlayer.needsPlaybackRetry, "active interruption must suppress engine restart retries")
            let releaseDeadline = Date().addingTimeInterval(1.0)
            while Date() < releaseDeadline {
                let count = await MainActor.run { ExperienceVideoAudioSession.activePlayerCount }
                if count == 0 { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let activeCallsBeforeSteps = await MainActor.run { mockSession.setActiveCalls.filter { $0 }.count }

            // Stepping while interrupted must not attempt to reactivate AVAudioSession or restart engine.
            for step in 1...4 {
                await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + Int64(step) * 16 + 100)
            }
            XCTAssertFalse(audioPlayer.needsPlaybackRetry)
            let activeCallsDuringInterruption = await MainActor.run { mockSession.setActiveCalls.filter { $0 }.count }
            XCTAssertEqual(
                activeCallsDuringInterruption,
                activeCallsBeforeSteps,
                "must not reactivate audio session while an iOS interruption is in progress"
            )

            // End audio interruption -> must reclaim .ambient and restart playback.
            audioPlayer.triggerAudioInterruptionForTesting(began: false)
            let resumeDeadline = Date().addingTimeInterval(1.0)
            while Date() < resumeDeadline {
                let count = await MainActor.run { ExperienceVideoAudioSession.activePlayerCount }
                if count == 1 { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let (resumedActive, resumedCategory) = await MainActor.run {
                (ExperienceVideoAudioSession.activePlayerCount, mockSession.category)
            }
            XCTAssertEqual(resumedActive, 1)
            XCTAssertEqual(resumedCategory, .ambient)
            XCTAssertFalse(audioPlayer.needsPlaybackRetry)

            try await edge.close()
        } catch {
            try? await edge.close()
            throw error
        }
    }

    func test_failed_resume_preclaim_retries_paused_clip_voices_on_recovery() async throws {
        let mockSession = await MainActor.run { () -> MockAudioSessionBackend in
            let mock = MockAudioSessionBackend()
            ExperienceVideoAudioSession.setBackendForTesting(mock)
            return mock
        }
        defer {
            Task { @MainActor in
                ExperienceVideoAudioSession.setBackendForTesting(nil)
            }
        }

        // Minimal 44.1 kHz mono 16-bit PCM WAV (~20 ms).
        let sampleCount = 882
        let dataByteCount = sampleCount * 2
        var wav = Data(capacity: 44 + dataByteCount)
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) }
        }
        wav.append(contentsOf: "RIFF".utf8)
        appendLE(UInt32(36 + dataByteCount))
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(UInt16(1))
        appendLE(UInt32(44_100))
        appendLE(UInt32(44_100 * 2))
        appendLE(UInt16(2))
        appendLE(UInt16(16))
        wav.append(contentsOf: "data".utf8)
        appendLE(UInt32(dataByteCount))
        for i in 0..<sampleCount {
            appendLE(Int16(sin(Double(i) * 0.1) * 4000.0))
        }

        let audioPlayer = Scene3dAudioPlayer()
        defer { audioPlayer.dispose() }

        audioPlayer.registerClip(path: "sfx/loop.wav", bytes: wav)
        audioPlayer.handle(Scene3dAudioCommand(
            action: .play,
            ownerId: 1,
            path: "sfx/loop.wav",
            volume: 0.7,
            pitch: 1.0,
            looping: true
        ))
        XCTAssertEqual(audioPlayer.activeVoiceCount, 1)

        // Pause releases the ambient session claim.
        await audioPlayer.setPausedAsync(true)
        let pauseDeadline = Date().addingTimeInterval(1.0)
        while Date() < pauseDeadline {
            let count = await MainActor.run { ExperienceVideoAudioSession.activePlayerCount }
            if count == 0 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        // Transiently fail ambient activation during resume: engine must stay stopped
        // and flag `needsPlaybackRetry == true` so clip loops recover on retry.
        await MainActor.run { mockSession.failActivation = true }
        await audioPlayer.setPausedAsync(false)
        XCTAssertTrue(audioPlayer.needsPlaybackRetry)
        let failedResumeActive = await MainActor.run { ExperienceVideoAudioSession.activePlayerCount }
        XCTAssertEqual(failedResumeActive, 0)

        // Clear activation failure and retry -> ambient session + engine + loop resume cleanly.
        await MainActor.run { mockSession.failActivation = false }
        await audioPlayer.retryPlaybackIfNeeded()
        XCTAssertFalse(audioPlayer.needsPlaybackRetry)
        let (recoveredActive, recoveredCategory) = await MainActor.run {
            (ExperienceVideoAudioSession.activePlayerCount, mockSession.category)
        }
        XCTAssertEqual(recoveredActive, 1)
        XCTAssertEqual(recoveredCategory, .ambient)
    }
}
#endif
#endif
