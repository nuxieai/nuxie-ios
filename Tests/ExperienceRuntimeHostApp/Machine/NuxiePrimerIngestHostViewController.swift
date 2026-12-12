import Foundation
@_spi(Testing) import Nuxie
import PrimerMachine
import os
import StoreKit
import UIKit

// FOR TESTS ONLY. This module exists only while the Nux machine's tests-only
// library is staged, and the runtime host app shows this screen for
// `--nuxie-nux-ingest`. It is the probe for a manual run against a local
// stack (docs/primer-local-run.md); nothing here is deployed.

/// An app built from the SDK with a Nux Experience runner, set up against a
/// real ingest: the SDK is set up with a [`PrimerHost`] as its option, its
/// endpoint is the ingest the launch names, and its requests go out over a
/// real URLSession. The screen only configures the SDK and drives it, as an
/// app does: it says who the person is, sends the Experience's start event
/// when asked, and shows what crossed the network, so a run can see what
/// the host did (its profile, its files, each `/nux` request and its kind).
///
/// Each setting is a launch argument or, when the argument is absent, an
/// environment variable (`SIMCTL_CHILD_<name>` from `simctl launch`, or the
/// scheme's environment in Xcode):
///
/// | Argument | Environment | |
/// |---|---|---|
/// | `--nuxie-nux-ingest <url>` | `NUXIE_NUX_INGEST` | the ingest, required |
/// | `--nuxie-nux-api-key <key>` | `NUXIE_NUX_API_KEY` | the App's test key, required |
/// | `--nuxie-nux-person <id>` | `NUXIE_NUX_PERSON` | identify as her at launch |
/// | `--nuxie-nux-event <name>` | `NUXIE_NUX_EVENT` | the start event, `onboarding_completed` by default |
/// | `--nuxie-nux-products <ids>` | `NUXIE_NUX_PRODUCTS` | App Store ids to load, Stillwater's three by default |
///
/// The SDK keeps its files where an app's are (no temporary storage), so a
/// record and its disk outlive a kill and a relaunch, as a run of the
/// evening offer needs.
@MainActor
public final class NuxiePrimerIngestHostViewController: UIViewController {
    /// The settings, read once from the launch.
    struct Settings {
        static let stillwaterProducts = ["stillwater.pro.yearly", "stillwater.pro.monthly", "stillwater.pro.yearly.offer"]

        let ingest: URL?
        let apiKey: String?
        let person: String?
        let event: String
        let products: [String]

        static func current(_ process: ProcessInfo = .processInfo) -> Self {
            func value(_ flag: String, _ variable: String) -> String? {
                let arguments = process.arguments
                if let at = arguments.firstIndex(of: flag), arguments.indices.contains(at + 1),
                   !arguments[at + 1].hasPrefix("--") {
                    return arguments[at + 1]
                }
                return process.environment[variable].flatMap { $0.isEmpty ? nil : $0 }
            }
            return Self(
                ingest: value("--nuxie-nux-ingest", "NUXIE_NUX_INGEST").flatMap(URL.init(string:)),
                apiKey: value("--nuxie-nux-api-key", "NUXIE_NUX_API_KEY"),
                person: value("--nuxie-nux-person", "NUXIE_NUX_PERSON"),
                event: value("--nuxie-nux-event", "NUXIE_NUX_EVENT") ?? "onboarding_completed",
                products: value("--nuxie-nux-products", "NUXIE_NUX_PRODUCTS")?
                    .split(separator: ",").map(String.init) ?? stillwaterProducts)
        }
    }

    private static let logger = Logger(subsystem: "com.nuxie.sdk.experience-runtime-host", category: "nux-probe")

    private let settings = Settings.current()
    private let host = PrimerHost()
    private let settingsLabel = UILabel()
    private let clockLabel = UILabel()
    private let personLabel = UILabel()
    private let personField = UITextField()
    private let productsLabel = UILabel()
    private let logView = UITextView()
    private var lines: [String] = []
    private var clock: Timer?
    private var setUp = false

