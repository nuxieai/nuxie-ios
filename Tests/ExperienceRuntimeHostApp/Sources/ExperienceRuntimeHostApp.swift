@_spi(Testing) import Nuxie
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
                .onOpenURL { url in _ = NuxieSDK.shared.navigate(to: url) }
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        }
    }
}

private struct ExperienceRuntimeHostView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        #if canImport(NuxieMachineHost)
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
        let controller = UIViewController()
        controller.view.backgroundColor = .systemBackground
        return UINavigationController(rootViewController: controller)
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
}

#if canImport(NuxieMachineHost)
private enum MachineLinksSDK {
    @MainActor
    static func setUp() {
        let sessions = URLSessionConfiguration.ephemeral
        sessions.protocolClasses = [NoNetwork.self]
        let configuration = NuxieConfiguration(apiKey: "pk_test_machine_navigate")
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
