#if (os(iOS) || os(macOS)) && !targetEnvironment(macCatalyst)
import AVFoundation
import Foundation

/// Coordinates `AVAudioSession` category/options across all audible video
/// decoders in the process (published Experiences and Nux machine screens).
///
/// Audio policy mapping (`Video.audioPolicy`, key `60010`, UNIV-8051):
/// - `0` (`"ambient"`, default) and `1` (`"mix"`, legacy non-interrupting):
///   `AVAudioSession.Category.ambient` with `options: []` (mixes with other
///   client audio and obeys the iOS hardware silent switch).
/// - `2` (`"duck"`): `AVAudioSession.Category.playback` with
///   `[.mixWithOthers, .duckOthers]` (ducks other audio and ignores the iOS
///   silent switch).
/// - `3` (`"exclusive"`): `AVAudioSession.Category.playback` with `[]`
///   (interrupts other audio and ignores the iOS silent switch).
///
/// Muted videos (`audible == false`, or `volume <= 0`) never register an active
/// player and never touch or interrupt `AVAudioSession` (no `.soloAmbient`
/// fallback).
@MainActor
package enum ExperienceVideoAudioSession {
    /// Platform-neutral resolved audio policy precedence across all audible
    /// players: `exclusive` > `duck` > `ambient`.
    package enum ResolvedPolicy: Equatable, Sendable {
        case ambient
        case duck
        case exclusive
    }

    /// Resolves the highest-precedence policy across all currently audible
    /// players, or `nil` when no audible players are active.
    package nonisolated static func resolvedPolicy(for policies: some Collection<UInt32>) -> ResolvedPolicy? {
        guard !policies.isEmpty else { return nil }
        var hasDuck = false
        for policy in policies {
            if policy == 3 { return .exclusive }
            if policy == 2 { hasDuck = true }
        }
        return hasDuck ? .duck : .ambient
    }

    #if canImport(UIKit)
    package struct Configuration: Equatable, Sendable {
        package let category: AVAudioSession.Category
        package let options: AVAudioSession.CategoryOptions

        package init(category: AVAudioSession.Category, options: AVAudioSession.CategoryOptions) {
            self.category = category
            self.options = options
        }
    }

    @MainActor
    package protocol Backend: AnyObject {
        var category: AVAudioSession.Category { get }
        var mode: AVAudioSession.Mode { get }
        var categoryOptions: AVAudioSession.CategoryOptions { get }
        func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws
        func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws
    }

    private final class SystemBackend: Backend {
        var category: AVAudioSession.Category { AVAudioSession.sharedInstance().category }
        var mode: AVAudioSession.Mode { AVAudioSession.sharedInstance().mode }
        var categoryOptions: AVAudioSession.CategoryOptions { AVAudioSession.sharedInstance().categoryOptions }

        func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {
            try AVAudioSession.sharedInstance().setCategory(category, mode: mode, options: options)
        }

        func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
            try AVAudioSession.sharedInstance().setActive(active, options: options)
        }
    }

    private static let systemBackend = SystemBackend()
    private static var backend: any Backend = systemBackend
    private static var players: [UUID: UInt32] = [:]
    private static var saved: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    private static var installed: Configuration?
    private static var activated = false

    /// Resolves the `AVAudioSession` category and options for all active
    /// audible policies, or `nil` when no audible players are active.
    package nonisolated static func configuration(for policies: some Collection<UInt32>) -> Configuration? {
        guard let resolved = resolvedPolicy(for: policies) else { return nil }
        switch resolved {
        case .ambient:
            return Configuration(category: .ambient, options: [])
        case .duck:
            return Configuration(category: .playback, options: [.mixWithOthers, .duckOthers])
        case .exclusive:
            return Configuration(category: .playback, options: [])
        }
    }

    /// Test seam to inject a mock `Backend` and reset tracked state.
    package static func setBackendForTesting(_ custom: (any Backend)?) {
        backend = custom ?? systemBackend
        players.removeAll()
        saved = nil
        installed = nil
        activated = false
    }
    #endif

    package static var activePlayerCount: Int {
        #if canImport(UIKit)
        players.count
        #else
        0
        #endif
    }

    package static func isActive(id: UUID) -> Bool {
        #if canImport(UIKit)
        players[id] != nil
        #else
        false
        #endif
    }

    package static func update(id: UUID, policy: UInt32, audible: Bool) throws {
        #if canImport(UIKit)
        let previousEntry = players[id]
        if audible {
            players[id] = policy
        } else {
            players.removeValue(forKey: id)
        }
        let session = backend
        guard let target = configuration(for: players.values) else {
            guard let previous = saved, let current = installed else { return }
            let wasActivated = activated
            saved = nil
            installed = nil
            activated = false
            guard session.category == current.category,
                  session.mode == .default,
                  session.categoryOptions == current.options else { return }
            if wasActivated {
                try session.setActive(false, options: .notifyOthersOnDeactivation)
            }
            try session.setCategory(previous.0, mode: previous.1, options: previous.2)
            return
        }
        if installed == target && activated { return }
        let priorSaved = saved
        let priorInstalled = installed
        let priorActivated = activated
        if saved == nil {
            saved = (session.category, session.mode, session.categoryOptions)
        }
        var categoryMutated = false
        do {
            try session.setCategory(target.category, mode: .default, options: target.options)
            categoryMutated = true
            try session.setActive(true, options: [])
            installed = target
            activated = true
        } catch {
            if let previousEntry {
                players[id] = previousEntry
            } else {
                players.removeValue(forKey: id)
            }
            if categoryMutated {
                let rollbackTarget: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)? =
                    if let priorInstalled {
                        (priorInstalled.category, .default, priorInstalled.options)
                    } else if let saved {
                        saved
                    } else {
                        nil
                    }
                var restored = false
                if let rollbackTarget {
                    do {
                        try session.setCategory(rollbackTarget.0, mode: rollbackTarget.1, options: rollbackTarget.2)
                        restored = true
                    } catch {
                        // Restoration failed; keep `saved`/`installed` matching the
                        // backend's actual category/options and mark `activated`
                        // false so subsequent updates or deactivation can recover.
                    }
                }
                if restored {
                    saved = priorSaved
                    installed = priorInstalled
                    activated = priorActivated
                } else {
                    installed = target
                    activated = false
                }
            } else {
                saved = priorSaved
                installed = priorInstalled
                activated = priorActivated
            }
            throw error
        }
        #endif
    }
}
#endif
