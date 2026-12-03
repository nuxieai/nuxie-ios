import Foundation

extension NuxieCore {
    /// What a Nux Experience runner works through: its own folder,
    /// `nuxie/nux` under the SDK's Application Support folder (or under the
    /// storage path a test set), the publications' stored files in it,
    /// fetched with the SDK's URL session, the app's store through the
    /// SDK's product and transaction services, this install's own id, and
    /// the event log for the tracks its Experiences make.
    func nuxExperienceServices() -> NuxExperienceServices {
        let internalConfiguration = configuration.internalConfiguration
        let base = internalConfiguration.customStoragePath
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = base.appendingPathComponent("nuxie", isDirectory: true)
            .appendingPathComponent("nux", isDirectory: true)
        let files = NuxFiles(directory: directory, session: internalConfiguration.urlSession ?? .shared)
        let store = NuxieStoreService(products: productService, transactions: transactionService)
        return NuxExperienceServices(directory: directory, files: files, store: store,
                                     install: NuxInstall.id(in: directory),
                                     tracks: NuxieTrackService(events: eventLog, identity: identity))
    }
}

/// This install's own id for Nux: made once and kept in the runner's
/// folder, so it is the same through sign-in, sign-out and reset, and new
/// only when the app's data is gone.
enum NuxInstall {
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
