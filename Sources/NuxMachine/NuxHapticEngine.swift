#if os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import CoreHaptics
import Foundation
import NuxEngine
import UIKit

/// Explicit teardown reason passed to `NuxMachineEdge.close(reason:)`.
///
/// - `.finished`: normal terminal completion — stops all page-scoped engine
///   haptic owners while preserving `SessionActionOwner` and retaining the
///   actuator until any committed action pattern (e.g. `"buzz"`) finishes.
/// - `.dismissed`, `.fault`, `.cancelled`: cancels `SessionActionOwner`
///   immediately alongside every page-scoped engine handle.
package enum NuxMachineCloseReason: Equatable, Sendable {
    case finished
    case dismissed
    case fault
    case cancelled
}

/// Composite owner identity isolating per-player engine haptic owners from each
/// other and from session-scoped action haptics (`Row.haptic`).
package enum NuxHapticOwnerKey: Hashable, Sendable {
    /// Session-scoped owner for imperative `Row.haptic` action statements.
    case sessionAction
    /// Engine timeline owner namespaced by `(playerInstanceId, engineOwnerId)`
    /// so concurrent screen players allocating local `ownerId = 1` never collide.
    case engine(playerInstanceId: UInt64, engineOwnerId: UInt64)
}

/// Built-in preset set shared between Primer actions and engine haptic commands.
package enum NuxMachineHapticPreset: String, CaseIterable, Equatable, Hashable, Sendable {
    case selection
    case light
    case medium
    case heavy
    case soft
    case rigid
    case success
    case warning
    case error
    case nudge
    case buzz

    package var canonicalPulses: [NuxMachineHapticPulse] {
        switch self {
        case .selection:
            return [NuxMachineHapticPulse(delayMs: 0, durationMs: 8, intensity: 0.3)]
        case .light:
            return [NuxMachineHapticPulse(delayMs: 0, durationMs: 15, intensity: 0.4)]
        case .medium:
            return [NuxMachineHapticPulse(delayMs: 0, durationMs: 25, intensity: 0.7)]
        case .heavy:
            return [NuxMachineHapticPulse(delayMs: 0, durationMs: 35, intensity: 1.0)]
        case .soft:
            return [NuxMachineHapticPulse(delayMs: 0, durationMs: 40, intensity: 0.5)]
        case .rigid:
            return [NuxMachineHapticPulse(delayMs: 0, durationMs: 10, intensity: 1.0)]
        case .success:
            return [
                NuxMachineHapticPulse(delayMs: 0, durationMs: 30, intensity: 0.5),
                NuxMachineHapticPulse(delayMs: 60, durationMs: 40, intensity: 1.0),
            ]
        case .warning:
            return [
                NuxMachineHapticPulse(delayMs: 0, durationMs: 40, intensity: 0.8),
                NuxMachineHapticPulse(delayMs: 100, durationMs: 40, intensity: 0.6),
            ]
        case .error:
            return [
                NuxMachineHapticPulse(delayMs: 0, durationMs: 40, intensity: 0.7),
                NuxMachineHapticPulse(delayMs: 40, durationMs: 40, intensity: 0.7),
                NuxMachineHapticPulse(delayMs: 40, durationMs: 40, intensity: 0.9),
                NuxMachineHapticPulse(delayMs: 40, durationMs: 50, intensity: 0.6),
            ]
        case .nudge:
            return [
                NuxMachineHapticPulse(delayMs: 0, durationMs: 80, intensity: 0.8),
                NuxMachineHapticPulse(delayMs: 80, durationMs: 50, intensity: 0.3),
            ]
        case .buzz:
            return [NuxMachineHapticPulse(delayMs: 0, durationMs: 1000, intensity: 1.0)]
        }
    }
}

/// One pulse decoded from a `"nux.haptic"` host command or preset decomposition.
package struct NuxMachineHapticPulse: Equatable, Hashable, Sendable {
    package let delayMs: UInt32
    package let durationMs: UInt32
    package let intensity: Float

    package init(delayMs: UInt32 = 0, durationMs: UInt32, intensity: Float = 0.5) {
        self.delayMs = delayMs
        self.durationMs = durationMs
        if intensity.isFinite {
            self.intensity = min(1.0, max(0.0, intensity))
        } else {
            self.intensity = 0.0
        }
    }
}

/// Parsed `"nux.haptic"` host command emitted by `nux-capi`.
///
/// `offsetMs` / `evalOffsetMs` are strictly deterministic eval metadata and are
/// intentionally ignored as future delays on real-time native hosts.
package enum NuxHapticCommand: Equatable, Sendable {
    case prepare
    case preset(ownerId: UInt64, preset: String, intensity: Float)
    case pulses(ownerId: UInt64, pulses: [NuxMachineHapticPulse])
    case stop(ownerId: UInt64)

    package static func parse(_ command: NuxieNativeHostCommand) -> NuxHapticCommand? {
        guard command.name == "nux.haptic",
              case .object(let fields) = command.value else {
            return nil
        }

        var actionRaw: String?
        var ownerId: UInt64 = 0
        var presetRaw: String?
        var intensity: Float = 1.0
        var rawPulses: [NuxieNativeHostValue]?

        for field in fields {
            switch field.key {
            case "action":
                if case .string(let value) = field.value {
                    actionRaw = value
                }
            case "ownerId":
                if case .number(let value) = field.value,
                   value.isFinite,
                   value >= 0,
                   value < Double(UInt64.max) {
                    ownerId = UInt64(value)
                }
            case "preset":
                if case .string(let value) = field.value {
                    presetRaw = value
                }
            case "intensity":
                if case .number(let value) = field.value {
                    intensity = value.isFinite ? min(1.0, max(0.0, Float(value))) : 0.0
                }
            case "pulses":
                if case .list(let items) = field.value {
                    rawPulses = items
                }
            default:
                break
            }
        }

        switch actionRaw {
        case "prepare":
            return .prepare
        case "preset":
            guard let preset = presetRaw, !preset.isEmpty else { return nil }
            return .preset(ownerId: ownerId, preset: preset, intensity: intensity)
        case "pulses":
            guard let rawPulses else { return nil }
            var decoded: [NuxMachineHapticPulse] = []
            decoded.reserveCapacity(rawPulses.count)
            for item in rawPulses {
                guard case .object(let pulseFields) = item else { continue }
                var delayMs: UInt32 = 0
                var durationMs: UInt32 = 0
                var pulseIntensity: Float = 0.5
                for field in pulseFields {
                    switch field.key {
                    case "delayMs":
                        if case .number(let value) = field.value,
                           value.isFinite,
                           value >= 0 {
                            delayMs = UInt32(min(Double(UInt32.max), value.rounded()))
                        }
                    case "durationMs":
                        if case .number(let value) = field.value,
                           value.isFinite,
                           value >= 0 {
                            durationMs = UInt32(min(Double(UInt32.max), value.rounded()))
                        }
                    case "intensity":
                        if case .number(let value) = field.value {
                            pulseIntensity = value.isFinite ? min(1.0, max(0.0, Float(value))) : 0.0
                        }
                    default:
                        break
                    }
                }
                decoded.append(NuxMachineHapticPulse(
                    delayMs: delayMs,
                    durationMs: durationMs,
                    intensity: pulseIntensity
                ))
            }
            return .pulses(ownerId: ownerId, pulses: decoded)
        case "stop":
            return .stop(ownerId: ownerId)
        default:
            return nil
        }
    }
}

