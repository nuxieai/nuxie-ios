#if os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import Foundation
import Nuxie

/// `nux build` folders as a profile would list them. Each folder's
/// `manifest.json` names its plan, views and drawn files by their places in
/// the folder, and its `provenance.json` carries the identity fields
/// (`identity`) a server adds when it publishes. The folders sit side by
/// side under one base, as a profile's publications sit under one asset
/// base, so each key is the folder's name and then the manifest's key.
package enum PrimerFixture {
    /// The folders `names` under `base` (a `file:` folder), in that order,
    /// each read through the decoder the profile uses.
    package static func publications(_ names: [String], under base: URL) throws -> [PrimerPublication] {
        try names.map { name in
            let folder = base.appendingPathComponent(name, isDirectory: true)
            var entry = try object(folder.appendingPathComponent("manifest.json"))
            let provenance = try object(folder.appendingPathComponent("provenance.json"))
            guard let identity = provenance["identity"] as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: folder.path])
            }
            entry.merge(identity) { _, added in added }
            entry["plan"] = try placed(entry["plan"], under: name)
            entry["assets"] = try (entry["assets"] as? [Any] ?? []).map { try placed($0, under: name) }
            let data = try JSONSerialization.data(withJSONObject: entry)
            return try JSONDecoder().decode(PrimerPublication.self, from: data)
        }
    }

    /// `file` with its key under the folder `name`.
    private static func placed(_ file: Any?, under name: String) throws -> [String: Any] {
        guard var file = file as? [String: Any], let key = file["key"] as? String else {
            throw CocoaError(.fileReadCorruptFile)
        }
        file["key"] = "\(name)/\(key)"
        return file
    }

    private static func object(_ file: URL) throws -> [String: Any] {
        let value = try JSONSerialization.jsonObject(with: Data(contentsOf: file))
        guard let object = value as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: file.path])
        }
        return object
    }
}
#endif
