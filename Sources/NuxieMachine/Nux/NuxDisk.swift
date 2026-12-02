#if os(iOS) && !targetEnvironment(macCatalyst)
import CryptoKit
import Foundation

/// What each Nux Experience's device kept for a person where a kill does
/// not reach it (`nux_machine_disk`): one file for each person, Experience
/// and plan, written whole by an atomic rename. The copy of the record is
/// never among it, so after a kill a session opened on the same plan for the
/// same person takes it back (`nux_machine_restore`) and has no copy. What
/// was kept for one person is never read for another.
package struct NuxDisk: Sendable {
    /// One file: the person (the device's key for her), the Experience and
    /// the plan's SHA-256.
    package struct Kept: Hashable, Sendable {
        package let person: UInt64
        package let experience: String
        package let plan: String

        package init(person: UInt64, experience: String, plan: String) {
            self.person = person
            self.experience = experience
            self.plan = plan
        }

        /// The file's name: the person's key, the SHA-256 of the
        /// Experience's id, then the plan's, so any id makes a name of
        /// safe characters.
        var name: String {
            "\(NuxDisk.prefix(person))\(NuxDisk.hex(experience))-\(plan)"
        }
    }

    private let directory: URL

    /// The files under `directory`.
    package init(directory: URL) {
        self.directory = directory
    }

    /// What the device kept as `kept` names, or none when it kept nothing.
    package func read(_ kept: Kept) -> Data? {
        try? Data(contentsOf: directory.appendingPathComponent(kept.name))
    }

    /// Keep `bytes` as `kept` names, in place of what was kept.
    package func write(_ bytes: Data, as kept: Kept) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try bytes.write(to: directory.appendingPathComponent(kept.name), options: .atomic)
    }

    /// Remove every file not among `kept`, another person's included.
    package func keep(_ kept: [Kept]) {
        let names = Set(kept.map(\.name))
        guard let stored = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in stored where !names.contains(name) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// Remove every file kept for anyone but `person`.
    package func keep(person: UInt64) {
        let prefix = NuxDisk.prefix(person)
        guard let stored = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in stored where !name.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// How every file kept for `person` begins.
    static func prefix(_ person: UInt64) -> String {
        "\(person)-"
    }

    static func hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
#endif
