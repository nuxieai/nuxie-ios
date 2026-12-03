import Foundation

extension NuxieCore {
    /// What a Nux Experience runner works through: its own folder,
    /// `nuxie/nux` under the SDK's Application Support folder (or under the
    /// storage path a test set), the publications' stored files in it,
    /// fetched with the SDK's URL session, and the app's store through the
    /// SDK's product and transaction services.
    func nuxExperienceServices() -> NuxExperienceServices {
        let internalConfiguration = configuration.internalConfiguration
        let base = internalConfiguration.customStoragePath
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = base.appendingPathComponent("nuxie", isDirectory: true)
            .appendingPathComponent("nux", isDirectory: true)
        let files = NuxFiles(directory: directory, session: internalConfiguration.urlSession ?? .shared)
        let store = NuxieStoreService(products: productService, transactions: transactionService, identity: identity)
        return NuxExperienceServices(directory: directory, files: files, store: store)
    }
}
