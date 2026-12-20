import Foundation
#if os(iOS) && !targetEnvironment(macCatalyst)
import Contacts
import ContactsUI
import PhotosUI
import UIKit
import UniformTypeIdentifiers
#endif

/// Terminal status returned by `nux/system` `share(...)`.
public enum NuxShareStatus: String, Equatable, Hashable, Sendable, CaseIterable {
    case shared
    case canceled
    case unavailable
}

/// Result returned by `nux/system` `share(text:url:title:)`.
public struct NuxShareResult: Equatable, Hashable, Sendable {
    public let status: NuxShareStatus
    public let activity: String?

    public init(status: NuxShareStatus, activity: String? = nil) {
        self.status = status
        self.activity = activity
    }

    package var orderedPrimerFields: [NuxValue] {
        [
            .string(status.rawValue),
            activity.map(NuxValue.string) ?? .null,
        ]
    }
}

/// Requested media filter for `nux/system` `pickMedia(kind:limit:)`.
public enum NuxMediaPickKind: String, Equatable, Hashable, Sendable, CaseIterable {
    case images
    case videos
    case any
}

/// Kind of an individual picked media item.
public enum NuxPickedMediaKind: String, Equatable, Hashable, Sendable, CaseIterable {
    case image
    case video
}

/// One media item returned by `nux/system` `pickMedia(kind:limit:)`.
public struct NuxPickedMediaItem: Equatable, Hashable, Sendable {
    public let uri: String
    public let kind: NuxPickedMediaKind
    public let width: Double
    public let height: Double

    public init(uri: String, kind: NuxPickedMediaKind, width: Double, height: Double) {
        self.uri = uri
        self.kind = kind
        self.width = width
        self.height = height
    }

    package func toNuxValue() -> NuxValue {
        .record([
            "uri": .string(uri),
            "kind": .string(kind.rawValue),
            "width": .number(width),
            "height": .number(height),
        ])
    }
}

/// Terminal status returned by `nux/system` `pickMedia(...)`.
public enum NuxMediaPickStatus: String, Equatable, Hashable, Sendable, CaseIterable {
    case selected
    case canceled
    case unavailable
}

/// Result returned by `nux/system` `pickMedia(kind:limit:)`.
public struct NuxMediaPickResult: Equatable, Hashable, Sendable {
    public let status: NuxMediaPickStatus
    public let items: [NuxPickedMediaItem]

    public init(status: NuxMediaPickStatus, items: [NuxPickedMediaItem] = []) {
        self.status = status
        self.items = items
    }

    package var orderedPrimerFields: [NuxValue] {
        [
            .string(status.rawValue),
            .list(items.map { $0.toNuxValue() }),
        ]
    }
}

/// Terminal status returned by `nux/system` `pickContact()`.
public enum NuxContactPickStatus: String, Equatable, Hashable, Sendable, CaseIterable {
    case selected
    case canceled
    case unavailable
}

/// Result returned by `nux/system` `pickContact()`.
public struct NuxContactPickResult: Equatable, Hashable, Sendable {
    public let status: NuxContactPickStatus
    public let displayName: String?
    public let email: String?
    public let phone: String?

    public init(
        status: NuxContactPickStatus,
        displayName: String? = nil,
        email: String? = nil,
        phone: String? = nil
    ) {
        self.status = status
        self.displayName = displayName
        self.email = email
        self.phone = phone
    }

    package var orderedPrimerFields: [NuxValue] {
        [
            .string(status.rawValue),
            displayName.map(NuxValue.string) ?? .null,
            email.map(NuxValue.string) ?? .null,
            phone.map(NuxValue.string) ?? .null,
        ]
    }
}

/// Host adapter servicing `nux/system` client externs (`share`, `pickMedia`, `pickContact`).
public protocol NuxSystemAdapter: Sendable {
    func share(text: String?, url: URL?, title: String?) async -> NuxShareResult
    func pickMedia(kind: NuxMediaPickKind, limit: Int) async -> NuxMediaPickResult
    func pickContact() async -> NuxContactPickResult
}

/// Default iOS system sheet adapter backed by `UIActivityViewController`,
/// `PHPickerViewController`, and `CNContactPickerViewController`.
///
/// Both `PHPickerViewController` and `CNContactPickerViewController` run
/// out-of-process and require zero Photos or Contacts usage descriptions.
public final class NuxDefaultSystemAdapter: NuxSystemAdapter, @unchecked Sendable {
    #if os(iOS) && !targetEnvironment(macCatalyst)
    private let windowSceneProvider: (@MainActor @Sendable () -> UIWindowScene?)?
    package let hasCustomWindowSceneProvider: Bool