/// Silence-folded, Core Haptics-ready event derived from a pulse batch.
package struct NormalizedHapticEvent: Equatable, Sendable {
    package let relativeTimeMs: UInt64
    package let durationMs: UInt32
    package let intensity: Float
    package let isTransient: Bool
    package let sharpness: Float

    package var relativeTimeSeconds: TimeInterval {
        TimeInterval(relativeTimeMs) / 1000.0
    }

    package var durationSeconds: TimeInterval {
        TimeInterval(durationMs) / 1000.0
    }

    package init(
        relativeTimeMs: UInt64,
        durationMs: UInt32,
        intensity: Float,
        isTransient: Bool,
        sharpness: Float
    ) {
        self.relativeTimeMs = relativeTimeMs
        self.durationMs = durationMs
        self.intensity = intensity
        self.isTransient = isTransient
        self.sharpness = sharpness
    }
}

/// UIKit impact styles mirrored cleanly for backend testing without UIKit coupling.
package enum NuxUIKitImpactStyle: Equatable, Hashable, Sendable {
    case light
    case medium
    case heavy
    case soft
    case rigid

    var uiKitStyle: UIImpactFeedbackGenerator.FeedbackStyle {
        switch self {
        case .light: return .light
        case .medium: return .medium
        case .heavy: return .heavy
        case .soft: return .soft
        case .rigid: return .rigid
        }
    }
}

/// UIKit notification styles mirrored cleanly for backend testing.
package enum NuxUIKitNotificationType: Equatable, Hashable, Sendable {
    case success
    case warning
    case error

    var uiKitType: UINotificationFeedbackGenerator.FeedbackType {
        switch self {
        case .success: return .success
        case .warning: return .warning
        case .error: return .error
        }
    }
}

/// Internal actuator interface consumed by `NuxMachineEdge`.
package protocol NuxMachineHapticActuator: AnyObject, Sendable {
    func prepare()
    func playPreset(_ preset: String, intensity: Float, ownerKey: NuxHapticOwnerKey)
    func playPulses(_ pulses: [NuxMachineHapticPulse], ownerKey: NuxHapticOwnerKey)
    func stop(ownerKey: NuxHapticOwnerKey)
    func stop(ownerKeys: [NuxHapticOwnerKey])
    func stop(playerInstanceId: UInt64)
    func stopAll()
    func finishPreservingSessionAction()
    func dispose()
}

/// Hardware playback backend seam enabling deterministic Simulator unit tests.
package protocol NuxHapticPlaybackBackend: AnyObject, Sendable {
    var supportsHaptics: Bool { get }
    func prepareUIKitGenerators()
    func triggerUIKitSelection()
    func triggerUIKitImpact(style: NuxUIKitImpactStyle, intensity: Float)
    func triggerUIKitNotification(type: NuxUIKitNotificationType)
    func cancelPendingUIKitTriggers()
    func startPattern(
        id: UInt64,
        events: [NormalizedHapticEvent],
        totalDurationSeconds: TimeInterval,
        onCompleted: @escaping @Sendable (UInt64) -> Void
    ) -> Bool
    func stopPattern(id: UInt64)
    func dispose()
}

package extension NuxHapticPlaybackBackend {
    func cancelPendingUIKitTriggers() {}
}

