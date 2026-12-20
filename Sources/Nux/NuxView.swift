#if os(iOS) && !targetEnvironment(macCatalyst) && canImport(SwiftUI)
import Foundation
import SwiftUI
import UIKit

/// Declarative SwiftUI view embedding a standalone Nux experience inline inside
/// its layout bounds with reactive `resources`, custom `(library, name)` extern
/// hooks, built-in `nux/app` & `nux/store` adapters, and zero Nuxie Cloud dependency.
public struct NuxView: View {
    private enum BundleSource {
        case descriptor(NuxBundle)
        case loaded(NuxLoadedBundle)

        var identityKey: String {
            switch self {
            case .descriptor(let bundle):
                return Self.describeBundle(bundle)
            case .loaded(let loaded):
                return "loaded:\(loaded.manifestSha256):\(Self.describeTrust(loaded.trustPolicy))"
            }
        }

        private static func describeBundle(_ bundle: NuxBundle) -> String {
            switch bundle {
            case .appBundle(let name, let bundleURL):
                return "app:\(name)|\(bundleURL.standardizedFileURL.path)"
            case .localDirectory(let url, let trust):
                return "dir:\(url.standardizedFileURL.path)|\(describeTrust(trust))"
            case .archive(let url, let trust):
                return "arch:\(url.standardizedFileURL.path)|\(describeTrust(trust))"
            case .remote(let url, let trust, let cache):
                return "remote:\(url.absoluteString)|\(describeTrust(trust))|\(describeCache(cache))"
            }
        }

        private static func describeTrust(_ trust: NuxTrustPolicy) -> String {
            switch trust {
            case .appBundle:
                return "appBundle"
            case .development:
                return "development"
            case .unsignedRemoteUnsafe(let allowHostExterns):
                return "unsigned:\(allowHostExterns)"
            case .signed(let publicKeys, let bundleId, let minimumVersion, let enforceExpiration, let clockSkewTolerance, let antiRollback):
                let keys = publicKeys
                    .map { "\($0.id ?? ""):\($0.fingerprintSha256)" }
                    .joined(separator: ",")
                let rb = antiRollback.map {
                    "\($0.trustDomain ?? ""):\($0.storageURL?.standardizedFileURL.path ?? "")"
                } ?? ""
                return "signed:[\(keys)]|\(bundleId ?? "")|\(minimumVersion.map(String.init) ?? "")|\(enforceExpiration)|\(clockSkewTolerance)|\(rb)"
            }
        }

        private static func describeCache(_ cache: NuxCachePolicy) -> String {
            switch cache {
            case .cacheFirstThenRefresh: return "cacheFirst"
            case .networkFirstWithFallback: return "networkFirst"
            case .cacheOnly: return "cacheOnly"
            }
        }
    }

    private let source: BundleSource
    private var configuration: NuxConfiguration

    public init(
        bundle: NuxBundle,
        resources: [String: NuxValue] = [:],
        startEvent: String? = nil,
        startArguments: [String: NuxValue] = [:],
        presentationMode: NuxPresentationMode = .automatic,
        colorScheme: NuxColorSchemeMode = .system,
        persistenceURL: URL? = nil,
        loader: NuxLoader = NuxLoader(),
        store: (any NuxStoreDelegate)? = NuxStoreKitAdapter(),
        app: (any NuxAppAdapter)? = NuxDefaultAppAdapter(),
        health: (any NuxHealthAdapter)? = NuxUnavailableHealthAdapter(),
        auth: (any NuxAuthAdapter)? = NuxDefaultAuthAdapter(),
        system: (any NuxSystemAdapter)? = NuxDefaultSystemAdapter(),
        hapticsEnabled: Bool = true,
        hapticAdapter: (any NuxHapticAdapter)? = nil
    ) {
        self.source = .descriptor(bundle)
        self.configuration = NuxConfiguration(
            resources: resources,
            startEvent: startEvent,
            startArguments: startArguments,
            presentationMode: presentationMode,
            colorScheme: colorScheme,
            persistenceURL: persistenceURL,
            loader: loader,
            app: app,
            store: store,
            health: health,
            auth: auth,
            system: system,
            hapticsEnabled: hapticsEnabled,
            hapticAdapter: hapticAdapter
        )
    }