    public init(windowSceneProvider: (@MainActor @Sendable () -> UIWindowScene?)? = nil) {
        self.windowSceneProvider = windowSceneProvider
        self.hasCustomWindowSceneProvider = windowSceneProvider != nil
    }

    package func binding(
        windowSceneProvider: @escaping @MainActor @Sendable () -> UIWindowScene?
    ) -> NuxDefaultSystemAdapter {
        NuxDefaultSystemAdapter(windowSceneProvider: windowSceneProvider)
    }
    #else
    public init() {}
    #endif

    public func share(text: String?, url: URL?, title: String?) async -> NuxShareResult {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let hasPayload = (text?.isEmpty == false) || (url != nil) || (title?.isEmpty == false)
        guard hasPayload else {
            return NuxShareResult(status: .unavailable, activity: nil)
        }
        let cancelBox = NuxPresentationCancelBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Task { @MainActor [weak self] in
                    guard let self, let presenter = self.resolveTopPresenter() else {
                        continuation.resume(returning: NuxShareResult(status: .unavailable, activity: nil))
                        return
                    }
                    var items: [Any] = []
                    if let text, !text.isEmpty { items.append(text) }
                    if let url { items.append(url) }
                    if items.isEmpty, let title, !title.isEmpty { items.append(title) }
                    let activityVC = UIActivityViewController(activityItems: items, applicationActivities: nil)
                    if let popover = activityVC.popoverPresentationController {
                        popover.sourceView = presenter.view
                        popover.sourceRect = CGRect(
                            x: presenter.view.bounds.midX,
                            y: presenter.view.bounds.midY,
                            width: 1,
                            height: 1
                        )
                        popover.permittedArrowDirections = []
                    }
                    let coordinator = NuxShareCoordinator(
                        controller: activityVC,
                        continuation: continuation
                    )
                    activityVC.completionWithItemsHandler = { activityType, completed, _, _ in
                        Task { @MainActor in
                            if completed {
                                coordinator.finish(NuxShareResult(status: .shared, activity: activityType?.rawValue))
                            } else {
                                coordinator.finish(NuxShareResult(status: .canceled, activity: nil))
                            }
                        }
                    }
                    if cancelBox.attach({ coordinator.cancel() }) {
                        coordinator.cancel()
                        return
                    }
                    presenter.present(activityVC, animated: true) {
                        if activityVC.presentingViewController == nil {
                            coordinator.finish(NuxShareResult(status: .unavailable, activity: nil))
                        }
                    }
                }
            }
        } onCancel: {
            cancelBox.cancel()
        }
        #else
        return NuxShareResult(status: .unavailable, activity: nil)
        #endif
    }

    public func pickMedia(kind: NuxMediaPickKind, limit: Int) async -> NuxMediaPickResult {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let cancelBox = NuxPresentationCancelBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Task { @MainActor [weak self] in
                    guard let self, let presenter = self.resolveTopPresenter() else {
                        continuation.resume(returning: NuxMediaPickResult(status: .unavailable, items: []))
                        return
                    }
                    var config = PHPickerConfiguration()
                    config.selectionLimit = max(1, limit)
                    switch kind {
                    case .images:
                        config.filter = .images
                    case .videos:
                        config.filter = .videos
                    case .any:
                        config.filter = nil
                    }
                    let picker = PHPickerViewController(configuration: config)
                    let coordinator = NuxPhotoPickerCoordinator(
                        picker: picker,
                        continuation: continuation
                    )
                    picker.delegate = coordinator
                    picker.presentationController?.delegate = coordinator
                    if cancelBox.attach({ coordinator.cancel() }) {
                        coordinator.cancel()
                        return
                    }
                    presenter.present(picker, animated: true) {
                        if picker.presentingViewController == nil {
                            coordinator.finish(NuxMediaPickResult(status: .unavailable, items: []))
                        }
                    }
                }
            }
        } onCancel: {
            cancelBox.cancel()
        }
        #else
        return NuxMediaPickResult(status: .unavailable, items: [])
        #endif
    }

    public func pickContact() async -> NuxContactPickResult {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let cancelBox = NuxPresentationCancelBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Task { @MainActor [weak self] in
                    guard let self, let presenter = self.resolveTopPresenter() else {
                        continuation.resume(returning: NuxContactPickResult(status: .unavailable))
                        return
                    }
                    let picker = CNContactPickerViewController()
                    let coordinator = NuxContactPickerCoordinator(
                        picker: picker,
                        continuation: continuation
                    )
                    picker.delegate = coordinator
                    picker.presentationController?.delegate = coordinator
                    if cancelBox.attach({ coordinator.cancel() }) {
                        coordinator.cancel()
                        return
                    }
                    presenter.present(picker, animated: true) {
                        if picker.presentingViewController == nil {
                            coordinator.finish(NuxContactPickResult(status: .unavailable))
                        }
                    }
                }
            }
        } onCancel: {
            cancelBox.cancel()
        }
        #else
        return NuxContactPickResult(status: .unavailable)
        #endif
    }

    #if os(iOS) && !targetEnvironment(macCatalyst)
    @MainActor
    private func resolveWindowScene() -> UIWindowScene? {
        if let windowSceneProvider {
            guard let provided = windowSceneProvider(),
                  provided.activationState == .foregroundActive else {
                return nil
            }
            return provided
        }
        let foregroundScenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
        if let keyScene = foregroundScenes.first(where: { $0.windows.contains(where: \.isKeyWindow) }) {
            return keyScene
        }
        return foregroundScenes.first
    }

    @MainActor
    private func resolveTopPresenter() -> UIViewController? {
        guard let scene = resolveWindowScene(),
              let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first,
              var current = window.rootViewController else {
            return nil
        }
        while let next = current.presentedViewController, !next.isBeingDismissed {
            current = next
        }
        guard current.view.window != nil,
              !current.isBeingDismissed,
              current.presentedViewController == nil else {
            return nil
        }
        return current
    }
    #endif
}