/// Native iOS haptic engine combining pooled `UIFeedbackGenerator`s with a lazy
/// `CHHapticEngine` (`playsHapticsOnly = true`), composite owner isolation,
/// pending-onset-preserving batch scheduling, silence folding, and automatic
/// `SessionActionOwner` retention across `.finished` teardown.
package final class NuxDefaultHapticEngine: NuxMachineHapticActuator, @unchecked Sendable {
    /// Hardware haptic capability truth on this Apple device.
    package static var hardwareSupportsHaptics: Bool {
        CHHapticEngine.capabilitiesForHardware().supportsHaptics
    }

    package static let maxActivePlayersPerOwner = 8

    private struct PulseSpan {
        let start: TimeInterval
        let end: TimeInterval
    }

    private struct ActivePlayer {
        let id: UInt64
        let ownerKey: NuxHapticOwnerKey
        let endTime: TimeInterval
        let spans: [PulseSpan]

        func isVibrating(at now: TimeInterval) -> Bool {
            spans.contains { $0.start <= now && now < $0.end }
        }
    }

    private let lock = NSLock()
    private let hapticsEnabled: Bool
    private let backend: any NuxHapticPlaybackBackend
    private let clock: @Sendable () -> TimeInterval
    private var activePlayers: [NuxHapticOwnerKey: [ActivePlayer]] = [:]
    private var nextPatternId: UInt64 = 1
    private var disposed = false
    private var finishingPreservingSessionAction = false
    /// Self-retention box kept alive ONLY while `.finished` teardown waits for
    /// a committed `SessionActionOwner` pattern to finish naturally.
    private var pendingDrainRetention: NuxDefaultHapticEngine?
    private var drainSafetyWorkItem: DispatchWorkItem?

    package init(
        hapticsEnabled: Bool = true,
        backend: (any NuxHapticPlaybackBackend)? = nil,
        clock: (@Sendable () -> TimeInterval)? = nil
    ) {
        self.hapticsEnabled = hapticsEnabled
        self.backend = backend ?? CoreHapticsPlaybackBackend()
        self.clock = clock ?? { ProcessInfo.processInfo.systemUptime }
    }

    deinit {
        dispose()
    }

    /// Number of currently tracked unexpired players (for tests).
    package var activePlayerCount: Int {
        lock.withLock {
            pruneExpiredLocked(now: clock())
            return activePlayers.values.reduce(0) { $0 + $1.count }
        }
    }

    /// Number of tracked owners (for tests verifying auto-retirement).
    package var activeOwnerCount: Int {
        lock.withLock {
            pruneExpiredLocked(now: clock())
            return activePlayers.count
        }
    }

    /// Whether this engine is retaining itself until an active `SessionActionOwner`
    /// pattern completes after `.finished` teardown (for tests).
    package var isRetainingForSessionActionDrain: Bool {
        lock.withLock { pendingDrainRetention != nil }
    }

    /// Normalizes a pulse batch by folding `intensity <= 0.0` pulses into delay/off-time,
    /// mapping `durationMs <= 35` to `HapticTransient` with duration-derived sharpness
    /// `clamp(1.0 - (durationMs - 8) / 36.0, 0.25, 0.95)` and `durationMs > 35` to
    /// `HapticContinuous` with sharpness `0.5`, and shifting all onsets by `leadShiftMs`.
    package static func normalizePulses(
        _ pulses: [NuxMachineHapticPulse],
        leadShiftMs: UInt64 = 0
    ) -> (events: [NormalizedHapticEvent], totalDurationMs: UInt64) {
        var cursorMs: UInt64 = leadShiftMs
        var events: [NormalizedHapticEvent] = []
        events.reserveCapacity(pulses.count)
        var maxEndMs: UInt64 = 0

        for pulse in pulses {
            cursorMs &+= UInt64(pulse.delayMs)
            let durationMs = pulse.durationMs
            let intensity = pulse.intensity.isFinite ? min(1.0, max(0.0, pulse.intensity)) : 0.0
            if durationMs > 0 && intensity > 0.0 {
                let isTransient = durationMs <= 35
                let sharpness: Float
                if isTransient {
                    let raw = 1.0 - (Float(durationMs) - 8.0) / 36.0
                    sharpness = min(0.95, max(0.25, raw))
                } else {
                    sharpness = 0.5
                }
                events.append(NormalizedHapticEvent(
                    relativeTimeMs: cursorMs,
                    durationMs: durationMs,
                    intensity: intensity,
                    isTransient: isTransient,
                    sharpness: sharpness
                ))
                let endMs = cursorMs &+ UInt64(durationMs)
                if endMs > maxEndMs {
                    maxEndMs = endMs
                }
            }
            cursorMs &+= UInt64(durationMs)
        }
        return (events, maxEndMs)
    }

    package func prepare() {
        guard hapticsEnabled, backend.supportsHaptics else { return }
        let canRun: Bool = lock.withLock { !disposed && !finishingPreservingSessionAction }
        guard canRun else { return }
        backend.prepareUIKitGenerators()
    }

    package func playPreset(_ presetName: String, intensity: Float, ownerKey: NuxHapticOwnerKey) {
        guard hapticsEnabled, backend.supportsHaptics else { return }
        guard let preset = NuxMachineHapticPreset(rawValue: presetName) else { return }
        guard intensity.isFinite else { return }
        let clamped = min(1.0, max(0.0, intensity))
        guard clamped > 0.0 else { return }

        let (canRun, preemptedIds): (Bool, [UInt64]) = lock.withLock {
            guard !disposed, !finishingPreservingSessionAction else { return (false, []) }
            pruneExpiredLocked(now: clock())
            if ownerKey == .sessionAction {
                let ids = removeAllPlayersLocked(for: .sessionAction)
                return (true, ids)
            }
            return (true, [])
        }
        guard canRun else { return }
        for id in preemptedIds {
            backend.stopPattern(id: id)
        }

        let isDefaultIntensity = abs(clamped - 1.0) <= 0.001
        switch preset {
        case .light:
            backend.triggerUIKitImpact(style: .light, intensity: clamped)
        case .medium:
            backend.triggerUIKitImpact(style: .medium, intensity: clamped)
        case .heavy:
            backend.triggerUIKitImpact(style: .heavy, intensity: clamped)
        case .soft:
            backend.triggerUIKitImpact(style: .soft, intensity: clamped)
        case .rigid:
            backend.triggerUIKitImpact(style: .rigid, intensity: clamped)
        case .selection:
            if isDefaultIntensity {
                backend.triggerUIKitSelection()
            } else {
                playPulses(Self.scalePulses(preset.canonicalPulses, by: clamped), ownerKey: ownerKey)
            }
        case .success:
            if isDefaultIntensity {
                backend.triggerUIKitNotification(type: .success)
            } else {
                playPulses(Self.scalePulses(preset.canonicalPulses, by: clamped), ownerKey: ownerKey)
            }
        case .warning:
            if isDefaultIntensity {
                backend.triggerUIKitNotification(type: .warning)
            } else {
                playPulses(Self.scalePulses(preset.canonicalPulses, by: clamped), ownerKey: ownerKey)
            }
        case .error:
            if isDefaultIntensity {
                backend.triggerUIKitNotification(type: .error)
            } else {
                playPulses(Self.scalePulses(preset.canonicalPulses, by: clamped), ownerKey: ownerKey)
            }
        case .nudge, .buzz:
            playPulses(Self.scalePulses(preset.canonicalPulses, by: clamped), ownerKey: ownerKey)
        }
    }

    package func playPulses(_ pulses: [NuxMachineHapticPulse], ownerKey: NuxHapticOwnerKey) {
        guard hapticsEnabled, backend.supportsHaptics else { return }
        guard !pulses.isEmpty else { return }

        // Fast-check silence folding before mutating active owner state so completely
        // silent commands skip playback cleanly without cancelling pending beats.
        let probe = Self.normalizePulses(pulses, leadShiftMs: 0)
        guard !probe.events.isEmpty else { return }

        let plan: (
            patternId: UInt64,
            events: [NormalizedHapticEvent],
            totalDurationSeconds: TimeInterval,
            cancelledIds: [UInt64]
        )? = lock.withLock {
            guard !disposed, !finishingPreservingSessionAction else { return nil }
            let now = clock()
            pruneExpiredLocked(now: now)

            var cancelledIds: [UInt64] = []
            var leadShiftMs: UInt64 = 0

            if ownerKey == .sessionAction {
                // Subsequent `Row.haptic` always preempts active `SessionActionOwner` playback.
                cancelledIds.append(contentsOf: removeAllPlayersLocked(for: .sessionAction))
            } else if var existing = activePlayers[ownerKey], !existing.isEmpty {
                // Preserve still-pending non-overlapping future pulses across unequal frames
                // (e.g. 1ms, 14ms, 20ms across 16ms -> 8ms); only cancel players actively
                // vibrating across the incoming batch's first audible onset.
                let firstAudibleSec = probe.events.first?.relativeTimeSeconds ?? 0
                let incomingFirstStart = now + firstAudibleSec
                var kept: [ActivePlayer] = []
                kept.reserveCapacity(existing.count)
                for player in existing {
                    if player.isVibrating(at: incomingFirstStart) {
                        cancelledIds.append(player.id)
                    } else {
                        kept.append(player)
                    }
                }
                while kept.count >= Self.maxActivePlayersPerOwner {
                    cancelledIds.append(kept.removeFirst().id)
                }
                if let maxPendingEnd = kept.map(\.endTime).max() {
                    if maxPendingEnd > incomingFirstStart + 1e-9 {
                        let shiftMs = max(0.0, (maxPendingEnd - incomingFirstStart) * 1000.0 - 1e-6)
                        leadShiftMs = UInt64(shiftMs.rounded(.up))
                    }
                }
                existing = kept
                if existing.isEmpty {
                    activePlayers.removeValue(forKey: ownerKey)
                } else {
                    activePlayers[ownerKey] = existing
                }
            }

            let normalized = leadShiftMs == 0
                ? probe
                : Self.normalizePulses(pulses, leadShiftMs: leadShiftMs)
            guard !normalized.events.isEmpty else { return nil }

            let totalDurationSeconds = TimeInterval(normalized.totalDurationMs) / 1000.0
            let patternId = nextPatternId
            nextPatternId &+= 1

            let spans = normalized.events.map { event in
                let start = now + event.relativeTimeSeconds
                return PulseSpan(start: start, end: start + event.durationSeconds)
            }
            let endTime = now + totalDurationSeconds
            activePlayers[ownerKey, default: []].append(ActivePlayer(
                id: patternId,
                ownerKey: ownerKey,
                endTime: endTime,
                spans: spans
            ))

            return (patternId, normalized.events, totalDurationSeconds, cancelledIds)
        }

        guard let plan else { return }
        for id in plan.cancelledIds {
            backend.stopPattern(id: id)
        }

        let started = backend.startPattern(
            id: plan.patternId,
            events: plan.events,
            totalDurationSeconds: plan.totalDurationSeconds
        ) { [weak self] completedId in
            self?.handlePatternCompleted(id: completedId)
        }

        if !started {
            handlePatternCompleted(id: plan.patternId)
        } else {
            let stillTracked: Bool = lock.withLock {
                guard !disposed else { return false }
                return activePlayers[ownerKey]?.contains(where: { $0.id == plan.patternId }) ?? false
            }
            if !stillTracked {
                backend.stopPattern(id: plan.patternId)
            }
        }
    }

    package func stop(ownerKey: NuxHapticOwnerKey) {
        let victimIds: [UInt64] = lock.withLock {
            removeAllPlayersLocked(for: ownerKey)
        }
        for id in victimIds {
            backend.stopPattern(id: id)
        }
        maybeFinishDraining()
    }

    package func stop(ownerKeys: [NuxHapticOwnerKey]) {
        guard !ownerKeys.isEmpty else { return }
        let victimIds: [UInt64] = lock.withLock {
            var ids: [UInt64] = []
            for key in ownerKeys {
                ids.append(contentsOf: removeAllPlayersLocked(for: key))
            }
            return ids
        }
        for id in victimIds {
            backend.stopPattern(id: id)
        }
        maybeFinishDraining()
    }

    package func stop(playerInstanceId: UInt64) {
        let victimIds: [UInt64] = lock.withLock {
            pruneExpiredLocked(now: clock())
            var ids: [UInt64] = []
            for key in Array(activePlayers.keys) {
                if case .engine(let pid, _) = key, pid == playerInstanceId {
                    ids.append(contentsOf: removeAllPlayersLocked(for: key))
                }
            }
            return ids
        }
        for id in victimIds {
            backend.stopPattern(id: id)
        }
        maybeFinishDraining()
    }

    package func stopAll() {
        let (victimIds, safetyItem): ([UInt64], DispatchWorkItem?) = lock.withLock {
            var ids: [UInt64] = []
            for players in activePlayers.values {
                ids.append(contentsOf: players.map(\.id))
            }
            activePlayers.removeAll()
            let item = drainSafetyWorkItem
            drainSafetyWorkItem = nil
            pendingDrainRetention = nil
            return (ids, item)
        }
        safetyItem?.cancel()
        backend.cancelPendingUIKitTriggers()
        for id in victimIds {
            backend.stopPattern(id: id)
        }
    }

    /// Stops all page-scoped engine owners while preserving `SessionActionOwner`
    /// and retaining `self` until any committed session action pattern finishes
    /// naturally (or its safety expiry elapses).
    package func finishPreservingSessionAction() {
        enum Decision {
            case alreadyDisposed
            case disposeNow([UInt64])
            case retainUntilDrain(stopPageIds: [UInt64], safetyDelaySeconds: TimeInterval)
        }

        let decision: Decision = lock.withLock {
            guard !disposed else { return .alreadyDisposed }
            finishingPreservingSessionAction = true
            let now = clock()
            pruneExpiredLocked(now: now)

            var stopPageIds: [UInt64] = []
            for key in Array(activePlayers.keys) where key != .sessionAction {
                stopPageIds.append(contentsOf: removeAllPlayersLocked(for: key))
            }

            guard let sessionPlayers = activePlayers[.sessionAction], !sessionPlayers.isEmpty else {
                disposed = true
                let item = drainSafetyWorkItem
                drainSafetyWorkItem = nil
                item?.cancel()
                pendingDrainRetention = nil
                return .disposeNow(stopPageIds)
            }

            pendingDrainRetention = self
            let maxEnd = sessionPlayers.map(\.endTime).max() ?? now
            let remaining = max(0.05, maxEnd - now + 0.25)
            return .retainUntilDrain(stopPageIds: stopPageIds, safetyDelaySeconds: remaining)
        }

        switch decision {
        case .alreadyDisposed:
            return
        case .disposeNow(let stopPageIds):
            for id in stopPageIds {
                backend.stopPattern(id: id)
            }
            backend.dispose()
        case .retainUntilDrain(let stopPageIds, let safetyDelaySeconds):
            for id in stopPageIds {
                backend.stopPattern(id: id)
            }
            let work = DispatchWorkItem { [weak self] in
                self?.disposeAfterDrainTimeout()
            }
            let shouldSchedule: Bool = lock.withLock {
                guard !disposed, pendingDrainRetention != nil else { return false }
                drainSafetyWorkItem?.cancel()
                drainSafetyWorkItem = work
                return true
            }
            if shouldSchedule {
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + safetyDelaySeconds,
                    execute: work
                )
            }
        }
    }

    package func dispose() {
        let (shouldDispose, victimIds, safetyItem): (Bool, [UInt64], DispatchWorkItem?) = lock.withLock {
            guard !disposed else { return (false, [], nil) }
            disposed = true
            var ids: [UInt64] = []
            for players in activePlayers.values {
                ids.append(contentsOf: players.map(\.id))
            }
            activePlayers.removeAll()
            let item = drainSafetyWorkItem
            drainSafetyWorkItem = nil
            pendingDrainRetention = nil
            return (true, ids, item)
        }
        guard shouldDispose else { return }
        safetyItem?.cancel()
        backend.cancelPendingUIKitTriggers()
        for id in victimIds {
            backend.stopPattern(id: id)
        }
        backend.dispose()
    }

    // MARK: - Private helpers

    private func handlePatternCompleted(id: UInt64) {
        lock.withLock {
            for key in Array(activePlayers.keys) {
                guard var list = activePlayers[key] else { continue }
                list.removeAll { $0.id == id }
                if list.isEmpty {
                    activePlayers.removeValue(forKey: key)
                } else {
                    activePlayers[key] = list
                }
            }
        }
        maybeFinishDraining()
    }

    private func maybeFinishDraining() {
        let (shouldDispose, safetyItem): (Bool, DispatchWorkItem?) = lock.withLock {
            guard finishingPreservingSessionAction, !disposed else { return (false, nil) }
            pruneExpiredLocked(now: clock())
            guard activePlayers[.sessionAction]?.isEmpty ?? true else { return (false, nil) }
            disposed = true
            let item = drainSafetyWorkItem
            drainSafetyWorkItem = nil
            pendingDrainRetention = nil
            return (true, item)
        }
        if shouldDispose {
            safetyItem?.cancel()
            backend.dispose()
        }
    }

    private func disposeAfterDrainTimeout() {
        let shouldDispose: Bool = lock.withLock {
            guard finishingPreservingSessionAction, !disposed else { return false }
            pruneExpiredLocked(now: clock())
            if let remaining = activePlayers[.sessionAction], !remaining.isEmpty {
                activePlayers.removeValue(forKey: .sessionAction)
            }
            disposed = true
            drainSafetyWorkItem = nil
            pendingDrainRetention = nil
            return true
        }
        if shouldDispose {
            backend.dispose()
        }
    }

    private func removeAllPlayersLocked(for ownerKey: NuxHapticOwnerKey) -> [UInt64] {
        guard let removed = activePlayers.removeValue(forKey: ownerKey) else { return [] }
        return removed.map(\.id)
    }

    private func pruneExpiredLocked(now: TimeInterval) {
        for key in Array(activePlayers.keys) {
            guard var list = activePlayers[key] else { continue }
            list.removeAll { $0.endTime <= now }
            if list.isEmpty {
                activePlayers.removeValue(forKey: key)
            } else {
                activePlayers[key] = list
            }
        }
    }

    private static func scalePulses(
        _ pulses: [NuxMachineHapticPulse],
        by scale: Float
    ) -> [NuxMachineHapticPulse] {
        pulses.map { pulse in
            NuxMachineHapticPulse(
                delayMs: pulse.delayMs,
                durationMs: pulse.durationMs,
                intensity: min(1.0, max(0.0, pulse.intensity * scale))
            )
        }
    }
}