    public init() {
        super.init(nibName: nil, bundle: nil)
        title = "Nux on a local ingest"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        navigationItem.largeTitleDisplayMode = .never

        for (label, identifier) in [(settingsLabel, "nux-probe-settings"), (clockLabel, "nux-probe-clock"),
                                    (personLabel, "nux-probe-person"), (productsLabel, "nux-probe-products")] {
            label.font = .preferredFont(forTextStyle: .footnote)
            label.numberOfLines = 0
            label.accessibilityIdentifier = identifier
        }
        productsLabel.text = "Products: loading"

        personField.placeholder = "distinct id"
        personField.borderStyle = .roundedRect
        personField.autocapitalizationType = .none
        personField.autocorrectionType = .no
        personField.text = settings.person
        personField.accessibilityIdentifier = "nux-probe-person-field"

        let send = Self.button("Send \(settings.event)", "nux-probe-send") { [weak self] in self?.sendEvent() }
        let identify = Self.button("Identify", "nux-probe-identify") { [weak self] in
            self?.identify(self?.personField.text ?? "")
        }
        let newPerson = Self.button("New person", "nux-probe-new-person") { [weak self] in
            let id = "probe-\(UUID().uuidString.prefix(8).lowercased())"
            self?.personField.text = id
            self?.identify(id)
        }
        let products = Self.button("Load products", "nux-probe-load-products") { [weak self] in self?.loadProducts() }
        let buy = Self.button("StoreKit sheet: buy \(settings.products.first ?? "nothing")", "nux-probe-buy") {
            [weak self] in self?.buyFirstProduct()
        }
        let people = UIStackView(arrangedSubviews: [personField, identify, newPerson])
        people.spacing = 8

        logView.isEditable = false
        logView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        logView.accessibilityIdentifier = "nux-probe-log"
        logView.backgroundColor = .secondarySystemBackground

        let stack = UIStackView(arrangedSubviews: [settingsLabel, clockLabel, personLabel, people, send, products,
                                                   buy, productsLabel, logView])
        stack.axis = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
        ])
        logView.setContentHuggingPriority(.defaultLow, for: .vertical)
    }

    override public func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !setUp else { return }
        setUp = true
        showClock()
        clock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.showClock() }
        }
        loadProducts()
        setUpSDK()
    }

    /// The SDK against the ingest, with the host as its Nux Experience
    /// runner, its requests passing through [`PrimerProbeNetwork`] to be seen.
    private func setUpSDK() {
        let key = settings.apiKey.map { "\($0.prefix(12))…" } ?? "missing"
        settingsLabel.text = "Ingest: \(settings.ingest?.absoluteString ?? "missing")\nKey: \(key)"
        guard let ingest = settings.ingest, let apiKey = settings.apiKey else {
            note("Not set up: name the ingest (--nuxie-nux-ingest or NUXIE_NUX_INGEST) and the test key "
                 + "(--nuxie-nux-api-key or NUXIE_NUX_API_KEY)")
            return
        }
        PrimerProbeNetwork.note = { line in Task { @MainActor [weak self] in self?.note(line) } }
        let sessions = URLSessionConfiguration.default
        sessions.protocolClasses = [PrimerProbeNetwork.self] + (sessions.protocolClasses ?? [])
        let configuration = NuxieConfiguration(apiKey: apiKey)
        configuration.environment = .development
        configuration.logLevel = .debug
        configuration.testingOverrides.apiEndpoint = ingest
        configuration.testingOverrides.urlSession = URLSession(configuration: sessions)
        configuration.nuxExperiences = host
        do {
            try NuxieSDK.shared.setup(with: configuration)
        } catch {
            note("The SDK did not set up: \(error)")
            return
        }
        note("Set up against \(ingest.absoluteString)")
        if let person = settings.person {
            identify(person)
        } else {
            showPerson()
        }
    }

    private func identify(_ id: String) {
        let id = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard NuxieSDK.shared.isSetup, !id.isEmpty else { return }
        NuxieSDK.shared.identify(id)
        note("Identified as \(id)")
        showPerson()
    }

    private func sendEvent() {
        guard NuxieSDK.shared.isSetup else {
            note("Not sent: the SDK is not set up")
            return
        }
        NuxieSDK.shared.trigger(settings.event)
        note("Sent \(settings.event)")
    }

    /// The products as StoreKit answers them, with no SDK in the way: with
    /// the scheme's StoreKit configuration, the configuration's.
    private func loadProducts() {
        let ids = settings.products
        productsLabel.text = "Products: loading \(ids.joined(separator: ", "))"
        Task { @MainActor [weak self] in
            let text: String
            do {
                let found = try await Product.products(for: ids)
                text = ids.map { id in
                    guard let product = found.first(where: { $0.id == id }) else { return "\(id): not in the store" }
                    return Self.describe(product)
                }.joined(separator: "\n")
            } catch {
                text = "failed: \(error)"
            }
            self?.productsLabel.text = "Products:\n\(text)"
            self?.note("Products: \(text.replacingOccurrences(of: "\n", with: "; "))")
        }
    }

    /// The first product bought straight through StoreKit, not through the
    /// SDK's checkout: it shows the purchase sheet against the StoreKit
    /// configuration. A Nux paywall's own purchase goes through the SDK's
    /// checkout, with the purchase context its publication carries.
    private func buyFirstProduct() {
        guard let id = settings.products.first else { return }
        note("StoreKit sheet: buying \(id)")
        Task { @MainActor [weak self] in
            let outcome: String
            do {
                guard let product = try await Product.products(for: [id]).first else {
                    self?.note("StoreKit sheet: \(id) is not in the store")
                    return
                }
                switch try await product.purchase() {
                case .success(.verified(let transaction)):
                    outcome = "verified transaction \(transaction.id)"
                case .success(.unverified(let transaction, let error)):
                    outcome = "unverified transaction \(transaction.id): \(error)"
                case .userCancelled:
                    outcome = "cancelled"
                case .pending:
                    outcome = "pending"
                @unknown default:
                    outcome = "an unknown result"
                }
            } catch {
                outcome = "failed: \(error)"
            }
            self?.note("StoreKit sheet: \(id) \(outcome)")
        }
    }

    private static func describe(_ product: Product) -> String {
        var line = "\(product.id): \(product.displayName), \(product.displayPrice)"
        if let subscription = product.subscription {
            line += " every \(describe(subscription.subscriptionPeriod)), group \(subscription.subscriptionGroupID)"
            if let intro = subscription.introductoryOffer {
                line += ", intro \(intro.paymentMode.rawValue) \(describe(intro.period)) at \(intro.displayPrice)"
            }
        }
        return line
    }

    private static func describe(_ period: Product.SubscriptionPeriod) -> String {
        let unit: String
        switch period.unit {
        case .day: unit = "day"
        case .week: unit = "week"
        case .month: unit = "month"
        case .year: unit = "year"
        @unknown default: unit = "\(period.unit)"
        }
        return period.value == 1 ? unit : "\(period.value) \(unit)s"
    }

    /// The phone's time zone as the SDK reads it (`TimeZone.current`, which
    /// the host's clock hands the machine) and the local time on it, with
    /// the `TZ` the process was launched with.
    private func showClock() {
        let zone = TimeZone.current
        let formatter = DateFormatter()
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let offset = zone.secondsFromGMT() / 60
        let sign = offset < 0 ? "-" : "+"
        let gmt = String(format: "GMT%@%02d:%02d", sign, abs(offset) / 60, abs(offset) % 60)
        let tz = ProcessInfo.processInfo.environment["TZ"] ?? "unset"
        clockLabel.text = "Time zone: \(zone.identifier) (\(gmt)), TZ=\(tz)\nLocal time: \(formatter.string(from: Date()))"
    }

    private func showPerson() {
        personLabel.text = "Person: \(NuxieSDK.shared.getDistinctId())"
    }

    /// A line on screen and in the unified log (subsystem
    /// `com.nuxie.sdk.experience-runtime-host`, category `nux-probe`).
    private func note(_ line: String) {
        Self.logger.notice("\(line, privacy: .public)")
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        lines.append("\(formatter.string(from: Date())) \(line)")
        logView.text = lines.suffix(200).joined(separator: "\n")
        logView.scrollRangeToVisible(NSRange(location: (logView.text as NSString).length, length: 0))
    }

    private static func button(_ title: String, _ identifier: String, _ action: @escaping () -> Void) -> UIButton {
        let button = UIButton(configuration: .bordered())
        button.configuration?.title = title
        button.accessibilityIdentifier = identifier
        button.addAction(UIAction { _ in action() }, for: .primaryActionTriggered)
        return button
    }
}

