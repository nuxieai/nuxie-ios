@_spi(Testing) import Nuxie
import CoreText
import NuxieRuntime
import SwiftUI
import UIKit
#if canImport(NuxieMachineHost)
import NuxieMachineHost
#endif

@main
struct NuxieExperienceRuntimeHostApp: App {
    var body: some Scene {
        WindowGroup {
            ExperienceRuntimeHostView()
                .ignoresSafeArea()
                // A link the app opens (the `nuxie-machine-host` scheme) goes
                // to the Experience on screen first, as an app hands its
                // links to the SDK. This host routes no link itself. The app
                // has one scene (its Info.plist turns multiple scenes off),
                // and that scene claims every link, so a link reaches the
                // scene already showing the Experience, not a new one.
                .onOpenURL { url in _ = NuxieSDK.shared.navigate(to: url) }
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        }
    }
}

private struct ExperienceRuntimeHostView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        #if canImport(NuxieMachineHost)
        // Present only in the build with the Nux machine's library staged.
        if ProcessInfo.processInfo.arguments.contains("--nuxie-machine-paywall") {
            if ProcessInfo.processInfo.arguments.contains("--nuxie-machine-navigate") {
                MachineLinksSDK.setUp()
            }
            return UINavigationController(rootViewController: NuxieMachineHostViewController())
        }
        if ProcessInfo.processInfo.arguments.contains("--nuxie-machine-counter") {
            return UINavigationController(rootViewController: NuxieMachineCounterHostViewController())
        }
        if ProcessInfo.processInfo.arguments.contains("--nuxie-machine-gallery") {
            return UINavigationController(rootViewController: NuxieMachineGalleryHostViewController())
        }
        if ProcessInfo.processInfo.arguments.contains("--nuxie-nux-folder") {
            return UINavigationController(rootViewController: NuxieNuxHostViewController())
        }
        if ProcessInfo.processInfo.arguments.contains("--nuxie-nux-ingest") {
            return UINavigationController(rootViewController: NuxieNuxIngestHostViewController())
        }
        #endif
        if ProcessInfo.processInfo.arguments.contains("--nuxie-accessibility-qualification")
            || ProcessInfo.processInfo.arguments.contains("--nuxie-sheets-qualification") {
            return UINavigationController(rootViewController: AccessibilityJourneyHostViewController())
        }
        let configuration = ExperienceRuntimeHostConfiguration.current()
        let list = ExperienceRuntimeFixtureListViewController(configuration: configuration)
        let navigation = UINavigationController(rootViewController: list)
        navigation.navigationBar.prefersLargeTitles = true
        // A capture run addresses one presentation state directly, so skip
        // straight to the browser that knows how to present it.
        if ProcessInfo.processInfo.arguments.contains("--nuxie-presentation-state") {
            navigation.pushViewController(
                PresentationStatesBrowserViewController(),
                animated: false
            )
        }
        return navigation
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
}

#if canImport(NuxieMachineHost)
/// The SDK set up for `--nuxie-machine-navigate`, so a link the app opens
/// reaches the machine's Experience on screen through
/// `NuxieSDK.navigate(to:)`. It reaches no network and runs nothing in the
/// background: the Experience is the machine's, started by the host's
/// screen, not one the SDK fetched.
private enum MachineLinksSDK {
    @MainActor
    static func setUp() {
        let sessions = URLSessionConfiguration.ephemeral
        sessions.protocolClasses = [NoNetwork.self]
        let configuration = NuxieConfiguration(apiKey: "machine-navigate")
        configuration.environment = .development
        configuration.testingOverrides.apiEndpoint = URL(string: "https://machine.sdk-fixtures.nuxie.test")
        configuration.testingOverrides.urlSession = URLSession(configuration: sessions)
        configuration.testingOverrides.suppressBackgroundWork = true
        configuration.testingOverrides.customStoragePath = FileManager.default.temporaryDirectory
            .appendingPathComponent("machine-navigate/\(UUID().uuidString)", isDirectory: true)
        do {
            try NuxieSDK.shared.setup(with: configuration)
        } catch {
            preconditionFailure("the SDK did not set up for --nuxie-machine-navigate: \(error)")
        }
    }

    /// Answers every request with no connection.
    private final class NoNetwork: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
        override func stopLoading() {}
    }
}
#endif

private struct ExperienceRuntimeHostConfiguration {
    let fixtureNames: [String]
    let initialScreenID: String?
    let initialNavigationStack: [String]
    let hideNavigation: Bool
    let presentationDiagnosticsEnabled: Bool

