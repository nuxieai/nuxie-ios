import Foundation

extension NuxieCore {
    /// What a Nux Experience runner works through: its own folder,
    /// `nuxie/nux` under the SDK's Application Support folder (or under the
    /// storage path a test set), the publications' stored files in it,
    /// fetched with the SDK's URL session, the app's store through the
    /// SDK's product and transaction services, this install's own id, the
    /// event log for the tracks its Experiences make, and `POST /nux` on the
    /// SDK's API with this install's id.
    func nuxExperienceServices() -> NuxExperienceServices {
        let internalConfiguration = configuration.internalConfiguration
        let directory = NuxInstall.directory(storagePath: internalConfiguration.customStoragePath)
        let files = NuxFiles(directory: directory, session: internalConfiguration.urlSession ?? .shared)
        let store = NuxieStoreService(products: productService, transactions: transactionService)
        // The id the profile channel names too, so both name the same one
        // even when it could not be kept.
        let install = nuxInstall ?? NuxInstall.id(in: directory)
        return NuxExperienceServices(directory: directory, files: files, store: store, install: install,
                                     tracks: NuxieTrackService(events: eventLog, identity: identity),
                                     transport: NuxieNuxTransport(api: api, identity: identity, installId: install),
                                     sleepProvider: sleepProvider)
    }
}

/// This install's own id for Nux: made once and kept in the runner's
/// folder, so it is the same through sign-in, sign-out and reset, and new
/// only when the app's data is gone. It is the device's one name for itself:
/// `POST /nux` names it as `installId`, and a track's event id is built
/// over it.
enum NuxInstall {
    /// The runner's own folder: `nuxie/nux` under the SDK's Application
    /// Support folder, or under the storage path a test set.
    static func directory(storagePath: URL?) -> URL {
        let base = storagePath
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("nuxie", isDirectory: true)
            .appendingPathComponent("nux", isDirectory: true)
    }

    /// `id` as a request names it: `POST /nux` and `POST /profile` alike.
    static func wire(_ id: UUID) -> String {
        id.uuidString
    }

    /// The id kept in `directory`, made and kept now when there is none or
    /// it cannot be read. One that cannot be kept serves this launch alone,
    /// and that is logged: a track restored in a later launch then has a new
    /// id, and the queue keeps it a second time.
    static func id(in directory: URL) -> UUID {
        let file = directory.appendingPathComponent("install", isDirectory: false)
        if let text = try? String(contentsOf: file, encoding: .utf8),
           let kept = UUID(uuidString: text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return kept
        }
        let made = UUID()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(made.uuidString.lowercased().utf8).write(to: file, options: .atomic)
        } catch {
            LogError("Nux: the install's id could not be kept: \(error)")
        }
        return made
    }
}
