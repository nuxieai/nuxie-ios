#if os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import AVFoundation
import Foundation
import NuxEngine

/// Identity of an audio stream emitted by one `<scene3d>` controller instance.
package struct Scene3dAudioVoiceKey: Hashable, Sendable {
    package let ownerId: UInt64
    package let path: String

    package init(ownerId: UInt64, path: String) {
        self.ownerId = ownerId
        self.path = path
    }
}

/// Parsed `"scene3d.audio"` host command emitted by `nux-capi`.
package struct Scene3dAudioCommand: Equatable, Sendable {
    package enum Action: Equatable, Sendable {
        case play
        case stop
    }

    package let action: Action
    package let ownerId: UInt64
    package let path: String
    package let volume: Float
    package let pitch: Float
    package let looping: Bool

    package init(
        action: Action,
        ownerId: UInt64,
        path: String,
        volume: Float = 1.0,
        pitch: Float = 1.0,
        looping: Bool = false
    ) {
        self.action = action
        self.ownerId = ownerId
        self.path = path
        self.volume = Self.clampFinite(volume, min: 0.0, max: 2.0, fallback: 1.0)
        self.pitch = Self.clampFinite(pitch, min: 0.1, max: 4.0, fallback: 1.0)
        self.looping = looping
    }

    package var voiceKey: Scene3dAudioVoiceKey {
        Scene3dAudioVoiceKey(ownerId: ownerId, path: path)
    }

    package static func parse(_ command: NuxieNativeHostCommand) -> Scene3dAudioCommand? {
        guard command.name == "scene3d.audio",
              case .object(let fields) = command.value else {
            return nil
        }
        var actionRaw: String?
        var pathRaw: String?
        var volume: Float = 1.0
        var pitch: Float = 1.0
        var looping = false
        var ownerId: UInt64 = 0

        for field in fields {
            switch field.key {
            case "action":
                if case .string(let value) = field.value {
                    actionRaw = value
                }
            case "path":
                if case .string(let value) = field.value {
                    pathRaw = value
                }
            case "volume":
                if case .number(let value) = field.value, value.isFinite {
                    volume = Float(value)
                }
            case "pitch":
                if case .number(let value) = field.value, value.isFinite {
                    pitch = Float(value)
                }
            case "looping":
                if case .bool(let value) = field.value {
                    looping = value
                }
            case "ownerId":
                if case .number(let value) = field.value,
                   value.isFinite,
                   value >= 0,
                   value < Double(UInt64.max) {
                    ownerId = UInt64(value)
                }
            default:
                break
            }
        }

        guard let path = pathRaw, !path.isEmpty else {
            return nil
        }
        let action: Action
        switch actionRaw {
        case "play":
            action = .play
        case "stop":
            action = .stop
        default:
            return nil
        }
        return Scene3dAudioCommand(
            action: action,
            ownerId: ownerId,
            path: path,
            volume: volume,
            pitch: pitch,
            looping: looping
        )
    }

    private static func clampFinite(_ value: Float, min lower: Float, max upper: Float, fallback: Float) -> Float {
        guard value.isFinite else { return fallback }
        return Swift.min(upper, Swift.max(lower, value))
    }
}

/// Playback backend seam enabling deterministic unit tests without audio hardware.
package protocol Scene3dAudioBackend: AnyObject, Sendable {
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
    ) -> Bool
    func stopVoice(id: UInt64)
    func setMuted(_ muted: Bool)
    func setPaused(_ paused: Bool)
    func invalidateClip(path: String)
    func dispose()
}