/// The SDK's network as the probe sees it: every request goes on unchanged
/// over a real URLSession, and each is noted with its method, path, status
/// and, for `/nux`, the kind its body names (`ask_if_current`, `report`,
/// `take_copy`, `ask_about_call`). Nothing else of a body is noted: it
/// carries the key.
final class PrimerProbeNetwork: URLProtocol {
    nonisolated(unsafe) static var note: (@Sendable (String) -> Void)?

    private static let forwarding = URLSession(configuration: .default)
    private var forwarded: URLSessionDataTask?

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.scheme == "http" || request.url?.scheme == "https"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var outgoing = request
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read)
        outgoing.httpBody = body
        let what = Self.describe(request, body: body)
        self.forwarded = Self.forwarding.dataTask(with: outgoing) { [weak self] data, response, error in
            guard let self else { return }
            if let error {
                Self.note?("\(what) failed: \(error.localizedDescription)")
                self.client?.urlProtocol(self, didFailWithError: error)
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            var line = "\(what) \(status)"
            if !(200..<300).contains(status), let data, let text = String(data: data.prefix(240), encoding: .utf8) {
                line += " \(text)"
            }
            Self.note?(line)
            if let response {
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            }
            if let data {
                self.client?.urlProtocol(self, didLoad: data)
            }
            self.client?.urlProtocolDidFinishLoading(self)
        }
        forwarded?.resume()
    }

    override func stopLoading() {
        forwarded?.cancel()
    }

    private static func describe(_ request: URLRequest, body: Data?) -> String {
        let method = request.httpMethod ?? "GET"
        let url = request.url
        let path = url.map { "\($0.host ?? "")\($0.path)" } ?? "?"
        if url?.path.hasSuffix("/v1/sync") == true {
            guard request.value(forHTTPHeaderField: "Content-Encoding") == nil, let body,
                  let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let items = json["items"] as? [[String: Any]] else {
                return "\(method) \(path)"
            }
            let kinds = items.compactMap { $0["kind"] as? String }
            return kinds.isEmpty ? "\(method) \(path)" : "\(method) \(path) [\(kinds.joined(separator: ","))]"
        }
        guard url?.path.hasSuffix("/nux") == true else { return "\(method) \(path)" }
        guard request.value(forHTTPHeaderField: "Content-Encoding") == nil, let body,
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let kind = json["kind"] as? String else {
            return "\(method) \(path) (kind unread)"
        }
        return "\(method) \(path) \(kind)"
    }

    private static func read(_ stream: InputStream) -> Data {
        var data = Data()
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