#if os(iOS) && !targetEnvironment(macCatalyst)
private final class NuxPresentationCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var onCancelAction: (@MainActor @Sendable () -> Void)?

    func attach(_ action: @escaping @MainActor @Sendable () -> Void) -> Bool {
        lock.lock()
        let alreadyCancelled = cancelled
        if !alreadyCancelled {
            onCancelAction = action
        }
        lock.unlock()
        return alreadyCancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let action = onCancelAction
        onCancelAction = nil
        lock.unlock()
        if let action {
            Task { @MainActor in
                action()
            }
        }
    }
}

@MainActor
private final class NuxShareCoordinator {
    private weak var controller: UIViewController?
    private var continuation: CheckedContinuation<NuxShareResult, Never>?
    private var selfRetain: NuxShareCoordinator?

    init(
        controller: UIViewController,
        continuation: CheckedContinuation<NuxShareResult, Never>
    ) {
        self.controller = controller
        self.continuation = continuation
        self.selfRetain = self
    }

    func cancel() {
        if let vc = controller, vc.presentingViewController != nil {
            vc.dismiss(animated: false)
        }
        finish(NuxShareResult(status: .canceled, activity: nil))
    }

    func finish(_ result: NuxShareResult) {
        guard let continuation else { return }
        self.continuation = nil
        self.controller = nil
        self.selfRetain = nil
        continuation.resume(returning: result)
    }
}

@MainActor
private final class NuxPhotoPickerCoordinator: NSObject, PHPickerViewControllerDelegate, UIAdaptivePresentationControllerDelegate {
    private weak var picker: PHPickerViewController?
    private var continuation: CheckedContinuation<NuxMediaPickResult, Never>?
    private var selfRetain: NuxPhotoPickerCoordinator?
    private var isLoadingResults = false
    private var isCancelled = false
    private var loadTask: Task<Void, Never>?
    private var activeProgress: Progress?
    private var createdTempURLs: [URL] = []

    init(
        picker: PHPickerViewController,
        continuation: CheckedContinuation<NuxMediaPickResult, Never>
    ) {
        self.picker = picker
        self.continuation = continuation
        super.init()
        self.selfRetain = self
    }

    func cancel() {
        isCancelled = true
        activeProgress?.cancel()
        activeProgress = nil
        loadTask?.cancel()
        loadTask = nil
        cleanupTempFiles()
        if let picker, picker.presentingViewController != nil {
            picker.dismiss(animated: false)
        }
        finish(NuxMediaPickResult(status: .canceled, items: []))
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        guard !results.isEmpty else {
            picker.dismiss(animated: true) { [weak self] in
                self?.finish(NuxMediaPickResult(status: .canceled, items: []))
            }
            return
        }
        isLoadingResults = true
        let providers = results.map(\.itemProvider)
        picker.dismiss(animated: true) { [weak self] in
            guard let self, !self.isCancelled else { return }
            self.loadTask = Task { @MainActor [weak self] in
                guard let self else { return }
                var items: [NuxPickedMediaItem] = []
                for provider in providers {
                    if self.isCancelled || Task.isCancelled {
                        self.cleanupTempFiles()
                        return
                    }
                    if let (item, tempURL) = await self.loadPickedItemOnMainActor(from: provider) {
                        if self.isCancelled || Task.isCancelled {
                            try? FileManager.default.removeItem(at: tempURL)
                            self.cleanupTempFiles()
                            return
                        }
                        self.createdTempURLs.append(tempURL)
                        items.append(item)
                    }
                }
                self.activeProgress = nil
                if self.isCancelled || Task.isCancelled {
                    self.cleanupTempFiles()
                    return
                }
                if items.isEmpty {
                    self.finish(NuxMediaPickResult(status: .unavailable, items: []))
                } else {
                    self.createdTempURLs.removeAll()
                    self.finish(NuxMediaPickResult(status: .selected, items: items))
                }
            }
        }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        if !isLoadingResults {
            finish(NuxMediaPickResult(status: .canceled, items: []))
        }
    }