    public init(
        loadedBundle: NuxLoadedBundle,
        resources: [String: NuxValue] = [:],
        startEvent: String? = nil,
        startArguments: [String: NuxValue] = [:],
        presentationMode: NuxPresentationMode = .automatic,
        colorScheme: NuxColorSchemeMode = .system,
        persistenceURL: URL? = nil,
        store: (any NuxStoreDelegate)? = NuxStoreKitAdapter(),
        app: (any NuxAppAdapter)? = NuxDefaultAppAdapter(),
        health: (any NuxHealthAdapter)? = NuxUnavailableHealthAdapter(),
        auth: (any NuxAuthAdapter)? = NuxDefaultAuthAdapter(),
        system: (any NuxSystemAdapter)? = NuxDefaultSystemAdapter(),
        hapticsEnabled: Bool = true,
        hapticAdapter: (any NuxHapticAdapter)? = nil
    ) {
        self.source = .loaded(loadedBundle)
        self.configuration = NuxConfiguration(
            resources: resources,
            startEvent: startEvent,
            startArguments: startArguments,
            presentationMode: presentationMode,
            colorScheme: colorScheme,
            persistenceURL: persistenceURL,
            app: app,
            store: store,
            health: health,
            auth: auth,
            system: system,
            hapticsEnabled: hapticsEnabled,
            hapticAdapter: hapticAdapter
        )
    }

    /// Registers a handler for a local `send client <name>` extern declared in the experience.
    public func onNuxSend(_ name: String, perform handler: @escaping NuxExternHandler) -> NuxView {
        var copy = self
        copy.configuration.sendHandlers[NuxExternKey(library: nil, name: name)] = handler
        return copy
    }

    /// Registers a handler for a library-scoped `send client <name>` extern (e.g. `"acme/account"`).
    public func onNuxSend(
        _ library: String,
        _ name: String,
        perform handler: @escaping NuxExternHandler
    ) -> NuxView {
        var copy = self
        copy.configuration.sendHandlers[NuxExternKey(library: library, name: name)] = handler
        return copy
    }

    /// Registers a handler for a local `source client <name>` extern declared in the experience.
    public func onNuxSource(_ name: String, perform handler: @escaping NuxExternHandler) -> NuxView {
        var copy = self
        copy.configuration.sourceHandlers[NuxExternKey(library: nil, name: name)] = handler
        return copy
    }

    /// Registers a handler for a library-scoped `source client <name>` extern (e.g. `"acme/account"`).
    public func onNuxSource(
        _ library: String,
        _ name: String,
        perform handler: @escaping NuxExternHandler
    ) -> NuxView {
        var copy = self
        copy.configuration.sourceHandlers[NuxExternKey(library: library, name: name)] = handler
        return copy
    }

    /// Registers a callback invoked when the experience exits, dismisses, or fails.
    public func onNuxOutcome(
        _ action: @escaping @MainActor @Sendable (NuxOutcome) -> Void
    ) -> NuxView {
        var copy = self
        copy.configuration.onOutcome = action
        return copy
    }

    private var mountIdentity: String {
        let start = configuration.startEvent ?? ""
        let startArgs = (try? NuxValue.record(configuration.startArguments).toResourceJSON())
            ?? String(describing: configuration.startArguments)
        let mode = String(describing: configuration.presentationMode)
        let persist = configuration.persistenceURL?.standardizedFileURL.path ?? ""
        return "\(source.identityKey)|\(start)|\(startArgs)|\(mode)|\(persist)"
    }

    public var body: some View {
        NuxRepresentable(source: source, configuration: configuration)
            .id(mountIdentity)
    }

    private struct NuxRepresentable: UIViewControllerRepresentable {
        let source: BundleSource
        let configuration: NuxConfiguration

        func makeUIViewController(context: Context) -> NuxViewController {
            switch source {
            case .descriptor(let bundle):
                return NuxViewController(bundle: bundle, configuration: configuration)
            case .loaded(let loaded):
                return NuxViewController(loadedBundle: loaded, configuration: configuration)
            }
        }

        func updateUIViewController(_ uiViewController: NuxViewController, context: Context) {
            uiViewController.updateAdapters(
                sendHandlers: configuration.sendHandlers,
                sourceHandlers: configuration.sourceHandlers,
                app: configuration.app,
                store: configuration.store,
                health: configuration.health,
                auth: configuration.auth,
                system: configuration.system
            )
            uiViewController.updateColorScheme(configuration.colorScheme)
            uiViewController.updateOutcomeHandler(configuration.onOutcome)
            uiViewController.updateResources(configuration.resources)
        }

        static func dismantleUIViewController(_ uiViewController: NuxViewController, coordinator: ()) {
            uiViewController.teardown()
        }
    }
}
#endif
