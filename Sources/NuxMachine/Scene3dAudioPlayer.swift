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

        guard let path = pathRaw, !path.isEmpty, ownerId != Scene3dAudioPlayer.sessionAudioOwnerId else {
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

    /// Parses a declarative client `"nux/audio"` `play_audio` or `stop_audio`
    /// machine send into a session-scoped `Scene3dAudioCommand` owned by
    /// `Scene3dAudioPlayer.sessionAudioOwnerId` (`0`), strictly disjoint from
    /// `<scene3d>` engine owners (`1+`).
    ///
    /// Returns `nil` for unrelated calls or `play_audio` calls missing a
    /// non-empty `src` path. For `stop_audio()` with no `src`, returns a `.stop`
    /// command with `path: ""` meaning wildcard-stop all session-owner voices.
    package static func parse(nuxAudioCall call: NuxMachineCall) -> Scene3dAudioCommand? {
        guard call.place == .client,
              call.library == "nux/audio",
              !call.awaited else {
            return nil
        }

        func argument(named name: String, positionalIndex: Int) -> NuxMachineArgumentValue? {
            if let named = call.arguments.first(where: { $0.name == name }) {
                return named.value
            }
            if positionalIndex < call.arguments.count, call.arguments[positionalIndex].name.isEmpty {
                return call.arguments[positionalIndex].value
            }
            return nil
        }

        switch call.externName {
        case "play_audio":
            guard case .text(let rawSrc)? = argument(named: "src", positionalIndex: 0),
                  !rawSrc.isEmpty else {
                return nil
            }
            let volume: Float
            if case .number(let v)? = argument(named: "volume", positionalIndex: 1), v.isFinite {
                volume = Float(v)
            } else {
                volume = 1.0
            }
            let pitch: Float
            if case .number(let p)? = argument(named: "pitch", positionalIndex: 2), p.isFinite {
                pitch = Float(p)
            } else {
                pitch = 1.0
            }
            let looping: Bool
            if case .bool(let l)? = argument(named: "loop", positionalIndex: 3) {
                looping = l
            } else {
                looping = false
            }
            return Scene3dAudioCommand(
                action: .play,
                ownerId: Scene3dAudioPlayer.sessionAudioOwnerId,
                path: rawSrc,
                volume: volume,
                pitch: pitch,
                looping: looping
            )

        case "stop_audio":
            let path: String
            if case .text(let rawSrc)? = argument(named: "src", positionalIndex: 0),
               !rawSrc.isEmpty {
                path = rawSrc
            } else {
                path = ""
            }
            return Scene3dAudioCommand(
                action: .stop,
                ownerId: Scene3dAudioPlayer.sessionAudioOwnerId,
                path: path,
                volume: 0.0,
                pitch: 1.0,
                looping: false
            )

        default:
            return nil
        }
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
    /// Decodes and caches PCM bytes for `path` without touching `AVAudioSession`
    /// or starting `AVAudioEngine`, enabling post-decode cancellation checks
    /// before committing playback.
    func predecodeClip(path: String, bytes: Data) -> Bool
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
    var hasActiveAudioSessionClaim: Bool { get }
    var isAudioInterrupted: Bool { get }
    /// Activates the shared `.ambient` `AVAudioSession` synchronously on the
    /// caller's dedicated audio queue (never on `@MainActor`).
    func prepareAudioSessionForPlayback(forResume: Bool) -> Bool
    func reconcileAudioSessionClaim()
    /// Ends any post-clip idle grace window and immediately stops the engine
    /// and releases `AVAudioSession` if no voices or processors are active.
    func deactivateIdleSession()
    func triggerConfigurationChangeForTesting()
    func triggerAudioInterruptionForTesting(began: Bool)
    func dispose()
}

extension Scene3dAudioBackend {
    package func predecodeClip(path: String, bytes: Data) -> Bool {
        true
    }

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

    package var hasActiveAudioSessionClaim: Bool { true }

    package var isAudioInterrupted: Bool { false }

    package func prepareAudioSessionForPlayback(forResume: Bool) -> Bool { true }

    package func reconcileAudioSessionClaim() {}

    package func deactivateIdleSession() {}

    package func triggerConfigurationChangeForTesting() {}

    package func triggerAudioInterruptionForTesting(began: Bool) {}
}

/// Bounded native iOS audio player for `<scene3d>` `scene:audio(...)` commands
/// and Luau audio processors (`NuxAudioProcessorMixer`).
///
/// Architecture:
/// - All desired audio state (`desiredProcessors`, `paused`, `muted`, `disposed`,
///   `activeVoices`, `pendingVoiceOps`, retry backoff) lives under one `lock`.
/// - All asynchronous `AVAudioSession` activation (`com.nuxie.audio.session`)
///   and `AVAudioEngine` attach/detach/resume work is serialized through ONE
///   single coalesced reconciler loop on a dedicated serial GCD queue
///   (`com.nuxie.scene3d.audio.reconciler`), never on `@MainActor`,
///   `NuxMachineEdge`, or the Swift cooperative thread pool.
/// - While the reconciler is active (e.g. during cold CoreAudio/audio-session
///   startup), every mutator (`syncProcessorMixerNonBlocking`,
///   `removeProcessorMixer`, `setPaused`, `setMuted`, `stopAll`, `dispose`)
///   updates desired state in O(1) under `lock` and returns immediately; the
///   running reconciler converges the backend to the latest desired state on
///   its next iteration.
/// - When idle (`!reconcilerActive`), synchronous clip/control APIs claim
///   exclusive backend ownership under `lock` and apply immediately.
package final class Scene3dAudioPlayer: @unchecked Sendable {
    package static let defaultMaxVoices = 16
    package static let defaultProcessorIdleHysteresis: TimeInterval = 0.5
    package static let defaultOneShotDrainSafetyTimeout: TimeInterval = 15.0
    /// Debounced idle grace keeping `AVAudioEngine`/`AVAudioSession` warm across inter-clip gaps.
    package static let defaultIdleSessionGraceInterval: TimeInterval = 2.5
    /// Reserved audio owner ID for declarative `"nux/audio"` session commands
    /// (`play_audio` / `stop_audio`). `<scene3d>` engines allocate `ownerId >= 1`,
    /// keeping session-scoped audio strictly isolated from per-scene clips.
    package static let sessionAudioOwnerId: UInt64 = 0
    private static let maxAutomaticRetries = 3
    private static let initialRetryDelayNanos: UInt64 = 150_000_000
    private static let exhaustedRetryCooldownNanos: UInt64 = 2_000_000_000

    /// Normalizes a relative clip path by stripping a single leading `./` prefix
    /// and any leading `/` characters while preserving dot-directories such as
    /// `.nuxie/media/<sha>.mp3` (matching Web `normalizeAudioPath`).
    package static func normalizeClipPath(_ raw: String) -> String {
        var slice = raw[...]
        if slice.hasPrefix("./") {
            slice = slice.dropFirst(2)
        }
        while slice.hasPrefix("/") {
            slice = slice.dropFirst()
        }
        return String(slice)
    }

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

    private struct DesiredProcessor {
        let mixer: NuxAudioProcessorMixer
        var idleSinceNanos: UInt64?
        let generation: UInt64
    }

    private struct AttachedProcessor {
        let mixer: NuxAudioProcessorMixer
        let generation: UInt64
    }

    private struct RetryBackoff {
        let generation: UInt64
        var attempts: Int
        var nextAllowedNanos: UInt64
        var autoRetry: Bool = false
    }

    private enum PendingVoiceOp {
        case invalidateClip(path: String)
        case stopVoice(id: UInt64)
        case detachProcessor(id: UInt64, generation: UInt64)
        case deactivateIdleSession
        case startVoice(
            id: UInt64,
            path: String,
            bytes: Data,
            volume: Float,
            pitch: Float,
            looping: Bool
        )
    }

    private struct VersionWaiter {
        let targetVersion: UInt64
        let continuation: CheckedContinuation<Void, Never>
    }

    private let lock = NSLock()
    /// Dedicated serial queue executing all asynchronous `AVAudioSession` and
    /// `AVAudioEngine` reconciliation strictly one step at a time, off
    /// `@MainActor`, `NuxMachineEdge`, and Swift's cooperative thread pool.
    private let reconcilerQueue = DispatchQueue(
        label: "com.nuxie.scene3d.audio.reconciler",
        qos: .userInitiated
    )
    private let timerQueue = DispatchQueue(
        label: "com.nuxie.scene3d.audio.timers",
        qos: .utility
    )
    private let backend: any Scene3dAudioBackend
    private let maxVoices: Int
    private let processorIdleHysteresisNanos: UInt64
    private let oneShotDrainSafetyTimeoutNanos: UInt64

    // MARK: Desired State (guarded by `lock`)
    private var clips: [String: Data] = [:]
    private var activeVoices: [ActiveVoice] = []
    private var desiredProcessors: [UInt64: DesiredProcessor] = [:]
    private var pendingVoiceOps: [PendingVoiceOp] = []
    private var pendingVoiceOpsHead = 0
    private var desiredMuted = false
    private var desiredPaused = false
    private var desiredDisposed = false
    private var finishingPreservingOneShots = false
    private var pendingFinishingLoadCount = 0
    private var finishingLoadTasks: [Task<Void, Never>] = []
    private var retryRequested = false
    private var stateVersion: UInt64 = 0
    private var nextVoiceId: UInt64 = 1
    private var nextProcessorGeneration: UInt64 = 1

    // MARK: Reconciled State (written only by the exclusive owner of `reconcilerActive`, read under `lock`)
    private var reconcilerActive = false
    private var attachedProcessors: [UInt64: AttachedProcessor] = [:]
    private var backendVoiceIds: Set<UInt64> = []
    private var reconciledMuted = false
    private var reconciledPaused = false
    private var reconciledDisposed = false

    // MARK: Timers, Backoff & Async Waiters (guarded by `lock`)
    private var processorRetryBackoff: [UInt64: RetryBackoff] = [:]
    private var voiceRetryBackoff = RetryBackoff(generation: 0, attempts: 0, nextAllowedNanos: 0)
    private var processorIdleTimer: DispatchSourceTimer?
    private var retryTimer: DispatchSourceTimer?
    private var retryTimerDeadlineNanos: UInt64 = .max
    /// Self-retention box kept alive ONLY while `.finished` teardown waits for
    /// committed `"nux/audio"` session one-shots to finish naturally.
    private var pendingDrainRetention: Scene3dAudioPlayer?
    private var drainSafetyTimer: DispatchSourceTimer?
    private var versionWaiters: [VersionWaiter] = []
    private var resumeWaiters: [CheckedContinuation<Void, Never>] = []
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    package init(
        maxVoices: Int = Scene3dAudioPlayer.defaultMaxVoices,
        processorIdleHysteresis: TimeInterval = Scene3dAudioPlayer.defaultProcessorIdleHysteresis,
        oneShotDrainSafetyTimeout: TimeInterval = Scene3dAudioPlayer.defaultOneShotDrainSafetyTimeout,
        idleSessionGraceInterval: TimeInterval = Scene3dAudioPlayer.defaultIdleSessionGraceInterval,
        backend: (any Scene3dAudioBackend)? = nil
    ) {
        self.maxVoices = max(1, min(64, maxVoices))
        let clampedHysteresis = max(0.01, min(30.0, processorIdleHysteresis))
        self.processorIdleHysteresisNanos = UInt64((clampedHysteresis * 1_000_000_000.0).rounded())
        let clampedDrainTimeout = max(0.02, min(120.0, oneShotDrainSafetyTimeout))
        self.oneShotDrainSafetyTimeoutNanos = UInt64((clampedDrainTimeout * 1_000_000_000.0).rounded())
        let clampedIdleGrace = max(0.0, min(30.0, idleSessionGraceInterval))
        self.backend = backend ?? AVAudioEngineScene3dBackend(idleSessionGraceInterval: clampedIdleGrace)
    }

    deinit {
        dispose()
    }

    // MARK: - Observable State

    package var activeVoiceCount: Int {
        lock.withLock { activeVoices.count }
    }

    package var activeProcessorMixerCount: Int {
        lock.withLock { attachedProcessors.count }
    }

    /// Total processor registrations currently held on the backend (for leak tests).
    package var registeredProcessorMixerCount: Int {
        lock.withLock { attachedProcessors.count }
    }

    /// Number of cold processor startups currently pending reconciliation (for concurrency tests).
    package var pendingProcessorStartupCountForTesting: Int {
        let nowNanos = DispatchTime.now().uptimeNanoseconds
        return lock.withLock {
            var count = 0
            for (id, desired) in desiredProcessors {
                if attachedProcessors[id]?.generation == desired.generation { continue }
                if isProcessorInBackoffLocked(id: id, generation: desired.generation, nowNanos: nowNanos) {
                    continue
                }
                count += 1
            }
            return count
        }
    }

    /// Whether `id` currently has an attached processor mixer or an active
    /// non-backed-off desired startup.
    package func hasProcessorMixer(id: UInt64) -> Bool {
        let nowNanos = DispatchTime.now().uptimeNanoseconds
        return lock.withLock {
            if attachedProcessors[id] != nil { return true }
            guard let desired = desiredProcessors[id] else { return false }
            return !isProcessorInBackoffLocked(id: id, generation: desired.generation, nowNanos: nowNanos)
        }
    }

    package var isMuted: Bool {
        lock.withLock { desiredMuted }
    }

    package var isPaused: Bool {
        lock.withLock { desiredPaused }
    }

    /// Whether this player is self-retained while draining finishing
    /// `"nux/audio"` session one-shot voices after `.finished` teardown (for tests).
    package var isRetainingForOneShotDrain: Bool {
        lock.withLock { pendingDrainRetention != nil }
    }

    /// Whether a clip matching `path` (raw or normalized) is already registered.
    package func hasClip(path: String) -> Bool {
        lock.withLock {
            !desiredDisposed && resolveClipPathLocked(path) != nil
        }
    }

    /// Number of queued voice operations awaiting reconciliation (for bounded-queue tests).
    package var pendingVoiceOpCountForTesting: Int {
        lock.withLock { pendingVoiceOps.count - pendingVoiceOpsHead }
    }

    /// Whether active clip voices or processor sources are waiting for a retry
    /// after a transient engine-start or ambient-session preclaim failure
    /// (false while explicitly paused or interrupted by iOS audio session).
    package var needsPlaybackRetry: Bool {
        let eligible: Bool = lock.withLock {
            !desiredDisposed
                && !desiredPaused
                && (!activeVoices.isEmpty || !attachedProcessors.isEmpty)
        }
        return eligible && backend.needsEngineRestart
    }

    // MARK: - Playback Retry

    /// Non-blocking, coalesced trigger for `retryPlaybackIfNeeded()` so frame
    /// stepping never awaits CoreAudio or `AVAudioSession` recovery IPC.
    package func triggerPlaybackRetryIfNeeded() {
        let nowNanos = DispatchTime.now().uptimeNanoseconds
        let shouldCheckBackend: Bool = lock.withLock {
            guard !desiredDisposed, !desiredPaused, !reconcilerActive else { return false }
            return hasUnthrottledRetryTargetLocked(nowNanos: nowNanos)
        }
        guard shouldCheckBackend, backend.needsEngineRestart else { return }
        lock.withLock {
            guard !desiredDisposed, !desiredPaused, !reconcilerActive else { return }
            guard hasUnthrottledRetryTargetLocked(nowNanos: nowNanos) else { return }
            retryRequested = true
            stateVersion &+= 1
            scheduleReconcileLocked()
        }
    }

    /// Retries ambient session claim + engine/voice resume when playback is
    /// unpaused and not interrupted but a prior resume or route restart failed
    /// (covering both clip-only screens and processor screens).
    package func retryPlaybackIfNeeded() async {
        guard backend.needsEngineRestart else { return }
        let targetVersion: UInt64? = lock.withLock {
            guard !desiredDisposed, !desiredPaused else { return nil }
            guard !activeVoices.isEmpty || !attachedProcessors.isEmpty else { return nil }
            clearRetryBackoffsLocked()
            retryRequested = true
            stateVersion &+= 1
            scheduleReconcileLocked()
            return stateVersion
        }
        if let targetVersion {
            await waitForVersion(targetVersion)
        }
    }

    // MARK: - Clips & Voices

    private func resolveClipPathLocked(_ path: String) -> String? {
        if let bytes = clips[path], !bytes.isEmpty {
            return path
        }
        let normalized = Self.normalizeClipPath(path)
        if normalized != path, let bytes = clips[normalized], !bytes.isEmpty {
            return normalized
        }
        return nil
    }

    private func matchesVoiceKeyLocked(_ voiceKey: Scene3dAudioVoiceKey, target: Scene3dAudioVoiceKey) -> Bool {
        guard voiceKey.ownerId == target.ownerId else { return false }
        if voiceKey.path == target.path { return true }
        let resolvedTarget = resolveClipPathLocked(target.path) ?? Self.normalizeClipPath(target.path)
        return voiceKey.path == resolvedTarget || Self.normalizeClipPath(voiceKey.path) == resolvedTarget
    }

    package func registerClip(path: String, bytes: Data) {
        guard !path.isEmpty, !bytes.isEmpty else { return }
        enum Action {
            case none
            case syncNow
            case queued
        }
        let action: Action = lock.withLock {
            guard !desiredDisposed, !finishingPreservingOneShots else { return .none }
            if clips[path] == bytes { return .none }
            clips[path] = bytes
            if !reconcilerActive {
                reconcilerActive = true
                return .syncNow
            }
            enqueueInvalidateClipLocked(path: path)
            stateVersion &+= 1
            return .queued
        }
        if case .syncNow = action {
            backend.invalidateClip(path: path)
            finishExclusiveSyncOwnership()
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
            if command.path.isEmpty {
                stopOwner(command.ownerId, loopsOnly: false)
            } else {
                stop(key: command.voiceKey)
            }
        case .play:
            play(command)
        }
    }

    /// Non-blocking command dispatch for `NuxMachineEdge` so cold clip
    /// decoding (`AVAudioFile`), voice stop, and `AVAudioEngine` startup always
    /// execute on `reconcilerQueue` rather than holding the edge's serial turn.
    package func handleNonBlocking(_ command: Scene3dAudioCommand) {
        switch command.action {
        case .stop:
            if command.path.isEmpty {
                stopOwnerNonBlocking(command.ownerId, loopsOnly: false)
            } else {
                stopNonBlocking(key: command.voiceKey)
            }
        case .play:
            playNonBlocking(command)
        }
    }

    private func stopNonBlocking(key: Scene3dAudioVoiceKey) {
        lock.withLock {
            var ids: [UInt64] = []
            activeVoices.removeAll { voice in
                if matchesVoiceKeyLocked(voice.key, target: key) {
                    ids.append(voice.id)
                    return true
                }
                return false
            }
            guard !ids.isEmpty else { return }
            enqueueVoiceStopsLocked(ids)
            stateVersion &+= 1
            scheduleReconcileLocked()
        }
        maybeFinishDraining()
    }

    /// Non-blocking variant of `stopOwner(_:loopsOnly:)` for `NuxMachineEdge`
    /// delivery turns. Updates desired voice state in O(1) under `lock` and
    /// executes backend teardown on `reconcilerQueue`.
    package func stopOwnerNonBlocking(_ ownerId: UInt64, loopsOnly: Bool = false) {
        lock.withLock {
            var ids: [UInt64] = []
            activeVoices.removeAll { voice in
                if voice.key.ownerId == ownerId && (!loopsOnly || voice.looping) {
                    ids.append(voice.id)
                    return true
                }
                return false
            }
            guard !ids.isEmpty else { return }
            enqueueVoiceStopsLocked(ids)
            stateVersion &+= 1
            scheduleReconcileLocked()
        }
        maybeFinishDraining()
    }

    private func playNonBlocking(_ command: Scene3dAudioCommand) {
        lock.withLock {
            guard !desiredDisposed,
                  !finishingPreservingOneShots,
                  let resolvedPath = resolveClipPathLocked(command.path),
                  let bytes = clips[resolvedPath],
                  !bytes.isEmpty else {
                return
            }
            let voiceKey = Scene3dAudioVoiceKey(ownerId: command.ownerId, path: resolvedPath)
            var evicted: [UInt64] = []
            if command.looping {
                activeVoices.removeAll { voice in
                    if voice.key == voiceKey && voice.looping {
                        evicted.append(voice.id)
                        return true
                    }
                    return false
                }
            }
            while activeVoices.count >= maxVoices {
                if let nonLoopIndex = activeVoices.firstIndex(where: { !$0.looping }) {
                    evicted.append(activeVoices.remove(at: nonLoopIndex).id)
                } else {
                    evicted.append(activeVoices.removeFirst().id)
                }
            }
            let voiceId = nextVoiceId
            nextVoiceId &+= 1
            activeVoices.append(ActiveVoice(id: voiceId, key: voiceKey, looping: command.looping))
            enqueueVoiceStopsLocked(evicted)
            pendingVoiceOps.append(.startVoice(
                id: voiceId,
                path: resolvedPath,
                bytes: bytes,
                volume: command.volume,
                pitch: command.pitch,
                looping: command.looping
            ))
            stateVersion &+= 1
            scheduleReconcileLocked()
        }
    }

    package func stop(key: Scene3dAudioVoiceKey) {
        enum Action {
            case none
            case syncNow([UInt64])
            case queued
        }
        let action: Action = lock.withLock {
            var ids: [UInt64] = []
            activeVoices.removeAll { voice in
                if matchesVoiceKeyLocked(voice.key, target: key) {
                    ids.append(voice.id)
                    return true
                }
                return false
            }
            guard !ids.isEmpty else { return .none }
            if !reconcilerActive {
                reconcilerActive = true
                for id in ids { backendVoiceIds.remove(id) }
                return .syncNow(ids)
            }
            enqueueVoiceStopsLocked(ids)
            stateVersion &+= 1
            return .queued
        }
        if case .syncNow(let ids) = action {
            for id in ids { backend.stopVoice(id: id) }
            finishExclusiveSyncOwnership()
        }
        maybeFinishDraining()
    }

    /// Stops all active or queued voices owned by `ownerId`. When `loopsOnly` is
    /// `true`, non-looping one-shot voices continue ringing out naturally while
    /// looping beds stop immediately.
    package func stopOwner(_ ownerId: UInt64, loopsOnly: Bool = false) {
        enum Action {
            case none
            case syncNow([UInt64])
            case queued
        }
        let action: Action = lock.withLock {
            var ids: [UInt64] = []
            activeVoices.removeAll { voice in
                if voice.key.ownerId == ownerId && (!loopsOnly || voice.looping) {
                    ids.append(voice.id)
                    return true
                }
                return false
            }
            guard !ids.isEmpty else { return .none }
            if !reconcilerActive {
                reconcilerActive = true
                for id in ids { backendVoiceIds.remove(id) }
                return .syncNow(ids)
            }
            enqueueVoiceStopsLocked(ids)
            stateVersion &+= 1
            return .queued
        }
        if case .syncNow(let ids) = action {
            for id in ids { backend.stopVoice(id: id) }
            finishExclusiveSyncOwnership()
        }
        maybeFinishDraining()
    }

    /// Non-blocking screen teardown: stops `keys`, queues `removingProcessorId`
    /// detach behind those stops, and ends idle session grace when unused.
    package func stopNonBlocking(
        keys: some Sequence<Scene3dAudioVoiceKey>,
        removingProcessorId: UInt64? = nil,
        deactivateIfIdle: Bool = false
    ) {
        let keySet = Set(keys)
        guard !keySet.isEmpty || removingProcessorId != nil || deactivateIfIdle else { return }
        lock.withLock {
            guard !desiredDisposed else { return }
            var ids: [UInt64] = []
            if !keySet.isEmpty {
                activeVoices.removeAll { voice in
                    guard keySet.contains(voice.key)
                        || keySet.contains(where: { matchesVoiceKeyLocked(voice.key, target: $0) }) else { return false }
                    ids.append(voice.id)
                    return true
                }
            }
            var detachTarget: (id: UInt64, generation: UInt64)?
            var processorChanged = false
            if let processorId = removingProcessorId {
                let hadDesired = desiredProcessors.removeValue(forKey: processorId) != nil
                processorRetryBackoff.removeValue(forKey: processorId)
                detachTarget = attachedProcessors[processorId].map { (processorId, $0.generation) }
                processorChanged = hadDesired || detachTarget != nil
            }
            let shouldDeactivate = deactivateIfIdle && activeVoices.isEmpty && desiredProcessors.isEmpty
                && !attachedProcessors.contains { $0.key != removingProcessorId }
            guard !ids.isEmpty || processorChanged || shouldDeactivate else { return }
            enqueueVoiceStopsLocked(ids)
            if let target = detachTarget {
                pendingVoiceOps.append(.detachProcessor(id: target.id, generation: target.generation))
            }
            if shouldDeactivate { enqueueDeactivateIdleSessionLocked() }
            stateVersion &+= 1
            scheduleReconcileLocked()
        }
        maybeFinishDraining()
    }

    package func stop(keys: some Sequence<Scene3dAudioVoiceKey>) {
        let keySet = Set(keys)
        guard !keySet.isEmpty else { return }
        let syncNowIds: [UInt64]? = lock.withLock {
            var ids: [UInt64] = []
            activeVoices.removeAll { voice in
                let matched = keySet.contains(voice.key)
                    || keySet.contains(where: { matchesVoiceKeyLocked(voice.key, target: $0) })
                if matched {
                    ids.append(voice.id)
                    return true
                }
                return false
            }
            guard !ids.isEmpty else { return nil }
            if !reconcilerActive {
                reconcilerActive = true
                for id in ids { backendVoiceIds.remove(id) }
                return ids
            }
            enqueueVoiceStopsLocked(ids)
            stateVersion &+= 1
            return nil
        }
        if let syncNowIds {
            for id in syncNowIds { backend.stopVoice(id: id) }
            finishExclusiveSyncOwnership()
        }
        maybeFinishDraining()
    }

    private func play(_ command: Scene3dAudioCommand) {
        struct PlayPlan {
            let id: UInt64
            let resolvedPath: String
            let bytes: Data
            let muted: Bool
            let paused: Bool
            let evictedIds: [UInt64]
            let runSyncNow: Bool
        }
        let plan: PlayPlan? = lock.withLock {
            guard !desiredDisposed,
                  !finishingPreservingOneShots,
                  let resolvedPath = resolveClipPathLocked(command.path),
                  let bytes = clips[resolvedPath],
                  !bytes.isEmpty else {
                return nil
            }
            let voiceKey = Scene3dAudioVoiceKey(ownerId: command.ownerId, path: resolvedPath)
            var evicted: [UInt64] = []
            if command.looping {
                activeVoices.removeAll { voice in
                    if voice.key == voiceKey && voice.looping {
                        evicted.append(voice.id)
                        return true
                    }
                    return false
                }
            }
            while activeVoices.count >= maxVoices {
                if let nonLoopIndex = activeVoices.firstIndex(where: { !$0.looping }) {
                    evicted.append(activeVoices.remove(at: nonLoopIndex).id)
                } else {
                    evicted.append(activeVoices.removeFirst().id)
                }
            }
            let voiceId = nextVoiceId
            nextVoiceId &+= 1
            activeVoices.append(ActiveVoice(id: voiceId, key: voiceKey, looping: command.looping))
            if !reconcilerActive {
                reconcilerActive = true
                for id in evicted { backendVoiceIds.remove(id) }
                return PlayPlan(
                    id: voiceId,
                    resolvedPath: resolvedPath,
                    bytes: bytes,
                    muted: desiredMuted,
                    paused: desiredPaused,
                    evictedIds: evicted,
                    runSyncNow: true
                )
            }
            enqueueVoiceStopsLocked(evicted)
            pendingVoiceOps.append(.startVoice(
                id: voiceId,
                path: resolvedPath,
                bytes: bytes,
                volume: command.volume,
                pitch: command.pitch,
                looping: command.looping
            ))
            stateVersion &+= 1
            return PlayPlan(
                id: voiceId,
                resolvedPath: resolvedPath,
                bytes: bytes,
                muted: desiredMuted,
                paused: desiredPaused,
                evictedIds: [],
                runSyncNow: false
            )
        }
        guard let plan, plan.runSyncNow else { return }
        for evictedId in plan.evictedIds {
            backend.stopVoice(id: evictedId)
        }
        let started = backend.startVoice(
            id: plan.id,
            path: plan.resolvedPath,
            bytes: plan.bytes,
            volume: command.volume,
            pitch: command.pitch,
            looping: command.looping,
            muted: plan.muted,
            paused: plan.paused
        ) { [weak self] finishedId in
            self?.handleVoiceEnded(id: finishedId)
        }
        let rollbackStop: Bool = lock.withLock {
            guard started else {
                activeVoices.removeAll { $0.id == plan.id }
                return false
            }
            guard !desiredDisposed, activeVoices.contains(where: { $0.id == plan.id }) else {
                return true
            }
            backendVoiceIds.insert(plan.id)
            return false
        }
        if rollbackStop {
            backend.stopVoice(id: plan.id)
        }
        finishExclusiveSyncOwnership()
    }

    private func handleVoiceEnded(id: UInt64) {
        lock.withLock {
            activeVoices.removeAll { $0.id == id }
            backendVoiceIds.remove(id)
        }
        maybeFinishDraining()
    }

    // MARK: - Mute & Pause Controls

    package func setMuted(_ muted: Bool) {
        let runSyncNow: Bool = lock.withLock {
            guard !desiredDisposed, desiredMuted != muted else { return false }
            desiredMuted = muted
            if !muted {
                let hadPendingRetry = !processorRetryBackoff.isEmpty || voiceRetryBackoff.attempts > 0
                clearRetryBackoffsLocked()
                if hadPendingRetry {
                    retryRequested = true
                }
            }
            stateVersion &+= 1
            if !reconcilerActive {
                reconcilerActive = true
                reconciledMuted = muted
                return true
            }
            return false
        }
        guard runSyncNow else { return }
        backend.setMuted(muted)
        finishExclusiveSyncOwnership()
    }

    package func setPaused(_ paused: Bool) {
        if paused, lock.withLock({ finishingPreservingOneShots && !desiredDisposed }) {
            dispose()
            return
        }
        let (runSyncNow, supersededResumes): (Bool, [CheckedContinuation<Void, Never>]) = lock.withLock {
            guard !desiredDisposed else { return (false, []) }
            let changed = desiredPaused != paused
            desiredPaused = paused
            var waitersToWake: [CheckedContinuation<Void, Never>] = []
            if !paused {
                let hadPendingRetry = !processorRetryBackoff.isEmpty || voiceRetryBackoff.attempts > 0
                clearRetryBackoffsLocked()
                if hadPendingRetry {
                    retryRequested = true
                }
            } else {
                cancelRetryTimerLocked()
                waitersToWake = resumeWaiters
                resumeWaiters.removeAll()
            }
            guard changed else { return (false, waitersToWake) }
            stateVersion &+= 1
            if !reconcilerActive {
                reconcilerActive = true
                reconciledPaused = paused
                return (true, waitersToWake)
            }
            return (false, waitersToWake)
        }
        for continuation in supersededResumes {
            continuation.resume()
        }
        guard runSyncNow else { return }
        backend.setPaused(paused, allowEngineStart: !paused)
        finishExclusiveSyncOwnership()
    }

    /// Async pause/resume for `NuxMachineEdge` that reclaims the shared
    /// `.ambient` `ExperienceVideoAudioSession` on the dedicated serial audio
    /// queue (off `@MainActor`) BEFORE restarting `AVAudioEngine` after
    /// backgrounding or recovery suspension.
    package func setPausedAsync(_ paused: Bool) async {
        if paused {
            setPaused(true)
            return
        }
        await withCheckedContinuation { continuation in
            let completeImmediately: Bool = lock.withLock {
                guard !desiredDisposed else { return true }
                if desiredPaused {
                    desiredPaused = false
                    clearRetryBackoffsLocked()
                    stateVersion &+= 1
                    resumeWaiters.append(continuation)
                    scheduleReconcileLocked()
                    return false
                }
                // Already unpaused: only wait if an earlier resume transition
                // has not finished reconciling yet (never wait on unrelated
                // cold processor startups).
                if reconcilerActive && reconciledPaused {
                    resumeWaiters.append(continuation)
                    return false
                }
                return true
            }
            if completeImmediately {
                continuation.resume()
            }
        }
    }

    // MARK: - Luau Audio Processor Mixers

    /// Non-blocking processor synchronization for `NuxMachineEdge.stepPlayer`.
    ///
    /// - Fast paths (`activeCount == 0`, steady-state attached & healthy, or a
    ///   startup already queued/backing off for the same `(id, mixer)`) finish
    ///   synchronously under `lock` in microseconds with zero backend contention.
    /// - Cold attach / engine restart schedules the single serial reconciler
    ///   on `reconcilerQueue`, activating `AVAudioSession` on
    ///   `com.nuxie.audio.session` and `AVAudioEngine` off `@MainActor`,
    ///   `NuxMachineEdge`, and Swift's cooperative thread pool.
    package func syncProcessorMixerNonBlocking(id: UInt64, mixer: NuxAudioProcessorMixer) {
        let activeCount = mixer.activeCount
        let nowNanos = DispatchTime.now().uptimeNanoseconds

        if activeCount == 0 {
            lock.withLock {
                guard !desiredDisposed else { return }
                if attachedProcessors[id] != nil {
                    if var existing = desiredProcessors[id] {
                        if existing.idleSinceNanos == nil {
                            existing.idleSinceNanos = nowNanos
                            desiredProcessors[id] = existing
                        }
                    }
                    ensureIdleMonitorTimerLocked()
                } else {
                    if desiredProcessors.removeValue(forKey: id) != nil {
                        stateVersion &+= 1
                    }
                    processorRetryBackoff.removeValue(forKey: id)
                }
            }
            return
        }

        // Fast check under `lock` BEFORE consulting `backend.needsEngineRestart`
        // so repeated active frames while cold startup is in flight never touch
        // backend state.
        let needsBackendCheck: Bool = lock.withLock {
            guard !desiredDisposed, !finishingPreservingOneShots else { return false }
            if var desired = desiredProcessors[id], desired.mixer === mixer {
                desired.idleSinceNanos = nil
                desiredProcessors[id] = desired
                if attachedProcessors[id]?.generation == desired.generation {
                    ensureIdleMonitorTimerLocked()
                    if reconcilerActive { return false }
                    if isProcessorInBackoffLocked(id: id, generation: desired.generation, nowNanos: nowNanos) {
                        return false
                    }
                    return true // Check `backend.needsEngineRestart` outside `lock`.
                }
                // Not yet attached: either reconciler is already handling it, or
                // it's waiting on exponential retry backoff.
                if isProcessorInBackoffLocked(id: id, generation: desired.generation, nowNanos: nowNanos) {
                    return false
                }
                stateVersion &+= 1
                scheduleReconcileLocked()
                return false
            }
            // Fresh mixer or replacement for `id`.
            let gen = nextProcessorGeneration
            nextProcessorGeneration &+= 1
            desiredProcessors[id] = DesiredProcessor(mixer: mixer, idleSinceNanos: nil, generation: gen)
            processorRetryBackoff.removeValue(forKey: id)
            stateVersion &+= 1
            scheduleReconcileLocked()
            return false
        }

        guard needsBackendCheck, backend.needsEngineRestart else { return }
        lock.withLock {
            guard !desiredDisposed,
                  let desired = desiredProcessors[id],
                  desired.mixer === mixer,
                  !isProcessorInBackoffLocked(id: id, generation: desired.generation, nowNanos: nowNanos) else {
                return
            }
            stateVersion &+= 1
            scheduleReconcileLocked()
        }
    }

    /// Async variant of `syncProcessorMixer` that ensures
    /// `ExperienceVideoAudioSession` configures `.ambient` off `@MainActor`
    /// BEFORE `AVAudioEngine.start()`, then waits for reconciliation.
    @discardableResult
    package func syncProcessorMixerAsync(id: UInt64, mixer: NuxAudioProcessorMixer) async -> Bool {
        if mixer.activeCount == 0 {
            syncProcessorMixerNonBlocking(id: id, mixer: mixer)
            return lock.withLock { attachedProcessors[id] != nil }
        }
        let targetVersion: UInt64? = lock.withLock {
            guard !desiredDisposed, !finishingPreservingOneShots else { return nil }
            let gen: UInt64
            if var desired = desiredProcessors[id], desired.mixer === mixer {
                desired.idleSinceNanos = nil
                desiredProcessors[id] = desired
                gen = desired.generation
            } else {
                gen = nextProcessorGeneration
                nextProcessorGeneration &+= 1
                desiredProcessors[id] = DesiredProcessor(mixer: mixer, idleSinceNanos: nil, generation: gen)
            }
            processorRetryBackoff.removeValue(forKey: id)
            stateVersion &+= 1
            scheduleReconcileLocked()
            return stateVersion
        }
        if let targetVersion {
            await waitForVersion(targetVersion)
        }
        return lock.withLock { attachedProcessors[id]?.mixer === mixer }
    }

    /// Synchronous processor mixer sync (kept for direct synchronous callers/tests).
    @discardableResult
    package func syncProcessorMixer(id: UInt64, mixer: NuxAudioProcessorMixer) -> Bool {
        let activeCount = mixer.activeCount
        if activeCount == 0 {
            syncProcessorMixerNonBlocking(id: id, mixer: mixer)
            return lock.withLock { attachedProcessors[id] != nil }
        }
        let nowNanos = DispatchTime.now().uptimeNanoseconds
        let needsRestart = backend.needsEngineRestart
        enum Plan {
            case alreadyHealthy
            case syncNow(generation: UInt64, detachPrevious: Bool, muted: Bool, paused: Bool)
            case deferred
        }
        let plan: Plan = lock.withLock {
            guard !desiredDisposed, !finishingPreservingOneShots else { return .deferred }
            if var desired = desiredProcessors[id],
               desired.mixer === mixer,
               attachedProcessors[id]?.generation == desired.generation,
               !needsRestart {
                desired.idleSinceNanos = nil
                desiredProcessors[id] = desired
                ensureIdleMonitorTimerLocked()
                return .alreadyHealthy
            }
            let gen: UInt64
            let detachPrevious: Bool
            if var desired = desiredProcessors[id], desired.mixer === mixer {
                desired.idleSinceNanos = nil
                desiredProcessors[id] = desired
                gen = desired.generation
                detachPrevious = false
            } else {
                gen = nextProcessorGeneration
                nextProcessorGeneration &+= 1
                desiredProcessors[id] = DesiredProcessor(mixer: mixer, idleSinceNanos: nil, generation: gen)
                detachPrevious = attachedProcessors[id] != nil
            }
            processorRetryBackoff.removeValue(forKey: id)
            stateVersion &+= 1
            if !reconcilerActive {
                reconcilerActive = true
                return .syncNow(
                    generation: gen,
                    detachPrevious: detachPrevious,
                    muted: desiredMuted,
                    paused: desiredPaused
                )
            }
            return .deferred
        }
        switch plan {
        case .alreadyHealthy:
            return true
        case .deferred:
            _ = nowNanos
            return lock.withLock { attachedProcessors[id]?.mixer === mixer }
        case .syncNow(let gen, let detachPrevious, let muted, let paused):
            if detachPrevious {
                backend.detachProcessorMixer(id: id)
                lock.withLock { _ = attachedProcessors.removeValue(forKey: id) }
            }
            let attached = backend.attachProcessorMixer(
                id: id,
                mixer: mixer,
                muted: muted,
                paused: paused
            )
            let keep: Bool = lock.withLock {
                guard attached, !desiredDisposed, desiredProcessors[id]?.generation == gen else {
                    return false
                }
                attachedProcessors[id] = AttachedProcessor(mixer: mixer, generation: gen)
                ensureIdleMonitorTimerLocked()
                return true
            }
            if attached && !keep {
                backend.detachProcessorMixer(id: id)
            }
            finishExclusiveSyncOwnership()
            return keep
        }
    }

    /// Awaits completion of the current reconciliation pass (for deterministic unit tests).
    package func waitForPendingProcessorSyncsForTesting() async {
        await withCheckedContinuation { continuation in
            let alreadyIdle: Bool = lock.withLock {
                guard reconcilerActive else { return true }
                idleWaiters.append(continuation)
                return false
            }
            if alreadyIdle {
                continuation.resume()
            }
        }
    }

    /// Immediately detaches and releases a screen's Luau audio processor mixer
    /// (e.g. on pop/close) without blocking behind an in-flight CoreAudio start.
    package func removeProcessorMixer(id: UInt64) {
        let detachSyncNow: Bool = lock.withLock {
            let hadDesired = desiredProcessors.removeValue(forKey: id) != nil
            processorRetryBackoff.removeValue(forKey: id)
            if !reconcilerActive {
                guard attachedProcessors.removeValue(forKey: id) != nil else {
                    return false
                }
                cancelIdleMonitorIfUnusedLocked()
                reconcilerActive = true
                return true
            }
            if hadDesired || attachedProcessors[id] != nil {
                stateVersion &+= 1
            }
            return false
        }
        guard detachSyncNow else { return }
        backend.detachProcessorMixer(id: id)
        finishExclusiveSyncOwnership()
    }

    /// Test seam exercising `AVAudioEngineConfigurationChange` recovery.
    package func triggerConfigurationChangeForTesting() {
        backend.triggerConfigurationChangeForTesting()
    }

    /// Test seam exercising `AVAudioSession.interruptionNotification` handling.
    package func triggerAudioInterruptionForTesting(began: Bool) {
        backend.triggerAudioInterruptionForTesting(began: began)
    }

    // MARK: - Pending Voice Queue Helpers (all `*Locked` methods require `lock`)

    private var hasPendingVoiceOpsLocked: Bool {
        pendingVoiceOpsHead < pendingVoiceOps.count
    }

    private func popPendingVoiceOpLocked() -> PendingVoiceOp {
        let op = pendingVoiceOps[pendingVoiceOpsHead]
        pendingVoiceOpsHead += 1
        if pendingVoiceOpsHead >= pendingVoiceOps.count {
            pendingVoiceOps.removeAll(keepingCapacity: true)
            pendingVoiceOpsHead = 0
        } else if pendingVoiceOpsHead >= 32 && pendingVoiceOpsHead * 2 >= pendingVoiceOps.count {
            pendingVoiceOps.removeFirst(pendingVoiceOpsHead)
            pendingVoiceOpsHead = 0
        }
        return op
    }

    private func prependPendingVoiceOpLocked(_ op: PendingVoiceOp) {
        if pendingVoiceOpsHead > 0 {
            pendingVoiceOpsHead -= 1
            pendingVoiceOps[pendingVoiceOpsHead] = op
        } else {
            pendingVoiceOps.insert(op, at: 0)
        }
    }

    private func clearPendingVoiceOpsLocked(preservingInvalidations: Bool) {
        guard hasPendingVoiceOpsLocked else {
            pendingVoiceOps.removeAll()
            pendingVoiceOpsHead = 0
            return
        }
        if preservingInvalidations {
            var kept: [PendingVoiceOp] = []
            for index in pendingVoiceOpsHead..<pendingVoiceOps.count {
                if case .invalidateClip = pendingVoiceOps[index] {
                    kept.append(pendingVoiceOps[index])
                }
            }
            pendingVoiceOps = kept
            pendingVoiceOpsHead = 0
        } else {
            pendingVoiceOps.removeAll()
            pendingVoiceOpsHead = 0
        }
    }

    private func enqueueInvalidateClipLocked(path: String) {
        if hasPendingVoiceOpsLocked {
            for index in stride(from: pendingVoiceOps.count - 1, through: pendingVoiceOpsHead, by: -1) {
                switch pendingVoiceOps[index] {
                case .startVoice(_, let startPath, _, _, _, _) where startPath == path:
                    pendingVoiceOps.append(.invalidateClip(path: path))
                    return
                case .invalidateClip(let existing) where existing == path:
                    return
                default:
                    continue
                }
            }
        }
        pendingVoiceOps.append(.invalidateClip(path: path))
    }

    /// Coalesces cancellation of `ids`: removes any still-queued `.startVoice`
    /// ops right out of `pendingVoiceOps` (freeing their `Data` payloads
    /// immediately and avoiding unnecessary `.stopVoice` ops for unstarted
    /// voices), while appending deduplicated `.stopVoice` ops only for voices
    /// that already left the queue (started or mid-start on `reconcilerQueue`).
    private func enqueueVoiceStopsLocked(_ ids: [UInt64]) {
        guard !ids.isEmpty else { return }
        let idSet = Set(ids)
        var removedQueuedStartIds: Set<UInt64> = []
        var alreadyQueuedStopIds: Set<UInt64> = []
        if hasPendingVoiceOpsLocked {
            var compacted: [PendingVoiceOp] = []
            compacted.reserveCapacity(pendingVoiceOps.count - pendingVoiceOpsHead)
            for index in pendingVoiceOpsHead..<pendingVoiceOps.count {
                let op = pendingVoiceOps[index]
                switch op {
                case .startVoice(let startId, _, _, _, _, _) where idSet.contains(startId):
                    removedQueuedStartIds.insert(startId)
                    continue
                case .stopVoice(let stopId):
                    alreadyQueuedStopIds.insert(stopId)
                    compacted.append(op)
                default:
                    compacted.append(op)
                }
            }
            pendingVoiceOps = compacted
            pendingVoiceOpsHead = 0
        }
        var appended: Set<UInt64> = []
        for id in ids where !removedQueuedStartIds.contains(id) && !alreadyQueuedStopIds.contains(id) {
            if appended.insert(id).inserted {
                pendingVoiceOps.append(.stopVoice(id: id))
            }
        }
    }

    private func enqueueDeactivateIdleSessionLocked() {
        if hasPendingVoiceOpsLocked, case .deactivateIdleSession = pendingVoiceOps.last {
            return
        }
        pendingVoiceOps.append(.deactivateIdleSession)
    }

    package func stopAll() {
        let syncCleanup: (voiceIds: [UInt64], processorIds: [UInt64])? = lock.withLock {
            guard !desiredDisposed else { return nil }
            let activeIds = activeVoices.map(\.id)
            activeVoices.removeAll()
            desiredProcessors.removeAll()
            processorRetryBackoff.removeAll()
            voiceRetryBackoff = RetryBackoff(generation: 0, attempts: 0, nextAllowedNanos: 0)
            // Collect unstarted `.startVoice` IDs before clearing so we only
            // queue backend stops for voices that already left the queue.
            var unstartedQueuedIds: Set<UInt64> = []
            if hasPendingVoiceOpsLocked {
                for index in pendingVoiceOpsHead..<pendingVoiceOps.count {
                    if case .startVoice(let id, _, _, _, _, _) = pendingVoiceOps[index] {
                        unstartedQueuedIds.insert(id)
                    }
                }
            }
            // Preserve queued clip-cache invalidations so replaced clip bytes
            // never read stale PCM from `decodedLRU` after `stopAll()`.
            clearPendingVoiceOpsLocked(preservingInvalidations: true)
            retryRequested = false
            cancelIdleMonitorTimerLocked()
            cancelRetryTimerLocked()
            stateVersion &+= 1

            let stopTargets = backendVoiceIds.union(activeIds).subtracting(unstartedQueuedIds)
            if !reconcilerActive {
                let voices = Array(stopTargets)
                backendVoiceIds.removeAll()
                let processors = Array(attachedProcessors.keys)
                attachedProcessors.removeAll()
                reconcilerActive = true
                return (voices, processors)
            }
            enqueueVoiceStopsLocked(Array(stopTargets))
            enqueueDeactivateIdleSessionLocked()
            return nil
        }
        guard let syncCleanup else {
            maybeFinishDraining()
            return
        }
        for id in syncCleanup.voiceIds {
            backend.stopVoice(id: id)
        }
        for id in syncCleanup.processorIds {
            backend.detachProcessorMixer(id: id)
        }
        backend.deactivateIdleSession()
        finishExclusiveSyncOwnership()
        maybeFinishDraining()
    }

    /// Cold non-looping `"nux/audio"` one-shot commands whose clip bytes are
    /// loaded asynchronously during normal session completion so finishing
    /// sound effects play even when uncached on `exit`.
    package struct PendingOneShotLoad: Sendable {
        package let path: String
        package let commands: [Scene3dAudioCommand]
        package let loadBytes: @Sendable () async -> Data?

        package init(
            path: String,
            commands: [Scene3dAudioCommand],
            loadBytes: @escaping @Sendable () async -> Data?
        ) {
            self.path = path
            self.commands = commands
            self.loadBytes = loadBytes
        }
    }

    /// Stops all `<scene3d>` voices (`ownerId != sessionAudioOwnerId`), all
    /// looping session voices, and all Luau audio processor mixers while
    /// preserving any already-started non-looping `"nux/audio"` session
    /// one-shot voices (and asynchronously finishing any `pendingOneShotLoads`
    /// still in flight) until natural completion or a bounded safety timeout,
    /// then disposes the backend cleanly with zero leaks.
    package func finishPreservingSessionOneShots(
        pendingOneShotLoads: [PendingOneShotLoad] = []
    ) {
        let validLoads: [PendingOneShotLoad] = pendingOneShotLoads.compactMap { load in
            let normalized = Self.normalizeClipPath(load.path)
            guard !normalized.isEmpty else { return nil }
            let filteredCommands = load.commands.filter {
                $0.action == .play && $0.ownerId == Self.sessionAudioOwnerId && !$0.looping
            }
            guard !filteredCommands.isEmpty else { return nil }
            return PendingOneShotLoad(
                path: normalized,
                commands: filteredCommands,
                loadBytes: load.loadBytes
            )
        }

        enum Decision {
            case none
            case disposeNow
            case drainQueued
            case syncTrim(voiceIds: [UInt64], processorIds: [UInt64])
        }
        let decision: Decision = lock.withLock {
            guard !desiredDisposed, !finishingPreservingOneShots else { return .none }
            finishingPreservingOneShots = true

            var removedVoiceIds: [UInt64] = []
            var survivingVoiceIds: Set<UInt64> = []
            activeVoices.removeAll { voice in
                let keep = (voice.key.ownerId == Self.sessionAudioOwnerId && !voice.looping)
                if keep {
                    survivingVoiceIds.insert(voice.id)
                    return false
                }
                removedVoiceIds.append(voice.id)
                return true
            }

            guard (!survivingVoiceIds.isEmpty || !validLoads.isEmpty), !desiredPaused else {
                return .disposeNow
            }

            let removedSet = Set(removedVoiceIds)
            desiredProcessors.removeAll()
            processorRetryBackoff.removeAll()
            cancelIdleMonitorTimerLocked()

            pendingDrainRetention = self
            pendingFinishingLoadCount += validLoads.count
            scheduleDrainSafetyTimerLocked()
            stateVersion &+= 1

            let backendStops = Array(backendVoiceIds.subtracting(survivingVoiceIds).union(removedSet))
            if !reconcilerActive {
                for id in backendStops { backendVoiceIds.remove(id) }
                let processors = Array(attachedProcessors.keys)
                attachedProcessors.removeAll()
                guard !backendStops.isEmpty || !processors.isEmpty else { return .drainQueued }
                reconcilerActive = true
                return .syncTrim(voiceIds: backendStops, processorIds: processors)
            }
            enqueueVoiceStopsLocked(backendStops)
            return .drainQueued
        }

        switch decision {
        case .none:
            return
        case .disposeNow:
            dispose()
            return
        case .drainQueued:
            break
        case .syncTrim(let voiceIds, let processorIds):
            for id in voiceIds {
                backend.stopVoice(id: id)
            }
            for id in processorIds {
                backend.detachProcessorMixer(id: id)
            }
            finishExclusiveSyncOwnership()
            maybeFinishDraining()
        }

        guard !validLoads.isEmpty else { return }
        var createdTasks: [Task<Void, Never>] = []
        createdTasks.reserveCapacity(validLoads.count)
        for load in validLoads {
            let task = Task { [weak self] in
                let loadedBytes = await load.loadBytes()
                self?.completePendingFinishingOneShotLoad(load, bytes: loadedBytes)
            }
            createdTasks.append(task)
        }
        let cancelCreated: Bool = lock.withLock {
            if desiredDisposed {
                return true
            }
            finishingLoadTasks.append(contentsOf: createdTasks)
            return false
        }
        if cancelCreated {
            for task in createdTasks {
                task.cancel()
            }
        }
    }

    private func completePendingFinishingOneShotLoad(
        _ load: PendingOneShotLoad,
        bytes: Data?
    ) {
        let shouldDisposeNow: Bool = lock.withLock {
            guard !desiredDisposed else { return false }
            pendingFinishingLoadCount = max(0, pendingFinishingLoadCount - 1)
            if !Task.isCancelled, let bytes, !bytes.isEmpty, !desiredPaused {
                let normalized = load.path
                if clips[normalized] != bytes {
                    clips[normalized] = bytes
                    enqueueInvalidateClipLocked(path: normalized)
                }
                let voiceKey = Scene3dAudioVoiceKey(
                    ownerId: Self.sessionAudioOwnerId,
                    path: normalized
                )
                for command in load.commands {
                    var evicted: [UInt64] = []
                    while activeVoices.count >= maxVoices {
                        if let nonLoopIndex = activeVoices.firstIndex(where: { !$0.looping }) {
                            evicted.append(activeVoices.remove(at: nonLoopIndex).id)
                        } else {
                            evicted.append(activeVoices.removeFirst().id)
                        }
                    }
                    let voiceId = nextVoiceId
                    nextVoiceId &+= 1
                    activeVoices.append(ActiveVoice(id: voiceId, key: voiceKey, looping: false))
                    enqueueVoiceStopsLocked(evicted)
                    pendingVoiceOps.append(.startVoice(
                        id: voiceId,
                        path: normalized,
                        bytes: bytes,
                        volume: command.volume,
                        pitch: command.pitch,
                        looping: false
                    ))
                }
                stateVersion &+= 1
                scheduleReconcileLocked()
            }
            return finishingPreservingOneShots && activeVoices.isEmpty && pendingFinishingLoadCount == 0
        }
        if shouldDisposeNow {
            dispose()
        }
    }

    private func maybeFinishDraining() {
        let shouldDispose: Bool = lock.withLock {
            finishingPreservingOneShots
                && !desiredDisposed
                && activeVoices.isEmpty
                && pendingFinishingLoadCount == 0
        }
        if shouldDispose {
            dispose()
        }
    }

    private func scheduleDrainSafetyTimerLocked() {
        guard !desiredDisposed else { return }
        cancelDrainSafetyTimerLocked()
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(
            deadline: .now() + .nanoseconds(Int(min(oneShotDrainSafetyTimeoutNanos, UInt64(Int.max))))
        )
        timer.setEventHandler { [weak self] in
            self?.handleDrainSafetyTimerFired()
        }
        drainSafetyTimer = timer
        timer.resume()
    }

    private func cancelDrainSafetyTimerLocked() {
        drainSafetyTimer?.cancel()
        drainSafetyTimer = nil
    }

    private func handleDrainSafetyTimerFired() {
        dispose()
    }

    package func dispose() {
        struct SyncDisposePlan {
            let voiceIds: [UInt64]
            let processorIds: [UInt64]
            let waiters: [CheckedContinuation<Void, Never>]
        }
        let (syncPlan, loadTasksToCancel): (SyncDisposePlan?, [Task<Void, Never>]) = lock.withLock {
            guard !desiredDisposed else { return (nil, []) }
            desiredDisposed = true
            let activeIds = activeVoices.map(\.id)
            activeVoices.removeAll()
            desiredProcessors.removeAll()
            processorRetryBackoff.removeAll()
            clearPendingVoiceOpsLocked(preservingInvalidations: false)
            clips.removeAll()
            retryRequested = false
            cancelIdleMonitorTimerLocked()
            cancelRetryTimerLocked()
            cancelDrainSafetyTimerLocked()
            pendingFinishingLoadCount = 0
            let tasks = finishingLoadTasks
            finishingLoadTasks.removeAll()
            pendingDrainRetention = nil
            stateVersion &+= 1

            if !reconcilerActive {
                reconcilerActive = true
                reconciledDisposed = true
                let voices = Array(backendVoiceIds.union(activeIds))
                backendVoiceIds.removeAll()
                let processors = Array(attachedProcessors.keys)
                attachedProcessors.removeAll()
                let waiters = drainAllWaitersLocked()
                return (SyncDisposePlan(voiceIds: voices, processorIds: processors, waiters: waiters), tasks)
            }
            return (nil, tasks)
        }
        for task in loadTasksToCancel {
            task.cancel()
        }
        guard let syncPlan else { return }
        for id in syncPlan.voiceIds {
            backend.stopVoice(id: id)
        }
        for id in syncPlan.processorIds {
            backend.detachProcessorMixer(id: id)
        }
        backend.dispose()
        let lateWaiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            reconcilerActive = false
            return drainAllWaitersLocked()
        }
        for continuation in syncPlan.waiters { continuation.resume() }
        for continuation in lateWaiters { continuation.resume() }
    }

    // MARK: - Single Serial Reconciler

    private func scheduleReconcileLocked() {
        guard !reconcilerActive else { return }
        reconcilerActive = true
        reconcilerQueue.async {
            self.runReconcilerLoop()
        }
    }

    private func finishExclusiveSyncOwnership() {
        let shouldLaunchReconciler: Bool
        let waitersToResume: [CheckedContinuation<Void, Never>]
        (shouldLaunchReconciler, waitersToResume) = lock.withLock {
            if finishingPreservingOneShots
                && activeVoices.isEmpty
                && pendingFinishingLoadCount == 0
                && !desiredDisposed {
                desiredDisposed = true
                cancelIdleMonitorTimerLocked()
                cancelRetryTimerLocked()
                cancelDrainSafetyTimerLocked()
                finishingLoadTasks.removeAll()
                pendingDrainRetention = nil
            }
            if desiredDisposed && !reconciledDisposed {
                return (true, [])
            }
            if hasPendingVoiceOpsLocked
                || desiredMuted != reconciledMuted
                || desiredPaused != reconciledPaused
                || retryRequested
                || hasProcessorDeltaLocked(nowNanos: DispatchTime.now().uptimeNanoseconds) {
                return (true, [])
            }
            reconcilerActive = false
            return (false, drainWaitersLocked(upToVersion: stateVersion, includeIdle: true))
        }
        if shouldLaunchReconciler {
            reconcilerQueue.async {
                self.runReconcilerLoop()
            }
        } else {
            for continuation in waitersToResume {
                continuation.resume()
            }
        }
    }

    private enum ReconcileStep {
        case idle([CheckedContinuation<Void, Never>])
        case dispose(voiceIds: [UInt64], processorIds: [UInt64])
        case voiceOp(PendingVoiceOp, muted: Bool, paused: Bool)
        case applyMute(Bool)
        case applyPauseTrue
        case detachProcessor(UInt64)
        case applyResume(needsPreclaim: Bool)
        case attachProcessor(
            id: UInt64,
            mixer: NuxAudioProcessorMixer,
            generation: UInt64,
            muted: Bool,
            paused: Bool,
            isRestart: Bool
        )
        case retryVoices(needsPreclaim: Bool)
        case reconcileIdleClaim
    }

    private func runReconcilerLoop() {
        var reconciledIdleClaim = false
        while true {
            let nowNanos = DispatchTime.now().uptimeNanoseconds
            let needsRestartSnapshot = backend.needsEngineRestart
            let step = nextReconcileStep(
                nowNanos: nowNanos,
                needsEngineRestart: needsRestartSnapshot,
                allowIdleClaimReconcile: !reconciledIdleClaim
            )

            switch step {
            case .idle(let waiters):
                for continuation in waiters {
                    continuation.resume()
                }
                return

            case .dispose(let voiceIds, let processorIds):
                for id in voiceIds { backend.stopVoice(id: id) }
                for id in processorIds { backend.detachProcessorMixer(id: id) }
                backend.dispose()
                let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
                    reconcilerActive = false
                    return drainAllWaitersLocked()
                }
                for continuation in waiters {
                    continuation.resume()
                }
                return

            case .voiceOp(let op, let muted, let paused):
                reconciledIdleClaim = false
                switch op {
                case .invalidateClip(let path):
                    backend.invalidateClip(path: path)
                case .stopVoice(let id):
                    backend.stopVoice(id: id)
                    lock.withLock { _ = backendVoiceIds.remove(id) }
                case .detachProcessor(let id, let generation):
                    let shouldDetach: Bool = lock.withLock {
                        guard attachedProcessors[id]?.generation == generation,
                              desiredProcessors[id]?.generation != generation else { return false }
                        attachedProcessors.removeValue(forKey: id)
                        cancelIdleMonitorIfUnusedLocked()
                        return true
                    }
                    if shouldDetach { backend.detachProcessorMixer(id: id) }
                case .deactivateIdleSession:
                    backend.deactivateIdleSession()
                case .startVoice(let id, let path, let bytes, let volume, let pitch, let looping):
                    reconcileStartVoice(
                        id: id,
                        path: path,
                        bytes: bytes,
                        volume: volume,
                        pitch: pitch,
                        looping: looping,
                        targetMuted: muted,
                        targetPaused: paused
                    )
                }

            case .applyMute(let muted):
                reconciledIdleClaim = false
                backend.setMuted(muted)

            case .applyPauseTrue:
                reconciledIdleClaim = false
                backend.setPaused(true, allowEngineStart: false)

            case .detachProcessor(let id):
                reconciledIdleClaim = false
                backend.detachProcessorMixer(id: id)

            case .applyResume(let needsPreclaim):
                reconciledIdleClaim = false
                reconcileResume(needsPreclaim: needsPreclaim)

            case .attachProcessor(let id, let mixer, let generation, let muted, let paused, let isRestart):
                reconciledIdleClaim = false
                reconcileAttachProcessor(
                    id: id,
                    mixer: mixer,
                    generation: generation,
                    targetMuted: muted,
                    targetPaused: paused,
                    isRestart: isRestart
                )

            case .retryVoices(let needsPreclaim):
                reconciledIdleClaim = false
                reconcileRetryVoices(needsPreclaim: needsPreclaim)

            case .reconcileIdleClaim:
                reconciledIdleClaim = true
                backend.reconcileAudioSessionClaim()
            }
        }
    }

    private func nextReconcileStep(
        nowNanos: UInt64,
        needsEngineRestart: Bool,
        allowIdleClaimReconcile: Bool
    ) -> ReconcileStep {
        lock.withLock {
            if finishingPreservingOneShots
                && activeVoices.isEmpty
                && pendingFinishingLoadCount == 0
                && !desiredDisposed {
                desiredDisposed = true
                cancelIdleMonitorTimerLocked()
                cancelRetryTimerLocked()
                cancelDrainSafetyTimerLocked()
                finishingLoadTasks.removeAll()
                pendingDrainRetention = nil
            }
            // Priority 1: Disposal always wins immediately.
            if desiredDisposed {
                if !reconciledDisposed {
                    reconciledDisposed = true
                    let voices = Array(backendVoiceIds)
                    backendVoiceIds.removeAll()
                    let processors = Array(attachedProcessors.keys)
                    attachedProcessors.removeAll()
                    return .dispose(voiceIds: voices, processorIds: processors)
                }
                reconcilerActive = false
                return .idle(drainAllWaitersLocked())
            }

            // Priority 2: Mute state convergence (before starting queued voices).
            if desiredMuted != reconciledMuted {
                reconciledMuted = desiredMuted
                return .applyMute(desiredMuted)
            }

            // Priority 3: Pause always takes precedence over starting voices or processors.
            if desiredPaused && !reconciledPaused {
                reconciledPaused = true
                return .applyPauseTrue
            }

            // Priority 4: Queued clip/voice ops — pop ONE op per iteration so
            // higher-priority dispose/mute/pause transitions always interleave
            // before any subsequent voice start, and use `reconciledPaused` so
            // a pending resume never bypasses Priority 6's `.ambient` preclaim.
            if hasPendingVoiceOpsLocked {
                let op = popPendingVoiceOpLocked()
                return .voiceOp(op, muted: reconciledMuted, paused: reconciledPaused)
            }

            // Priority 5: Detach any processor no longer desired or replaced by a new generation.
            for (id, attached) in attachedProcessors {
                if desiredProcessors[id]?.generation != attached.generation {
                    attachedProcessors.removeValue(forKey: id)
                    cancelIdleMonitorIfUnusedLocked()
                    return .detachProcessor(id)
                }
            }

            // Priority 6: Unpause (with `.ambient` preclaim when audible and active).
            if !desiredPaused && reconciledPaused {
                let hasActiveWork = !activeVoices.isEmpty
                    || !attachedProcessors.isEmpty
                    || !desiredProcessors.isEmpty
                let needsPreclaim = !desiredMuted && hasActiveWork && !backend.isAudioInterrupted
                return .applyResume(needsPreclaim: needsPreclaim)
            }

            // Priority 7: Attach new desired processors or restart attached ones when needed.
            let candidateIds = Array(desiredProcessors.keys).sorted()
            for id in candidateIds {
                guard let desired = desiredProcessors[id] else { continue }
                let alreadyAttached = attachedProcessors[id]?.generation == desired.generation
                if alreadyAttached {
                    guard !desiredPaused,
                          needsEngineRestart,
                          !backend.isAudioInterrupted,
                          !isProcessorInBackoffLocked(id: id, generation: desired.generation, nowNanos: nowNanos) else {
                        continue
                    }
                    if desired.mixer.activeCount == 0 { continue }
                    return .attachProcessor(
                        id: id,
                        mixer: desired.mixer,
                        generation: desired.generation,
                        muted: desiredMuted,
                        paused: desiredPaused,
                        isRestart: true
                    )
                }
                // Fresh cold attach.
                if desired.mixer.activeCount == 0 {
                    desiredProcessors.removeValue(forKey: id)
                    processorRetryBackoff.removeValue(forKey: id)
                    continue
                }
                if isProcessorInBackoffLocked(id: id, generation: desired.generation, nowNanos: nowNanos) {
                    continue
                }
                return .attachProcessor(
                    id: id,
                    mixer: desired.mixer,
                    generation: desired.generation,
                    muted: desiredMuted,
                    paused: desiredPaused,
                    isRestart: false
                )
            }

            // Priority 8: Explicit/auto engine restart retry for clip voices.
            // `retryPlaybackIfNeeded()` clears `voiceRetryBackoff.nextAllowedNanos`
            // directly so checking `nowNanos >= voiceRetryBackoff.nextAllowedNanos`
            // honors explicit retries while never letting unrelated processor
            // triggers bypass voice retry backoff.
            let shouldRetryVoices = !desiredPaused
                && !activeVoices.isEmpty
                && needsEngineRestart
                && !backend.isAudioInterrupted
                && nowNanos >= voiceRetryBackoff.nextAllowedNanos
            if shouldRetryVoices {
                retryRequested = false
                let needsPreclaim = !desiredMuted && !backend.isAudioInterrupted
                return .retryVoices(needsPreclaim: needsPreclaim)
            }

            retryRequested = false
            let needsIdleClaimCleanup = allowIdleClaimReconcile
                && attachedProcessors.isEmpty
                && activeVoices.isEmpty
                && backend.hasActiveAudioSessionClaim
            if needsIdleClaimCleanup {
                return .reconcileIdleClaim
            }
            reconcilerActive = false
            return .idle(drainWaitersLocked(upToVersion: stateVersion, includeIdle: true))
        }
    }

    /// Executes a queued cold/async voice start on `reconcilerQueue`:
    /// 1. Decodes clip PCM via `backend.predecodeClip` BEFORE claiming audio
    ///    session or touching `AVAudioEngine`.
    /// 2. Revalidates cancellation/disposal/mute/pause right after decode so
    ///    a voice cancelled mid-decode never claims `AVAudioSession` or plays.
    /// 3. Synchronously claims `.ambient` via `prepareAudioSessionForPlayback`
    ///    BEFORE starting `AVAudioEngine` when audible so cold declarative
    ///    clips never interrupt host music under iOS's default `.soloAmbient`.
    /// 4. Revalidates cancellation/disposal/mute/pause right after preclaim
    ///    before committing `backend.startVoice`.
    private func reconcileStartVoice(
        id: UInt64,
        path: String,
        bytes: Data,
        volume: Float,
        pitch: Float,
        looping: Bool,
        targetMuted: Bool,
        targetPaused: Bool
    ) {
        let initialWanted: Bool = lock.withLock {
            !desiredDisposed && activeVoices.contains { $0.id == id }
        }
        guard initialWanted else { return }

        guard backend.predecodeClip(path: path, bytes: bytes) else {
            lock.withLock {
                activeVoices.removeAll { $0.id == id }
            }
            return
        }

        enum PostDecodeDecision {
            case cancelled
            case yieldForStateConvergence
            case proceed(needsPreclaim: Bool)
        }
        let postDecode: PostDecodeDecision = lock.withLock {
            guard !desiredDisposed, activeVoices.contains(where: { $0.id == id }) else {
                return .cancelled
            }
            // If mute or pause changed while decoding, push the start op back
            // to the front of the queue so Priority 2/3 converges backend mute
            // and pause state BEFORE we claim `.ambient` or start the voice.
            if desiredMuted != targetMuted || (desiredPaused && !targetPaused) {
                prependPendingVoiceOpLocked(.startVoice(
                    id: id,
                    path: path,
                    bytes: bytes,
                    volume: volume,
                    pitch: pitch,
                    looping: looping
                ))
                return .yieldForStateConvergence
            }
            let needsPreclaim = !targetMuted && !targetPaused && !backend.isAudioInterrupted
            return .proceed(needsPreclaim: needsPreclaim)
        }

        let needsPreclaim: Bool
        switch postDecode {
        case .cancelled, .yieldForStateConvergence:
            return
        case .proceed(let preclaim):
            needsPreclaim = preclaim
        }

        if needsPreclaim {
            let claimed = backend.prepareAudioSessionForPlayback(forResume: false)
            if !claimed {
                let requeuedForStateChange: Bool = lock.withLock {
                    guard !desiredDisposed, activeVoices.contains(where: { $0.id == id }) else {
                        return false
                    }
                    // If paused, muted, or interrupted while preclaiming, yield
                    // back so Priority 2/3 converges and attaches silently/paused.
                    if desiredPaused || desiredMuted || backend.isAudioInterrupted {
                        prependPendingVoiceOpLocked(.startVoice(
                            id: id,
                            path: path,
                            bytes: bytes,
                            volume: volume,
                            pitch: pitch,
                            looping: looping
                        ))
                        return true
                    }
                    // Genuine `.ambient` activation failure: fail soft without
                    // starting `AVAudioEngine` under `.soloAmbient` and interrupting
                    // host background audio.
                    activeVoices.removeAll { $0.id == id }
                    return false
                }
                if !requeuedForStateChange {
                    backend.reconcileAudioSessionClaim()
                }
                return
            }
        }

        enum PostPreclaimDecision {
            case cancelled(shouldReconcileClaim: Bool)
            case yieldForStateConvergence
            case commit
        }
        let postPreclaim: PostPreclaimDecision = lock.withLock {
            guard !desiredDisposed, activeVoices.contains(where: { $0.id == id }) else {
                let hasOtherAudibleWork = !desiredDisposed
                    && !desiredPaused
                    && !desiredMuted
                    && !backend.isAudioInterrupted
                    && (!activeVoices.isEmpty || !attachedProcessors.isEmpty)
                return .cancelled(shouldReconcileClaim: needsPreclaim && !hasOtherAudibleWork)
            }
            if desiredMuted != targetMuted || (desiredPaused && !targetPaused) {
                prependPendingVoiceOpLocked(.startVoice(
                    id: id,
                    path: path,
                    bytes: bytes,
                    volume: volume,
                    pitch: pitch,
                    looping: looping
                ))
                return .yieldForStateConvergence
            }
            if !targetMuted && !targetPaused && !backend.isAudioInterrupted && !backend.hasActiveAudioSessionClaim {
                if !needsPreclaim {
                    prependPendingVoiceOpLocked(.startVoice(
                        id: id,
                        path: path,
                        bytes: bytes,
                        volume: volume,
                        pitch: pitch,
                        looping: looping
                    ))
                    return .yieldForStateConvergence
                }
                // Lost session claim concurrently before start: fail soft rather
                // than starting CoreAudio under `.soloAmbient`.
                activeVoices.removeAll { $0.id == id }
                return .cancelled(shouldReconcileClaim: true)
            }
            return .commit
        }

        switch postPreclaim {
        case .cancelled(let shouldReconcile):
            if shouldReconcile {
                backend.reconcileAudioSessionClaim()
            }
            return
        case .yieldForStateConvergence:
            return
        case .commit:
            break
        }

        let started = backend.startVoice(
            id: id,
            path: path,
            bytes: bytes,
            volume: volume,
            pitch: pitch,
            looping: looping,
            muted: targetMuted,
            paused: targetPaused
        ) { [weak self] finishedId in
            self?.handleVoiceEnded(id: finishedId)
        }
        let rollbackStop: Bool = lock.withLock {
            guard started else {
                activeVoices.removeAll { $0.id == id }
                return false
            }
            guard !desiredDisposed, activeVoices.contains(where: { $0.id == id }) else {
                return true
            }
            backendVoiceIds.insert(id)
            return false
        }
        if rollbackStop {
            backend.stopVoice(id: id)
        }
        if needsPreclaim && (!started || rollbackStop) {
            let hasOtherWork: Bool = lock.withLock { !desiredDisposed && (!activeVoices.isEmpty || !attachedProcessors.isEmpty) }
            hasOtherWork ? backend.reconcileAudioSessionClaim() : backend.deactivateIdleSession()
        }
    }

    private func reconcileResume(needsPreclaim: Bool) {
        var claimed = !needsPreclaim
        if needsPreclaim {
            claimed = backend.prepareAudioSessionForPlayback(forResume: true)
        }

        enum Decision {
            case startEngine
            case unpauseWithoutStart
            case retryPreclaim
            case aborted
        }
        let decision: Decision = lock.withLock {
            guard !desiredDisposed, !desiredPaused else {
                return .aborted
            }
            // If a processor removal or voice stop arrived while preclaiming,
            // yield back to the loop so Priority 4/5 detach/stop executes BEFORE
            // starting `AVAudioEngine` (preventing brief playback of removed audio).
            let hasPendingRemovals = hasPendingVoiceOpsLocked
                || attachedProcessors.contains { id, attached in
                    desiredProcessors[id]?.generation != attached.generation
                }
            if hasPendingRemovals {
                return .retryPreclaim
            }
            let hasActiveWork = !activeVoices.isEmpty || !desiredProcessors.isEmpty
            if !needsPreclaim
                && hasActiveWork
                && !desiredMuted
                && !backend.isAudioInterrupted
                && !backend.hasActiveAudioSessionClaim {
                // `muted` flipped to false or work arrived while we skipped preclaim;
                // loop back to Priority 6 with `needsPreclaim = true`.
                return .retryPreclaim
            }
            reconciledPaused = false
            if !needsPreclaim || claimed || desiredMuted || backend.isAudioInterrupted {
                return .startEngine
            }
            // Genuine preclaim activation failure: preserve unpaused intent without
            // starting CoreAudio under `.soloAmbient`, and schedule bounded retry.
            recordVoiceRetryFailureLocked(nowNanos: DispatchTime.now().uptimeNanoseconds)
            return .unpauseWithoutStart
        }

        switch decision {
        case .aborted:
            if needsPreclaim {
                backend.reconcileAudioSessionClaim()
            }
        case .retryPreclaim:
            return
        case .startEngine:
            backend.setPaused(false, allowEngineStart: true)
            if backend.needsEngineRestart {
                lock.withLock {
                    recordVoiceRetryFailureLocked(nowNanos: DispatchTime.now().uptimeNanoseconds)
                }
            } else {
                lock.withLock {
                    voiceRetryBackoff = RetryBackoff(generation: 0, attempts: 0, nextAllowedNanos: 0)
                }
            }
        case .unpauseWithoutStart:
            backend.setPaused(false, allowEngineStart: false)
            backend.reconcileAudioSessionClaim()
        }

        // Complete `setPausedAsync(false)` waiters right after the resume
        // transition finishes so unrelated cold processor startups in Priority 7
        // never stall screen transitions or presence handling.
        let waitersToWake: [CheckedContinuation<Void, Never>] = lock.withLock {
            let list = resumeWaiters
            resumeWaiters.removeAll()
            return list
        }
        for continuation in waitersToWake {
            continuation.resume()
        }
    }

    private func reconcileAttachProcessor(
        id: UInt64,
        mixer: NuxAudioProcessorMixer,
        generation: UInt64,
        targetMuted: Bool,
        targetPaused: Bool,
        isRestart: Bool
    ) {
        let needsPreclaim = !targetMuted
            && !targetPaused
            && !backend.isAudioInterrupted

        if needsPreclaim {
            let claimed = backend.prepareAudioSessionForPlayback(forResume: false)
            if !claimed {
                let shouldReconcileClaim: Bool = lock.withLock {
                    guard !desiredDisposed,
                          desiredProcessors[id]?.generation == generation else {
                        return true
                    }
                    // If paused, muted, or interrupted while preclaim was running,
                    // loop back without recording a failure so Priority 3/4/7
                    // attaches silently/paused and a later resume works seamlessly.
                    if desiredPaused || desiredMuted || backend.isAudioInterrupted {
                        return true
                    }
                    if mixer.activeCount > 0 {
                        recordProcessorRetryFailureLocked(
                            id: id,
                            generation: generation,
                            nowNanos: DispatchTime.now().uptimeNanoseconds
                        )
                    } else if !isRestart {
                        desiredProcessors.removeValue(forKey: id)
                        processorRetryBackoff.removeValue(forKey: id)
                    }
                    return true
                }
                if shouldReconcileClaim {
                    backend.reconcileAudioSessionClaim()
                }
                return
            }
        }

        // Revalidate desired state right before invoking CoreAudio so a removal,
        // disposal, pause, mute, or unmute arriving during preclaim is honored first.
        let (stillReady, shouldReconcileClaim): (Bool, Bool) = lock.withLock {
            let ready = !desiredDisposed
                && desiredProcessors[id]?.generation == generation
                && desiredMuted == targetMuted
                && desiredPaused == targetPaused
                && mixer.activeCount > 0
                && (targetMuted || targetPaused || backend.isAudioInterrupted || backend.hasActiveAudioSessionClaim)
            if ready {
                return (true, false)
            }
            if !isRestart && desiredProcessors[id]?.generation == generation && mixer.activeCount == 0 {
                desiredProcessors.removeValue(forKey: id)
                processorRetryBackoff.removeValue(forKey: id)
            }
            // If another immediately actionable audible processor is already queued
            // in `desiredProcessors`, keep the just-claimed `.ambient` session intact
            // for the next reconciler iteration instead of releasing and reclaiming it.
            let nowNanos = DispatchTime.now().uptimeNanoseconds
            let hasOtherAudibleWork = !desiredDisposed
                && !desiredPaused
                && !desiredMuted
                && !backend.isAudioInterrupted
                && (!activeVoices.isEmpty || desiredProcessors.contains { otherId, other in
                    otherId != id
                        && other.mixer.activeCount > 0
                        && !isProcessorInBackoffLocked(id: otherId, generation: other.generation, nowNanos: nowNanos)
                })
            return (false, needsPreclaim && !hasOtherAudibleWork)
        }
        guard stillReady else {
            if shouldReconcileClaim {
                backend.reconcileAudioSessionClaim()
            }
            return
        }

        let attached = backend.attachProcessorMixer(
            id: id,
            mixer: mixer,
            muted: targetMuted,
            paused: targetPaused
        )

        let keepAttached: Bool = lock.withLock {
            guard attached,
                  !desiredDisposed,
                  desiredProcessors[id]?.generation == generation else {
                if !attached, !desiredDisposed,
                   desiredProcessors[id]?.generation == generation {
                    if mixer.activeCount > 0 {
                        recordProcessorRetryFailureLocked(
                            id: id,
                            generation: generation,
                            nowNanos: DispatchTime.now().uptimeNanoseconds
                        )
                    } else {
                        desiredProcessors.removeValue(forKey: id)
                        processorRetryBackoff.removeValue(forKey: id)
                    }
                }
                return false
            }
            attachedProcessors[id] = AttachedProcessor(mixer: mixer, generation: generation)
            processorRetryBackoff.removeValue(forKey: id)
            ensureIdleMonitorTimerLocked()
            return true
        }

        if attached && !keepAttached {
            // Removed or disposed while `attachProcessorMixer` was executing:
            // immediately detach on this same serial queue so zero engine leaks.
            backend.detachProcessorMixer(id: id)
            backend.reconcileAudioSessionClaim()
        } else if !attached {
            backend.reconcileAudioSessionClaim()
        }
    }

    private func reconcileRetryVoices(needsPreclaim: Bool) {
        if needsPreclaim {
            let claimed = backend.prepareAudioSessionForPlayback(forResume: false)
            guard claimed else {
                lock.withLock {
                    if !desiredDisposed, !desiredPaused, !desiredMuted, !backend.isAudioInterrupted {
                        recordVoiceRetryFailureLocked(nowNanos: DispatchTime.now().uptimeNanoseconds)
                    }
                }
                backend.reconcileAudioSessionClaim()
                return
            }
        }
        let stillValid: Bool = lock.withLock {
            guard !desiredDisposed, !desiredPaused, !activeVoices.isEmpty else { return false }
            if !desiredMuted && !backend.isAudioInterrupted && !backend.hasActiveAudioSessionClaim {
                return false
            }
            return true
        }
        guard stillValid else {
            if needsPreclaim {
                backend.reconcileAudioSessionClaim()
            }
            return
        }
        backend.resumeEngineIfNeeded()
        if backend.needsEngineRestart {
            lock.withLock {
                recordVoiceRetryFailureLocked(nowNanos: DispatchTime.now().uptimeNanoseconds)
            }
        } else {
            lock.withLock {
                voiceRetryBackoff = RetryBackoff(generation: 0, attempts: 0, nextAllowedNanos: 0)
            }
        }
    }

    // MARK: - Retry Backoff & Timers (all `*Locked` methods require `lock`)

    private func isProcessorInBackoffLocked(id: UInt64, generation: UInt64, nowNanos: UInt64) -> Bool {
        guard let state = processorRetryBackoff[id], state.generation == generation else {
            return false
        }
        return nowNanos < state.nextAllowedNanos
    }

    private func hasUnthrottledRetryTargetLocked(nowNanos: UInt64) -> Bool {
        if !activeVoices.isEmpty && nowNanos >= voiceRetryBackoff.nextAllowedNanos {
            return true
        }
        return attachedProcessors.contains { id, attached in
            attached.mixer.activeCount > 0
                && !isProcessorInBackoffLocked(id: id, generation: attached.generation, nowNanos: nowNanos)
        }
    }

    private func hasProcessorDeltaLocked(nowNanos: UInt64) -> Bool {
        for (id, attached) in attachedProcessors {
            if desiredProcessors[id]?.generation != attached.generation {
                return true
            }
        }
        for (id, desired) in desiredProcessors {
            if attachedProcessors[id]?.generation != desired.generation,
               !isProcessorInBackoffLocked(id: id, generation: desired.generation, nowNanos: nowNanos) {
                return true
            }
        }
        return false
    }

    private func clearRetryBackoffsLocked() {
        processorRetryBackoff.removeAll()
        voiceRetryBackoff = RetryBackoff(generation: 0, attempts: 0, nextAllowedNanos: 0)
        cancelRetryTimerLocked()
    }

    private func recordProcessorRetryFailureLocked(id: UInt64, generation: UInt64, nowNanos: UInt64) {
        var state = processorRetryBackoff[id]
        if state?.generation != generation {
            state = RetryBackoff(generation: generation, attempts: 0, nextAllowedNanos: 0)
        }
        let attempt = state?.attempts ?? 0
        if attempt < Self.maxAutomaticRetries {
            let delay = Self.initialRetryDelayNanos << UInt64(attempt)
            let deadline = nowNanos &+ delay
            processorRetryBackoff[id] = RetryBackoff(
                generation: generation,
                attempts: attempt + 1,
                nextAllowedNanos: deadline,
                autoRetry: true
            )
            scheduleRetryTimerLocked(fireAtNanos: deadline, nowNanos: nowNanos)
        } else {
            processorRetryBackoff[id] = RetryBackoff(
                generation: generation,
                attempts: attempt,
                nextAllowedNanos: nowNanos &+ Self.exhaustedRetryCooldownNanos,
                autoRetry: false
            )
        }
    }

    private func recordVoiceRetryFailureLocked(nowNanos: UInt64) {
        let attempt = voiceRetryBackoff.attempts
        if attempt < Self.maxAutomaticRetries {
            let delay = Self.initialRetryDelayNanos << UInt64(attempt)
            let deadline = nowNanos &+ delay
            voiceRetryBackoff = RetryBackoff(
                generation: 0,
                attempts: attempt + 1,
                nextAllowedNanos: deadline,
                autoRetry: true
            )
            scheduleRetryTimerLocked(fireAtNanos: deadline, nowNanos: nowNanos)
        } else {
            voiceRetryBackoff = RetryBackoff(
                generation: 0,
                attempts: attempt,
                nextAllowedNanos: nowNanos &+ Self.exhaustedRetryCooldownNanos,
                autoRetry: false
            )
        }
    }

    private func scheduleRetryTimerLocked(fireAtNanos: UInt64, nowNanos: UInt64) {
        guard !desiredDisposed else { return }
        if retryTimer != nil && fireAtNanos >= retryTimerDeadlineNanos {
            return
        }
        cancelRetryTimerLocked()
        retryTimerDeadlineNanos = fireAtNanos
        let delayNanos = fireAtNanos > nowNanos ? (fireAtNanos - nowNanos) : 1_000_000
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(deadline: .now() + .nanoseconds(Int(min(delayNanos, UInt64(Int.max)))))
        timer.setEventHandler { [weak self] in
            self?.handleRetryTimerFired()
        }
        retryTimer = timer
        timer.resume()
    }

    private func cancelRetryTimerLocked() {
        retryTimer?.cancel()
        retryTimer = nil
        retryTimerDeadlineNanos = .max
    }

    private func handleRetryTimerFired() {
        let nowNanos = DispatchTime.now().uptimeNanoseconds
        lock.withLock {
            retryTimer = nil
            retryTimerDeadlineNanos = .max
            guard !desiredDisposed, !desiredPaused else { return }

            // Re-arm timer if another entry still has a future deadline.
            var nextDeadline: UInt64 = .max
            var hasReadyTarget = false

            for (id, desired) in desiredProcessors {
                guard let backoff = processorRetryBackoff[id],
                      backoff.generation == desired.generation,
                      backoff.autoRetry else { continue }
                if nowNanos >= backoff.nextAllowedNanos {
                    hasReadyTarget = true
                } else {
                    nextDeadline = min(nextDeadline, backoff.nextAllowedNanos)
                }
            }
            if !activeVoices.isEmpty, voiceRetryBackoff.autoRetry, voiceRetryBackoff.nextAllowedNanos > 0 {
                if nowNanos >= voiceRetryBackoff.nextAllowedNanos {
                    hasReadyTarget = true
                } else {
                    nextDeadline = min(nextDeadline, voiceRetryBackoff.nextAllowedNanos)
                }
            }
            if nextDeadline != .max {
                scheduleRetryTimerLocked(fireAtNanos: nextDeadline, nowNanos: nowNanos)
            }
            if hasReadyTarget {
                retryRequested = true
                stateVersion &+= 1
                scheduleReconcileLocked()
            }
        }
    }

    private func ensureIdleMonitorTimerLocked() {
        guard !desiredDisposed, processorIdleTimer == nil else { return }
        guard !attachedProcessors.isEmpty else { return }
        let pollNanos = max(UInt64(10_000_000), min(UInt64(250_000_000), processorIdleHysteresisNanos / 2))
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(
            deadline: .now() + .nanoseconds(Int(pollNanos)),
            repeating: .nanoseconds(Int(pollNanos))
        )
        timer.setEventHandler { [weak self] in
            self?.pollIdleProcessors()
        }
        processorIdleTimer = timer
        timer.resume()
    }

    private func cancelIdleMonitorIfUnusedLocked() {
        guard attachedProcessors.isEmpty else { return }
        cancelIdleMonitorTimerLocked()
    }

    private func cancelIdleMonitorTimerLocked() {
        processorIdleTimer?.cancel()
        processorIdleTimer = nil
    }

    private func pollIdleProcessors() {
        let nowNanos = DispatchTime.now().uptimeNanoseconds
        lock.withLock {
            guard !desiredDisposed else {
                cancelIdleMonitorTimerLocked()
                return
            }
            guard !attachedProcessors.isEmpty else {
                cancelIdleMonitorTimerLocked()
                return
            }
            var removedAny = false
            for (id, attached) in attachedProcessors {
                guard var desired = desiredProcessors[id],
                      desired.generation == attached.generation else {
                    continue
                }
                if desired.mixer.activeCount > 0 {
                    desired.idleSinceNanos = nil
                    desiredProcessors[id] = desired
                    continue
                }
                if let idleSince = desired.idleSinceNanos {
                    if nowNanos >= idleSince, nowNanos &- idleSince >= processorIdleHysteresisNanos {
                        desiredProcessors.removeValue(forKey: id)
                        processorRetryBackoff.removeValue(forKey: id)
                        removedAny = true
                    }
                } else {
                    desired.idleSinceNanos = nowNanos
                    desiredProcessors[id] = desired
                }
            }
            if removedAny {
                stateVersion &+= 1
                scheduleReconcileLocked()
            }
        }
    }

    // MARK: - Async Waiters

    private func waitForVersion(_ targetVersion: UInt64) async {
        await withCheckedContinuation { continuation in
            let alreadyReached: Bool = lock.withLock {
                if desiredDisposed && reconciledDisposed { return true }
                if !reconcilerActive && stateVersion >= targetVersion { return true }
                versionWaiters.append(VersionWaiter(targetVersion: targetVersion, continuation: continuation))
                return false
            }
            if alreadyReached {
                continuation.resume()
            }
        }
    }

    private func drainWaitersLocked(
        upToVersion version: UInt64,
        includeIdle: Bool
    ) -> [CheckedContinuation<Void, Never>] {
        var ready: [CheckedContinuation<Void, Never>] = []
        var remaining: [VersionWaiter] = []
        for waiter in versionWaiters {
            if waiter.targetVersion <= version {
                ready.append(waiter.continuation)
            } else {
                remaining.append(waiter)
            }
        }
        versionWaiters = remaining
        if includeIdle {
            ready.append(contentsOf: resumeWaiters)
            resumeWaiters.removeAll()
            ready.append(contentsOf: idleWaiters)
            idleWaiters.removeAll()
        }
        return ready
    }

    private func drainAllWaitersLocked() -> [CheckedContinuation<Void, Never>] {
        var all = versionWaiters.map(\.continuation)
        versionWaiters.removeAll()
        all.append(contentsOf: resumeWaiters)
        resumeWaiters.removeAll()
        all.append(contentsOf: idleWaiters)
        idleWaiters.removeAll()
        return all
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

    /// Lock-protected boolean readable without contending on `AVAudioEngineScene3dBackend.lock`
    /// while `AVAudioEngine.start()` is in progress.
    private final class AtomicFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        var current: Bool {
            lock.withLock { value }
        }

        func set(_ newValue: Bool) {
            lock.withLock { value = newValue }
        }
    }

    /// Standalone lock-protected target claim state so queued `ExperienceVideoAudioSession`
    /// updates always observe the authoritative latest desired claim.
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
    private let needsRestartFlag = AtomicFlag()
    private let sessionClaimedFlag = AtomicFlag()
    private let interruptedFlag = AtomicFlag()
    private let recoveryQueue = DispatchQueue(
        label: "com.nuxie.scene3d.audio.recovery",
        qos: .userInitiated
    )
    private let idleGraceQueue = DispatchQueue(label: "com.nuxie.scene3d.audio.idle-grace", qos: .utility)
    private let idleSessionGraceNanos: UInt64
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
    private var audioSessionConfirmed = false
    private var idleGraceActive = false
    private var idleGraceGeneration: UInt64 = 0
    private var idleGraceTimer: DispatchSourceTimer?
    private var tempDirectoryCreated = false
    private var disposed = false

    init(idleSessionGraceInterval: TimeInterval = Scene3dAudioPlayer.defaultIdleSessionGraceInterval) {
        let clamped = max(0.0, min(30.0, idleSessionGraceInterval))
        self.idleSessionGraceNanos = UInt64((clamped * 1_000_000_000.0).rounded())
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
            cancelIdleSessionGraceLocked()
            self.muted = muted
            self.paused = paused

            guard let (engine, masterMixer) = ensureEngineLocked() else {
                updateAudioSessionClaimLocked()
                refreshNeedsRestartFlagLocked()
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

            if paused {
                for voice in voices.values {
                    voice.player.pause()
                }
                engine.pause()
            } else if !interrupted && !engine.isRunning {
                do {
                    try startEngineAndResumeVoicesLocked(engine)
                } catch {
                    engine.detach(player)
                    engine.detach(varispeed)
                    updateAudioSessionClaimLocked()
                    refreshNeedsRestartFlagLocked()
                    return false
                }
            }

            voices[id] = VoiceNodes(player: player, varispeed: varispeed, looping: looping)
            updateAudioSessionClaimLocked()
            refreshNeedsRestartFlagLocked()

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
            guard !disposed, teardownVoiceLocked(id: id) else { return }
            finishVoiceTeardownLocked()
        }
    }

    var needsEngineRestart: Bool {
        needsRestartFlag.current
    }

    var hasActiveAudioSessionClaim: Bool {
        sessionClaimedFlag.current
    }

    var isAudioInterrupted: Bool {
        interruptedFlag.current
    }

    private func refreshNeedsRestartFlagLocked() {
        let needsRestart = !disposed && !paused && !interrupted
            && (!voices.isEmpty || !processorSources.isEmpty)
            && !(engine?.isRunning ?? false)
        needsRestartFlag.set(needsRestart)
    }

    func prepareAudioSessionForPlayback(forResume: Bool) -> Bool {
        let check: (alreadyConfirmed: Bool, shouldAttempt: Bool, claimID: UUID) = lock.withLock {
            guard !disposed, !muted, !interrupted, (forResume || !paused) else {
                return (false, false, sessionClaimID)
            }
            if audioSessionConfirmed {
                // Cancel any pending idle grace timer atomically before handing
                // the warm session back to the caller so an expiring timer can
                // never race and deactivate the session mid-start.
                cancelIdleSessionGraceLocked()
                return (true, false, sessionClaimID)
            }
            return (false, true, sessionClaimID)
        }
        if check.alreadyConfirmed { return true }
        guard check.shouldAttempt else { return false }

        // Executes on `com.nuxie.audio.session` (never `@MainActor`).
        let activatedOnQueue = AtomicFlag()
        let succeeded: Bool
        do {
            try ExperienceVideoAudioSession.update(
                id: check.claimID,
                policy: 0,
                resolveAudible: { [weak self] in
                    guard let self else { return false }
                    let (callerWants, latestBackendDemand): (Bool, Bool) = self.lock.withLock {
                        let canPlay = !self.disposed && !self.muted && !self.interrupted
                        let hasLiveWork = !self.voices.isEmpty
                            || !self.processorSources.isEmpty
                            || self.idleGraceActive
                        let backendWants = canPlay && (
                            (!self.paused && hasLiveWork)
                                || (self.audioSessionClaimed && self.sessionClaimState.desired)
                        )
                        let wanted = canPlay && (forResume || !self.paused)
                        return (wanted, backendWants || wanted)
                    }
                    activatedOnQueue.set(callerWants)
                    return latestBackendDemand
                }
            )
            succeeded = true
        } catch {
            succeeded = false
        }
        guard succeeded, activatedOnQueue.current else {
            return false
        }

        let (kept, shouldRelease): (Bool, Bool) = lock.withLock {
            let canPlay = !disposed && !muted && !interrupted
            if canPlay && (forResume || !paused) {
                cancelIdleSessionGraceLocked()
                audioSessionClaimed = true
                audioSessionConfirmed = true
                sessionClaimedFlag.set(true)
                sessionClaimState.setDesired(true)
                return (true, false)
            }
            let hasLiveWork = !voices.isEmpty || !processorSources.isEmpty || idleGraceActive
            let backendStillWants = canPlay && (
                (!paused && hasLiveWork)
                    || (audioSessionClaimed && sessionClaimState.desired)
            )
            if backendStillWants {
                audioSessionClaimed = true
                audioSessionConfirmed = true
                sessionClaimedFlag.set(true)
                sessionClaimState.setDesired(true)
                return (false, false)
            }
            audioSessionClaimed = false
            audioSessionConfirmed = false
            sessionClaimedFlag.set(false)
            sessionClaimState.setDesired(false)
            return (false, true)
        }
        if shouldRelease {
            let state = sessionClaimState
            ExperienceVideoAudioSession.enqueueUpdate(
                id: check.claimID,
                policy: 0,
                resolveAudible: { state.desired }
            )
        }
        return kept
    }

    func reconcileAudioSessionClaim() {
        lock.withLock {
            stopEngineIfIdleLocked()
            updateAudioSessionClaimLocked()
            refreshNeedsRestartFlagLocked()
        }
    }

    func deactivateIdleSession() {
        lock.withLock {
            guard !disposed else { return }
            cancelIdleSessionGraceLocked()
            stopEngineIfIdleLocked()
            updateAudioSessionClaimLocked()
            refreshNeedsRestartFlagLocked()
        }
    }

    func resumeEngineIfNeeded() {
        lock.withLock {
            let hasActiveWork = !voices.isEmpty || !processorSources.isEmpty
            guard !disposed, !paused, !interrupted, hasActiveWork, let engine else {
                stopEngineIfIdleLocked()
                updateAudioSessionClaimLocked()
                refreshNeedsRestartFlagLocked()
                return
            }
            do {
                try startEngineAndResumeVoicesLocked(engine)
            } catch {
                // Leave engine stopped so subsequent retries can recover.
            }
            updateAudioSessionClaimLocked()
            refreshNeedsRestartFlagLocked()
        }
    }

    func triggerConfigurationChangeForTesting() {
        handleEngineConfigurationChange()
    }

    func triggerAudioInterruptionForTesting(began: Bool) {
        #if canImport(UIKit)
        if began {
            handleAudioSessionInterruption(rawType: AVAudioSession.InterruptionType.began.rawValue)
        } else {
            recoveryQueue.async { [weak self] in
                self?.handleAudioSessionInterruption(rawType: AVAudioSession.InterruptionType.ended.rawValue)
            }
        }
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
                refreshNeedsRestartFlagLocked()
                return false
            }
            cancelIdleSessionGraceLocked()
            self.muted = muted
            self.paused = paused

            if let existing = processorSources[id] {
                if existing.mixer === mixer {
                    masterMixer?.outputVolume = muted ? 0.0 : 1.0
                    if paused {
                        for voice in voices.values {
                            voice.player.pause()
                        }
                        engine?.pause()
                    } else if !interrupted, let engine, !engine.isRunning {
                        do {
                            try startEngineAndResumeVoicesLocked(engine)
                        } catch {
                            updateAudioSessionClaimLocked()
                            refreshNeedsRestartFlagLocked()
                            return false
                        }
                    }
                    updateAudioSessionClaimLocked()
                    refreshNeedsRestartFlagLocked()
                    return true
                }
                teardownProcessorSourceLocked(id: id)
            }

            guard let (engine, masterMixer) = ensureEngineLocked() else {
                stopEngineIfIdleLocked()
                updateAudioSessionClaimLocked()
                refreshNeedsRestartFlagLocked()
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
                stopEngineIfIdleLocked()
                updateAudioSessionClaimLocked()
                refreshNeedsRestartFlagLocked()
                return false
            }

            // Retain a dedicated C NuxAudioMixer reference BEFORE attaching the
            // AVAudioSourceNode; it is released ONLY after engine stop/pause + detach.
            guard let rawHandle = mixer.retainRawHandle() else {
                stopEngineIfIdleLocked()
                updateAudioSessionClaimLocked()
                refreshNeedsRestartFlagLocked()
                return false
            }
            let sourceNode = Scene3dAudioPlayer.makeAudioProcessorSourceNode(
                rawHandle: rawHandle,
                sampleRate: sampleRate,
                format: format
            )

            engine.attach(sourceNode)
            engine.connect(sourceNode, to: masterMixer, format: format)

            if paused {
                for voice in voices.values {
                    voice.player.pause()
                }
                engine.pause()
            } else if !interrupted && !engine.isRunning {
                do {
                    try startEngineAndResumeVoicesLocked(engine)
                } catch {
                    engine.disconnectNodeOutput(sourceNode)
                    engine.detach(sourceNode)
                    rawHandle.release()
                    updateAudioSessionClaimLocked()
                    refreshNeedsRestartFlagLocked()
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
            refreshNeedsRestartFlagLocked()
            return true
        }
    }

    func detachProcessorMixer(id: UInt64) {
        lock.withLock {
            cancelIdleSessionGraceLocked()
            teardownProcessorSourceLocked(id: id)
            stopEngineIfIdleLocked()
            updateAudioSessionClaimLocked()
            refreshNeedsRestartFlagLocked()
        }
    }

    func setMuted(_ muted: Bool) {
        lock.withLock {
            self.muted = muted
            masterMixer?.outputVolume = muted ? 0.0 : 1.0
            if muted {
                cancelIdleSessionGraceLocked()
                stopEngineIfIdleLocked()
            }
            updateAudioSessionClaimLocked()
            refreshNeedsRestartFlagLocked()
        }
    }

    func setPaused(_ paused: Bool) {
        setPaused(paused, allowEngineStart: true)
    }

    func setPaused(_ paused: Bool, allowEngineStart: Bool) {
        lock.withLock {
            guard !disposed else { return }
            if !paused && self.paused == false { return }
            self.paused = paused
            let hasActiveWork = !voices.isEmpty || !processorSources.isEmpty
            if paused {
                cancelIdleSessionGraceLocked()
                for voice in voices.values {
                    voice.player.pause()
                }
                if hasActiveWork {
                    engine?.pause()
                } else {
                    engine?.stop()
                }
            } else if allowEngineStart && !interrupted && hasActiveWork, let engine {
                do {
                    try startEngineAndResumeVoicesLocked(engine)
                } catch {
                    // Best-effort resume; `needsEngineRestart` allows retry.
                }
            }
            updateAudioSessionClaimLocked()
            refreshNeedsRestartFlagLocked()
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

    func predecodeClip(path: String, bytes: Data) -> Bool {
        decodedBuffer(path: path, bytes: bytes) != nil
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
            cancelIdleSessionGraceLocked()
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
            audioSessionConfirmed = false
            sessionClaimedFlag.set(false)
            interruptedFlag.set(false)
            sessionClaimState.setDesired(false)
            let hadTempDir = tempDirectoryCreated
            tempDirectoryCreated = false
            refreshNeedsRestartFlagLocked()
            return (hadClaim, hadTempDir, savedObservers)
        }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        if shouldReleaseSession {
            let claimID = sessionClaimID
            let state = sessionClaimState
            ExperienceVideoAudioSession.enqueueUpdate(
                id: claimID,
                policy: 0,
                resolveAudible: { state.desired }
            )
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
            guard !disposed, teardownVoiceLocked(id: id) else { return false }
            finishVoiceTeardownLocked()
            return true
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
            cancelIdleSessionGraceLocked()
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
            refreshNeedsRestartFlagLocked()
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
                interruptedFlag.set(true)
                cancelIdleSessionGraceLocked()
                for voice in voices.values {
                    voice.player.pause()
                }
                if voices.isEmpty && processorSources.isEmpty {
                    engine.stop()
                } else {
                    engine.pause()
                }
                updateAudioSessionClaimLocked()
                refreshNeedsRestartFlagLocked()
                return (false, false)
            case .ended:
                interrupted = false
                interruptedFlag.set(false)
                let hasActiveWork = !voices.isEmpty || !processorSources.isEmpty
                let shouldResume = !paused && hasActiveWork && !engine.isRunning
                let needsClaim = shouldResume && !muted && !audioSessionConfirmed
                if !shouldResume {
                    updateAudioSessionClaimLocked()
                }
                refreshNeedsRestartFlagLocked()
                return (needsClaim, shouldResume)
            @unknown default:
                return (false, false)
            }
        }
        guard resumePlan.shouldResume else { return }
        // Run blocking session preclaim and engine restart off `recoveryQueue`
        // (and off `@MainActor`) so a subsequent `.began` interruption
        // notification can immediately set `interrupted = true` and cancel it.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            if resumePlan.needsClaim {
                guard self.prepareAudioSessionForPlayback(forResume: false) else {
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

    private func finishVoiceTeardownLocked() {
        if voices.isEmpty && processorSources.isEmpty {
            armIdleSessionGraceOrTeardownLocked()
        } else {
            updateAudioSessionClaimLocked()
        }
        refreshNeedsRestartFlagLocked()
    }

    private func armIdleSessionGraceOrTeardownLocked() {
        guard voices.isEmpty && processorSources.isEmpty else { return }
        let canKeepWarm = !disposed && !paused && !interrupted && !muted
            && idleSessionGraceNanos > 0 && (engine?.isRunning ?? false)
        guard canKeepWarm else {
            cancelIdleSessionGraceLocked()
            stopEngineIfIdleLocked()
            updateAudioSessionClaimLocked()
            return
        }
        idleGraceTimer?.cancel()
        idleGraceActive = true
        idleGraceGeneration &+= 1
        let expectedGeneration = idleGraceGeneration
        let timer = DispatchSource.makeTimerSource(queue: idleGraceQueue)
        timer.schedule(deadline: .now() + .nanoseconds(Int(min(idleSessionGraceNanos, UInt64(Int.max)))))
        timer.setEventHandler { [weak self] in
            self?.handleIdleSessionGraceExpired(generation: expectedGeneration)
        }
        idleGraceTimer = timer
        timer.resume()
        updateAudioSessionClaimLocked()
    }

    private func cancelIdleSessionGraceLocked() {
        idleGraceGeneration &+= 1
        idleGraceActive = false
        idleGraceTimer?.cancel()
        idleGraceTimer = nil
    }

    private func handleIdleSessionGraceExpired(generation: UInt64) {
        lock.withLock {
            guard !disposed, idleGraceGeneration == generation else { return }
            cancelIdleSessionGraceLocked()
            stopEngineIfIdleLocked()
            updateAudioSessionClaimLocked()
            refreshNeedsRestartFlagLocked()
        }
    }

    private func stopEngineIfIdleLocked() {
        guard voices.isEmpty && processorSources.isEmpty && !idleGraceActive else { return }
        if let engine, engine.isRunning { engine.stop() }
    }

    private func updateAudioSessionClaimLocked() {
        let hasActiveWork = !voices.isEmpty || !processorSources.isEmpty
        let engineActive = engine?.isRunning ?? false
        let shouldClaim = !disposed && !paused && !interrupted && !muted
            && engineActive && (hasActiveWork || idleGraceActive)
        guard shouldClaim != audioSessionClaimed else { return }
        audioSessionClaimed = shouldClaim
        if !shouldClaim {
            audioSessionConfirmed = false
            sessionClaimedFlag.set(false)
        }
        sessionClaimState.setDesired(shouldClaim)
        let claimID = sessionClaimID
        let state = sessionClaimState
        // Policy 0 = ambient: mixes with host music and obeys iOS hardware silent switch.
        // `audioSessionConfirmed` / `sessionClaimedFlag` flip to `true` only after
        // `ExperienceVideoAudioSession` confirms activation succeeded.
        ExperienceVideoAudioSession.enqueueUpdate(
            id: claimID,
            policy: 0,
            resolveAudible: { state.desired },
            onSuccess: { [weak self] desired in
                if desired {
                    self?.handleAudioSessionClaimConfirmed()
                }
            },
            onError: { [weak self] desired, _ in
                if desired {
                    self?.handleAudioSessionClaimFailed()
                }
            }
        )
    }

    private func handleAudioSessionClaimConfirmed() {
        lock.withLock {
            guard !disposed, audioSessionClaimed, sessionClaimState.desired else { return }
            audioSessionConfirmed = true
            sessionClaimedFlag.set(true)
        }
    }

    private func handleAudioSessionClaimFailed() {
        lock.withLock {
            guard !disposed else { return }
            audioSessionClaimed = false
            audioSessionConfirmed = false
            sessionClaimedFlag.set(false)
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