/// Closure-backed actuator bridging a host-provided public `NuxHapticAdapter`
/// into `NuxMachineEdge` without introducing a `NuxMachine -> Nux` dependency.
package final class NuxBridgedHapticActuator: NuxMachineHapticActuator, @unchecked Sendable {
    package typealias PrepareHandler = @Sendable () -> Void
    package typealias PresetHandler = @Sendable (_ preset: String, _ intensity: Float, _ ownerKey: UInt64) -> Void
    package typealias PulsesHandler = @Sendable (_ pulses: [NuxMachineHapticPulse], _ ownerKey: UInt64) -> Void
    package typealias StopOwnerHandler = @Sendable (_ ownerKey: UInt64) -> Void
    package typealias StopAllHandler = @Sendable () -> Void

    private struct TrackedOwner {
        let numericKey: UInt64
        var endTime: TimeInterval
    }

    private let lock = NSLock()
    private let hapticsEnabled: Bool
    private let clock: @Sendable () -> TimeInterval
    private let onPrepare: PrepareHandler
    private let onPlayPreset: PresetHandler
    private let onPlayPulses: PulsesHandler
    private let onStopOwner: StopOwnerHandler
    private let onStopAll: StopAllHandler
    private var ownerEntries: [NuxHapticOwnerKey: TrackedOwner] = [:]
    private var nextEngineOwnerId: UInt64 = 1
    private var disposed = false
    private var stoppedAllSinceLastPlay = false

    package init(
        hapticsEnabled: Bool,
        clock: (@Sendable () -> TimeInterval)? = nil,
        prepare: @escaping PrepareHandler,
        playPreset: @escaping PresetHandler,
        playPulses: @escaping PulsesHandler,
        stopOwner: @escaping StopOwnerHandler,
        stopAll: @escaping StopAllHandler
    ) {
        self.hapticsEnabled = hapticsEnabled
        self.clock = clock ?? { ProcessInfo.processInfo.systemUptime }
        self.onPrepare = prepare
        self.onPlayPreset = playPreset
        self.onPlayPulses = playPulses
        self.onStopOwner = stopOwner
        self.onStopAll = stopAll
    }

    /// Number of currently tracked unexpired engine owners (for tests).
    package var trackedEngineOwnerCount: Int {
        lock.withLock {
            pruneExpiredLocked(now: clock())
            return ownerEntries.count
        }
    }

    package func prepare() {
        guard hapticsEnabled else { return }
        let canRun: Bool = lock.withLock { !disposed }
        guard canRun else { return }
        onPrepare()
    }

    package func playPreset(_ preset: String, intensity: Float, ownerKey: NuxHapticOwnerKey) {
        guard hapticsEnabled else { return }
        guard let resolved = NuxMachineHapticPreset(rawValue: preset) else { return }
        guard intensity.isFinite else { return }
        let clamped = min(1.0, max(0.0, intensity))
        guard clamped > 0.0 else { return }
        let durationSec = TimeInterval(NuxDefaultHapticEngine.normalizePulses(resolved.canonicalPulses).totalDurationMs) / 1000.0
        guard let numericKey = acquireNumericOwnerKey(for: ownerKey, durationSeconds: durationSec) else { return }
        onPlayPreset(preset, clamped, numericKey)
    }

    package func playPulses(_ pulses: [NuxMachineHapticPulse], ownerKey: NuxHapticOwnerKey) {
        guard hapticsEnabled else { return }
        let normalized = NuxDefaultHapticEngine.normalizePulses(pulses)
        guard !normalized.events.isEmpty else { return }
        let durationSec = TimeInterval(normalized.totalDurationMs) / 1000.0
        guard let numericKey = acquireNumericOwnerKey(for: ownerKey, durationSeconds: durationSec) else { return }
        onPlayPulses(pulses, numericKey)
    }

    package func stop(ownerKey: NuxHapticOwnerKey) {
        guard hapticsEnabled else { return }
        guard let numericKey = removeNumericOwnerKey(for: ownerKey) else { return }
        onStopOwner(numericKey)
    }

    package func stop(ownerKeys: [NuxHapticOwnerKey]) {
        guard hapticsEnabled, !ownerKeys.isEmpty else { return }
        let numericKeys: [UInt64] = lock.withLock {
            pruneExpiredLocked(now: clock())
            return ownerKeys.compactMap { key -> UInt64? in
                if key == .sessionAction { return 0 }
                return ownerEntries.removeValue(forKey: key)?.numericKey
            }
        }
        for key in numericKeys {
            onStopOwner(key)
        }
    }

    package func stop(playerInstanceId: UInt64) {
        guard hapticsEnabled else { return }
        let numericKeys: [UInt64] = lock.withLock {
            pruneExpiredLocked(now: clock())
            var keys: [UInt64] = []
            for key in Array(ownerEntries.keys) {
                if case .engine(let pid, _) = key, pid == playerInstanceId,
                   let entry = ownerEntries.removeValue(forKey: key) {
                    keys.append(entry.numericKey)
                }
            }
            return keys
        }
        for key in numericKeys {
            onStopOwner(key)
        }
    }

    package func stopAll() {
        guard hapticsEnabled else { return }
        let shouldCall: Bool = lock.withLock {
            ownerEntries.removeAll()
            if stoppedAllSinceLastPlay {
                return false
            }
            stoppedAllSinceLastPlay = true
            return true
        }
        if shouldCall {
            onStopAll()
        }
    }

    package func finishPreservingSessionAction() {
        guard hapticsEnabled else {
            lock.withLock {
                disposed = true
                ownerEntries.removeAll()
            }
            return
        }
        let pageKeys: [UInt64] = lock.withLock {
            guard !disposed else { return [] }
            disposed = true
            pruneExpiredLocked(now: clock())
            let keys = ownerEntries.values.map(\.numericKey)
            ownerEntries.removeAll()
            return keys
        }
        for key in pageKeys {
            onStopOwner(key)
        }
    }

    package func dispose() {
        guard hapticsEnabled else {
            lock.withLock {
                disposed = true
                ownerEntries.removeAll()
            }
            return
        }
        let shouldStop: Bool = lock.withLock {
            guard !disposed else { return false }
            disposed = true
            ownerEntries.removeAll()
            if stoppedAllSinceLastPlay {
                return false
            }
            stoppedAllSinceLastPlay = true
            return true
        }
        if shouldStop {
            onStopAll()
        }
    }

    private func acquireNumericOwnerKey(for key: NuxHapticOwnerKey, durationSeconds: TimeInterval) -> UInt64? {
        lock.withLock {
            guard !disposed else { return nil }
            let now = clock()
            pruneExpiredLocked(now: now)
            stoppedAllSinceLastPlay = false
            switch key {
            case .sessionAction:
                return 0
            case .engine:
                let expiry = now + max(0.05, durationSeconds + 0.05)
                if var existing = ownerEntries[key] {
                    existing.endTime = max(existing.endTime, expiry)
                    ownerEntries[key] = existing
                    return existing.numericKey
                }
                let assigned = nextEngineOwnerId
                nextEngineOwnerId &+= 1
                if nextEngineOwnerId == 0 { nextEngineOwnerId = 1 }
                ownerEntries[key] = TrackedOwner(numericKey: assigned, endTime: expiry)
                return assigned
            }
        }
    }

    private func removeNumericOwnerKey(for key: NuxHapticOwnerKey) -> UInt64? {
        lock.withLock {
            pruneExpiredLocked(now: clock())
            switch key {
            case .sessionAction:
                return 0
            case .engine:
                return ownerEntries.removeValue(forKey: key)?.numericKey
            }
        }
    }

    private func pruneExpiredLocked(now: TimeInterval) {
        for (key, entry) in ownerEntries where entry.endTime <= now {
            ownerEntries.removeValue(forKey: key)
        }
    }
}

