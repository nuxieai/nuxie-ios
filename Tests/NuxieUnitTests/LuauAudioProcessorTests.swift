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
        UFJNUCwAAQAAAAAAAAABAAAAAAAAAAABFQAAAAEDCAEAAAAHAAAAAAQAAAAACAMAAAAHBAAAAAIA
        AAAABwYAAAAAAAAAAAcGAAAAAAAAAAAHBgAAAAAAAAAABwYAAAAAAAAAAAcGAAAAAAAAAAAHBgAA
        AAAAAAAABwYAAAAAAAAAAAcGAAAAAAAAAAAHBgAAAAAAAAAABwYAAAAAAAAAAAcGAAAAAAAAAAAH
        BgAAAAAAAAAABwYAAAAAAAAAAAcGAAAAAAAAAAAHBgAAAAMAAAAACQAAAAMAAAADAAAAAAAAAAAD
        AAAABAAAAAAAAAAAAwAAAAUAAAACAAAAAAMAAAAGAAAAAQAAAAAFAAAABwAAAAQAAAAABQAAAAgA
        AAAAAAAAABQAAAAEAAAAAAAAAAAUAAAABQAAAAIAAAAAFAAAAAYAAAABAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAgAAAAIAAAAFAAAAAAAAAAIAAAAAAAEAAAkAAAAAAAAAAgAAAAIAAAAAAAEAAAAA
        AAAGAAAAGQAAAA4AAAAAAAAAAgAAAA4AAAAIAAAAAAABGgAAAA8AAAACAAAAAQAAABYAAAAGAAAA
        AAABGwAAABAAAAADAAAAAQAAABwAAAAEAAAAAAADHAAAABEAAAAEAAAAAQAAACAAAAAEAAAAAAAD
        HQAAABIAAAAFAAAAAQAAACQAAAAGAAAAAAABHgAAABMAAAAGAAAAAQAAACoAAAAFAAAAAAADBwAA
        AAAAAAAAAAAAAAAAAAEAAAABAAAAAAAAAAIAAAABAAAAAwAAAAEAAAAEAAAAAAAAAAUAAAAAAAAA
        AwAAAAoAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAUAAAAAAAAA/////wEBARINCv8SDQr/EAAAAAQAAAABAAAAAAAAAAAAAAAAAAAAAAAA
        AAIAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAwAAAAAAAAD/////AQEBEg0K/xINCv8S
        AAAABQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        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
        AgEAAAABAAAAAwAAAPMAAQIAAAALAAAABAAAABIBAgIAAAALAAAACAAAACABAgAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAEUAAAAAAADAAAAEwAAABQAAAAA
        AAAAAAAAAAAAAAABAAAAAAAAAAABAAAAAAQAAAAAAAAAAAAAARUAAAAWAAAAAAAAAAAAAAABAAAA
        AQAAAAAAAAAAAQQAAAABAAAAAAAAAAAAAAEXAAAAGAAAAAAAAAAAAAAAAgAAAAEAAAAAAAAAAAEF
        AAAAAAAAAAAAAAAAAAABAAAAAAAAAAAFAAAAAAAAAAEvAAAAAgAAAAAAAAAAAAICAAAAAAAAAAAA
        AAAAAAAAAgMAAAAAAAAAAAAAAAAAAAACBAAAAAAAAAAAAAAAAQAAAAIFAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAgAAAA8AAAAJAAAAAgEAAAAAAAAAAAAAAAAAAwAAAA8A
        AAAKAAAAAgIAAAAAAAAAAAAAAAAABAAAAA8AAAALAAAAAgMAAAAAAAAAAAABAAAAAgAAAA8AAAAN
        AAAAAgAAAAAAAAAAAAAAAAAAAgAAAAEBHwAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAQEg
        AAAAAAEBAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAIAAAAHAAAAc3RhcnRlZAAAAAAPAAAAb3Blbl9xdWlldF9vbmx5AAAAAAQA
        AAABAAUPAAAAYXVkaW8vYm93bC5sdWF1BRgAAABzY3JpcHRzL2Jvd2xfY2FudmFzLmx1YXUFGQAA
        AHNjcmlwdHMvcXVpZXRfY2FudmFzLmx1YXUAAAAAAAAAAC4AAAAAAAAAFAAAAHNpbmdpbmctYm93
        bC1maXh0dXJlAwAAAG5hdgIAAABpZAUAAAByb3V0ZQYAAABwYXJhbXMFAAAAcXVlcnkHAAAAZW50
        cmllcwQAAABuZXh0CgAAAGJvd2xBY3RpdmUKAAAAQm93bFNjcmVlbgYAAABvblN0b3AHAAAAb25T
        dGFydAwAAABvbk9wZW5TZWNvbmQJAAAAZm9udC1zaXplAwAAAHRhcBAAAABCb3dsU2Vjb25kU2Ny
        ZWVuBwAAAG9uQ2xvc2ULAAAAUXVpZXRTY3JlZW4EAAAAYm93bAEAAAAvBQAAAGJvd2wyBgAAAC9i
        b3dsMgUAAABxdWlldAYAAAAvcXVpZXQKAAAAYmVnaW5fYm93bAsAAABiZWdpbl9xdWlldAcAAABz
        aWxlbmNlBAAAAHJpbmcQAAAAb3Blbl9zZWNvbmRfYm93bAkAAABjbG9zZV90b3AHAAAAc3RhcnRl
        ZA8AAABvcGVuX3F1aWV0X29ubHkGAAAAY29sdW1uGAAAAHNjcmlwdHMvYm93bF9jYW52YXMubHVh
        dQgAAABzdG9wLWJ0bgQAAAB0ZXh0BAAAAFN0b3AGAAAAU3lzdGVtCQAAAHN0YXJ0LWJ0bgUAAABT
        dGFydAoAAABzZWNvbmQtYnRuBgAAAFNlY29uZAkAAABjbG9zZS1idG4FAAAAQ2xvc2UZAAAAc2Ny
        aXB0cy9xdWlldF9jYW52YXMubHVhdTEAAAA1ATABAAAAAAAA8D8wSwIBAAAAAAAA8D8gMBkAADBL
        AgEAAAAAAADwPyAwAQAAAAAAAPA/NgEAAAAMAAAAADUCAAAAAAAANQM2AAAAAAQwDAAAAAA1AgIA
        AAAAADUDNgAAAAAEMAEAAAAAAAAAADYBAAAABDABAAAAAAAA8D82AQAAAAQwDAAAAAA1AgEAAAAA
        ADUDNgAAAAAEMAwAAAAANQQ2AAAAAAQwDAEAAAAwAAAAAA==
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
        private(set) var reconcileCount = 0
        private(set) var mutedHistory: [Bool] = []
        private(set) var pausedHistory: [Bool] = []
        private(set) var disposed = false
        private var simulatedNeedsRestart = false
        private var failNextAttach = false
        private var preclaimEnteredHook: (@Sendable () -> Void)?
        private var preclaimGate: DispatchSemaphore?

        var currentAttachedIds: [UInt64] { lock.withLock { attachedIds } }
        var currentDetachedIds: [UInt64] { lock.withLock { detachedIds } }
        var currentPreclaimCount: Int { lock.withLock { preclaimCount } }
        var currentResumePreclaimCount: Int { lock.withLock { resumePreclaimCount } }
        var currentReconcileCount: Int { lock.withLock { reconcileCount } }
        var isDisposed: Bool { lock.withLock { disposed } }

        func setSimulatedNeedsRestart(_ value: Bool) {
            lock.withLock { simulatedNeedsRestart = value }
        }

        func setFailNextAttach(_ value: Bool) {
            lock.withLock { failNextAttach = value }
        }

        func setPreclaimGate(
            _ semaphore: DispatchSemaphore?,
            onEntered: (@Sendable () -> Void)? = nil
        ) {
            lock.withLock {
                preclaimGate = semaphore
                preclaimEnteredHook = onEntered
            }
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

        func prepareAudioSessionForPlayback(forResume: Bool) -> Bool {
            let (gate, entered): (DispatchSemaphore?, (@Sendable () -> Void)?) = lock.withLock {
                preclaimCount += 1
                if forResume { resumePreclaimCount += 1 }
                return (preclaimGate, preclaimEnteredHook)
            }
            entered?()
            gate?.wait()
            return true
        }

        func reconcileAudioSessionClaim() {
            lock.withLock { reconcileCount += 1 }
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

    private final class MockAudioSessionBackend: ExperienceVideoAudioSession.Backend, @unchecked Sendable {
        struct ActivationError: Error {}

        private let lock = NSLock()
        private var _category: AVAudioSession.Category = .soloAmbient
        private var _mode: AVAudioSession.Mode = .default
        private var _categoryOptions: AVAudioSession.CategoryOptions = []
        private var _failActivation = false
        private var _setCategoryCalls: [(AVAudioSession.Category, AVAudioSession.CategoryOptions)] = []
        private var _setActiveCalls: [Bool] = []
        private var _invokedOnMainThread = false

        var category: AVAudioSession.Category { lock.withLock { _category } }
        var mode: AVAudioSession.Mode { lock.withLock { _mode } }
        var categoryOptions: AVAudioSession.CategoryOptions { lock.withLock { _categoryOptions } }
        var failActivation: Bool {
            get { lock.withLock { _failActivation } }
            set { lock.withLock { _failActivation = newValue } }
        }
        var setCategoryCalls: [(AVAudioSession.Category, AVAudioSession.CategoryOptions)] {
            lock.withLock { _setCategoryCalls }
        }
        var setActiveCalls: [Bool] {
            lock.withLock { _setActiveCalls }
        }
        var invokedOnMainThread: Bool {
            lock.withLock { _invokedOnMainThread }
        }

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
                _setCategoryCalls.append((category, options))
            }
        }

        func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
            let onMain = Thread.isMainThread
            let shouldFail: Bool = lock.withLock {
                if onMain { _invokedOnMainThread = true }
                _setActiveCalls.append(active)
                return active && _failActivation
            }
            if shouldFail {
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
            await audioPlayer.waitForPendingProcessorSyncsForTesting()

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
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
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
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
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

        let mockSession = MockAudioSessionBackend()
        ExperienceVideoAudioSession.setBackendForTesting(mockSession)
        defer {
            ExperienceVideoAudioSession.setBackendForTesting(nil)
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
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            let fault = await edge.fault
            XCTAssertNil(fault)
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 0)

            XCTAssertEqual(ExperienceVideoAudioSession.activePlayerCount, 0)
            XCTAssertEqual(mockSession.setCategoryCalls.count, 0, "quiet script screen must never configure AVAudioSession")
            XCTAssertEqual(mockSession.setActiveCalls.count, 0, "quiet script screen must never activate AVAudioSession")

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
            await audioPlayer.waitForPendingProcessorSyncsForTesting()

            let currentScreen1Shown = await edge.shown
            let screen1Shown = try XCTUnwrap(currentScreen1Shown)
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 1)
            XCTAssertEqual(backend.currentAttachedIds, [1])

            // Tap Second button (y = 360..420) to push BowlSecondScreen.
            await tap(edge: edge, on: screen1Shown, x: 100, y: 390, now: now + 50)
            await edge.assetsAnswered()
            await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + 100)
            await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + 116)
            await audioPlayer.waitForPendingProcessorSyncsForTesting()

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

        let mockSession = MockAudioSessionBackend()
        ExperienceVideoAudioSession.setBackendForTesting(mockSession)
        defer {
            ExperienceVideoAudioSession.setBackendForTesting(nil)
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
            await audioPlayer.waitForPendingProcessorSyncsForTesting()

            let mountedScreen = await edge.screen()
            let screen = try XCTUnwrap(mountedScreen)
            let retainedMixer = try await screen.retainAudioProcessorMixer()
            let mixer = try XCTUnwrap(retainedMixer)
            XCTAssertEqual(mixer.activeCount, 1)
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 1)

            // Confirm .ambient (options: []) audio session claim landed OFF MainActor.
            XCTAssertEqual(mockSession.category, .ambient)
            XCTAssertEqual(mockSession.categoryOptions, [])
            XCTAssertEqual(ExperienceVideoAudioSession.activePlayerCount, 1)
            XCTAssertFalse(mockSession.invokedOnMainThread, "AVAudioSession must never be configured on MainActor")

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

            // Allow the asynchronous serial audio-session release to settle and verify
            // ExperienceVideoAudioSession returned to 0 active claims.
            let deadline = Date().addingTimeInterval(1.0)
            while Date() < deadline {
                if ExperienceVideoAudioSession.activePlayerCount == 0 { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(ExperienceVideoAudioSession.activePlayerCount, 0, "dispose must release ExperienceVideoAudioSession claim")
            XCTAssertFalse(mockSession.invokedOnMainThread, "AVAudioSession disposal release must stay off MainActor")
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

        let mockSession = MockAudioSessionBackend()
        mockSession.failActivation = true
        ExperienceVideoAudioSession.setBackendForTesting(mockSession)
        defer {
            ExperienceVideoAudioSession.setBackendForTesting(nil)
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
            await audioPlayer.waitForPendingProcessorSyncsForTesting()

            // Preclaim threw: must not attach or start AVAudioEngine without .ambient,
            // and must not leak a stale registration.
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 0)
            XCTAssertEqual(audioPlayer.registeredProcessorMixerCount, 0)
            XCTAssertEqual(ExperienceVideoAudioSession.activePlayerCount, 0)

            // Once activation succeeds again, the bounded backoff retry recovers,
            // claims .ambient, and attaches the active processor cleanly.
            mockSession.failActivation = false
            let recoveryDeadline = Date().addingTimeInterval(1.5)
            while Date() < recoveryDeadline {
                await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + 32)
                await audioPlayer.waitForPendingProcessorSyncsForTesting()
                if audioPlayer.activeProcessorMixerCount == 1 { break }
                try await Task.sleep(nanoseconds: 15_000_000)
            }
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 1)
            XCTAssertEqual(ExperienceVideoAudioSession.activePlayerCount, 1)
            XCTAssertEqual(mockSession.category, .ambient)
            XCTAssertFalse(mockSession.invokedOnMainThread)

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

        let mockSession = MockAudioSessionBackend()
        ExperienceVideoAudioSession.setBackendForTesting(mockSession)
        defer {
            ExperienceVideoAudioSession.setBackendForTesting(nil)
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
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 1)

            // Background pauses engine and releases ambient audio session claim.
            await edge.presence(here: false, now: now + 50)
            let pauseDeadline = Date().addingTimeInterval(1.0)
            while Date() < pauseDeadline {
                if ExperienceVideoAudioSession.activePlayerCount == 0 { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(ExperienceVideoAudioSession.activePlayerCount, 0)
            XCTAssertEqual(mockSession.category, .soloAmbient)

            // Returning to foreground awaits ambient session claim BEFORE restarting engine.
            await edge.presence(here: true, now: now + 100)
            XCTAssertEqual(ExperienceVideoAudioSession.activePlayerCount, 1, "ambient session must already be active when presence(here: true) resumes playback")
            XCTAssertEqual(mockSession.category, .ambient)
            XCTAssertFalse(mockSession.invokedOnMainThread)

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
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertEqual(backend.currentAttachedIds, [1])
            XCTAssertEqual(backend.currentPreclaimCount, 1)

            // Simulate engine.start() failing during a route configuration change.
            backend.setSimulatedNeedsRestart(true)
            await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + 32)
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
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

        let mockSession = MockAudioSessionBackend()
        ExperienceVideoAudioSession.setBackendForTesting(mockSession)
        defer {
            ExperienceVideoAudioSession.setBackendForTesting(nil)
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
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 1)

            // Begin audio interruption -> must suppress restart retries and release claim.
            audioPlayer.triggerAudioInterruptionForTesting(began: true)
            XCTAssertFalse(audioPlayer.needsPlaybackRetry, "active interruption must suppress engine restart retries")
            let releaseDeadline = Date().addingTimeInterval(1.0)
            while Date() < releaseDeadline {
                if ExperienceVideoAudioSession.activePlayerCount == 0 { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let activeCallsBeforeSteps = mockSession.setActiveCalls.filter { $0 }.count

            // Stepping while interrupted must not attempt to reactivate AVAudioSession or restart engine.
            for step in 1...4 {
                await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + Int64(step) * 16 + 100)
            }
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertFalse(audioPlayer.needsPlaybackRetry)
            let activeCallsDuringInterruption = mockSession.setActiveCalls.filter { $0 }.count
            XCTAssertEqual(
                activeCallsDuringInterruption,
                activeCallsBeforeSteps,
                "must not reactivate audio session while an iOS interruption is in progress"
            )

            // End audio interruption -> must reclaim .ambient and restart playback.
            audioPlayer.triggerAudioInterruptionForTesting(began: false)
            let resumeDeadline = Date().addingTimeInterval(1.0)
            while Date() < resumeDeadline {
                if ExperienceVideoAudioSession.activePlayerCount == 1 { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(ExperienceVideoAudioSession.activePlayerCount, 1)
            XCTAssertEqual(mockSession.category, .ambient)
            XCTAssertFalse(audioPlayer.needsPlaybackRetry)
            XCTAssertFalse(mockSession.invokedOnMainThread)

            try await edge.close()
        } catch {
            try? await edge.close()
            throw error
        }
    }

    func test_failed_resume_preclaim_retries_paused_clip_voices_on_recovery() async throws {
        let mockSession = MockAudioSessionBackend()
        ExperienceVideoAudioSession.setBackendForTesting(mockSession)
        defer {
            ExperienceVideoAudioSession.setBackendForTesting(nil)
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
            if ExperienceVideoAudioSession.activePlayerCount == 0 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        // Transiently fail ambient activation during resume: engine must stay stopped
        // and flag `needsPlaybackRetry == true` so clip loops recover on retry.
        mockSession.failActivation = true
        await audioPlayer.setPausedAsync(false)
        XCTAssertTrue(audioPlayer.needsPlaybackRetry)
        XCTAssertEqual(ExperienceVideoAudioSession.activePlayerCount, 0)

        // Clear activation failure and retry -> ambient session + engine + loop resume cleanly.
        mockSession.failActivation = false
        await audioPlayer.retryPlaybackIfNeeded()
        XCTAssertFalse(audioPlayer.needsPlaybackRetry)
        XCTAssertEqual(ExperienceVideoAudioSession.activePlayerCount, 1)
        XCTAssertEqual(mockSession.category, .ambient)
        XCTAssertFalse(mockSession.invokedOnMainThread, "AVAudioSession must never be touched on MainActor")
    }

    func test_edge_step_player_does_not_block_on_cold_audio_startup_and_closing_mid_startup_leaks_nothing() async throws {
        try XCTSkipUnless(
            NuxAudioProcessorMixer.isSupported,
            "Linked Nux.xcframework predates NUX_AUDIO_PROCESSOR_CAPI"
        )

        let preclaimEntered = DispatchSemaphore(value: 0)
        let releasePreclaim = DispatchSemaphore(value: 0)
        let backend = RecordingAudioBackend()
        backend.setPreclaimGate(releasePreclaim) {
            preclaimEntered.signal()
        }

        let audioPlayer = Scene3dAudioPlayer(backend: backend)
        let session = try NuxMachineSession(plan: try SingingBowlBundle.planData())
        let edge = NuxMachineEdge(
            session: session,
            store: NoopStore(),
            bytes: try SingingBowlBundle.byteSource(),
            scene3dAudio: audioPlayer,
            onReport: { _ in }
        )
        let now: Int64 = 10_000_000

        do {
            await edge.start(event: "started", now: now)
            await edge.assetsAnswered()
            await edge.frame(elapsedSeconds: 0, now: now)

            // Frame 1 triggers Audio.start("audio/bowl.luau") -> stepPlayer MUST return
            // immediately while prepareAudioSessionForPlayback is still blocked!
            let frameStart = Date()
            await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + 16)
            let frameElapsed = Date().timeIntervalSince(frameStart)
            XCTAssertLessThan(
                frameElapsed,
                0.5,
                "stepPlayer must not block on cold audio session/engine startup"
            )
            XCTAssertEqual(
                preclaimEntered.wait(timeout: .now() + 2.0),
                .success,
                "background cold audio startup should have started preclaim"
            )
            // Repeat frames while cold startup is blocked must coalesce cleanly.
            await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now + 32)
            XCTAssertEqual(backend.currentPreclaimCount, 1)
            XCTAssertTrue(backend.currentAttachedIds.isEmpty)

            // Close edge MID-STARTUP while preclaim is still blocked -> close() must
            // return promptly without waiting, and releasing preclaim must NEVER attach.
            let closeStart = Date()
            try await edge.close()
            XCTAssertLessThan(Date().timeIntervalSince(closeStart), 1.0)
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 0)

            releasePreclaim.signal()
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertTrue(backend.isDisposed)
            XCTAssertTrue(
                backend.currentAttachedIds.isEmpty,
                "closing edge mid-startup must never attach or start audio after close"
            )
            XCTAssertEqual(audioPlayer.activeProcessorMixerCount, 0)
            XCTAssertEqual(audioPlayer.registeredProcessorMixerCount, 0)
        } catch {
            releasePreclaim.signal()
            try? await edge.close()
            throw error
        }
    }
}