    static func current() -> Self {
        let availableFixtureNames = loadFixtureIndex().fixtures.map(\.id)
        let listed = argument(named: "--nuxie-fixtures").map {
            $0.split(separator: ",").map(String.init).filter { !$0.isEmpty }
        }
        let selected = argument(named: "--nuxie-fixture")
        let requestedFixtureNames: [String]
        if let listed, !listed.isEmpty {
            requestedFixtureNames = listed
        } else if let selected {
            requestedFixtureNames = [selected]
        } else {
            requestedFixtureNames = availableFixtureNames
        }
        precondition(
            requestedFixtureNames.allSatisfy(availableFixtureNames.contains),
            "Requested fixture is absent from fixture-index.json"
        )
        return Self(
            fixtureNames: requestedFixtureNames,
            initialScreenID: argument(named: "--nuxie-initial-screen"),
            initialNavigationStack: argument(named: "--nuxie-initial-navigation-stack")
                .map { $0.split(separator: ",").map(String.init) } ?? [],
            hideNavigation: ProcessInfo.processInfo.arguments.contains("--nuxie-hide-navigation"),
            presentationDiagnosticsEnabled: ProcessInfo.processInfo.arguments.contains(
                "--nuxie-presentation-diagnostics"
            )
        )
    }

    private static func loadFixtureIndex() -> ExperienceRuntimeFixtureIndex {
        let candidates = [
            Bundle.main.url(
                forResource: "fixture-index",
                withExtension: "json",
                subdirectory: "Fixtures"
            ),
            Bundle.main.resourceURL?
                .appendingPathComponent("Fixtures", isDirectory: true)
                .appendingPathComponent("fixture-index.json"),
        ].compactMap { $0 }
        guard let url = candidates.first(where: {
            FileManager.default.fileExists(atPath: $0.path)
        }) else {
            preconditionFailure("fixture-index.json is missing from the host bundle")
        }
        do {
            let index = try JSONDecoder().decode(
                ExperienceRuntimeFixtureIndex.self,
                from: Data(contentsOf: url)
            )
            precondition(
                index.schemaVersion == "nuxie-sdk-releases.v1",
                "Unsupported SDK fixture index"
            )
            return index
        } catch {
            preconditionFailure("Invalid fixture-index.json: \(error)")
        }
    }

    private static func argument(named name: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: name),
              arguments.indices.contains(index + 1) else {
            return nil
        }
        return arguments[index + 1]
    }
}

private struct ExperienceRuntimeFixtureIndex: Decodable {
    struct Fixture: Decodable {
        let id: String
    }

    let schemaVersion: String
    let fixtures: [Fixture]
}

private final class ExperienceRuntimeFixtureListViewController: UITableViewController {
    private let configuration: ExperienceRuntimeHostConfiguration

    init(configuration: ExperienceRuntimeHostConfiguration) {
        self.configuration = configuration
        super.init(style: .insetGrouped)
        title = "SDK release fixtures"
        navigationItem.largeTitleDisplayMode = .always
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.accessibilityIdentifier = "nuxie-fixture-list"
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "fixture")
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 2 }

    override func tableView(
        _ tableView: UITableView,
        titleForHeaderInSection section: Int
    ) -> String? {
        section == 0 ? "Renderer fixtures" : "Presentation review"
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? configuration.fixtureNames.count : 1
    }

    override func tableView(
        _ tableView: UITableView,
        cellForRowAt indexPath: IndexPath
    ) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "fixture", for: indexPath)
        var content = cell.defaultContentConfiguration()
        if indexPath.section == 0 {
            let name = configuration.fixtureNames[indexPath.row]
            content.text = name
            content.secondaryText = "signed descriptor release"
            cell.accessibilityIdentifier = "nuxie-fixture-\(name)"
        } else {
            content.text = "Presentation states"
            content.secondaryText = "Every mode under cold, slow, offline, and warm"
            cell.accessibilityIdentifier = "nuxie-presentation-states"
        }
        cell.contentConfiguration = content
        cell.accessoryType = .disclosureIndicator
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let destination: UIViewController = indexPath.section == 0
            ? ExperienceRuntimeHostRootViewController(
                fixtureName: configuration.fixtureNames[indexPath.row],
                configuration: configuration
            )
            : PresentationStatesBrowserViewController()
        navigationController?.pushViewController(destination, animated: true)
    }
}

private final class ExperienceRuntimeHostRootViewController: UIViewController {
    private let fixtureName: String
    private let configuration: ExperienceRuntimeHostConfiguration
    private let fixtureLabel = UILabel()
    private let statusLabel = UILabel()
    private let safeAreaProbe = UILabel()
    private let fontFallbackProbe = UILabel()
    private var fontSelections: [UInt32: String] = [:]