// MARK: - Production Core Haptics + UIKit Feedback Backend

/// Shared main-actor pool of UIKit feedback generators so `UIFeedbackGenerator`
/// instances are created, used, and retained strictly on the main actor with
/// zero off-main deallocation and zero Swift 6 concurrency warnings.
@MainActor
private final class UIKitHapticGeneratorPool {
    static let shared = UIKitHapticGeneratorPool()

    private let selection = UISelectionFeedbackGenerator()
    private let notification = UINotificationFeedbackGenerator()
    private let impacts: [NuxUIKitImpactStyle: UIImpactFeedbackGenerator] = [
        .light: UIImpactFeedbackGenerator(style: .light),
        .medium: UIImpactFeedbackGenerator(style: .medium),
        .heavy: UIImpactFeedbackGenerator(style: .heavy),
        .soft: UIImpactFeedbackGenerator(style: .soft),
        .rigid: UIImpactFeedbackGenerator(style: .rigid),
    ]

    private init() {}

    func prepare() {
        selection.prepare()
        notification.prepare()
        for generator in impacts.values {
            generator.prepare()
        }
    }

    func triggerSelection() {
        selection.selectionChanged()
    }

    func triggerImpact(style: NuxUIKitImpactStyle, intensity: Float) {
        impacts[style]?.impactOccurred(intensity: CGFloat(intensity))
    }

