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
    func attachProcessorMixer(
        id: UInt64,
        mixer: NuxAudioProcessorMixer,
        muted: Bool,
        paused: Bool
    ) -> Bool
    func detachProcessorMixer(id: UInt64)
    func setPaused(_ paused: Bool, allowEngineStart: Bool)
    func resumeEngineIfNeeded()
    var needsEngineRestart: Bool { get }
    func prepareAudioSessionForPlayback(forResume: Bool) async -> Bool
    func reconcileAudioSessionClaim()
    func triggerConfigurationChangeForTesting()
    func triggerAudioInterruptionForTesting(began: Bool)
    func dispose()
}

extension Scene3dAudioBackend {
    package func attachProcessorMixer(
        id: UInt64,
        mixer: NuxAudioProcessorMixer,
        muted: Bool,
        paused: Bool
    ) -> Bool {
        false
    }

    package func detachProcessorMixer(id: UInt64) {}

    package func setPaused(_ paused: Bool, allowEngineStart: Bool) {
        if allowEngineStart || paused {
            setPaused(paused)
        }
    }

    package func resumeEngineIfNeeded() {}

    package var needsEngineRestart: Bool { false }

    package func prepareAudioSessionForPlayback(forResume: Bool) async -> Bool { true }

    package func reconcileAudioSessionClaim() {}

    package func triggerConfigurationChangeForTesting() {}

    package func triggerAudioInterruptionForTesting(began: Bool) {}
}