/// Deterministic concurrency & teardown tests for `Scene3dAudioPlayer` and
/// `ExperienceVideoAudioSession` that run unconditionally on every runtime
/// (including runtimes built without `NUX_AUDIO_PROCESSOR_CAPI`).
final class Scene3dAudioAsyncStartupTests: XCTestCase {
    private final class LockedUInt32: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt32
        init(_ value: UInt32) { self.value = value }
        func get() -> UInt32 { lock.withLock { value } }
        func set(_ newValue: UInt32) { lock.withLock { value = newValue } }
    }

    private final class BlockingAudioSessionBackend: ExperienceVideoAudioSession.Backend, @unchecked Sendable {
        private let lock = NSLock()
        private var _category: AVAudioSession.Category = .soloAmbient
        private var _mode: AVAudioSession.Mode = .default
        private var _categoryOptions: AVAudioSession.CategoryOptions = []
        private var _invokedOnMainThread = false
        private var _setActiveEntered: DispatchSemaphore?
        private var _setActiveGate: DispatchSemaphore?
        private var _setActiveTrueCount = 0

        var category: AVAudioSession.Category { lock.withLock { _category } }
        var mode: AVAudioSession.Mode { lock.withLock { _mode } }
        var categoryOptions: AVAudioSession.CategoryOptions { lock.withLock { _categoryOptions } }
        var invokedOnMainThread: Bool { lock.withLock { _invokedOnMainThread } }
        var setActiveTrueCount: Int { lock.withLock { _setActiveTrueCount } }

        func blockNextActivation(entered: DispatchSemaphore, release: DispatchSemaphore) {
            lock.withLock {
                _setActiveEntered = entered
                _setActiveGate = release
            }
        }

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
            let (entered, gate): (DispatchSemaphore?, DispatchSemaphore?) = lock.withLock {
                if onMain { _invokedOnMainThread = true }
                if active {
                    _setActiveTrueCount += 1
                    let e = _setActiveEntered
                    let g = _setActiveGate
                    _setActiveEntered = nil
                    _setActiveGate = nil
                    return (e, g)
                }
                return (nil, nil)
            }
            entered?.signal()
            gate?.wait()
        }
    }

    private final class GatedAudioBackend: Scene3dAudioBackend, @unchecked Sendable {
        private let lock = NSLock()
        /// Separate contention lock optionally held throughout `attachProcessorMixer`
        /// AND read by `needsEngineRestart` to prove `syncProcessorMixerNonBlocking`
        /// coalesces pending startups BEFORE consulting `backend.needsEngineRestart`.
        private let attachContentionLock = NSLock()
        private var _holdContentionLockDuringAttach = false
        private var _attachedIds: [UInt64] = []
        private var _liveIds: Set<UInt64> = []
        private var _detachedIds: [UInt64] = []
        private var _preclaimCount = 0
        private var _resumePreclaimCount = 0
        private var _reconcileCount = 0
        private var _sessionClaimed = false
        private var _disposed = false
        private var _simulatedNeedsRestart = false
        private var _failNextAttach = false
        private var _preclaimEntered: DispatchSemaphore?
        private var _preclaimGate: DispatchSemaphore?
        private var _preclaimGateOneShot = false
        private var _preclaimOneShotResult: Bool?
        private var _attachEntered: DispatchSemaphore?
        private var _attachGate: DispatchSemaphore?
        private var _attachInvokedOnMainThread = false
        private var _attachObservedEvents: [(id: UInt64, muted: Bool, paused: Bool, preclaimCountAtAttach: Int)] = []

        var attachedIds: [UInt64] { lock.withLock { _attachedIds } }
        var detachedIds: [UInt64] { lock.withLock { _detachedIds } }
        var preclaimCount: Int { lock.withLock { _preclaimCount } }
        var resumePreclaimCount: Int { lock.withLock { _resumePreclaimCount } }
        var reconcileCount: Int { lock.withLock { _reconcileCount } }
        var isDisposed: Bool { lock.withLock { _disposed } }
        var hasActiveAudioSessionClaim: Bool { lock.withLock { _sessionClaimed } }
        var attachInvokedOnMainThread: Bool { lock.withLock { _attachInvokedOnMainThread } }
        var attachObservedEvents: [(id: UInt64, muted: Bool, paused: Bool, preclaimCountAtAttach: Int)] {
            lock.withLock { _attachObservedEvents }
        }

        func setHoldContentionLockDuringAttach(_ value: Bool) {
            lock.withLock { _holdContentionLockDuringAttach = value }
        }

        func setSimulatedNeedsRestart(_ value: Bool) {
            lock.withLock { _simulatedNeedsRestart = value }
        }

        func setFailNextAttach(_ value: Bool) {
            lock.withLock { _failNextAttach = value }
        }

        var needsEngineRestart: Bool {
            let contend = lock.withLock { _holdContentionLockDuringAttach }
            if contend {
                return attachContentionLock.withLock {
                    lock.withLock { _simulatedNeedsRestart }
                }
            }
            return lock.withLock { _simulatedNeedsRestart }
        }

        func blockPreclaim(
            entered: DispatchSemaphore?,
            release: DispatchSemaphore?,
            oneShot: Bool = false,
            result: Bool? = nil
        ) {
            lock.withLock {
                _preclaimEntered = entered
                _preclaimGate = release
                _preclaimGateOneShot = oneShot
                _preclaimOneShotResult = result
            }
        }

        func blockAttach(entered: DispatchSemaphore?, release: DispatchSemaphore?) {
            lock.withLock {
                _attachEntered = entered
                _attachGate = release
            }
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
        func setMuted(_ muted: Bool) {}
        func setPaused(_ paused: Bool) {
            lock.withLock {
                if paused {
                    _sessionClaimed = false
                }
            }
        }
        func invalidateClip(path: String) {}

        func prepareAudioSessionForPlayback(forResume: Bool) -> Bool {
            let (entered, gate, overrideResult): (DispatchSemaphore?, DispatchSemaphore?, Bool?) = lock.withLock {
                _preclaimCount += 1
                if forResume { _resumePreclaimCount += 1 }
                let e = _preclaimEntered
                let g = _preclaimGate
                let r = _preclaimOneShotResult
                if _preclaimGateOneShot {
                    _preclaimEntered = nil
                    _preclaimGate = nil
                    _preclaimGateOneShot = false
                    _preclaimOneShotResult = nil
                }
                return (e, g, r)
            }
            entered?.signal()
            gate?.wait()
            let result = overrideResult ?? true
            if result {
                lock.withLock {
                    if !_disposed {
                        _sessionClaimed = true
                    }
                }
            }
            return result
        }

        func reconcileAudioSessionClaim() {
            lock.withLock {
                _reconcileCount += 1
                if _liveIds.isEmpty {
                    _sessionClaimed = false
                }
            }
        }

        func attachProcessorMixer(
            id: UInt64,
            mixer: NuxAudioProcessorMixer,
            muted: Bool,
            paused: Bool
        ) -> Bool {
            let onMain = Thread.isMainThread
            let contend = lock.withLock { _holdContentionLockDuringAttach }
            let execute: () -> Bool = {
                let (entered, gate): (DispatchSemaphore?, DispatchSemaphore?) = self.lock.withLock {
                    if onMain { self._attachInvokedOnMainThread = true }
                    self._attachObservedEvents.append((id, muted, paused, self._preclaimCount))
                    return (self._attachEntered, self._attachGate)
                }
                entered?.signal()
                gate?.wait()
                return self.lock.withLock {
                    guard !self._disposed else { return false }
                    if self._failNextAttach {
                        self._failNextAttach = false
                        return false
                    }
                    self._simulatedNeedsRestart = false
                    self._attachedIds.append(id)
                    self._liveIds.insert(id)
                    return true
                }
            }
            if contend {
                return attachContentionLock.withLock(execute)
            }
            return execute()
        }

        func detachProcessorMixer(id: UInt64) {
            lock.withLock {
                _detachedIds.append(id)
                _liveIds.remove(id)
                if _liveIds.isEmpty {
                    _sessionClaimed = false
                }
            }
        }

        func dispose() {
            lock.withLock {
                _disposed = true
                _liveIds.removeAll()
                _sessionClaimed = false
            }
        }
    }

    func test_audio_session_activation_runs_off_main_actor_and_never_blocks_main_thread() async throws {
        let mockSession = BlockingAudioSessionBackend()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        mockSession.blockNextActivation(entered: entered, release: release)
        ExperienceVideoAudioSession.setBackendForTesting(mockSession)
        defer {
            release.signal()
            ExperienceVideoAudioSession.setBackendForTesting(nil)
        }

        let claimID = UUID()
        let updateTask = Task {
            try await ExperienceVideoAudioSession.updateAsync(id: claimID, policy: 0, audible: true)
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2.0), .success)

        // While AVAudioSession.setActive(true) is blocked on its serial queue,
        // @MainActor MUST stay completely responsive and unblocked.
        let mainStart = Date()
        let ranOnMain = await MainActor.run { Thread.isMainThread }
        let mainElapsed = Date().timeIntervalSince(mainStart)
        XCTAssertTrue(ranOnMain)
        XCTAssertLessThan(mainElapsed, 0.2, "MainActor must not block while AVAudioSession activates")

        release.signal()
        try await updateTask.value
        XCTAssertFalse(
            mockSession.invokedOnMainThread,
            "AVAudioSession.setCategory/setActive must execute on the dedicated serial audio queue, never MainActor"
        )
        XCTAssertEqual(mockSession.setActiveTrueCount, 1)
        XCTAssertEqual(mockSession.category, .ambient)

        try await ExperienceVideoAudioSession.updateAsync(id: claimID, policy: 0, audible: false)
        XCTAssertEqual(ExperienceVideoAudioSession.activePlayerCount, 0)
        XCTAssertFalse(mockSession.invokedOnMainThread)
    }

    func test_sync_processor_mixer_nonblocking_returns_immediately_and_coalesces_startup() async throws {
        let preclaimEntered = DispatchSemaphore(value: 0)
        let releasePreclaim = DispatchSemaphore(value: 0)
        let attachEntered = DispatchSemaphore(value: 0)
        let releaseAttach = DispatchSemaphore(value: 0)
        let backend = GatedAudioBackend()
        backend.blockPreclaim(entered: preclaimEntered, release: releasePreclaim)
        backend.blockAttach(entered: attachEntered, release: releaseAttach)

        let player = Scene3dAudioPlayer(backend: backend)
        defer {
            releasePreclaim.signal()
            releaseAttach.signal()
            player.dispose()
        }

        let active = LockedUInt32(1)
        let mixer = NuxAudioProcessorMixer.makeMockForTesting { active.get() }

        // Even when called from MainActor, syncProcessorMixerNonBlocking must return
        // immediately without waiting for AVAudioSession or AVAudioEngine.start().
        let callElapsed: TimeInterval = await MainActor.run {
            let start = Date()
            for _ in 0..<5 {
                player.syncProcessorMixerNonBlocking(id: 1, mixer: mixer)
            }
            return Date().timeIntervalSince(start)
        }
        XCTAssertLessThan(callElapsed, 0.05, "syncProcessorMixerNonBlocking must not stall caller")
        XCTAssertEqual(player.pendingProcessorStartupCountForTesting, 1, "repeated calls must coalesce into one startup")
        XCTAssertEqual(preclaimEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(backend.preclaimCount, 1)
        XCTAssertTrue(backend.attachedIds.isEmpty)

        // Release preclaim -> attach runs on dedicated setup queue (NOT main thread).
        releasePreclaim.signal()
        XCTAssertEqual(attachEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertFalse(backend.attachInvokedOnMainThread, "attachProcessorMixer must never run on MainActor")

        releaseAttach.signal()
        await player.waitForPendingProcessorSyncsForTesting()

        XCTAssertEqual(player.activeProcessorMixerCount, 1)
        XCTAssertEqual(player.pendingProcessorStartupCountForTesting, 0)
        XCTAssertEqual(backend.attachedIds, [1])
        XCTAssertEqual(backend.preclaimCount, 1)

        // Steady-state call after attach takes fast path without spawning startup tasks.
        player.syncProcessorMixerNonBlocking(id: 1, mixer: mixer)
        XCTAssertEqual(player.pendingProcessorStartupCountForTesting, 0)
        XCTAssertEqual(backend.preclaimCount, 1)
        XCTAssertEqual(backend.attachedIds, [1])
    }

    func test_mid_startup_dispose_remove_idle_and_overlap_never_leak_engine_or_start_after_close() async throws {
        // Case 1: dispose() called while prepareAudioSessionForPlayback is blocked.
        do {
            let preclaimEntered = DispatchSemaphore(value: 0)
            let releasePreclaim = DispatchSemaphore(value: 0)
            let backend = GatedAudioBackend()
            backend.blockPreclaim(entered: preclaimEntered, release: releasePreclaim)
            let player = Scene3dAudioPlayer(backend: backend)
            let mixer = NuxAudioProcessorMixer.makeMockForTesting { 1 }

            player.syncProcessorMixerNonBlocking(id: 1, mixer: mixer)
            XCTAssertEqual(preclaimEntered.wait(timeout: .now() + 2.0), .success)

            let disposeStart = Date()
            player.dispose()
            XCTAssertLessThan(Date().timeIntervalSince(disposeStart), 0.1)

            releasePreclaim.signal()
            await player.waitForPendingProcessorSyncsForTesting()
            XCTAssertTrue(backend.isDisposed)
            XCTAssertTrue(backend.attachedIds.isEmpty, "disposed player must never attach after close")
            XCTAssertEqual(player.activeProcessorMixerCount, 0)
            XCTAssertEqual(player.registeredProcessorMixerCount, 0)
        }

        // Case 2: removeProcessorMixer(id:) called while prepareAudioSessionForPlayback is blocked.
        do {
            let preclaimEntered = DispatchSemaphore(value: 0)
            let releasePreclaim = DispatchSemaphore(value: 0)
            let backend = GatedAudioBackend()
            backend.blockPreclaim(entered: preclaimEntered, release: releasePreclaim)
            let player = Scene3dAudioPlayer(backend: backend)
            defer { player.dispose() }
            let mixer = NuxAudioProcessorMixer.makeMockForTesting { 1 }

            player.syncProcessorMixerNonBlocking(id: 7, mixer: mixer)
            XCTAssertEqual(preclaimEntered.wait(timeout: .now() + 2.0), .success)

            player.removeProcessorMixer(id: 7)
            XCTAssertFalse(player.hasProcessorMixer(id: 7))

            releasePreclaim.signal()
            await player.waitForPendingProcessorSyncsForTesting()
            XCTAssertTrue(backend.attachedIds.isEmpty, "removed screen must never attach after pop")
            XCTAssertGreaterThanOrEqual(backend.reconcileCount, 1, "aborted sole preclaim must reconcile audio session claim")
            XCTAssertEqual(player.activeProcessorMixerCount, 0)
        }

        // Case 3: dispose() called WHILE attachProcessorMixer is executing on setup queue.
        // dispose() MUST return promptly without blocking the edge lane, invalidate startup
        // immediately, and serialize rollback-detach + backend.dispose() behind the attach.
        do {
            let attachEntered = DispatchSemaphore(value: 0)
            let releaseAttach = DispatchSemaphore(value: 0)
            let backend = GatedAudioBackend()
            backend.blockAttach(entered: attachEntered, release: releaseAttach)
            let player = Scene3dAudioPlayer(backend: backend)
            let mixer = NuxAudioProcessorMixer.makeMockForTesting { 1 }

            player.syncProcessorMixerNonBlocking(id: 9, mixer: mixer)
            XCTAssertEqual(attachEntered.wait(timeout: .now() + 2.0), .success)

            let disposeStart = Date()
            player.dispose()
            XCTAssertLessThan(
                Date().timeIntervalSince(disposeStart),
                0.05,
                "dispose() must not block caller on in-flight AVAudioEngine.start()"
            )
            XCTAssertEqual(player.activeProcessorMixerCount, 0)
            XCTAssertEqual(player.registeredProcessorMixerCount, 0)

            releaseAttach.signal()
            await player.waitForPendingProcessorSyncsForTesting()

            XCTAssertTrue(backend.isDisposed)
            XCTAssertEqual(backend.detachedIds, [9], "in-flight attach must be deterministically detached on dispose")
            XCTAssertEqual(player.activeProcessorMixerCount, 0)
            XCTAssertEqual(player.registeredProcessorMixerCount, 0)
        }

        // Case 4: activeCount drops to 0 mid-startup -> cancels startup without attaching.
        do {
            let preclaimEntered = DispatchSemaphore(value: 0)
            let releasePreclaim = DispatchSemaphore(value: 0)
            let backend = GatedAudioBackend()
            backend.blockPreclaim(entered: preclaimEntered, release: releasePreclaim)
            let player = Scene3dAudioPlayer(backend: backend)
            defer { player.dispose() }
            let active = LockedUInt32(1)
            let mixer = NuxAudioProcessorMixer.makeMockForTesting { active.get() }

            player.syncProcessorMixerNonBlocking(id: 11, mixer: mixer)
            XCTAssertEqual(preclaimEntered.wait(timeout: .now() + 2.0), .success)

            active.set(0)
            player.syncProcessorMixerNonBlocking(id: 11, mixer: mixer)
            XCTAssertFalse(player.hasProcessorMixer(id: 11))

            releasePreclaim.signal()
            await player.waitForPendingProcessorSyncsForTesting()
            XCTAssertTrue(backend.attachedIds.isEmpty, "stopped processor must not attach after activeCount hit 0")
            XCTAssertGreaterThanOrEqual(backend.reconcileCount, 1)
        }

        // Case 5: overlapping Screen 1 + Screen 2 preclaims where Screen 1 is removed mid-startup.
        // Screen 1 must NOT prematurely drop the shared session claim while Screen 2 is still starting.
        do {
            let preclaimEntered = DispatchSemaphore(value: 0)
            let releasePreclaim = DispatchSemaphore(value: 0)
            let backend = GatedAudioBackend()
            backend.blockPreclaim(entered: preclaimEntered, release: releasePreclaim)
            let player = Scene3dAudioPlayer(backend: backend)
            defer { player.dispose() }
            let mixer1 = NuxAudioProcessorMixer.makeMockForTesting { 1 }
            let mixer2 = NuxAudioProcessorMixer.makeMockForTesting { 1 }

            player.syncProcessorMixerNonBlocking(id: 1, mixer: mixer1)
            XCTAssertEqual(preclaimEntered.wait(timeout: .now() + 2.0), .success)

            // Queue Screen 2 and remove Screen 1 while Screen 1's preclaim is blocked.
            // The single serial reconciler skips attaching Screen 1, preserves the
            // active session claim (zero premature reconcile), and attaches Screen 2.
            player.syncProcessorMixerNonBlocking(id: 2, mixer: mixer2)
            player.removeProcessorMixer(id: 1)

            backend.blockPreclaim(entered: nil, release: nil)
            releasePreclaim.signal()
            await player.waitForPendingProcessorSyncsForTesting()
            XCTAssertEqual(backend.reconcileCount, 0, "aborted Screen 1 must preserve session claim for queued Screen 2")
            XCTAssertEqual(backend.attachedIds, [2])
            XCTAssertTrue(backend.hasActiveAudioSessionClaim)
            XCTAssertEqual(player.activeProcessorMixerCount, 1)
        }
    }

    func test_coalescing_does_not_contend_on_backend_lock_during_in_flight_engine_start() async throws {
        let attachEntered = DispatchSemaphore(value: 0)
        let releaseAttach = DispatchSemaphore(value: 0)
        let backend = GatedAudioBackend()
        backend.setHoldContentionLockDuringAttach(true)
        backend.blockAttach(entered: attachEntered, release: releaseAttach)

        let player = Scene3dAudioPlayer(backend: backend)
        defer {
            releaseAttach.signal()
            player.dispose()
        }
        let mixer = NuxAudioProcessorMixer.makeMockForTesting { 1 }

        // Frame 1 kicks off background startup -> enters attachProcessorMixer holding attachContentionLock.
        player.syncProcessorMixerNonBlocking(id: 1, mixer: mixer)
        XCTAssertEqual(attachEntered.wait(timeout: .now() + 2.0), .success)

        // Frame 2 while attachProcessorMixer holds the backend lock MUST coalesce
        // BEFORE consulting backend.needsEngineRestart and return immediately!
        let frame2Start = Date()
        player.syncProcessorMixerNonBlocking(id: 1, mixer: mixer)
        player.triggerPlaybackRetryIfNeeded()
        let frame2Elapsed = Date().timeIntervalSince(frame2Start)
        XCTAssertLessThan(
            frame2Elapsed,
            0.05,
            "Frame 2 must coalesce pending startup without contending on backend lock held during engine.start()"
        )

        releaseAttach.signal()
        await player.waitForPendingProcessorSyncsForTesting()
        XCTAssertEqual(backend.attachedIds, [1])
        XCTAssertEqual(player.activeProcessorMixerCount, 1)
    }

    func test_startup_revalidates_and_repreclaims_ambient_when_pause_resume_races_before_attach() async throws {
        let preclaimEntered = DispatchSemaphore(value: 0)
        let releasePreclaim = DispatchSemaphore(value: 0)
        let backend = GatedAudioBackend()
        // One-shot gate blocks ONLY the initial startup preclaim so subsequent
        // resume / revalidation preclaims execute without deadlocking the test.
        backend.blockPreclaim(entered: preclaimEntered, release: releasePreclaim, oneShot: true)

        let player = Scene3dAudioPlayer(backend: backend)
        defer {
            releasePreclaim.signal()
            player.dispose()
        }

        let mixer = NuxAudioProcessorMixer.makeMockForTesting { 1 }
        // Start Screen 2 audibly -> enters initial prepareAudioSessionForPlayback and blocks.
        player.syncProcessorMixerNonBlocking(id: 2, mixer: mixer)
        XCTAssertEqual(preclaimEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(backend.preclaimCount, 1)

        // While initial preclaim is in flight: pause then unpause. Because the
        // single serial reconciler owns backend transitions, the session claim
        // is never dropped mid-flight and audible attach proceeds with an active
        // `.ambient` claim.
        player.setPaused(true)
        player.setPaused(false)
        XCTAssertEqual(backend.resumePreclaimCount, 0)

        // Unblock the initial preclaim.
        releasePreclaim.signal()
        await player.waitForPendingProcessorSyncsForTesting()

        XCTAssertTrue(backend.hasActiveAudioSessionClaim, "active .ambient claim must hold before audible attach")
        let screen2Attaches = backend.attachObservedEvents.filter { $0.id == 2 }
        XCTAssertEqual(screen2Attaches.count, 1)
        if let event = screen2Attaches.first {
            XCTAssertFalse(event.paused)
            XCTAssertFalse(event.muted)
            XCTAssertGreaterThanOrEqual(
                event.preclaimCountAtAttach,
                1,
                "audible attach must run only after .ambient preclaim"
            )
        }
    }

    func test_detaching_screen_a_while_screen_b_preclaims_keeps_or_reacquires_ambient_claim() async throws {
        let backend = GatedAudioBackend()
        let player = Scene3dAudioPlayer(backend: backend)
        defer { player.dispose() }

        let mixerA = NuxAudioProcessorMixer.makeMockForTesting { 1 }
        let mixerB = NuxAudioProcessorMixer.makeMockForTesting { 1 }

        // Screen A attaches first and establishes the session claim.
        player.syncProcessorMixerNonBlocking(id: 1, mixer: mixerA)
        await player.waitForPendingProcessorSyncsForTesting()
        XCTAssertEqual(backend.attachedIds, [1])
        XCTAssertTrue(backend.hasActiveAudioSessionClaim)

        // Screen B enters preclaim and blocks while Screen A is removed.
        let preclaimEntered = DispatchSemaphore(value: 0)
        let releasePreclaim = DispatchSemaphore(value: 0)
        backend.blockPreclaim(entered: preclaimEntered, release: releasePreclaim, oneShot: true)
        player.syncProcessorMixerNonBlocking(id: 2, mixer: mixerB)
        XCTAssertEqual(preclaimEntered.wait(timeout: .now() + 2.0), .success)

        // Removing Screen A while Screen B is mid-preclaim returns immediately
        // without blocking and serializes detach on the reconciler queue so the
        // shared session claim stays valid across the transition.
        let removeStart = Date()
        player.removeProcessorMixer(id: 1)
        XCTAssertLessThan(Date().timeIntervalSince(removeStart), 0.05)

        releasePreclaim.signal()
        await player.waitForPendingProcessorSyncsForTesting()
        XCTAssertEqual(backend.detachedIds, [1])
        XCTAssertEqual(backend.attachedIds, [1, 2])
        XCTAssertTrue(backend.hasActiveAudioSessionClaim)
        XCTAssertEqual(player.activeProcessorMixerCount, 1)
    }

    func test_cancelled_failed_engine_restart_detaches_existing_backend_source() async throws {
        let backend = GatedAudioBackend()
        let player = Scene3dAudioPlayer(processorIdleHysteresis: 5.0, backend: backend)
        defer { player.dispose() }

        let active = LockedUInt32(1)
        let mixer = NuxAudioProcessorMixer.makeMockForTesting { active.get() }

        // Initial cold attach succeeds.
        player.syncProcessorMixerNonBlocking(id: 42, mixer: mixer)
        await player.waitForPendingProcessorSyncsForTesting()
        XCTAssertEqual(backend.attachedIds, [42])
        XCTAssertEqual(player.activeProcessorMixerCount, 1)

        // Simulate engine needing restart, and make the restart attempt fail while
        // activeCount drops to 0 mid-restart (cancelling the startup token).
        let restartEntered = DispatchSemaphore(value: 0)
        let releaseRestart = DispatchSemaphore(value: 0)
        backend.setSimulatedNeedsRestart(true)
        backend.setFailNextAttach(true)
        backend.blockAttach(entered: restartEntered, release: releaseRestart)

        player.syncProcessorMixerNonBlocking(id: 42, mixer: mixer)
        XCTAssertEqual(restartEntered.wait(timeout: .now() + 2.0), .success)

        // Drop activeCount to 0 while the restart attempt is inside attachProcessorMixer.
        active.set(0)
        player.syncProcessorMixerNonBlocking(id: 42, mixer: mixer)

        // Let the failed restart finish -> rollback MUST detach the pre-existing source
        // from the backend so no source or raw handle is orphaned!
        releaseRestart.signal()
        await player.waitForPendingProcessorSyncsForTesting()

        XCTAssertEqual(player.activeProcessorMixerCount, 0)
        XCTAssertEqual(player.registeredProcessorMixerCount, 0)
        XCTAssertEqual(
            backend.detachedIds,
            [42],
            "failed cancelled restart of an already-attached source must detach it from the backend"
        )
    }

    func test_remove_processor_mixer_during_in_flight_attach_returns_immediately_and_rolls_back() async throws {
        let attachEntered = DispatchSemaphore(value: 0)
        let releaseAttach = DispatchSemaphore(value: 0)
        let backend = GatedAudioBackend()
        backend.blockAttach(entered: attachEntered, release: releaseAttach)

        let player = Scene3dAudioPlayer(backend: backend)
        defer {
            releaseAttach.signal()
            player.dispose()
        }
        let mixer = NuxAudioProcessorMixer.makeMockForTesting { 1 }

        player.syncProcessorMixerNonBlocking(id: 55, mixer: mixer)
        XCTAssertEqual(attachEntered.wait(timeout: .now() + 2.0), .success)

        // Popping the screen while AVAudioEngine.start() is blocked inside attachProcessorMixer
        // MUST return immediately (without blocking NuxMachineEdge) and invalidate the token.
        let removeStart = Date()
        player.removeProcessorMixer(id: 55)
        let removeElapsed = Date().timeIntervalSince(removeStart)
        XCTAssertLessThan(
            removeElapsed,
            0.05,
            "removeProcessorMixer must invalidate pending startup without blocking on in-flight engine start"
        )
        XCTAssertFalse(player.hasProcessorMixer(id: 55))

        // Once the in-flight attach returns, rollback MUST detach it immediately and never commit it.
        releaseAttach.signal()
        await player.waitForPendingProcessorSyncsForTesting()
        XCTAssertEqual(backend.detachedIds, [55], "popped screen must rollback-detach immediately after in-flight attach finishes")
        XCTAssertEqual(player.activeProcessorMixerCount, 0)
        XCTAssertEqual(player.registeredProcessorMixerCount, 0)
    }

    func test_set_paused_async_false_during_paused_attach_reclaims_ambient_before_starting_engine() async throws {
        let attachEntered = DispatchSemaphore(value: 0)
        let releaseAttach = DispatchSemaphore(value: 0)
        let backend = GatedAudioBackend()
        backend.blockAttach(entered: attachEntered, release: releaseAttach)

        let player = Scene3dAudioPlayer(backend: backend)
        defer {
            releaseAttach.signal()
            player.dispose()
        }
        let mixer = NuxAudioProcessorMixer.makeMockForTesting { 1 }

        // Start paused -> attach enters backend.attachProcessorMixer(paused: true) with 0 preclaims.
        player.setPaused(true)
        player.syncProcessorMixerNonBlocking(id: 66, mixer: mixer)
        XCTAssertEqual(attachEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(backend.preclaimCount, 0)

        // While id 66 is inside attachProcessorMixer (not yet committed to `processors`),
        // resume via setPausedAsync(false). It MUST claim .ambient before unpausing backend!
        let resumeTask = Task {
            await player.setPausedAsync(false)
        }
        try await Task.sleep(nanoseconds: 25_000_000)
        releaseAttach.signal()
        await resumeTask.value
        await player.waitForPendingProcessorSyncsForTesting()

        XCTAssertGreaterThanOrEqual(
            backend.resumePreclaimCount,
            1,
            "setPausedAsync(false) racing a paused attach must claim .ambient before starting the engine"
        )
        XCTAssertEqual(player.activeProcessorMixerCount, 1)
    }

    func test_set_paused_true_during_in_flight_attach_returns_immediately_and_pauses_after_attach() async throws {
        let attachEntered = DispatchSemaphore(value: 0)
        let releaseAttach = DispatchSemaphore(value: 0)
        let backend = GatedAudioBackend()
        backend.blockAttach(entered: attachEntered, release: releaseAttach)

        let player = Scene3dAudioPlayer(backend: backend)
        defer {
            releaseAttach.signal()
            player.dispose()
        }
        let mixer = NuxAudioProcessorMixer.makeMockForTesting { 1 }

        player.syncProcessorMixerNonBlocking(id: 77, mixer: mixer)
        XCTAssertEqual(attachEntered.wait(timeout: .now() + 2.0), .success)

        // Pausing during an in-flight AVAudioEngine.start() must not block NuxMachineEdge.
        let pauseStart = Date()
        await player.setPausedAsync(true)
        XCTAssertLessThan(
            Date().timeIntervalSince(pauseStart),
            0.05,
            "setPausedAsync(true) must record pause intent without blocking on in-flight attach"
        )
        XCTAssertTrue(player.isPaused)

        releaseAttach.signal()
        await player.waitForPendingProcessorSyncsForTesting()
        XCTAssertTrue(player.isPaused)
        XCTAssertFalse(backend.hasActiveAudioSessionClaim, "deferred pause after attach must release session claim")
    }

    func test_set_paused_async_false_during_audio_interruption_preserves_unpaused_intent_until_interruption_ends() async throws {
        let mockSession = BlockingAudioSessionBackend()
        ExperienceVideoAudioSession.setBackendForTesting(mockSession)
        defer { ExperienceVideoAudioSession.setBackendForTesting(nil) }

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

        let player = Scene3dAudioPlayer()
        defer { player.dispose() }
        player.registerClip(path: "sfx/loop.wav", bytes: wav)
        player.handle(Scene3dAudioCommand(
            action: .play,
            ownerId: 1,
            path: "sfx/loop.wav",
            volume: 0.7,
            pitch: 1.0,
            looping: true
        ))
        XCTAssertEqual(player.activeVoiceCount, 1)

        // Pause (app backgrounded), then begin an iOS audio interruption.
        await player.setPausedAsync(true)
        player.triggerAudioInterruptionForTesting(began: true)

        // Foreground resume while interruption is still active MUST record unpaused
        // intent (`isPaused == false`) without spinning or leaving player stuck paused.
        await player.setPausedAsync(false)
        XCTAssertFalse(player.isPaused, "foreground resume during audio interruption must preserve unpaused intent")

        // When interruption ends, playback reclaims .ambient and resumes cleanly.
        player.triggerAudioInterruptionForTesting(began: false)
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline {
            if ExperienceVideoAudioSession.activePlayerCount == 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(ExperienceVideoAudioSession.activePlayerCount, 1)
        XCTAssertEqual(mockSession.category, .ambient)
        XCTAssertFalse(mockSession.invokedOnMainThread)
    }

    /// Regression: pausing playback while an initial processor startup's session
    /// preclaim is queued must NOT discard the pending mixer; it must attach in
    /// paused state so a subsequent `setPausedAsync(false)` resumes cleanly
    /// without waiting for another active screen step.
    func test_pausing_mid_preclaim_preserves_processor_for_subsequent_resume() async throws {
        let backend = GatedAudioBackend()
        let player = Scene3dAudioPlayer(backend: backend)
        defer { player.dispose() }

        let preclaimEntered = DispatchSemaphore(value: 0)
        let preclaimRelease = DispatchSemaphore(value: 0)
        backend.blockPreclaim(
            entered: preclaimEntered,
            release: preclaimRelease,
            oneShot: true,
            result: false
        )

        let mixer = NuxAudioProcessorMixer.makeMockForTesting { 1 }
        player.syncProcessorMixerNonBlocking(id: 501, mixer: mixer)

        // Wait until the background startup is blocked inside prepareAudioSessionForPlayback.
        let enteredResult = await Task.detached {
            preclaimEntered.wait(timeout: .now() + 2.0)
        }.value
        XCTAssertEqual(enteredResult, .success)

        // Pause while preclaim is queued, then let the superseded preclaim return false.
        player.setPaused(true)
        preclaimRelease.signal()

        await player.waitForPendingProcessorSyncsForTesting()

        // Processor MUST have attached in paused state rather than being discarded.
        XCTAssertTrue(player.hasProcessorMixer(id: 501),
                      "paused startup must preserve processor attachment for subsequent resume")
        XCTAssertEqual(backend.attachedIds, [501])
        XCTAssertEqual(backend.attachObservedEvents.last?.paused, true)

        // Resuming without another active screen step must preclaim and unpause it.
        await player.setPausedAsync(false)
        XCTAssertEqual(backend.attachedIds, [501])
        XCTAssertGreaterThanOrEqual(backend.preclaimCount, 2)
        XCTAssertFalse(player.isPaused)
    }

    /// Regression: when a cold processor startup fails transiently on a settled
    /// screen (no further `syncProcessorMixerNonBlocking` calls), bounded retry
    /// must automatically recover and attach the active mixer.
    func test_failed_cold_startup_retries_automatically_on_settled_screen() async throws {
        let backend = GatedAudioBackend()
        let player = Scene3dAudioPlayer(backend: backend)
        defer { player.dispose() }

        // Fail ONLY the initial preclaim attempt; subsequent retry succeeds.
        backend.blockPreclaim(
            entered: nil,
            release: nil,
            oneShot: true,
            result: false
        )

        let mixer = NuxAudioProcessorMixer.makeMockForTesting { 1 }
        player.syncProcessorMixerNonBlocking(id: 601, mixer: mixer)

        // Do NOT call syncProcessorMixerNonBlocking again (settled screen).
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            if backend.attachedIds == [601] { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        XCTAssertEqual(backend.attachedIds, [601],
                       "transient cold-startup failure must recover via bounded retry on a settled screen")
        XCTAssertGreaterThanOrEqual(backend.preclaimCount, 2)
        XCTAssertTrue(player.hasProcessorMixer(id: 601))
    }
}
#endif
#endif