    init(fixtureName: String, configuration: ExperienceRuntimeHostConfiguration) {
        self.fixtureName = fixtureName
        self.configuration = configuration
        super.init(nibName: nil, bundle: nil)
        title = fixtureName
        navigationItem.largeTitleDisplayMode = .never
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        installProbe(fixtureLabel, identifier: "nuxie-current-fixture", value: fixtureName)
        installProbe(statusLabel, identifier: "nuxie-runtime-status", value: "loading:\(fixtureName)")
        installProbe(safeAreaProbe, identifier: "nuxie-safe-area-probe", value: "")
        if ProcessInfo.processInfo.arguments.contains("--nuxie-font-fallback-oracle") {
            installProbe(fontFallbackProbe, identifier: "nuxie-font-fallback-oracle", value: "")
            ExperienceRuntimeFontFallbackProvider.observeSelections { [weak self] scalar, name in
                // Compare the actual hook answer with a separate CoreText query.
                guard let unicode = Unicode.Scalar(scalar),
                      let base = CTFontCreateUIFontForLanguage(.system, 20, nil) else { return }
                let text = String(unicode) as CFString
                let expected = CTFontCreateForStringWithLanguage(base, text,
                    CFRange(location: 0, length: CFStringGetLength(text)), nil)
                let matches = name == CTFontCopyPostScriptName(expected) as String
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.fontSelections[scalar] = String(format: "%04X", scalar) + "=" + name + (matches ? ":match" : ":wrong")
                    self.setProbe(self.fontFallbackProbe, value: self.fontSelections.sorted { $0.key < $1.key }
                        .map(\.value).joined(separator: ";"))
                }
            }
        }
        loadFixture()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if configuration.hideNavigation {
            navigationController?.setNavigationBarHidden(true, animated: false)
        }
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        updateSafeAreaProbe()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateSafeAreaProbe()
    }

    private func loadFixture() {
        do {
            guard let resourceURL = Bundle.main.resourceURL else {
                throw ExperienceRuntimeHostError.missingResourceRoot
            }
            let fixtureURL = resourceURL
                .appendingPathComponent("Fixtures", isDirectory: true)
                .appendingPathComponent(fixtureName, isDirectory: true)
            guard FileManager.default.fileExists(
                atPath: fixtureURL.appendingPathComponent("profile.json").path
            ) else {
                throw ExperienceRuntimeHostError.missingFixture(fixtureName)
            }
            let cacheRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("nuxie-experience-runtime-host", isDirectory: true)
                .appendingPathComponent(fixtureName, isDirectory: true)
            let child = try JourneyFixtureHost.makeViewController(
                fixtureBaseURL: fixtureURL,
                cacheRootURL: cacheRoot,
                initialScreenID: configuration.initialScreenID,
                initialNavigationStack: configuration.initialNavigationStack,
                presentationDiagnosticsEnabled: configuration.presentationDiagnosticsEnabled,
                statusObserver: { [weak self] status in
                    self?.setProbe(self?.statusLabel, value: "\(status):\(self?.fixtureName ?? "")")
                }
            )
            addChild(child)
            child.view.translatesAutoresizingMaskIntoConstraints = false
            view.insertSubview(child.view, at: 0)
            NSLayoutConstraint.activate([
                child.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                child.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                child.view.topAnchor.constraint(equalTo: ProcessInfo.processInfo.arguments.contains("--nuxie-keyboard-qualification")
                    ? view.safeAreaLayoutGuide.topAnchor : view.topAnchor),
                child.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            ])
            child.didMove(toParent: self)
        } catch {
            view.accessibilityIdentifier = "nuxie-experience-host-error"
            setProbe(fixtureLabel, value: "error:\(fixtureName)")
            setProbe(statusLabel, value: "error:\(error.localizedDescription)")
        }
    }

    private func installProbe(_ label: UILabel, identifier: String, value: String) {
        label.accessibilityIdentifier = identifier
        label.isAccessibilityElement = true
        label.textColor = .clear
        label.font = .systemFont(ofSize: 1)
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            label.topAnchor.constraint(equalTo: view.topAnchor),
            label.widthAnchor.constraint(equalToConstant: 1),
            label.heightAnchor.constraint(equalToConstant: 1)
        ])
        setProbe(label, value: value)
    }

    private func setProbe(_ label: UILabel?, value: String) {
        label?.text = value
        label?.accessibilityLabel = value
    }

    private func updateSafeAreaProbe() {
        let insets = view.safeAreaInsets
        let size = view.bounds.size
        setProbe(
            safeAreaProbe,
            value: String(
                format: "t:%.1f l:%.1f b:%.1f r:%.1f w:%.1f h:%.1f",
                insets.top, insets.left, insets.bottom, insets.right,
                size.width, size.height
            )
        )
    }
}

private enum ExperienceRuntimeHostError: LocalizedError {
    case missingResourceRoot
    case missingFixture(String)

    var errorDescription: String? {
        switch self {
        case .missingResourceRoot:
            "Experience runtime host could not resolve Bundle.main.resourceURL"
        case .missingFixture(let fixture):
            "Signed Journey release fixture is missing: \(fixture)"
        }
    }
}
