#if (os(iOS) || os(macOS)) && !targetEnvironment(macCatalyst)
import AVFoundation
import Foundation

/// Coordinates `AVAudioSession` category/options across all audible video
/// decoders in the process (published Experiences and Nux machine screens).
@MainActor
package enum ExperienceVideoAudioSession {
    #if canImport(UIKit)
    private static var players: [UUID: UInt32] = [:]
    private static var saved: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    private static var installed: AVAudioSession.CategoryOptions?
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
        if audible { players[id] = policy } else { players.removeValue(forKey: id) }
        let session = AVAudioSession.sharedInstance()
        if players.isEmpty {
            guard let previous = saved, let options = installed else { return }
            saved = nil; installed = nil
            guard session.category == .playback, session.mode == .default, session.categoryOptions == options else { return }
            try session.setActive(false, options: .notifyOthersOnDeactivation)
            try session.setCategory(previous.0, mode: previous.1, options: previous.2)
            return
        }
        var options: AVAudioSession.CategoryOptions = .mixWithOthers
        for policy in players.values {
            if policy == 0 || policy == 3 { options = []; break }
            if policy == 2 { options.insert(.duckOthers) }
        }
        if installed == options { return }
        if saved == nil { saved = (session.category, session.mode, session.categoryOptions) }
        try session.setCategory(.playback, mode: .default, options: options)
        installed = options
        try session.setActive(true)
        #endif
    }
}
#endif