    func triggerNotification(type: NuxUIKitNotificationType) {
        notification.notificationOccurred(type.uiKitType)
    }
}

/// Thread-safe one-way cancellation latch shared between a
/// `CoreHapticsPlaybackBackend` and its queued main-thread UIKit trigger blocks.
///
/// Normal `.finished` teardown leaves the latch uncancelled so already-committed
/// UIKit presets still fire on the main queue even after the backend deallocates,
/// while `.dismissed` / `.fault` / `.cancelled` (`cancelPendingUIKitTriggers`)
/// trips the latch immediately to suppress unexecuted triggers.
private final class UIKitCancelLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    func cancel() {
        lock.withLock { cancelled = true }
    }
}

/// Queue-confined Core Haptics engine and active advanced player state owned
/// exclusively by `CoreHapticsPlaybackBackend.queue`, avoiding any lock held
/// across blocking Core Haptics IPC or callback threads.
private final class CoreHapticsQueueState: @unchecked Sendable {
    struct Entry {
        let player: any CHHapticAdvancedPatternPlayer
        let onCompleted: @Sendable (UInt64) -> Void
    }

    var engine: CHHapticEngine?
    var engineRunning = false
    var players: [UInt64: Entry] = [:]
}

private final class CoreHapticsPlaybackBackend: NuxHapticPlaybackBackend, @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "io.nuxie.haptics.corehaptics", qos: .userInteractive)
    private let queueState = CoreHapticsQueueState()
    private let uiKitCancelLatch = UIKitCancelLatch()
    private var cancelledIds: Set<UInt64> = []
    private var disposed = false

    var supportsHaptics: Bool {
        CHHapticEngine.capabilitiesForHardware().supportsHaptics
    }

    deinit {
        dispose()
    }

    func cancelPendingUIKitTriggers() {
        uiKitCancelLatch.cancel()
    }

    func prepareUIKitGenerators() {
        guard supportsHaptics, !uiKitCancelLatch.isCancelled else { return }
        let canRun: Bool = lock.withLock { !disposed }
        guard canRun else { return }
        let latch = uiKitCancelLatch
        Self.runOnMain {
            guard !latch.isCancelled else { return }
            UIKitHapticGeneratorPool.shared.prepare()
        }
    }

    func triggerUIKitSelection() {
        guard supportsHaptics, !uiKitCancelLatch.isCancelled else { return }
        let latch = uiKitCancelLatch
        Self.runOnMain {
            guard !latch.isCancelled else { return }
            UIKitHapticGeneratorPool.shared.triggerSelection()
        }
    }

    func triggerUIKitImpact(style: NuxUIKitImpactStyle, intensity: Float) {
        guard supportsHaptics, !uiKitCancelLatch.isCancelled else { return }
        let latch = uiKitCancelLatch
        Self.runOnMain {
            guard !latch.isCancelled else { return }
            UIKitHapticGeneratorPool.shared.triggerImpact(style: style, intensity: intensity)
        }
    }

    func triggerUIKitNotification(type: NuxUIKitNotificationType) {
        guard supportsHaptics, !uiKitCancelLatch.isCancelled else { return }
        let latch = uiKitCancelLatch
        Self.runOnMain {
            guard !latch.isCancelled else { return }
            UIKitHapticGeneratorPool.shared.triggerNotification(type: type)
        }
    }

    func startPattern(
        id: UInt64,
        events: [NormalizedHapticEvent],
        totalDurationSeconds: TimeInterval,
        onCompleted: @escaping @Sendable (UInt64) -> Void
    ) -> Bool {
        guard supportsHaptics, !events.isEmpty else { return false }

        let accepted: Bool = lock.withLock { !disposed }
        guard accepted else { return false }

        let state = queueState
        queue.async { [weak self] in
            guard let self else {
                onCompleted(id)
                return
            }
            let cancelledOrDisposed: Bool = self.lock.withLock {
                self.disposed || self.cancelledIds.remove(id) != nil
            }
            guard !cancelledOrDisposed else { return }
            self.startPatternOnQueue(
                id: id,
                events: events,
                state: state,
                onCompleted: onCompleted
            )
        }
        return true
    }

    func stopPattern(id: UInt64) {
        lock.withLock {
            if !disposed {
                cancelledIds.insert(id)
            }
        }
        let state = queueState
        queue.async { [weak self] in
            if let self {
                self.lock.withLock {
                    _ = self.cancelledIds.remove(id)
                }
            }
            guard let entry = state.players.removeValue(forKey: id) else { return }
            entry.player.completionHandler = { _ in }
            try? entry.player.stop(atTime: CHHapticTimeImmediate)
        }
    }

    func dispose() {
        let shouldDispose: Bool = lock.withLock {
            guard !disposed else { return false }
            disposed = true
            cancelledIds.removeAll()
            return true
        }
        guard shouldDispose else { return }
        let state = queueState
        queue.async {
            let activeEntries = Array(state.players.values)
            state.players.removeAll()
            let activeEngine = state.engine
            state.engine = nil
            state.engineRunning = false
            for entry in activeEntries {
                entry.player.completionHandler = { _ in }
                try? entry.player.stop(atTime: CHHapticTimeImmediate)
            }
            activeEngine?.stop(completionHandler: nil)
        }
    }

    private func startPatternOnQueue(
        id: UInt64,
        events: [NormalizedHapticEvent],
        state: CoreHapticsQueueState,
        onCompleted: @escaping @Sendable (UInt64) -> Void
    ) {
        let chEvents: [CHHapticEvent] = events.map { event in
            let intensityParam = CHHapticEventParameter(
                parameterID: .hapticIntensity,
                value: event.intensity
            )
            let sharpnessParam = CHHapticEventParameter(
                parameterID: .hapticSharpness,
                value: event.sharpness
            )
            if event.isTransient {
                return CHHapticEvent(
                    eventType: .hapticTransient,
                    parameters: [intensityParam, sharpnessParam],
                    relativeTime: event.relativeTimeSeconds
                )
            } else {
                return CHHapticEvent(
                    eventType: .hapticContinuous,
                    parameters: [intensityParam, sharpnessParam],
                    relativeTime: event.relativeTimeSeconds,
                    duration: event.durationSeconds
                )
            }
        }

        let pattern: CHHapticPattern
        do {
            pattern = try CHHapticPattern(events: chEvents, parameters: [])
        } catch {
            onCompleted(id)
            return
        }

        guard let engine = ensureEngineOnQueue(state) else {
            onCompleted(id)
            return
        }

        for attempt in 0..<2 {
            if !state.engineRunning {
                do {
                    try engine.start()
                    state.engineRunning = true
                } catch {
                    state.engineRunning = false
                    onCompleted(id)
                    return
                }
            }

            let cancelledNow: Bool = lock.withLock {
                disposed || cancelledIds.remove(id) != nil
            }
            guard !cancelledNow else { return }

            var createdPlayer: (any CHHapticAdvancedPatternPlayer)?
            do {
                let player = try engine.makeAdvancedPlayer(with: pattern)
                createdPlayer = player
                player.completionHandler = { [weak self] _ in
                    self?.handlePlayerCompleted(id: id)
                }
                state.players[id] = CoreHapticsQueueState.Entry(player: player, onCompleted: onCompleted)
                try player.start(atTime: CHHapticTimeImmediate)
                return
            } catch {
                state.players.removeValue(forKey: id)
                createdPlayer?.completionHandler = { _ in }
                state.engineRunning = false
                if attempt == 1 {
                    onCompleted(id)
                    return
                }
            }
        }
    }

    private func ensureEngineOnQueue(_ state: CoreHapticsQueueState) -> CHHapticEngine? {
        if let engine = state.engine {
            return engine
        }
        do {
            let created = try CHHapticEngine()
            // Never duck or interrupt music, podcasts, or video audio.
            created.playsHapticsOnly = true
            created.stoppedHandler = { [weak self] _ in
                self?.handleEngineStopped()
            }
            created.resetHandler = { [weak self] in
                self?.handleEngineReset()
            }
            state.engine = created
            state.engineRunning = false
            return created
        } catch {
            return nil
        }
    }

    private func handlePlayerCompleted(id: UInt64) {
        let state = queueState
        queue.async {
            guard let entry = state.players.removeValue(forKey: id) else { return }
            entry.onCompleted(id)
        }
    }

    private func handleEngineStopped() {
        let state = queueState
        queue.async {
            state.engineRunning = false
            let dropped = state.players.map { ($0.key, $0.value.onCompleted) }
            state.players.removeAll()
            for (id, callback) in dropped {
                callback(id)
            }
        }
    }

    private func handleEngineReset() {
        let state = queueState
        queue.async {
            // Do not eagerly restart in resetHandler (the app may be backgrounded
            // or idle); the next `startPattern` lazily restarts the engine.
            state.engineRunning = false
            let dropped = state.players.map { ($0.key, $0.value.onCompleted) }
            state.players.removeAll()
            for (id, callback) in dropped {
                callback(id)
            }
        }
    }

    private static func runOnMain(_ work: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { work() }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { work() }
            }
        }
    }
}
#endif