/// Bounded native iOS audio player for `<scene3d>` `scene:audio(...)` commands.
///
/// Enforces:
/// - Hard concurrent voice cap (default 16), stealing oldest one-shot voice first.
/// - `(ownerId, path)` isolation so separate `<scene3d>` instances never clobber
///   each other's clips or stop calls.
/// - Loop deduplication per `(ownerId, path)`.
/// - Clean mute, background pause/resume, per-page stop, and disposal teardown.
package final class Scene3dAudioPlayer: @unchecked Sendable {
    package static let defaultMaxVoices = 16

    private struct ActiveVoice {
        let id: UInt64
        let key: Scene3dAudioVoiceKey
        let looping: Bool
    }

    private let lock = NSLock()
    private let backend: any Scene3dAudioBackend
    private let maxVoices: Int
    private var clips: [String: Data] = [:]
    private var activeVoices: [ActiveVoice] = []
    private var nextVoiceId: UInt64 = 1
    private var muted = false
    private var paused = false
    private var disposed = false

    package init(
        maxVoices: Int = Scene3dAudioPlayer.defaultMaxVoices,
        backend: (any Scene3dAudioBackend)? = nil
    ) {
        self.maxVoices = max(1, min(64, maxVoices))
        self.backend = backend ?? AVAudioEngineScene3dBackend()
    }

    deinit {
        dispose()
    }

    package var activeVoiceCount: Int {
        lock.withLock { activeVoices.count }
    }

    package var isMuted: Bool {
        lock.withLock { muted }
    }

    package var isPaused: Bool {
        lock.withLock { paused }
    }

    package func registerClip(path: String, bytes: Data) {
        guard !path.isEmpty, !bytes.isEmpty else { return }
        let shouldInvalidate: Bool = lock.withLock {
            guard !disposed else { return false }
            if clips[path] == bytes { return false }
            clips[path] = bytes
            return true
        }
        if shouldInvalidate {
            backend.invalidateClip(path: path)
        }
    }

    package func registerClips(_ map: [String: Data]) {
        for (path, bytes) in map {
            registerClip(path: path, bytes: bytes)
        }
    }

    package func handle(_ command: Scene3dAudioCommand) {
        switch command.action {
        case .stop:
            stop(key: command.voiceKey)
        case .play:
            play(command)
        }
    }

    package func stop(key: Scene3dAudioVoiceKey) {
        let victimIds: [UInt64] = lock.withLock {
            var ids: [UInt64] = []
            activeVoices.removeAll { voice in
                if voice.key == key {
                    ids.append(voice.id)
                    return true
                }
                return false
            }
            return ids
        }
        for id in victimIds {
            backend.stopVoice(id: id)
        }
    }

    package func stop(keys: some Sequence<Scene3dAudioVoiceKey>) {
        let keySet = Set(keys)
        guard !keySet.isEmpty else { return }
        let victimIds: [UInt64] = lock.withLock {
            var ids: [UInt64] = []
            activeVoices.removeAll { voice in
                if keySet.contains(voice.key) {
                    ids.append(voice.id)
                    return true
                }
                return false
            }
            return ids
        }
        for id in victimIds {
            backend.stopVoice(id: id)
        }
    }

    package func setMuted(_ muted: Bool) {
        let changed: Bool = lock.withLock {
            guard !disposed, self.muted != muted else { return false }
            self.muted = muted
            return true
        }
        if changed {
            backend.setMuted(muted)
        }
    }

    package func setPaused(_ paused: Bool) {
        let changed: Bool = lock.withLock {
            guard !disposed, self.paused != paused else { return false }
            self.paused = paused
            return true
        }
        if changed {
            backend.setPaused(paused)
        }
    }

    package func stopAll() {
        let victimIds: [UInt64] = lock.withLock {
            let ids = activeVoices.map(\.id)
            activeVoices.removeAll()
            return ids
        }
        for id in victimIds {
            backend.stopVoice(id: id)
        }
    }

    package func dispose() {
        let (shouldDispose, victimIds): (Bool, [UInt64]) = lock.withLock {
            guard !disposed else { return (false, []) }
            disposed = true
            let ids = activeVoices.map(\.id)
            activeVoices.removeAll()
            clips.removeAll()
            return (true, ids)
        }
        guard shouldDispose else { return }
        for id in victimIds {
            backend.stopVoice(id: id)
        }
        backend.dispose()
    }

    private func play(_ command: Scene3dAudioCommand) {
        let plan: (id: UInt64, bytes: Data, muted: Bool, paused: Bool, evictedIds: [UInt64])? = lock.withLock {
            guard !disposed, let bytes = clips[command.path], !bytes.isEmpty else {
                return nil
            }
            var evicted: [UInt64] = []
            // Avoid stacking duplicate loops for the same (ownerId, path).
            if command.looping {
                activeVoices.removeAll { voice in
                    if voice.key == command.voiceKey && voice.looping {
                        evicted.append(voice.id)
                        return true
                    }
                    return false
                }
            }
            // Enforce hard concurrent voice cap: steal oldest non-looping voice first.
            while activeVoices.count >= maxVoices {
                if let nonLoopIndex = activeVoices.firstIndex(where: { !$0.looping }) {
                    evicted.append(activeVoices.remove(at: nonLoopIndex).id)
                } else {
                    evicted.append(activeVoices.removeFirst().id)
                }
            }
            let voiceId = nextVoiceId
            nextVoiceId &+= 1
            activeVoices.append(ActiveVoice(id: voiceId, key: command.voiceKey, looping: command.looping))
            return (voiceId, bytes, muted, paused, evicted)
        }

        guard let plan else { return }
        for evictedId in plan.evictedIds {
            backend.stopVoice(id: evictedId)
        }

        let started = backend.startVoice(
            id: plan.id,
            path: command.path,
            bytes: plan.bytes,
            volume: command.volume,
            pitch: command.pitch,
            looping: command.looping,
            muted: plan.muted,
            paused: plan.paused
        ) { [weak self] finishedId in
            self?.handleVoiceEnded(id: finishedId)
        }

        if !started {
            lock.withLock {
                activeVoices.removeAll { $0.id == plan.id }
            }
        }
    }

    private func handleVoiceEnded(id: UInt64) {
        lock.withLock {
            activeVoices.removeAll { $0.id == id }
        }
    }
}

