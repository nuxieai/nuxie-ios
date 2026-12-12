import Foundation
import PrimerMachine
import PrimerMachineTestSupport
import UIKit

// FOR TESTS ONLY. This module exists only while the Nux machine's library is
// staged, and the runtime host app shows this screen for
// `--nuxie-machine-counter`.

/// A plain app screen that opens a small counter drawn from its Nux alone.
/// "Open the counter" starts a record with the event `opened`, and the
/// machine's `present` row opens the counter as a cover. The edge draws
/// the plan's own compiled view, and the machine writes it from inside the
/// engine's step. One line says what the record holds.
///
/// UIKit's safe-area insets for the screen are shown to a UI test as
/// `nuxie-machine-safe-area`, from a window above the cover that takes no
/// touches ([`PrimerMachineSafeAreaWindow`]), so the counter's place can be
/// checked against them.
@MainActor
public final class PrimerMachineCounterHostViewController: UIViewController {
    private let titleLabel = UILabel()
    private let bodyLabel = UILabel()
    private let openButton = UIButton(configuration: .filled())
    private let recordLabel = UILabel()
    private var presenter: PrimerMachineSheetPresenter?
    private var safeArea: PrimerMachineSafeAreaWindow?

    public init() {
        super.init(nibName: nil, bundle: nil)
        title = "Tally"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        titleLabel.text = "Counter"
        titleLabel.font = .preferredFont(forTextStyle: .largeTitle)
        titleLabel.adjustsFontForContentSizeCategory = true
        bodyLabel.text = "The counter opens over this screen. Its view comes from its Nux source, compiled on this phone."
        bodyLabel.font = .preferredFont(forTextStyle: .body)
        bodyLabel.textColor = .secondaryLabel
        bodyLabel.numberOfLines = 0

        openButton.configuration?.title = "Open the counter"
        openButton.configuration?.cornerStyle = .large
        openButton.configuration?.buttonSize = .large
        openButton.accessibilityIdentifier = "nuxie-machine-open-counter"
        openButton.addAction(UIAction { [weak self] _ in self?.openCounter() }, for: .primaryActionTriggered)

        recordLabel.font = .preferredFont(forTextStyle: .footnote)
        recordLabel.textColor = .secondaryLabel
        recordLabel.numberOfLines = 0
        recordLabel.accessibilityIdentifier = "nuxie-machine-record"
        show(PrimerMachineSheetStatus(plan: nil, record: .notStarted))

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

    override public func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        if safeArea == nil, let scene = view.window?.windowScene {
            safeArea = PrimerMachineSafeAreaWindow(windowScene: scene)
        }
    }

    private func openCounter() {
        guard presenter == nil else { return }
        openButton.isEnabled = false
        let presenter = PrimerMachineSheetPresenter(host: self) { [weak self] status in self?.show(status) }
        self.presenter = presenter
        Task { @MainActor [weak self] in
            do {
                let plan = try PrimerMachineCounterFixture.load(from: .main)
                let folder = try PrimerMachineFolder(named: PrimerMachineCounterFixture.folder, in: .main)
                await presenter.start(plan: plan, store: PrimerMachineStandInStore(), bytes: folder.bytes,
                                      event: "opened")
            } catch {
                self?.recordLabel.text = "Record: the fixture did not load (\(error))"
            }
        }
    }

    private func show(_ status: PrimerMachineSheetStatus) {
        recordLabel.text = "Record: " + PrimerMachineSheetPresenter.describe(status.record)
    }
}

/// The counter as the staged host app bundles it under `views-slice-1/`:
/// its two program files, the plan's header, and the rows of the folder's
/// other files. The same files the machine's simulator suite uses. The
/// bundled `main.test.pr` is there for provenance only; `load` names the
/// program files, so it is never loaded.
enum PrimerMachineCounterFixture {
    /// The folder in the app bundle.
    static let folder = "views-slice-1"

    private struct Provenance: Decodable {
        struct Plan: Decodable {
            let root: String
            let app: String
            let experience: String
            let version: UInt32
        }
        let plan: Plan
    }

    struct Missing: Error, CustomStringConvertible {
        let name: String
        var description: String { "views-slice-1/\(name) is not in the app bundle" }
    }

    static func load(from bundle: Bundle) throws -> PrimerMachinePlanSource {
        func data(_ name: String) throws -> Data {
            let parts = name.split(separator: ".", maxSplits: 1).map(String.init)
            guard let url = bundle.url(forResource: parts[0], withExtension: parts[1],
                                       subdirectory: folder) else { throw Missing(name: name) }
            return try Data(contentsOf: url)
        }
        let provenance = try JSONDecoder().decode(Provenance.self, from: data("provenance.json"))
        let files = try ["main.pr", "counter.pr"].map {
            PrimerMachineSourceFile(path: $0, text: String(decoding: try data($0), as: UTF8.self))
        }
        let found = try PrimerMachineFolder(named: folder, in: bundle)
        return PrimerMachinePlanSource(files: files, assets: try found.assets(), drawings: try found.drawings(),
                                      root: provenance.plan.root,
                                      app: provenance.plan.app, experience: provenance.plan.experience,
                                      version: provenance.plan.version)
    }
}
