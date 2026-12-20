import Foundation

/// Built-in tactile presets supported by Primer's `haptic "<preset>"` statement
/// and Nux runtime haptic actuation.
public enum NuxHapticPreset: String, CaseIterable, Equatable, Hashable, Sendable {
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

    /// Canonical `(delayMs, durationMs, intensity)` pulse decomposition for this
    /// preset, used by expressive Core Haptics playback, scaled selection/notification
    /// intensities, and custom adapters.
    public var canonicalPulses: [NuxHapticPulse] {
        switch self {
        case .selection:
            return [NuxHapticPulse(delayMs: 0, durationMs: 8, intensity: 0.3)]
        case .light:
            return [NuxHapticPulse(delayMs: 0, durationMs: 15, intensity: 0.4)]
        case .medium:
            return [NuxHapticPulse(delayMs: 0, durationMs: 25, intensity: 0.7)]
        case .heavy:
            return [NuxHapticPulse(delayMs: 0, durationMs: 35, intensity: 1.0)]
        case .soft:
            return [NuxHapticPulse(delayMs: 0, durationMs: 40, intensity: 0.5)]
        case .rigid:
            return [NuxHapticPulse(delayMs: 0, durationMs: 10, intensity: 1.0)]
        case .success:
            return [
                NuxHapticPulse(delayMs: 0, durationMs: 30, intensity: 0.5),
                NuxHapticPulse(delayMs: 60, durationMs: 40, intensity: 1.0),
            ]
        case .warning:
            return [
                NuxHapticPulse(delayMs: 0, durationMs: 40, intensity: 0.8),
                NuxHapticPulse(delayMs: 100, durationMs: 40, intensity: 0.6),
            ]
        case .error:
            return [
                NuxHapticPulse(delayMs: 0, durationMs: 40, intensity: 0.7),
                NuxHapticPulse(delayMs: 40, durationMs: 40, intensity: 0.7),
                NuxHapticPulse(delayMs: 40, durationMs: 40, intensity: 0.9),
                NuxHapticPulse(delayMs: 40, durationMs: 50, intensity: 0.6),
            ]
        case .nudge:
            return [
                NuxHapticPulse(delayMs: 0, durationMs: 80, intensity: 0.8),
                NuxHapticPulse(delayMs: 80, durationMs: 50, intensity: 0.3),
            ]
        case .buzz:
            return [NuxHapticPulse(delayMs: 0, durationMs: 1000, intensity: 1.0)]
        }
    }
}

/// One pulse in a custom timeline-authored or canonical haptic sequence.
public struct NuxHapticPulse: Equatable, Hashable, Sendable {
    /// Gap in milliseconds after the previous pulse's end (or start of batch for pulse 0).
    public let delayMs: UInt32
    /// Real-world physical pulse duration in milliseconds.
    public let durationMs: UInt32
    /// Clamped actuation intensity in `0.0...1.0` (`0.0` represents silence).
    public let intensity: Float

    public init(delayMs: UInt32 = 0, durationMs: UInt32, intensity: Float = 0.5) {
        self.delayMs = delayMs
        self.durationMs = durationMs
        if intensity.isFinite {
            self.intensity = min(1.0, max(0.0, intensity))
        } else {
            self.intensity = 0.0
        }
    }
}

/// Optional host-supplied haptic actuation adapter for overriding or observing
/// haptic playback across standalone `Nux` and `Nuxie` experiences.
///
/// `ownerKey == 0` identifies the session-scoped action owner (`haptic "<preset>"`);
/// positive values uniquely identify engine timeline owners namespaced per live
/// screen player instance.
public protocol NuxHapticAdapter: Sendable {
    /// Pre-warms haptic generators ahead of an imminent user interaction.
    func prepare()
    /// Plays a built-in haptic preset scaled by `intensity` (`0.0...1.0`) under `ownerKey`.
    func playPreset(_ preset: NuxHapticPreset, intensity: Float, ownerKey: UInt64)
    /// Plays a coalesced custom pulse batch starting immediately at pulse 0 under `ownerKey`.
    func playPulses(_ pulses: [NuxHapticPulse], ownerKey: UInt64)
    /// Cancels any active playback associated with `ownerKey`.
    func stop(ownerKey: UInt64)
    /// Cancels all active haptic playback across every owner.
    func stopAll()
}

public extension NuxHapticAdapter {
    func prepare() {}
    func stop(ownerKey: UInt64) {}
    func stopAll() {}
}

#if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import NuxMachine

package enum NuxHapticActuatorFactory {
    /// Builds the `NuxMachineHapticActuator` for an edge from `hapticsEnabled`
    /// and an optional host-supplied `NuxHapticAdapter`.
    package static func make(
        hapticsEnabled: Bool,
        adapter: (any NuxHapticAdapter)?
    ) -> any NuxMachineHapticActuator {
        guard let adapter else {
            return NuxDefaultHapticEngine(hapticsEnabled: hapticsEnabled)
        }
        return NuxBridgedHapticActuator(
            hapticsEnabled: hapticsEnabled,
            prepare: { adapter.prepare() },
            playPreset: { presetRaw, intensity, ownerKey in
                guard let preset = NuxHapticPreset(rawValue: presetRaw) else { return }
                adapter.playPreset(preset, intensity: intensity, ownerKey: ownerKey)
            },
            playPulses: { pulses, ownerKey in
                let converted = pulses.map {
                    NuxHapticPulse(delayMs: $0.delayMs, durationMs: $0.durationMs, intensity: $0.intensity)
                }
                adapter.playPulses(converted, ownerKey: ownerKey)
            },
            stopOwner: { ownerKey in
                adapter.stop(ownerKey: ownerKey)
            },
            stopAll: {
                adapter.stopAll()
            }
        )
    }
}
#endif
