import Foundation
@_spi(Testing) import Nuxie
import NuxieMachine
import NuxieMachineTestSupport
import UIKit

// FOR TESTS ONLY. This module exists only while the Nux machine's tests-only
// library is staged, and the runtime host app shows this screen for
// `--nuxie-nux-folder`.

/// An app built from the SDK with a Nux Experience runner: the SDK is set
/// up with a [`NuxHost`] as its option, and the publications a profile would
/// list are the bundled `nux build` folders `--nuxie-nux-folder` names
/// (`bytes/<name>`, several split by commas, in the profile's order),
/// handed to the host as an admitted profile would hand them. The plan,
/// the views and each drawn file are fetched through a `file:` base and
/// checked against the manifest; everything after the manifest is the
/// product path. The app then triggers the event `--nuxie-nux-event` names
/// through the SDK, as an app does, every half second until a page is up,
/// since an event from before an Experience opened starts nothing.
///
/// The SDK reaches no network and runs nothing in the background: the
/// profile is the folders, not one the SDK fetched.
public final class NuxieNuxHostViewController: UIViewController {
    private let host = NuxHost()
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
        setUpSDK()
        do {
            guard let manifest = Bundle.main.url(forResource: "manifest", withExtension: "json",
                                                 subdirectory: "bytes/\(folders.first ?? "")") else {
                preconditionFailure("bytes/\(folders.first ?? "") is not in the app bundle")
            }
            let base = manifest.deletingLastPathComponent().deletingLastPathComponent()
            let publications = try NuxFixture.publications(folders, under: base)
            let host = host
            // The folders stand in for the profile: numbered above any
            // admission the SDK's own profile channel makes, so nothing it
            // hands the host replaces them.
            Task { await host.profile(publications, assetBase: base, admission: .max) }
        } catch {
            preconditionFailure("the folders \(folders) are not publications: \(error)")
        }
        sending = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.presentedViewController == nil else {
                    timer.invalidate()
                    return
                }
                NuxieSDK.shared.trigger(event)
            }
        }
    }

    /// The SDK, with the host as its Nux Experience runner, reaching no network.
    private func setUpSDK() {
        let sessions = URLSessionConfiguration.ephemeral
        sessions.protocolClasses = [NoNetwork.self]
        let configuration = NuxieConfiguration(apiKey: "nux-folder")
        configuration.environment = .development
        configuration.testingOverrides.apiEndpoint = URL(string: "https://nux.sdk-fixtures.nuxie.test")
        configuration.testingOverrides.urlSession = URLSession(configuration: sessions)
        configuration.testingOverrides.suppressBackgroundWork = true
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
