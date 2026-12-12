import Foundation
@_spi(Testing) import Nuxie
import PrimerMachine
import PrimerMachineTestSupport
import UIKit

// FOR TESTS ONLY. This module exists only while the Nux machine's tests-only
// library is staged, and the runtime host app shows this screen for
// `--nuxie-nux-folder`.

/// An app built from the SDK with a Nux Experience runner: the SDK is set
/// up with a [`PrimerHost`] as its option, and its network is the bundled
/// `nux build` folders `--nuxie-nux-folder` names (`bytes/<name>`, several
/// split by commas, in the profile's order) as [`PrimerFolderNetwork`] serves
/// them: the SDK fetches a profile that lists them and hands them to the
/// host through its profile channel, and the host fetches the plan, the
/// views and each drawn file from there and checks them against the
/// profile. The app then triggers the event `--nuxie-nux-event` names
/// through the SDK, as an app does, every half second until a page is up,
/// since an event from before an Experience opened starts nothing.
public final class NuxiePrimerHostViewController: UIViewController {
    private let host = PrimerHost()
    private var sending: Timer?

    override public func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let label = UILabel()
        label.text = "An app with Nux Experiences"
        label.accessibilityIdentifier = "nuxie-nux-host"
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }

    override public func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard sending == nil else { return }
        let arguments = ProcessInfo.processInfo.arguments
        let folders = Self.value(after: "--nuxie-nux-folder", in: arguments)?.split(separator: ",").map(String.init) ?? []
        let event = Self.value(after: "--nuxie-nux-event", in: arguments) ?? "opened"
        guard let manifest = Bundle.main.url(forResource: "manifest", withExtension: "json",
                                             subdirectory: "bytes/\(folders.first ?? "")") else {
            preconditionFailure("bytes/\(folders.first ?? "") is not in the app bundle")
        }
        do {
            try PrimerFolderNetwork.serve(folders, under: manifest.deletingLastPathComponent().deletingLastPathComponent())
        } catch {
            preconditionFailure("the folders \(folders) are not publications: \(error)")
        }
        setUpSDK()
        sending = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.presentedViewController == nil else {
                    self?.sending?.invalidate()
                    return
                }
                NuxieSDK.shared.trigger(event)
            }
        }
    }

    /// The SDK, with the host as its Nux Experience runner, reaching only the
    /// folders' network.
    private func setUpSDK() {
        let sessions = URLSessionConfiguration.ephemeral
        sessions.protocolClasses = [PrimerFolderNetwork.self]
        let configuration = NuxieConfiguration(apiKey: "nux-folder")
        configuration.environment = .development
        configuration.testingOverrides.apiEndpoint = PrimerFolderNetwork.apiEndpoint
        configuration.testingOverrides.urlSession = URLSession(configuration: sessions)
        configuration.testingOverrides.customStoragePath = FileManager.default.temporaryDirectory
            .appendingPathComponent("nux-folder/\(UUID().uuidString)", isDirectory: true)
        configuration.nuxExperiences = host
        do {
            try NuxieSDK.shared.setup(with: configuration)
        } catch {
            preconditionFailure("the SDK did not set up for --nuxie-nux-folder: \(error)")
        }
    }

    private static func value(after flag: String, in arguments: [String]) -> String? {
        guard let at = arguments.firstIndex(of: flag), arguments.indices.contains(at + 1) else { return nil }
        return arguments[at + 1]
    }
}
