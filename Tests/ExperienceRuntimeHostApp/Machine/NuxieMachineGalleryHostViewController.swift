import Foundation
import NuxieMachine
import NuxieMachineTestSupport
import UIKit

// FOR TESTS ONLY. This module exists only while the Nux machine's library is
// staged, and the runtime host app shows this screen for
// `--nuxie-machine-gallery`.

/// A plain app screen that opens today's picture as a sheet. "Open the
/// gallery" starts a record with the event `opened`, and the machine opens
/// the `views-today` page, which presents itself as a sheet whose swipe
/// closes it ([`NuxieMachineGalleryFixture`]). One line says what the
/// record holds.
///
/// With `--nuxie-machine-files-never-come` the bytes of the page's picture
/// and font never come ([`NuxieMachineUnansweredBytes`]), so the sheet
/// waits on its loading screen; otherwise they are read from the bundled
/// folder.
@MainActor
public final class NuxieMachineGalleryHostViewController: UIViewController {
    private let titleLabel = UILabel()
    private let bodyLabel = UILabel()
    private let openButton = UIButton(configuration: .filled())
    private let recordLabel = UILabel()
    private var presenter: NuxieMachineSheetPresenter?

    /// Whether the picture's bytes never come.
    private static var filesNeverCome: Bool {
        ProcessInfo.processInfo.arguments.contains("--nuxie-machine-files-never-come")
    }

    public init() {
        super.init(nibName: nil, bundle: nil)
        title = "Gallery"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        titleLabel.text = "Today's picture"
        titleLabel.font = .preferredFont(forTextStyle: .largeTitle)
        titleLabel.adjustsFontForContentSizeCategory = true
        bodyLabel.text = "The gallery opens over this screen as a sheet."
        bodyLabel.font = .preferredFont(forTextStyle: .body)
        bodyLabel.textColor = .secondaryLabel
        bodyLabel.numberOfLines = 0

        openButton.configuration?.title = "Open the gallery"
        openButton.configuration?.cornerStyle = .large
        openButton.configuration?.buttonSize = .large
        openButton.accessibilityIdentifier = "nuxie-machine-open-gallery"
        openButton.addAction(UIAction { [weak self] _ in self?.openGallery() }, for: .primaryActionTriggered)

        recordLabel.font = .preferredFont(forTextStyle: .footnote)
        recordLabel.textColor = .secondaryLabel
        recordLabel.numberOfLines = 0
        recordLabel.accessibilityIdentifier = "nuxie-machine-record"
        show(NuxieMachineSheetStatus(plan: nil, record: .notStarted))

        let stack = UIStackView(arrangedSubviews: [titleLabel, bodyLabel, openButton, recordLabel])
        stack.axis = .vertical
        stack.spacing = 16
        stack.setCustomSpacing(32, after: bodyLabel)
        stack.setCustomSpacing(28, after: openButton)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let margins = view.layoutMarginsGuide
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
        ])
    }

    private func openGallery() {
        guard presenter == nil else { return }
        openButton.isEnabled = false
        let presenter = NuxieMachineSheetPresenter(host: self) { [weak self] status in self?.show(status) }
        self.presenter = presenter
        Task { @MainActor [weak self] in
            do {
                let plan = try NuxieMachineGalleryFixture.load(from: .main)
                let folder = try NuxieMachineFolder(named: NuxieMachineGalleryFixture.folder, in: .main)
                let bytes: any NuxieMachineByteSource
                if Self.filesNeverCome {
                    bytes = NuxieMachineUnansweredBytes()
                } else {
                    bytes = folder.bytes
                }
                await presenter.start(plan: plan, store: NuxieMachineStandInStore(), bytes: bytes, event: "opened")
            } catch {
                self?.recordLabel.text = "Record: the fixture did not load (\(error))"
            }
        }
    }

    private func show(_ status: NuxieMachineSheetStatus) {
        recordLabel.text = "Record: " + NuxieMachineSheetPresenter.describe(status.record)
    }
}

/// A byte source that never answers: each ask waits until the edge stops
/// asking, as a phone whose request never comes back.
struct NuxieMachineUnansweredBytes: NuxieMachineByteSource {
    func bytes(for path: String) async throws -> Data {
        while true {
            try await Task.sleep(nanoseconds: 3_600_000_000_000)
        }
    }
}

/// Today's picture as the staged host app bundles it under `views-today/`:
/// its two program files as they are, the rows of the picture and the font
/// it shows, and the two drawings its symbols name. The same files the
/// machine's simulator suite uses. The folder's other files (its tests, the
/// script that draws the picture, the font's license, its provenance) are
/// not handed in.
enum NuxieMachineGalleryFixture {
    /// The folder in the app bundle.
    static let folder = "views-today"

    /// The program files, in the order they are handed in.
    static let sources = ["main.nux", "today.nux"]

    struct Missing: Error, CustomStringConvertible {
        let what: String
        var description: String { "views-today: \(what)" }
    }

    static func load(from bundle: Bundle) throws -> NuxieMachinePlanSource {
        let files = try sources.map { path in
            let name = (path as NSString).deletingPathExtension
            guard let url = bundle.url(forResource: name, withExtension: "nux", subdirectory: folder)
            else { throw Missing(what: "\(path) is not in the app bundle") }
            return NuxieMachineSourceFile(path: path, text: String(decoding: try Data(contentsOf: url), as: UTF8.self))
        }
        let contents = try NuxieMachineFolder(named: folder, in: bundle)
        let shown = try contents.assets().filter { $0.kind != .other }
        return NuxieMachinePlanSource(files: files, assets: shown, drawings: try contents.drawings(), root: "main",
                                      app: "app", experience: "today", version: 1)
    }
}
