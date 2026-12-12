#if PRIMER_MACHINE_ENABLED && canImport(PrimerMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || PRIMER_MACHINE_SIM_X86_64)
import CryptoKit
import Foundation

/// What each Nux Experience's device kept for a person where a kill does
/// not reach it (`PrimerMachineSession.disk`): one file for each person, Experience
/// and plan, written whole by an atomic rename. The copy of the record is
/// never among it, so after a kill a session opened on the same plan for the
/// same person takes it back (`PrimerMachineSession.restore(_:)`) and has no copy. What
/// was kept for one person is never read for another. Beside each file
/// is what it was kept for, so a prune can read its tracks first.
package struct PrimerDisk: Sendable {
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
            "\(PrimerDisk.prefix(person))\(PrimerDisk.hex(experience))-\(plan)"
        }
    }

    /// What a file was kept for, said beside it before the file is written
    /// ([`describe(_:views:)`]): the Experience's id and the SHA-256
    /// of the plan and the views its session opened. A prune reads it to
    /// open that session once more before the file goes
    /// ([`leaving(_:person:)`]).
    package struct About: Codable, Equatable, Sendable {
        package let experience: String
        package let plan: String
        package let views: String
        package let sessionId: String?
        package let installId: UUID?

        package init(
            experience: String,
            plan: String,
            views: String,
            sessionId: String? = nil,
            installId: UUID? = nil
        ) {
            self.experience = experience
            self.plan = plan
            self.views = views
            self.sessionId = sessionId
            self.installId = installId
        }
    }

    /// A file a prune is about to remove: the file, what it was kept for,
    /// and its bytes.
    package struct Leaving: Sendable {
        package let kept: Kept
        package let about: About
        package let bytes: Data
    }

    private let directory: URL

    /// The files under `directory`.
    package init(directory: URL) {
        self.directory = directory
    }

    /// Say beside `kept`'s file that its session opened the views with
    /// this SHA-256 (and optional report-dedup session/install identifiers), in place of what was said.
    package func describe(
        _ kept: Kept,
        views: String,
        sessionId: String? = nil,
        installId: UUID? = nil
    ) throws {
        let about = About(
            experience: kept.experience,
            plan: kept.plan,
            views: views,
            sessionId: sessionId,
            installId: installId
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(about).write(to: directory.appendingPathComponent(kept.name + Self.aboutSuffix),
                                              options: .atomic)
    }

    /// Read what was said beside `kept`'s file, or none when absent or malformed.
    package func readAbout(_ kept: Kept) -> About? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(kept.name + Self.aboutSuffix)) else {
            return nil
        }
        return try? JSONDecoder().decode(About.self, from: data)
    }

    /// The files of `person` that keeping `kept` removes, each with what it
    /// was kept for, in the order of their names. One nothing describes,
    /// or whose description names another file, is not among them.
    package func leaving(_ kept: [Kept], person: UInt64) -> [Leaving] {
        let names = Set(kept.map(\.name))
        let prefix = PrimerDisk.prefix(person)
        guard let stored = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        return stored.filter { $0.hasPrefix(prefix) && !$0.hasSuffix(Self.aboutSuffix) && !names.contains($0) }
            .sorted()
            .compactMap { name in
                guard let said = try? Data(contentsOf: directory.appendingPathComponent(name + Self.aboutSuffix)),
                      let about = try? JSONDecoder().decode(About.self, from: said) else { return nil }
                let file = Kept(person: person, experience: about.experience, plan: about.plan)
                guard file.name == name,
                      let bytes = try? Data(contentsOf: directory.appendingPathComponent(name)) else { return nil }
                return Leaving(kept: file, about: about, bytes: bytes)
            }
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

    /// Remove `kept`'s session bytes and `.about` metadata if present.
    package func remove(_ kept: Kept) throws {
        let fileURL = directory.appendingPathComponent(kept.name)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
        let aboutURL = directory.appendingPathComponent(kept.name + Self.aboutSuffix)
        if FileManager.default.fileExists(atPath: aboutURL.path) {
            try FileManager.default.removeItem(at: aboutURL)
        }
    }

    /// Remove every file not among `kept`, another person's included, and
    /// what was said of it.
    package func keep(_ kept: [Kept]) {
        let names = Set(kept.flatMap { [$0.name, $0.name + Self.aboutSuffix] })
        guard let stored = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in stored where !names.contains(name) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// Remove every file kept for anyone but `person`.
    package func keep(person: UInt64) {
        let prefix = PrimerDisk.prefix(person)
        guard let stored = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in stored where !name.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// How the name of what was said of a file ends, after the file's own.
    static let aboutSuffix = ".about"

    /// How every file kept for `person` begins.
    static func prefix(_ person: UInt64) -> String {
        "\(person)-"
    }

    static func hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
#endif