/// Bounded native iOS audio player for `<scene3d>` `scene:audio(...)` commands
/// and Luau audio processors (`NuxAudioProcessorMixer`).
///
/// Enforces:
/// - Hard concurrent voice cap (default 16), stealing oldest one-shot voice first.
/// - `(ownerId, path)` isolation so separate `<scene3d>` instances never clobber
///   each other's clips or stop calls.
/// - Loop deduplication per `(ownerId, path)`.
/// - Lazy real-time-safe `AVAudioSourceNode` attachment for active Luau audio
///   processor mixers with idle hysteresis teardown (~0.5s) and zero audio
///   session / engine overhead when unused.
/// - Clean mute, background pause/resume, per-page stop, configuration-change
///   recovery, and disposal teardown.
package final class Scene3dAudioPlayer: @unchecked Sendable {
    package static let defaultMaxVoices = 16
    package static let defaultProcessorIdleHysteresis: TimeInterval = 0.5

    /// Returns the host hardware audio sample rate in Hz (defaulting to
    /// 48,000 Hz) without activating or modifying `AVAudioSession`.
    package static func preferredHostSampleRate() -> UInt32 {
        #if canImport(UIKit)
        let rate = AVAudioSession.sharedInstance().sampleRate
        if rate.isFinite, rate >= 8_000, rate <= 192_000 {
            return UInt32(rate.rounded())
        }
        #endif
        return 48_000
    }

    /// Creates an `AVAudioSourceNode` that pulls planar Float32 PCM directly
    /// from `rawHandle` on CoreAudio's real-time render thread.
    ///
    /// CRITICAL REAL-TIME SAFETY:
    /// - Captures ONLY `rawHandle` (value-typed 8-byte `OpaquePointer` wrapper)
    ///   and `sampleRate` (4-byte `UInt32`).
    /// - ZERO Swift ARC retains/releases, ZERO heap allocations, ZERO locks,
    ///   and ZERO Objective-C calls execute inside the render block.
    /// - Caller owns the C `NuxAudioMixer` reference count and MUST NOT call
    ///   `rawHandle.release()` until after the node is detached from a
    ///   stopped/paused `AVAudioEngine`.
    package static func makeAudioProcessorSourceNode(
        rawHandle: NuxAudioProcessorRawHandle,
        sampleRate: UInt32,
        format: AVAudioFormat
    ) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            _ = rawHandle.renderAudioBufferList(
                audioBufferList,
                frameCount: frameCount,
                sampleRate: sampleRate
            )
            return noErr
        }
    }

    private struct ActiveVoice {
        let id: UInt64
        let key: Scene3dAudioVoiceKey
        let looping: Bool
    }

    private struct RegisteredProcessor {
        let id: UInt64
        let mixer: NuxAudioProcessorMixer
        var attached: Bool
        var idleSinceNanos: UInt64?
        var generation: UInt64
    }

    private let lock = NSLock()
    /// Serializes backend processor attach/detach/idle-expire/dispose transitions
    /// so an expired idle timer can never overtake and detach a concurrently
    /// restarted mixer. Lock order: `processorMutationLock` -> `lock` (never reverse).
    private let processorMutationLock = NSLock()
    private let idleMonitorQueue = DispatchQueue(
        label: "com.nuxie.scene3d.audio.processor-idle",
        qos: .utility
    )
    private let backend: any Scene3dAudioBackend
    private let maxVoices: Int
    private let processorIdleHysteresisNanos: UInt64
    private var clips: [String: Data] = [:]
    private var activeVoices: [ActiveVoice] = []
    private var processors: [UInt64: RegisteredProcessor] = [:]
    private var processorIdleTimer: DispatchSourceTimer?
    private var pendingResumeRetryTask: Task<Void, Never>?
    private var nextVoiceId: UInt64 = 1
    private var nextProcessorGeneration: UInt64 = 1
    private var pauseRevision: UInt64 = 0
    private var muted = false
    private var paused = false
    private var disposed = false

    package init(
        maxVoices: Int = Scene3dAudioPlayer.defaultMaxVoices,
        processorIdleHysteresis: TimeInterval = Scene3dAudioPlayer.defaultProcessorIdleHysteresis,
        backend: (any Scene3dAudioBackend)? = nil
    ) {
        self.maxVoices = max(1, min(64, maxVoices))
        let clampedHysteresis = max(0.01, min(30.0, processorIdleHysteresis))
        self.processorIdleHysteresisNanos = UInt64((clampedHysteresis * 1_000_000_000.0).rounded())
        self.backend = backend ?? AVAudioEngineScene3dBackend()
    }

    deinit {
        dispose()
    }

    package var activeVoiceCount: Int {
        lock.withLock { activeVoices.count }
    }

    package var activeProcessorMixerCount: Int {
        lock.withLock { processors.values.reduce(0) { $0 + ($1.attached ? 1 : 0) } }
    }

    /// Total processor registrations currently held (for leak verification in tests).
    package var registeredProcessorMixerCount: Int {
        lock.withLock { processors.count }
    }

    package var isMuted: Bool {
        lock.withLock { muted }
    }

    package var isPaused: Bool {
        lock.withLock { paused }
    }

    /// Whether active clip voices or processor sources are waiting for a retry
    /// after a transient engine-start or ambient-session preclaim failure
    /// (false while explicitly paused or interrupted by iOS audio session).
    package var needsPlaybackRetry: Bool {
        let eligible: Bool = lock.withLock { !disposed && !paused }
        return eligible && backend.needsEngineRestart
    }

    /// Retries ambient session claim + engine/voice resume when playback is
    /// unpaused and not interrupted but a prior resume or route restart failed
    /// (covering both clip-only screens and processor screens).
    package func retryPlaybackIfNeeded() async {
        let plan: (needsSessionClaim: Bool, revision: UInt64)? = lock.withLock {
            guard !disposed, !paused else { return nil }
            let hasActive = !activeVoices.isEmpty || processors.values.contains(where: \.attached)
            guard hasActive else { return nil }
            return (!muted, pauseRevision)
        }
        guard let plan, backend.needsEngineRestart else { return }

        if plan.needsSessionClaim {
            let claimed = await backend.prepareAudioSessionForPlayback(forResume: false)
            guard claimed else { return }
        }
        let stillUnpaused: Bool = lock.withLock {
            !disposed && !paused && pauseRevision == plan.revision
        }
        if stillUnpaused {
            backend.resumeEngineIfNeeded()
        } else if plan.needsSessionClaim {
            backend.reconcileAudioSessionClaim()
        }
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
        let (changed, retryTask): (Bool, Task<Void, Never>?) = lock.withLock {
            guard !disposed, self.paused != paused else { return (false, nil) }
            self.paused = paused
            self.pauseRevision &+= 1
            let task = pendingResumeRetryTask
            pendingResumeRetryTask = nil
            return (true, task)
        }
        retryTask?.cancel()
        if changed {
            backend.setPaused(paused)
        }
    }

    /// Async pause/resume for `NuxMachineEdge` that reclaims the shared
    /// `.ambient` `ExperienceVideoAudioSession` on `@MainActor` BEFORE
    /// restarting `AVAudioEngine` after backgrounding or recovery suspension.
    package func setPausedAsync(_ paused: Bool) async {
        if paused {
            setPaused(true)
            return
        }
        let plan: (revision: UInt64, needsSessionClaim: Bool)? = lock.withLock {
            guard !disposed, self.paused else { return nil }
            let hasActive = !activeVoices.isEmpty || processors.values.contains(where: \.attached)
            return (pauseRevision, !muted && hasActive)
        }
        guard let plan else { return }

        var claimed = true
        if plan.needsSessionClaim {
            claimed = await backend.prepareAudioSessionForPlayback(forResume: true)
        }

        let (shouldApply, nextRev, oldRetry): (Bool, UInt64, Task<Void, Never>?) = lock.withLock {
            guard !disposed, self.paused, self.pauseRevision == plan.revision else {
                return (false, self.pauseRevision, nil)
            }
            self.paused = false
            self.pauseRevision &+= 1
            let old = pendingResumeRetryTask
            pendingResumeRetryTask = nil
            return (true, self.pauseRevision, old)
        }
        oldRetry?.cancel()
        if shouldApply {
            let allowStart = !plan.needsSessionClaim || claimed
            backend.setPaused(false, allowEngineStart: allowStart)
            if !allowStart {
                scheduleBoundedResumeRetry(expectedRevision: nextRev)
            }
        } else if plan.needsSessionClaim && claimed {
            backend.reconcileAudioSessionClaim()
        }
    }

    private func scheduleBoundedResumeRetry(expectedRevision: UInt64) {
        let task = Task { [weak self] in
            // Bounded follow-up for settled screens (no active frame ticks) whose
            // foreground resume hit a transient audio-session activation error.
            for _ in 0..<4 {
                do {
                    try await Task.sleep(nanoseconds: 250_000_000)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                let stillWaiting: Bool = self.lock.withLock {
                    !self.disposed && !self.paused && self.pauseRevision == expectedRevision
                }
                guard stillWaiting, self.backend.needsEngineRestart else { return }
                await self.retryPlaybackIfNeeded()
                if !self.backend.needsEngineRestart { return }
            }
        }
        let replaced: Task<Void, Never>? = lock.withLock {
            guard !disposed, !paused, pauseRevision == expectedRevision else {
                return task
            }
            let prev = pendingResumeRetryTask
            pendingResumeRetryTask = task
            return prev
        }
        replaced?.cancel()
    }

    /// Async variant of `syncProcessorMixer` for `NuxMachineEdge` that ensures
    /// `ExperienceVideoAudioSession` configures `.ambient` on `@MainActor`
    /// BEFORE `AVAudioEngine.start()` activates CoreAudio (preventing even a
    /// brief interruption of host background music on first playback or restart).
    @discardableResult
    package func syncProcessorMixerAsync(id: UInt64, mixer: NuxAudioProcessorMixer) async -> Bool {
        let activeCount = mixer.activeCount
        let needsSessionPreclaim: Bool = {
            guard activeCount > 0 else { return false }
            let needsRestart = backend.needsEngineRestart
            return lock.withLock {
                guard !disposed, !muted, !paused else { return false }
                if let existing = processors[id], existing.mixer === mixer, existing.attached, !needsRestart {
                    return false
                }
                return true
            }
        }()
        if needsSessionPreclaim {
            let claimed = await backend.prepareAudioSessionForPlayback(forResume: false)
            if !claimed {
                // Do not start CoreAudio under `.soloAmbient` when ambient session
                // activation failed; return false so a subsequent active frame retries.
                return false
            }
        }
        let attached = syncProcessorMixer(id: id, mixer: mixer)
        if needsSessionPreclaim && !attached {
            backend.reconcileAudioSessionClaim()
        }
        return attached
    }

    /// Synchronize one screen's Luau audio processor mixer against its lock-free
    /// `activeCount`:
    /// - When `activeCount > 0`: lazily attaches an `AVAudioSourceNode` and
    ///   starts `AVAudioEngine` (clearing any idle hysteresis timer), or retries
    ///   starting the engine if a prior restart failed.
    /// - When `activeCount == 0`: never touches `AVAudioEngine`/`AVAudioSession`
    ///   if not already attached; if attached, marks idle start so the monitor
    ///   detaches cleanly after `processorIdleHysteresis` (~0.5s).
    ///
    /// Returns `true` while this mixer remains attached and running (or paused).
    @discardableResult
    package func syncProcessorMixer(id: UInt64, mixer: NuxAudioProcessorMixer) -> Bool {
        let activeCount = mixer.activeCount
        let nowNanos = DispatchTime.now().uptimeNanoseconds

        if activeCount == 0 {
            return lock.withLock {
                guard !disposed, var existing = processors[id], existing.attached else {
                    return false
                }
                if existing.idleSinceNanos == nil {
                    existing.idleSinceNanos = nowNanos
                    processors[id] = existing
                }
                ensureIdleMonitorTimerLocked()
                return true
            }
        }

        // Fast steady-state path: already attached with the same mixer and engine healthy.
        if !backend.needsEngineRestart {
            let alreadyHealthy: Bool = lock.withLock {
                guard !disposed else { return false }
                if var existing = processors[id], existing.mixer === mixer, existing.attached {
                    existing.idleSinceNanos = nil
                    processors[id] = existing
                    ensureIdleMonitorTimerLocked()
                    return true
                }
                return false
            }
            if alreadyHealthy {
                return true
            }
        }

        return processorMutationLock.withLock {
            let needsRestart = backend.needsEngineRestart
            let plan: (
                alreadyHealthy: Bool,
                wasSameAttached: Bool,
                detachPrevious: Bool,
                generation: UInt64,
                muted: Bool,
                paused: Bool
            )? = lock.withLock {
                guard !disposed else { return nil }
                if var existing = processors[id], existing.mixer === mixer, existing.attached {
                    if !needsRestart {
                        existing.idleSinceNanos = nil
                        processors[id] = existing
                        ensureIdleMonitorTimerLocked()
                        return (true, true, false, existing.generation, muted, paused)
                    }
                    existing.idleSinceNanos = nil
                    processors[id] = existing
                    return (false, true, false, existing.generation, muted, paused)
                }
                let detachPrevious = processors[id]?.attached ?? false
                let generation = nextProcessorGeneration
                nextProcessorGeneration &+= 1
                return (false, false, detachPrevious, generation, muted, paused)
            }

            guard let plan else { return false }
            if plan.alreadyHealthy { return true }

            if plan.detachPrevious {
                backend.detachProcessorMixer(id: id)
            }
            let attached = backend.attachProcessorMixer(
                id: id,
                mixer: mixer,
                muted: plan.muted,
                paused: plan.paused
            )

            let rollbackDetach: Bool = lock.withLock {
                if disposed {
                    processors.removeValue(forKey: id)
                    cancelIdleMonitorIfUnusedLocked()
                    return attached
                }
                if attached {
                    processors[id] = RegisteredProcessor(
                        id: id,
                        mixer: mixer,
                        attached: true,
                        idleSinceNanos: nil,
                        generation: plan.generation
                    )
                    ensureIdleMonitorTimerLocked()
                    return false
                }
                // If retrying engine restart for an already-attached source failed,
                // keep the registration so teardown still detaches it and future active
                // frames retry via `needsEngineRestart`. For fresh failed attaches,
                // drop the entry completely so no stale mixer reference leaks.
                if !plan.wasSameAttached {
                    processors.removeValue(forKey: id)
                    cancelIdleMonitorIfUnusedLocked()
                }
                return false
            }
            if rollbackDetach {
                backend.detachProcessorMixer(id: id)
                return false
            }
            return attached
        }
    }

    /// Immediately detach and release a screen's Luau audio processor mixer
    /// (e.g. when popping/closing that screen) without waiting for idle hysteresis.
    package func removeProcessorMixer(id: UInt64) {
        processorMutationLock.withLock {
            let shouldDetach: Bool = lock.withLock {
                guard let removed = processors.removeValue(forKey: id) else {
                    return false
                }
                cancelIdleMonitorIfUnusedLocked()
                return removed.attached
            }
            if shouldDetach {
                backend.detachProcessorMixer(id: id)
            }
        }
    }

    /// Test seam exercising `AVAudioEngineConfigurationChange` recovery
    /// deterministically without external audio-route hardware changes.
    package func triggerConfigurationChangeForTesting() {
        backend.triggerConfigurationChangeForTesting()
    }

    /// Test seam exercising `AVAudioSession.interruptionNotification` handling
    /// (`.began` / `.ended`) deterministically in unit tests.
    package func triggerAudioInterruptionForTesting(began: Bool) {
        backend.triggerAudioInterruptionForTesting(began: began)
    }

    package func stopAll() {
        processorMutationLock.withLock {
            let (victimIds, processorIds, retryTask): ([UInt64], [UInt64], Task<Void, Never>?) = lock.withLock {
                let ids = activeVoices.map(\.id)
                activeVoices.removeAll()
                let attachedProcessors = processors.values.filter(\.attached).map(\.id)
                processors.removeAll()
                cancelIdleMonitorTimerLocked()
                let retry = pendingResumeRetryTask
                pendingResumeRetryTask = nil
                return (ids, attachedProcessors, retry)
            }
            retryTask?.cancel()
            for id in victimIds {
                backend.stopVoice(id: id)
            }
            for id in processorIds {
                backend.detachProcessorMixer(id: id)
            }
        }
    }

    package func dispose() {
        processorMutationLock.withLock {
            let (shouldDispose, victimIds, processorIds, retryTask): (Bool, [UInt64], [UInt64], Task<Void, Never>?) = lock.withLock {
                guard !disposed else { return (false, [], [], nil) }
                disposed = true
                let ids = activeVoices.map(\.id)
                activeVoices.removeAll()
                let attachedProcessors = processors.values.filter(\.attached).map(\.id)
                processors.removeAll()
                cancelIdleMonitorTimerLocked()
                clips.removeAll()
                let retry = pendingResumeRetryTask
                pendingResumeRetryTask = nil
                return (true, ids, attachedProcessors, retry)
            }
            retryTask?.cancel()
            guard shouldDispose else { return }
            for id in victimIds {
                backend.stopVoice(id: id)
            }
            for id in processorIds {
                backend.detachProcessorMixer(id: id)
            }
            backend.dispose()
        }
    }

    private func ensureIdleMonitorTimerLocked() {
        guard !disposed, processorIdleTimer == nil else { return }
        guard processors.values.contains(where: \.attached) else { return }
        let pollNanos = max(UInt64(10_000_000), min(UInt64(250_000_000), processorIdleHysteresisNanos / 2))
        let timer = DispatchSource.makeTimerSource(queue: idleMonitorQueue)
        timer.schedule(
            deadline: .now() + .nanoseconds(Int(pollNanos)),
            repeating: .nanoseconds(Int(pollNanos)),
            leeway: .milliseconds(25)
        )
        timer.setEventHandler { [weak self] in
            self?.pollProcessorIdleState()
        }
        processorIdleTimer = timer
        timer.resume()
    }

    private func cancelIdleMonitorIfUnusedLocked() {
        if !processors.values.contains(where: \.attached) {
            cancelIdleMonitorTimerLocked()
        }
    }

    private func cancelIdleMonitorTimerLocked() {
        if let timer = processorIdleTimer {
            processorIdleTimer = nil
            timer.setEventHandler {}
            timer.cancel()
        }
    }

    private func pollProcessorIdleState() {
        let snapshot: [(id: UInt64, mixer: NuxAudioProcessorMixer, generation: UInt64)] = lock.withLock {
            guard !disposed else { return [] }
            return processors.values.compactMap { entry in
                entry.attached ? (entry.id, entry.mixer, entry.generation) : nil
            }
        }
        guard !snapshot.isEmpty else {
            lock.withLock { cancelIdleMonitorIfUnusedLocked() }
            return
        }
        // Poll lock-free atomic active counts outside `lock`.
        let counts: [(id: UInt64, mixer: NuxAudioProcessorMixer, generation: UInt64, activeCount: UInt32)] = snapshot.map {
            ($0.id, $0.mixer, $0.generation, $0.mixer.activeCount)
        }
        let nowNanos = DispatchTime.now().uptimeNanoseconds
        let candidates: [(id: UInt64, mixer: NuxAudioProcessorMixer, generation: UInt64)] = lock.withLock {
            guard !disposed else { return [] }
            var expired: [(id: UInt64, mixer: NuxAudioProcessorMixer, generation: UInt64)] = []
            for item in counts {
                guard var entry = processors[item.id],
                      entry.attached,
                      entry.generation == item.generation else { continue }
                if item.activeCount > 0 {
                    entry.idleSinceNanos = nil
                    processors[item.id] = entry
                } else if let idleSince = entry.idleSinceNanos {
                    if nowNanos >= idleSince, nowNanos &- idleSince >= processorIdleHysteresisNanos {
                        expired.append((item.id, item.mixer, item.generation))
                    }
                } else {
                    entry.idleSinceNanos = nowNanos
                    processors[item.id] = entry
                }
            }
            return expired
        }
        guard !candidates.isEmpty else { return }

        // Serialize idle detaches with `syncProcessorMixer` / `removeProcessorMixer` / `dispose`
        // and re-verify activeCount + generation inside `processorMutationLock` so an expired
        // idle timer can never detach a concurrently restarted mixer.
        processorMutationLock.withLock {
            let recheckNow = DispatchTime.now().uptimeNanoseconds
            for candidate in candidates {
                let stillInactive = candidate.mixer.activeCount == 0
                let shouldDetach: Bool = lock.withLock {
                    guard !disposed,
                          var entry = processors[candidate.id],
                          entry.attached,
                          entry.generation == candidate.generation else {
                        return false
                    }
                    if !stillInactive {
                        entry.idleSinceNanos = nil
                        processors[candidate.id] = entry
                        return false
                    }
                    guard let idleSince = entry.idleSinceNanos,
                          recheckNow >= idleSince,
                          recheckNow &- idleSince >= processorIdleHysteresisNanos else {
                        return false
                    }
                    // Drop the entry completely so closed/idle mixers never accumulate.
                    processors.removeValue(forKey: candidate.id)
                    cancelIdleMonitorIfUnusedLocked()
                    return true
                }
                if shouldDetach {
                    backend.detachProcessorMixer(id: candidate.id)
                }
            }
        }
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

/// AVAudioEngine-backed native audio engine with bounded LRU PCM decoding cache
/// and real-time-safe `AVAudioSourceNode` support for Luau audio processors.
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

    private struct ProcessorSourceEntry {
        let mixer: NuxAudioProcessorMixer
        let sourceNode: AVAudioSourceNode
        let rawHandle: NuxAudioProcessorRawHandle
        let sampleRate: UInt32
    }

    /// Standalone lock-protected target claim state so asynchronous `@MainActor`
    /// audio-session tasks always observe the authoritative latest claim even
    /// under rapid toggle or `deinit` teardown.
    private final class AudioSessionClaimState: @unchecked Sendable {
        private let lock = NSLock()
        private var desiredClaim = false

        var desired: Bool {
            lock.withLock { desiredClaim }
        }

        func setDesired(_ value: Bool) {
            lock.withLock { desiredClaim = value }
        }
    }

    private let lock = NSLock()
    private let recoveryQueue = DispatchQueue(
        label: "com.nuxie.scene3d.audio.recovery",
        qos: .userInitiated
    )
    private let sessionClaimID = UUID()
    private let sessionClaimState = AudioSessionClaimState()
    private let tempDirectory: URL
    private var engine: AVAudioEngine?
    private var masterMixer: AVAudioMixerNode?
    private var notificationObservers: [NSObjectProtocol] = []
    private var voices: [UInt64: VoiceNodes] = [:]
    private var processorSources: [UInt64: ProcessorSourceEntry] = [:]
    private var decodedLRU: [DecodedEntry] = []
    private var decodedPcmBytes = 0
    private var muted = false
    private var paused = false
    private var interrupted = false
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

            if !paused && !interrupted && !engine.isRunning {
                do {
                    try startEngineAndResumeVoicesLocked(engine)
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
            if !paused && !interrupted {
                player.play()
            }
            return true
        }
    }

    func stopVoice(id: UInt64) {
        lock.withLock {
            teardownVoiceLocked(id: id)
            stopEngineIfIdleLocked()
            updateAudioSessionClaimLocked()
        }
    }

    var needsEngineRestart: Bool {
        lock.withLock {
            !disposed && !paused && !interrupted
                && (!voices.isEmpty || !processorSources.isEmpty)
                && !(engine?.isRunning ?? false)
        }
    }

    func prepareAudioSessionForPlayback(forResume: Bool) async -> Bool {
        let check: (alreadyClaimed: Bool, shouldAttempt: Bool, claimID: UUID) = lock.withLock {
            guard !disposed, !muted, !interrupted, (forResume || !paused) else {
                return (false, false, sessionClaimID)
            }
            return (audioSessionClaimed, !audioSessionClaimed, sessionClaimID)
        }
        if check.alreadyClaimed { return true }
        guard check.shouldAttempt else { return true }

        let succeeded: Bool = await MainActor.run {
            do {
                try ExperienceVideoAudioSession.update(id: check.claimID, policy: 0, audible: true)
                return true
            } catch {
                return false
            }
        }
        guard succeeded else {
            // `ExperienceVideoAudioSession` rolled back its registration on failure;
            // leave `audioSessionClaimed == false` so future attempts retry cleanly.
            return false
        }

        let shouldKeep: Bool = lock.withLock {
            guard !disposed, !muted, !interrupted, (forResume || !paused) else {
                sessionClaimState.setDesired(false)
                return false
            }
            audioSessionClaimed = true
            sessionClaimState.setDesired(true)
            return true
        }
        if !shouldKeep {
            let state = sessionClaimState
            await MainActor.run {
                let desired = state.desired
                try? ExperienceVideoAudioSession.update(id: check.claimID, policy: 0, audible: desired)
            }
            return false
        }
        return true
    }

    func reconcileAudioSessionClaim() {
        lock.withLock {
            updateAudioSessionClaimLocked()
        }
    }

    func resumeEngineIfNeeded() {
        lock.withLock {
            let hasActiveWork = !voices.isEmpty || !processorSources.isEmpty
            guard !disposed, !paused, !interrupted, hasActiveWork, let engine else {
                updateAudioSessionClaimLocked()
                return
            }
            do {
                try startEngineAndResumeVoicesLocked(engine)
            } catch {
                // Leave engine stopped so subsequent retries can recover.
            }
            updateAudioSessionClaimLocked()
        }
    }

    func triggerConfigurationChangeForTesting() {
        handleEngineConfigurationChange()
    }

    func triggerAudioInterruptionForTesting(began: Bool) {
        #if canImport(UIKit)
        let type: AVAudioSession.InterruptionType = began ? .began : .ended
        handleAudioSessionInterruption(rawType: type.rawValue)
        #endif
    }

    func attachProcessorMixer(
        id: UInt64,
        mixer: NuxAudioProcessorMixer,
        muted: Bool,
        paused: Bool
    ) -> Bool {
        lock.withLock {
            guard !disposed else {
                updateAudioSessionClaimLocked()
                return false
            }
            self.muted = muted
            self.paused = paused

            if let existing = processorSources[id] {
                if existing.mixer === mixer {
                    masterMixer?.outputVolume = muted ? 0.0 : 1.0
                    if !paused && !interrupted, let engine, !engine.isRunning {
                        do {
                            try startEngineAndResumeVoicesLocked(engine)
                        } catch {
                            updateAudioSessionClaimLocked()
                            return false
                        }
                    }
                    updateAudioSessionClaimLocked()
                    return true
                }
                teardownProcessorSourceLocked(id: id)
            }

            guard let (engine, masterMixer) = ensureEngineLocked() else {
                updateAudioSessionClaimLocked()
                return false
            }
            masterMixer.outputVolume = muted ? 0.0 : 1.0

            let sampleRate = resolvedSampleRateLocked(engine: engine, masterMixer: masterMixer)
            guard let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Double(sampleRate),
                channels: 2,
                interleaved: false
            ) else {
                updateAudioSessionClaimLocked()
                return false
            }

            // Retain a dedicated C NuxAudioMixer reference BEFORE attaching the
            // AVAudioSourceNode; it is released ONLY after engine stop/pause + detach.
            guard let rawHandle = mixer.retainRawHandle() else {
                updateAudioSessionClaimLocked()
                return false
            }
            let sourceNode = Scene3dAudioPlayer.makeAudioProcessorSourceNode(
                rawHandle: rawHandle,
                sampleRate: sampleRate,
                format: format
            )

            engine.attach(sourceNode)
            engine.connect(sourceNode, to: masterMixer, format: format)

            if !paused && !interrupted && !engine.isRunning {
                do {
                    try startEngineAndResumeVoicesLocked(engine)
                } catch {
                    engine.disconnectNodeOutput(sourceNode)
                    engine.detach(sourceNode)
                    rawHandle.release()
                    updateAudioSessionClaimLocked()
                    return false
                }
            }

            processorSources[id] = ProcessorSourceEntry(
                mixer: mixer,
                sourceNode: sourceNode,
                rawHandle: rawHandle,
                sampleRate: sampleRate
            )
            updateAudioSessionClaimLocked()
            return true
        }
    }

    func detachProcessorMixer(id: UInt64) {
        lock.withLock {
            teardownProcessorSourceLocked(id: id)
            stopEngineIfIdleLocked()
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
        setPaused(paused, allowEngineStart: true)
    }

    func setPaused(_ paused: Bool, allowEngineStart: Bool) {
        lock.withLock {
            guard !disposed, self.paused != paused else { return }
            self.paused = paused
            let hasActiveWork = !voices.isEmpty || !processorSources.isEmpty
            if paused {
                for voice in voices.values {
                    voice.player.pause()
                }
                engine?.pause()
            } else if allowEngineStart, !interrupted, hasActiveWork, let engine {
                do {
                    try startEngineAndResumeVoicesLocked(engine)
                } catch {
                    updateAudioSessionClaimLocked()
                    return
                }
            }
            updateAudioSessionClaimLocked()
        }
    }

    private func startEngineAndResumeVoicesLocked(_ engine: AVAudioEngine) throws {
        if !engine.isRunning {
            try engine.start()
        }
        resumePausedVoicesLocked()
    }

    private func resumePausedVoicesLocked() {
        for voice in voices.values where !voice.player.isPlaying {
            voice.player.play()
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
        let (shouldReleaseSession, shouldRemoveTempDir, observers): (Bool, Bool, [NSObjectProtocol]) = lock.withLock {
            guard !disposed else { return (false, false, []) }
            disposed = true
            let savedObservers = notificationObservers
            notificationObservers.removeAll()
            // Stop the engine FIRST so CoreAudio's IO thread is guaranteed
            // halted before detaching AVAudioSourceNodes and releasing raw handles.
            engine?.stop()
            let allVoiceIds = Array(voices.keys)
            for id in allVoiceIds {
                teardownVoiceLocked(id: id)
            }
            let allProcessorEntries = Array(processorSources.values)
            processorSources.removeAll()
            for entry in allProcessorEntries {
                engine?.disconnectNodeOutput(entry.sourceNode)
                engine?.detach(entry.sourceNode)
                entry.rawHandle.release()
            }
            if let engine, let masterMixer {
                engine.detach(masterMixer)
            }
            engine = nil
            masterMixer = nil
            decodedLRU.removeAll()
            decodedPcmBytes = 0
            let hadClaim = audioSessionClaimed
            audioSessionClaimed = false
            sessionClaimState.setDesired(false)
            let hadTempDir = tempDirectoryCreated
            tempDirectoryCreated = false
            return (hadClaim, hadTempDir, savedObservers)
        }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        if shouldReleaseSession {
            let claimID = sessionClaimID
            let state = sessionClaimState
            Task { @MainActor in
                let desired = state.desired
                try? ExperienceVideoAudioSession.update(id: claimID, policy: 0, audible: desired)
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
                stopEngineIfIdleLocked()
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
        installEngineObserversLocked(for: newEngine)
        return (newEngine, newMaster)
    }

    private func installEngineObserversLocked(for targetEngine: AVAudioEngine) {
        let center = NotificationCenter.default
        let configObserver = center.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: targetEngine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.recoveryQueue.async { [weak self] in
                self?.handleEngineConfigurationChange()
            }
        }
        notificationObservers.append(configObserver)

        #if canImport(UIKit)
        let interruptionObserver = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let self else { return }
            let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            self.recoveryQueue.async { [weak self] in
                self?.handleAudioSessionInterruption(rawType: rawType)
            }
        }
        notificationObservers.append(interruptionObserver)
        #endif
    }

    private func handleEngineConfigurationChange() {
        lock.withLock {
            guard !disposed, let engine, let masterMixer else { return }
            // CoreAudio halts the IO unit before posting AVAudioEngineConfigurationChange;
            // call stop() defensively before mutating source nodes and releasing raw handles.
            engine.stop()
            masterMixer.outputVolume = muted ? 0.0 : 1.0
            engine.connect(masterMixer, to: engine.mainMixerNode, format: nil)

            let newSampleRate = resolvedSampleRateLocked(engine: engine, masterMixer: masterMixer)
            if let newFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Double(newSampleRate),
                channels: 2,
                interleaved: false
            ) {
                let existingIds = Array(processorSources.keys)
                for id in existingIds {
                    guard let old = processorSources.removeValue(forKey: id) else { continue }
                    engine.disconnectNodeOutput(old.sourceNode)
                    engine.detach(old.sourceNode)
                    old.rawHandle.release()

                    guard let freshHandle = old.mixer.retainRawHandle() else { continue }
                    let newNode = Scene3dAudioPlayer.makeAudioProcessorSourceNode(
                        rawHandle: freshHandle,
                        sampleRate: newSampleRate,
                        format: newFormat
                    )
                    engine.attach(newNode)
                    engine.connect(newNode, to: masterMixer, format: newFormat)
                    processorSources[id] = ProcessorSourceEntry(
                        mixer: old.mixer,
                        sourceNode: newNode,
                        rawHandle: freshHandle,
                        sampleRate: newSampleRate
                    )
                }
            }

            let hasActiveWork = !voices.isEmpty || !processorSources.isEmpty
            if !paused && !interrupted && hasActiveWork {
                do {
                    try startEngineAndResumeVoicesLocked(engine)
                } catch {
                    // Best-effort restart; `needsEngineRestart` retries on next active sync.
                }
            }
            updateAudioSessionClaimLocked()
        }
    }

    #if canImport(UIKit)
    private func handleAudioSessionInterruption(rawType: UInt?) {
        guard let rawType, let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
            return
        }
        let resumePlan: (needsClaim: Bool, shouldResume: Bool) = lock.withLock {
            guard !disposed, let engine else { return (false, false) }
            switch type {
            case .began:
                interrupted = true
                for voice in voices.values {
                    voice.player.pause()
                }
                engine.pause()
                updateAudioSessionClaimLocked()
                return (false, false)
            case .ended:
                interrupted = false
                let hasActiveWork = !voices.isEmpty || !processorSources.isEmpty
                let shouldResume = !paused && hasActiveWork && !engine.isRunning
                let needsClaim = shouldResume && !muted && !audioSessionClaimed
                if !shouldResume {
                    updateAudioSessionClaimLocked()
                }
                return (needsClaim, shouldResume)
            @unknown default:
                return (false, false)
            }
        }
        guard resumePlan.shouldResume else { return }
        Task { [weak self] in
            guard let self else { return }
            if resumePlan.needsClaim {
                guard await self.prepareAudioSessionForPlayback(forResume: false) else {
                    return
                }
            }
            self.resumeEngineIfNeeded()
        }
    }
    #endif

    private func resolvedSampleRateLocked(
        engine: AVAudioEngine,
        masterMixer: AVAudioMixerNode
    ) -> UInt32 {
        let mixerRate = masterMixer.outputFormat(forBus: 0).sampleRate
        if mixerRate.isFinite, mixerRate >= 8_000, mixerRate <= 192_000 {
            return UInt32(mixerRate.rounded())
        }
        let outputRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        if outputRate.isFinite, outputRate >= 8_000, outputRate <= 192_000 {
            return UInt32(outputRate.rounded())
        }
        return Scene3dAudioPlayer.preferredHostSampleRate()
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

    @discardableResult
    private func teardownProcessorSourceLocked(id: UInt64) -> Bool {
        guard let entry = processorSources.removeValue(forKey: id) else { return false }
        let hasRemainingWork = !voices.isEmpty || !processorSources.isEmpty
        if let engine {
            let wasRunning = engine.isRunning
            if !hasRemainingWork {
                engine.stop()
            } else if wasRunning {
                // Synchronously pause the IO unit before detaching and releasing
                // the raw C NuxAudioMixer pointer, preserving scheduled clip buffers.
                engine.pause()
            }
            engine.disconnectNodeOutput(entry.sourceNode)
            engine.detach(entry.sourceNode)
            // Safe: IO unit is stopped/paused and sourceNode is detached, so no
            // CoreAudio render callback can still be accessing `entry.rawHandle`.
            entry.rawHandle.release()
            if hasRemainingWork && wasRunning && !paused {
                do {
                    try engine.start()
                    for voice in voices.values where !voice.player.isPlaying {
                        voice.player.play()
                    }
                } catch {
                    // Best-effort restart.
                }
            }
        } else {
            entry.rawHandle.release()
        }
        return true
    }

    private func stopEngineIfIdleLocked() {
        guard voices.isEmpty && processorSources.isEmpty else { return }
        if let engine, engine.isRunning {
            engine.stop()
        }
    }

    private func updateAudioSessionClaimLocked() {
        let hasActiveWork = !voices.isEmpty || !processorSources.isEmpty
        let engineActive = engine?.isRunning ?? false
        let shouldClaim = !disposed && !paused && !interrupted && !muted && hasActiveWork && engineActive
        guard shouldClaim != audioSessionClaimed else { return }
        audioSessionClaimed = shouldClaim
        sessionClaimState.setDesired(shouldClaim)
        let claimID = sessionClaimID
        let state = sessionClaimState
        Task { @MainActor [weak self] in
            // Policy 0 = ambient: mixes with host music and obeys iOS hardware silent switch.
            let desired = state.desired
            do {
                try ExperienceVideoAudioSession.update(id: claimID, policy: 0, audible: desired)
            } catch {
                if desired {
                    // Roll back local claim state when activation failed so subsequent
                    // syncs retry instead of assuming the ambient session is active.
                    self?.handleAudioSessionClaimFailed()
                }
            }
        }
    }

    private func handleAudioSessionClaimFailed() {
        lock.withLock {
            guard !disposed else { return }
            audioSessionClaimed = false
            sessionClaimState.setDesired(false)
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
