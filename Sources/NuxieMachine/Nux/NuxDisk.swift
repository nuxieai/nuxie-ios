#if os(iOS) && !targetEnvironment(macCatalyst)
import CryptoKit
import Foundation

/// What each Nux Experience's device kept where a kill does not reach it
/// (`nux_machine_disk`): one file for each Experience and plan, written
/// whole by an atomic rename. The copy of the record is never among it, so
/// after a kill a session opened on the same plan takes it back
/// (`nux_machine_restore`) and has no copy.
package struct NuxDisk: Sendable {
    private let directory: URL

    /// The files under `directory`.
    package init(directory: URL) {
        self.directory = directory
    }

    /// What the device of `experience` on the plan whose SHA-256 is `plan`
    /// kept, or none when it kept nothing.
    package func read(experience: String, plan: String) -> Data? {
        try? Data(contentsOf: place(experience: experience, plan: plan))
    }

    /// Keep `bytes` for `experience` on `plan`, in place of what was kept.
    package func write(_ bytes: Data, experience: String, plan: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try bytes.write(to: place(experience: experience, plan: plan), options: .atomic)
    }

    /// Remove what was kept for every Experience and plan not among `kept`.
    package func keep(_ kept: [(experience: String, plan: String)]) {
        let names = Set(kept.map { Self.name(experience: $0.experience, plan: $0.plan) })
        guard let stored = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in stored where !names.contains(name) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    private func place(experience: String, plan: String) -> URL {
        directory.appendingPathComponent(Self.name(experience: experience, plan: plan))
    }

    /// The file's name: the SHA-256 of the Experience's id, then the plan's,
    /// so any id makes a name of fixed length and safe characters.
    static func name(experience: String, plan: String) -> String {
        let id = SHA256.hash(data: Data(experience.utf8)).map { String(format: "%02x", $0) }.joined()
        return "\(id)-\(plan)"
    }
}
#endif