/// AVAudioEngine-backed native audio engine with bounded LRU PCM decoding cache.
private final class AVAudioEngineScene3dBackend: Scene3dAudioBackend, @unchecked Sendable {
    private static let maxDecodedClips = 32
    private static let maxDecodedPcmBytes = 32 * 1024 * 1024

    private struct DecodedEntry {
        let path: String
        let buffer: AVAudioPCMBuffer
        let pcmBytes: Int
    }

    private struct VoiceNodes {
        let player: AVAudioPlayerNode
        let varispeed: AVAudioUnitVarispeed
        let looping: Bool
    }

    private let lock = NSLock()
    private let sessionClaimID = UUID()
    private let tempDirectory: URL
    private var engine: AVAudioEngine?
    private var masterMixer: AVAudioMixerNode?
    private var voices: [UInt64: VoiceNodes] = [:]
    private var decodedLRU: [DecodedEntry] = []
    private var decodedPcmBytes = 0
    private var muted = false
    private var paused = false
    private var audioSessionClaimed = false
    private var tempDirectoryCreated = false
    private var disposed = false

    init() {
        self.tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("nuxie-scene3d-audio-\(UUID().uuidString)", isDirectory: true)
    }

    deinit {
        dispose()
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
        guard let buffer = decodedBuffer(path: path, bytes: bytes) else {
            return false
        }
        return lock.withLock {
            guard !disposed else { return false }
            self.muted = muted
            self.paused = paused

            guard let (engine, masterMixer) = ensureEngineLocked() else {
                return false
            }
            masterMixer.outputVolume = muted ? 0.0 : 1.0

            let player = AVAudioPlayerNode()
            let varispeed = AVAudioUnitVarispeed()
            // AVAudioUnitVarispeed valid rate range is 0.25...4.0.
            varispeed.rate = min(4.0, max(0.25, pitch))
            player.volume = min(2.0, max(0.0, volume))

            engine.attach(player)
            engine.attach(varispeed)
            engine.connect(player, to: varispeed, format: buffer.format)
            engine.connect(varispeed, to: masterMixer, format: buffer.format)

            if !paused && !engine.isRunning {
                do {
                    try engine.start()
                } catch {
                    engine.detach(player)
                    engine.detach(varispeed)
                    return false
                }
            }

            voices[id] = VoiceNodes(player: player, varispeed: varispeed, looping: looping)
            updateAudioSessionClaimLocked()

            let options: AVAudioPlayerNodeBufferOptions = looping ? [.loops] : []
            player.scheduleBuffer(buffer, at: nil, options: options, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                guard !looping else { return }
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    guard let self else { return }
                    if self.cleanupFinishedVoice(id: id) {
                        onEnded(id)
                    }
                }
            }
            if !paused {
                player.play()
            }
            return true
        }
    }

    func stopVoice(id: UInt64) {
        lock.withLock {
            teardownVoiceLocked(id: id)
            updateAudioSessionClaimLocked()
        }
    }

    func setMuted(_ muted: Bool) {
        lock.withLock {
            self.muted = muted
            masterMixer?.outputVolume = muted ? 0.0 : 1.0
            updateAudioSessionClaimLocked()
        }
    }

    func setPaused(_ paused: Bool) {
        lock.withLock {
            guard !disposed, self.paused != paused else { return }
            self.paused = paused
            if paused {
                for voice in voices.values {
                    voice.player.pause()
                }
                engine?.pause()
            } else if !voices.isEmpty, let engine {
                if !engine.isRunning {
                    do {
                        try engine.start()
                    } catch {
                        return
                    }
                }
                for voice in voices.values {
                    voice.player.play()
                }
            }
            updateAudioSessionClaimLocked()
        }
    }

    func invalidateClip(path: String) {
        lock.withLock {
            if let index = decodedLRU.firstIndex(where: { $0.path == path }) {
                let removed = decodedLRU.remove(at: index)
                decodedPcmBytes = max(0, decodedPcmBytes - removed.pcmBytes)
            }
        }
    }

    func dispose() {
        let (shouldReleaseSession, shouldRemoveTempDir): (Bool, Bool) = lock.withLock {
            guard !disposed else { return (false, false) }
            disposed = true
            let allIds = Array(voices.keys)
            for id in allIds {
                teardownVoiceLocked(id: id)
            }
            if let engine {
                engine.stop()
                if let masterMixer {
                    engine.detach(masterMixer)
                }
            }
            engine = nil
            masterMixer = nil
            decodedLRU.removeAll()
            decodedPcmBytes = 0
            let hadClaim = audioSessionClaimed
            audioSessionClaimed = false
            let hadTempDir = tempDirectoryCreated
            tempDirectoryCreated = false
            return (hadClaim, hadTempDir)
        }
        if shouldReleaseSession {
            let claimID = sessionClaimID
            Task { @MainActor in
                try? ExperienceVideoAudioSession.update(id: claimID, policy: 0, audible: false)
            }
        }
        if shouldRemoveTempDir && FileManager.default.fileExists(atPath: tempDirectory.path) {
            do {
                try FileManager.default.removeItem(at: tempDirectory)
            } catch {
                // Best-effort temp directory cleanup.
            }
        }
    }

    @discardableResult
    private func cleanupFinishedVoice(id: UInt64) -> Bool {
        lock.withLock {
            guard !disposed else { return false }
            let removed = teardownVoiceLocked(id: id)
            if removed {
                updateAudioSessionClaimLocked()
            }
            return removed
        }
    }

    private func ensureEngineLocked() -> (AVAudioEngine, AVAudioMixerNode)? {
        if let engine, let masterMixer {
            return (engine, masterMixer)
        }
        let newEngine = AVAudioEngine()
        let newMaster = AVAudioMixerNode()
        newMaster.outputVolume = muted ? 0.0 : 1.0
        newEngine.attach(newMaster)
        newEngine.connect(newMaster, to: newEngine.mainMixerNode, format: nil)
        engine = newEngine
        masterMixer = newMaster
        return (newEngine, newMaster)
    }

    @discardableResult
    private func teardownVoiceLocked(id: UInt64) -> Bool {
        guard let nodes = voices.removeValue(forKey: id) else { return false }
        nodes.player.stop()
        if let engine {
            engine.detach(nodes.player)
            engine.detach(nodes.varispeed)
        }
        return true
    }

    private func updateAudioSessionClaimLocked() {
        let shouldClaim = !disposed && !paused && !muted && !voices.isEmpty
        guard shouldClaim != audioSessionClaimed else { return }
        audioSessionClaimed = shouldClaim
        let claimID = sessionClaimID
        Task { @MainActor in
            // Policy 0 = ambient: mixes with host music and obeys iOS hardware silent switch.
            try? ExperienceVideoAudioSession.update(id: claimID, policy: 0, audible: shouldClaim)
        }
    }

    private func decodedBuffer(path: String, bytes: Data) -> AVAudioPCMBuffer? {
        if let cached: AVAudioPCMBuffer = lock.withLock({
            guard !disposed else { return nil }
            if let index = decodedLRU.firstIndex(where: { $0.path == path }) {
                let entry = decodedLRU.remove(at: index)
                decodedLRU.append(entry)
                return entry.buffer
            }
            return nil
        }) {
            return cached
        }

        guard let buffer = decodePCMBufferFromDisk(path: path, bytes: bytes) else {
            return nil
        }
        let channels = max(1, Int(buffer.format.channelCount))
        let pcmBytes = max(4, Int(buffer.frameLength) * channels * MemoryLayout<Float>.size)

        lock.withLock {
            guard !disposed else { return }
            if pcmBytes <= Self.maxDecodedPcmBytes {
                if let index = decodedLRU.firstIndex(where: { $0.path == path }) {
                    let removed = decodedLRU.remove(at: index)
                    decodedPcmBytes = max(0, decodedPcmBytes - removed.pcmBytes)
                }
                while decodedLRU.count >= Self.maxDecodedClips ||
                    (!decodedLRU.isEmpty && decodedPcmBytes + pcmBytes > Self.maxDecodedPcmBytes) {
                    let evicted = decodedLRU.removeFirst()
                    decodedPcmBytes = max(0, decodedPcmBytes - evicted.pcmBytes)
                }
                decodedLRU.append(DecodedEntry(path: path, buffer: buffer, pcmBytes: pcmBytes))
                decodedPcmBytes += pcmBytes
            }
        }
        return buffer
    }

    private func decodePCMBufferFromDisk(path: String, bytes: Data) -> AVAudioPCMBuffer? {
        let ext = Self.sanitizedAudioExtension(for: path)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
            lock.withLock {
                if !disposed {
                    tempDirectoryCreated = true
                }
            }
            let fileURL = tempDirectory.appendingPathComponent("\(UUID().uuidString).\(ext)")
            defer { try? fm.removeItem(at: fileURL) }
            try bytes.write(to: fileURL, options: .atomic)

            let audioFile = try AVAudioFile(forReading: fileURL)
            let format = audioFile.processingFormat
            let channels = max(1, Int(format.channelCount))
            let maxFrames = Self.maxDecodedPcmBytes / max(1, channels * MemoryLayout<Float>.size)
            let totalFrames = min(Int(audioFile.length), maxFrames)
            guard totalFrames > 0,
                  let buffer = AVAudioPCMBuffer(
                      pcmFormat: format,
                      frameCapacity: AVAudioFrameCount(totalFrames)
                  ) else {
                return nil
            }
            try audioFile.read(into: buffer, frameCount: AVAudioFrameCount(totalFrames))
            return buffer.frameLength > 0 ? buffer : nil
        } catch {
            return nil
        }
    }

    private static func sanitizedAudioExtension(for path: String) -> String {
        let raw = URL(fileURLWithPath: path).pathExtension.lowercased()
        switch raw {
        case "wav", "mp3", "m4a", "aac", "flac", "ogg", "caf", "aif", "aiff":
            return raw
        default:
            return "wav"
        }
    }
}
#endif