    func finish(_ result: NuxMediaPickResult) {
        guard let continuation else { return }
        self.continuation = nil
        self.picker = nil
        self.loadTask = nil
        self.activeProgress = nil
        self.selfRetain = nil
        continuation.resume(returning: result)
    }

    private func cleanupTempFiles() {
        for url in createdTempURLs {
            try? FileManager.default.removeItem(at: url)
        }
        createdTempURLs.removeAll()
    }

    private func loadPickedItemOnMainActor(from provider: NSItemProvider) async -> (NuxPickedMediaItem, URL)? {
        if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
            return await loadFileItemOnMainActor(provider: provider, typeIdentifier: UTType.movie.identifier, kind: .video)
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            return await loadFileItemOnMainActor(provider: provider, typeIdentifier: UTType.image.identifier, kind: .image)
        }
        return nil
    }

    private func loadFileItemOnMainActor(
        provider: NSItemProvider,
        typeIdentifier: String,
        kind: NuxPickedMediaKind
    ) async -> (NuxPickedMediaItem, URL)? {
        await withCheckedContinuation { continuation in
            let progress = provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, _ in
                guard let url else {
                    continuation.resume(returning: nil)
                    return
                }
                let ext = url.pathExtension.isEmpty ? (kind == .video ? "mov" : "jpg") : url.pathExtension
                let dest = FileManager.default.temporaryDirectory
                    .appendingPathComponent("nux-picked-\(UUID().uuidString).\(ext)")
                do {
                    try FileManager.default.copyItem(at: url, to: dest)
                    var width = 0.0
                    var height = 0.0
                    if kind == .image, let image = UIImage(contentsOfFile: dest.path) {
                        width = Double(image.size.width * image.scale)
                        height = Double(image.size.height * image.scale)
                    }
                    let item = NuxPickedMediaItem(
                        uri: dest.absoluteString,
                        kind: kind,
                        width: width,
                        height: height
                    )
                    continuation.resume(returning: (item, dest))
                } catch {
                    continuation.resume(returning: nil)
                }
            }
            self.activeProgress = progress
        }
    }
}

@MainActor
private final class NuxContactPickerCoordinator: NSObject, CNContactPickerDelegate, UIAdaptivePresentationControllerDelegate {
    private weak var picker: CNContactPickerViewController?
    private var continuation: CheckedContinuation<NuxContactPickResult, Never>?
    private var selfRetain: NuxContactPickerCoordinator?

    init(
        picker: CNContactPickerViewController,
        continuation: CheckedContinuation<NuxContactPickResult, Never>
    ) {
        self.picker = picker
        self.continuation = continuation
        super.init()
        self.selfRetain = self
    }

    func cancel() {
        if let picker, picker.presentingViewController != nil {
            picker.dismiss(animated: false)
        }
        finish(NuxContactPickResult(status: .canceled))
    }

    nonisolated func contactPicker(_ picker: CNContactPickerViewController, didSelect contact: CNContact) {
        let name = CNContactFormatter.string(from: contact, style: .fullName)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let email = contact.emailAddresses.first?.value as String?
        let phone = contact.phoneNumbers.first?.value.stringValue
        let result = NuxContactPickResult(
            status: .selected,
            displayName: (name?.isEmpty == false) ? name : nil,
            email: email,
            phone: phone
        )
        Task { @MainActor in
            self.finish(result)
        }
    }

    nonisolated func contactPickerDidCancel(_ picker: CNContactPickerViewController) {
        Task { @MainActor in
            self.finish(NuxContactPickResult(status: .canceled))
        }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        finish(NuxContactPickResult(status: .canceled))
    }

    func finish(_ result: NuxContactPickResult) {
        guard let continuation else { return }
        self.continuation = nil
        self.picker = nil
        self.selfRetain = nil
        continuation.resume(returning: result)
    }
}
#endif
