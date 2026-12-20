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
        var items: [Any] = []
        if let text, !text.isEmpty { items.append(text) }
        if let url { items.append(url) }
        if items.isEmpty, let title, !title.isEmpty { items.append(title) }
        guard !items.isEmpty else {
            return NuxShareResult(status: .unavailable, activity: nil)
        }
        return await withCheckedContinuation { continuation in
            Task { @MainActor in
                guard let presenter = self.resolveTopPresenter() else {
                    continuation.resume(returning: NuxShareResult(status: .unavailable, activity: nil))
                    return
                }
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
                var resumed = false
                activityVC.completionWithItemsHandler = { activityType, completed, _, _ in
                    guard !resumed else { return }
                    resumed = true
                    if completed {
                        continuation.resume(returning: NuxShareResult(status: .shared, activity: activityType?.rawValue))
                    } else {
                        continuation.resume(returning: NuxShareResult(status: .canceled, activity: nil))
                    }
                }
                presenter.present(activityVC, animated: true)
            }
        }
        #else
        return NuxShareResult(status: .unavailable, activity: nil)
        #endif
    }

    public func pickMedia(kind: NuxMediaPickKind, limit: Int) async -> NuxMediaPickResult {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        return await withCheckedContinuation { continuation in
            Task { @MainActor in
                guard let presenter = self.resolveTopPresenter() else {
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
                let coordinator = NuxPhotoPickerCoordinator(continuation: continuation)
                picker.delegate = coordinator
                picker.presentationController?.delegate = coordinator
                presenter.present(picker, animated: true)
            }
        }
        #else
        return NuxMediaPickResult(status: .unavailable, items: [])
        #endif
    }

    public func pickContact() async -> NuxContactPickResult {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        return await withCheckedContinuation { continuation in
            Task { @MainActor in
                guard let presenter = self.resolveTopPresenter() else {
                    continuation.resume(returning: NuxContactPickResult(status: .unavailable))
                    return
                }
                let picker = CNContactPickerViewController()
                let coordinator = NuxContactPickerCoordinator(continuation: continuation)
                picker.delegate = coordinator
                picker.presentationController?.delegate = coordinator
                presenter.present(picker, animated: true)
            }
        }
        #else
        return NuxContactPickResult(status: .unavailable)
        #endif
    }

    #if os(iOS) && !targetEnvironment(macCatalyst)
    @MainActor
    private func resolveTopPresenter() -> UIViewController? {
        let root: UIViewController?
        if let scene = windowSceneProvider?() {
            root = (scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first)?.rootViewController
        } else {
            root = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .compactMap { $0.windows.first(where: \.isKeyWindow) ?? $0.windows.first }
                .first?
                .rootViewController
        }
        var current = root
        while let next = current?.presentedViewController {
            current = next
        }
        return current
    }
    #endif
}

#if os(iOS) && !targetEnvironment(macCatalyst)
@MainActor
private final class NuxPhotoPickerCoordinator: NSObject, PHPickerViewControllerDelegate, UIAdaptivePresentationControllerDelegate {
    private var continuation: CheckedContinuation<NuxMediaPickResult, Never>?
    private var selfRetain: NuxPhotoPickerCoordinator?

    init(continuation: CheckedContinuation<NuxMediaPickResult, Never>) {
        self.continuation = continuation
        super.init()
        self.selfRetain = self
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard !results.isEmpty else {
            finish(NuxMediaPickResult(status: .canceled, items: []))
            return
        }
        let providers = results.map(\.itemProvider)
        Task {
            var items: [NuxPickedMediaItem] = []
            for provider in providers {
                if let item = await Self.loadPickedItem(from: provider) {
                    items.append(item)
                }
            }
            await MainActor.run {
                if items.isEmpty {
                    self.finish(NuxMediaPickResult(status: .canceled, items: []))
                } else {
                    self.finish(NuxMediaPickResult(status: .selected, items: items))
                }
            }
        }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        finish(NuxMediaPickResult(status: .canceled, items: []))
    }

    private func finish(_ result: NuxMediaPickResult) {
        guard let continuation else { return }
        self.continuation = nil
        self.selfRetain = nil
        continuation.resume(returning: result)
    }

    private nonisolated static func loadPickedItem(from provider: NSItemProvider) async -> NuxPickedMediaItem? {
        if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
            return await loadFileItem(provider: provider, typeIdentifier: UTType.movie.identifier, kind: .video)
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            return await loadFileItem(provider: provider, typeIdentifier: UTType.image.identifier, kind: .image)
        }
        return nil
    }

    private nonisolated static func loadFileItem(
        provider: NSItemProvider,
        typeIdentifier: String,
        kind: NuxPickedMediaKind
    ) async -> NuxPickedMediaItem? {
        await withCheckedContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, _ in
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
                    continuation.resume(returning: NuxPickedMediaItem(
                        uri: dest.absoluteString,
                        kind: kind,
                        width: width,
                        height: height
                    ))
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

@MainActor
private final class NuxContactPickerCoordinator: NSObject, CNContactPickerDelegate, UIAdaptivePresentationControllerDelegate {
    private var continuation: CheckedContinuation<NuxContactPickResult, Never>?
    private var selfRetain: NuxContactPickerCoordinator?

    init(continuation: CheckedContinuation<NuxContactPickResult, Never>) {
        self.continuation = continuation
        super.init()
        self.selfRetain = self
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

    private func finish(_ result: NuxContactPickResult) {
        guard let continuation else { return }
        self.continuation = nil
        self.selfRetain = nil
        continuation.resume(returning: result)
    }
}
#endif
