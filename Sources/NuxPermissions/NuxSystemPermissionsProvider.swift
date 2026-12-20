import Foundation
import Nux
#if os(iOS) && !targetEnvironment(macCatalyst)
import AVFoundation
import Contacts
import CoreBluetooth
import CoreLocation
import CoreMotion
import EventKit
import Network
import Photos
import Speech
import UIKit
#endif

/// Opt-in iOS system permissions provider backed by Apple's usage-description-gated
/// frameworks (`AVFoundation`, `Photos`, `CoreLocation`, `Contacts`, `EventKit`,
/// `CoreBluetooth`, `CoreMotion`, `Network`, `Speech`).
///
/// Packaged as a separate `NuxPermissions` SwiftPM product so host apps that only
/// link `Nux` never inherit App Store `ITMS-90683` Info.plist usage requirements.
/// Both status queries and requests verify the required OS-version-specific
/// `Info.plist` usage description key(s) so missing keys degrade cleanly to
/// `.unknown` instead of advertising an unavailable prompt or triggering TCC `SIGABRT`.
public struct NuxSystemPermissionsProvider: NuxPermissionsProvider, Sendable {
    private let infoPlistLookup: @Sendable (String) -> Any?

    public init() {
        self.init(infoPlistLookup: { Bundle.main.object(forInfoDictionaryKey: $0) })
    }

    package init(infoPlistLookup: @escaping @Sendable (String) -> Any?) {
        self.infoPlistLookup = infoPlistLookup
    }

    public func cameraStatus() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasInfoPlistKey("NSCameraUsageDescription") else { return .unknown }
        return Self.mapAVStatus(AVCaptureDevice.authorizationStatus(for: .video))
        #else
        return .unknown
        #endif
    }

    public func requestCameraPermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasInfoPlistKey("NSCameraUsageDescription") else { return .unknown }
        let granted = await AVCaptureDevice.requestAccess(for: .video)
        return granted ? .granted : .denied
        #else
        return .unknown
        #endif
    }

    public func microphoneStatus() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasInfoPlistKey("NSMicrophoneUsageDescription") else { return .unknown }
        return Self.mapAVStatus(AVCaptureDevice.authorizationStatus(for: .audio))
        #else
        return .unknown
        #endif
    }

    public func requestMicrophonePermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasInfoPlistKey("NSMicrophoneUsageDescription") else { return .unknown }
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        return granted ? .granted : .denied
        #else
        return .unknown
        #endif
    }

    public func photosStatus() async -> NuxLimitedPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasInfoPlistKey("NSPhotoLibraryUsageDescription") else { return .unknown }
        return Self.mapPhotoStatus(PHPhotoLibrary.authorizationStatus(for: .readWrite))
        #else
        return .unknown
        #endif
    }

    public func requestPhotosPermission() async -> NuxLimitedPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasInfoPlistKey("NSPhotoLibraryUsageDescription") else { return .unknown }
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        return Self.mapPhotoStatus(status)
        #else
        return .unknown
        #endif
    }

    public func photosAddOnlyStatus() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasInfoPlistKey("NSPhotoLibraryAddUsageDescription") else { return .unknown }
        return Self.mapPhotoAddOnlyStatus(PHPhotoLibrary.authorizationStatus(for: .addOnly))
        #else
        return .unknown
        #endif
    }

    public func requestPhotosAddOnlyPermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasInfoPlistKey("NSPhotoLibraryAddUsageDescription") else { return .unknown }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        return Self.mapPhotoAddOnlyStatus(status)
        #else
        return .unknown
        #endif
    }

    public func locationStatus() async -> NuxLocationPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasInfoPlistKey("NSLocationWhenInUseUsageDescription") else { return .unknown }
        return await MainActor.run {
            let manager = CLLocationManager()
            return Self.mapLocationStatus(manager.authorizationStatus, accuracy: manager.accuracyAuthorization)
        }
        #else
        return .unknown
        #endif
    }

    public func requestLocationPermission(accuracy: NuxLocationAccuracy?) async -> NuxLocationPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasInfoPlistKey("NSLocationWhenInUseUsageDescription") else { return .unknown }
        return await LocationPermissionRequester.request(always: false)
        #else
        return .unknown
        #endif
    }

    public func requestBackgroundLocationPermission() async -> NuxLocationPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasInfoPlistKey("NSLocationWhenInUseUsageDescription"),
              hasInfoPlistKey("NSLocationAlwaysAndWhenInUseUsageDescription") else {
            return .unknown
        }
        return await LocationPermissionRequester.request(always: true)
        #else
        return .unknown
        #endif
    }

    public func contactsStatus() async -> NuxLimitedPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasInfoPlistKey("NSContactsUsageDescription") else { return .unknown }
        return Self.mapContactsStatus(CNContactStore.authorizationStatus(for: .contacts))
        #else
        return .unknown
        #endif
    }

    public func requestContactsPermission() async -> NuxLimitedPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasInfoPlistKey("NSContactsUsageDescription") else { return .unknown }
        let store = CNContactStore()
        _ = try? await store.requestAccess(for: .contacts)
        return Self.mapContactsStatus(CNContactStore.authorizationStatus(for: .contacts))
        #else
        return .unknown
        #endif
    }

    public func calendarStatus(access: NuxCalendarAccess?) async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let writeOnly = access == .writeOnly
        guard hasCalendarUsageKey(writeOnly: writeOnly) else { return .unknown }
        return Self.mapEventKitStatus(EKEventStore.authorizationStatus(for: .event), writeOnlyAccepted: writeOnly)
        #else
        return .unknown
        #endif
    }

    public func requestCalendarPermission(access: NuxCalendarAccess?) async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let writeOnly = access == .writeOnly
        guard hasCalendarUsageKey(writeOnly: writeOnly) else { return .unknown }
        let store = EKEventStore()
        if #available(iOS 17.0, *) {
            if writeOnly {
                _ = try? await store.requestWriteOnlyAccessToEvents()
            } else {
                _ = try? await store.requestFullAccessToEvents()
            }
        } else {
            _ = try? await store.requestAccess(to: .event)
        }
        return Self.mapEventKitStatus(EKEventStore.authorizationStatus(for: .event), writeOnlyAccepted: writeOnly)
        #else
        return .unknown
        #endif
    }

    public func remindersStatus() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasRemindersUsageKey() else { return .unknown }
        return Self.mapEventKitStatus(EKEventStore.authorizationStatus(for: .reminder), writeOnlyAccepted: false)
        #else
        return .unknown
        #endif
    }

    public func requestRemindersPermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasRemindersUsageKey() else { return .unknown }
        let store = EKEventStore()
        if #available(iOS 17.0, *) {
            _ = try? await store.requestFullAccessToReminders()
        } else {
            _ = try? await store.requestAccess(to: .reminder)
        }
        return Self.mapEventKitStatus(EKEventStore.authorizationStatus(for: .reminder), writeOnlyAccepted: false)
        #else
        return .unknown
        #endif
    }

    public func bluetoothStatus() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasInfoPlistKey("NSBluetoothAlwaysUsageDescription") else { return .unknown }
        return Self.mapBluetoothStatus(CBManager.authorization)
        #else
        return .unknown
        #endif
    }

    public func requestBluetoothPermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasInfoPlistKey("NSBluetoothAlwaysUsageDescription") else { return .unknown }
        let current = CBManager.authorization
        if current != .notDetermined {
            return Self.mapBluetoothStatus(current)
        }
        return await BluetoothPermissionRequester.request()
        #else
        return .unknown
        #endif
    }

    public func motionStatus() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasInfoPlistKey("NSMotionUsageDescription"),
              CMMotionActivityManager.isActivityAvailable() else {
            return .unknown
        }
        return Self.mapMotionStatus(CMMotionActivityManager.authorizationStatus())
        #else
        return .unknown
        #endif
    }

    public func requestMotionPermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasInfoPlistKey("NSMotionUsageDescription"),
              CMMotionActivityManager.isActivityAvailable() else {
            return .unknown
        }
        let current = CMMotionActivityManager.authorizationStatus()
        if current != .notDetermined {
            return Self.mapMotionStatus(current)
        }
        return await withCheckedContinuation { continuation in
            let manager = CMMotionActivityManager()
            let now = Date()
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            manager.queryActivityStarting(from: now.addingTimeInterval(-60), to: now, to: queue) { _, _ in
                continuation.resume(returning: Self.mapMotionStatus(CMMotionActivityManager.authorizationStatus()))
            }
        }
        #else
        return .unknown
        #endif
    }

    public func localNetworkStatus() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasInfoPlistKey("NSLocalNetworkUsageDescription"),
              declaredBonjourServiceType() != nil else {
            return .unknown
        }
        // Apple provides no non-prompting synchronous status getter for Local Network;
        // return the last reliably observed authorization outcome when available,
        // otherwise `.unknown` so callers never loop on an unpromptable dialog.
        if let cached = LocalNetworkPermissionRequester.cachedStatus() {
            return cached
        }
        return .unknown
        #else
        return .unknown
        #endif
    }

    public func requestLocalNetworkPermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasInfoPlistKey("NSLocalNetworkUsageDescription"),
              let bonjourType = declaredBonjourServiceType() else {
            return .unknown
        }
        return await LocalNetworkPermissionRequester.request(bonjourType: bonjourType)
        #else
        return .unknown
        #endif
    }

    public func speechRecognitionStatus() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasInfoPlistKey("NSSpeechRecognitionUsageDescription") else { return .unknown }
        return Self.mapSpeechStatus(SFSpeechRecognizer.authorizationStatus())
        #else
        return .unknown
        #endif
    }

    public func requestSpeechRecognitionPermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard hasInfoPlistKey("NSSpeechRecognitionUsageDescription") else { return .unknown }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: Self.mapSpeechStatus(status))
            }
        }
        #else
        return .unknown
        #endif
    }

    #if os(iOS) && !targetEnvironment(macCatalyst)
    private func hasInfoPlistKey(_ key: String) -> Bool {
        guard let value = infoPlistLookup(key) as? String else {
            return false
        }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func declaredBonjourServiceType() -> String? {
        guard let services = infoPlistLookup("NSBonjourServices") as? [String] else {
            return nil
        }
        return services
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && $0.hasPrefix("_") }
    }

    private func hasCalendarUsageKey(writeOnly: Bool) -> Bool {
        if #available(iOS 17.0, *) {
            return writeOnly
                ? (hasInfoPlistKey("NSCalendarsWriteOnlyAccessUsageDescription") || hasInfoPlistKey("NSCalendarsUsageDescription"))
                : (hasInfoPlistKey("NSCalendarsFullAccessUsageDescription") || hasInfoPlistKey("NSCalendarsUsageDescription"))
        } else {
            return hasInfoPlistKey("NSCalendarsUsageDescription")
        }
    }

    private func hasRemindersUsageKey() -> Bool {
        if #available(iOS 17.0, *) {
            return hasInfoPlistKey("NSRemindersFullAccessUsageDescription") || hasInfoPlistKey("NSRemindersUsageDescription")
        } else {
            return hasInfoPlistKey("NSRemindersUsageDescription")
        }
    }

    private static func mapAVStatus(_ status: AVAuthorizationStatus) -> NuxPermissionStatus {
        switch status {
        case .notDetermined: return .prompt
        case .authorized: return .granted
        case .denied, .restricted: return .denied
        @unknown default: return .unknown
        }
    }

    private static func mapPhotoStatus(_ status: PHAuthorizationStatus) -> NuxLimitedPermissionStatus {
        switch status {
        case .notDetermined: return .prompt
        case .authorized: return .granted
        case .limited: return .limited
        case .denied, .restricted: return .denied
        @unknown default: return .unknown
        }
    }

    private static func mapPhotoAddOnlyStatus(_ status: PHAuthorizationStatus) -> NuxPermissionStatus {
        switch status {
        case .notDetermined: return .prompt
        case .authorized, .limited: return .granted
        case .denied, .restricted: return .denied
        @unknown default: return .unknown
        }
    }

    fileprivate static func mapLocationStatus(
        _ status: CLAuthorizationStatus,
        accuracy: CLAccuracyAuthorization
    ) -> NuxLocationPermissionStatus {
        let mappedAccuracy: NuxLocationAccuracy = {
            switch accuracy {
            case .fullAccuracy: return .precise
            case .reducedAccuracy: return .approximate
            @unknown default: return .unknown
            }
        }()
        switch status {
        case .notDetermined:
            return .prompt
        case .authorizedWhenInUse:
            return NuxLocationPermissionStatus(state: .whenInUse, accuracy: mappedAccuracy, canPrompt: false)
        case .authorizedAlways:
            return NuxLocationPermissionStatus(state: .always, accuracy: mappedAccuracy, canPrompt: false)
        case .denied, .restricted:
            return .denied
        @unknown default:
            return .unknown
        }
    }

    private static func mapContactsStatus(_ status: CNAuthorizationStatus) -> NuxLimitedPermissionStatus {
        switch status {
        case .notDetermined: return .prompt
        case .authorized: return .granted
        case .denied, .restricted: return .denied
        @unknown default:
            if #available(iOS 18.0, *), status == .limited {
                return .limited
            }
            return .unknown
        }
    }

    private static func mapEventKitStatus(
        _ status: EKAuthorizationStatus,
        writeOnlyAccepted: Bool
    ) -> NuxPermissionStatus {
        switch status {
        case .notDetermined: return .prompt
        case .denied, .restricted: return .denied
        case .authorized: return .granted
        @unknown default:
            if #available(iOS 17.0, *) {
                if status == .fullAccess { return .granted }
                if status == .writeOnly {
                    return writeOnlyAccepted ? .granted : .denied(canPrompt: true)
                }
            }
            return .unknown
        }
    }

    fileprivate static func mapBluetoothStatus(_ status: CBManagerAuthorization) -> NuxPermissionStatus {
        switch status {
        case .notDetermined: return .prompt
        case .allowedAlways: return .granted
        case .denied, .restricted: return .denied
        @unknown default: return .unknown
        }
    }

    private static func mapMotionStatus(_ status: CMAuthorizationStatus) -> NuxPermissionStatus {
        switch status {
        case .notDetermined: return .prompt
        case .authorized: return .granted
        case .denied, .restricted: return .denied
        @unknown default: return .unknown
        }
    }

    private static func mapSpeechStatus(_ status: SFSpeechRecognizerAuthorizationStatus) -> NuxPermissionStatus {
        switch status {
        case .notDetermined: return .prompt
        case .authorized: return .granted
        case .denied, .restricted: return .denied
        @unknown default: return .unknown
        }
    }
    #endif
}

#if os(iOS) && !targetEnvironment(macCatalyst)
@MainActor
private final class LocationPermissionRequester: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var continuation: CheckedContinuation<NuxLocationPermissionStatus, Never>?
    private let requestedAlways: Bool
    private let initialStatus: CLAuthorizationStatus
    private var retainedSelf: LocationPermissionRequester?
    private var resignToken: (any NSObjectProtocol)?
    private var activeToken: (any NSObjectProtocol)?
    private var watchdogTask: Task<Void, Never>?
    private var sawPromptResign = false
    private var finished = false

    private init(always: Bool, initialStatus: CLAuthorizationStatus) {
        self.requestedAlways = always
        self.initialStatus = initialStatus
        super.init()
        manager.delegate = self
    }

    static func request(always: Bool) async -> NuxLocationPermissionStatus {
        let current = CLLocationManager()
        let status = current.authorizationStatus
        if !always && status != .notDetermined {
            return NuxSystemPermissionsProvider.mapLocationStatus(status, accuracy: current.accuracyAuthorization)
        }
        if always && status != .notDetermined && status != .authorizedWhenInUse {
            return NuxSystemPermissionsProvider.mapLocationStatus(status, accuracy: current.accuracyAuthorization)
        }
        let requester = LocationPermissionRequester(always: always, initialStatus: status)
        return await withTaskCancellationHandler {
            await requester.run()
        } onCancel: {
            Task { @MainActor in
                requester.cancel()
            }
        }
    }

    private func run() async -> NuxLocationPermissionStatus {
        if finished {
            return NuxSystemPermissionsProvider.mapLocationStatus(
                manager.authorizationStatus,
                accuracy: manager.accuracyAuthorization
            )
        }
        return await withCheckedContinuation { continuation in
            if finished {
                let mapped = NuxSystemPermissionsProvider.mapLocationStatus(
                    manager.authorizationStatus,
                    accuracy: manager.accuracyAuthorization
                )
                continuation.resume(returning: mapped)
                return
            }
            self.continuation = continuation
            self.retainedSelf = self
            if requestedAlways && initialStatus == .authorizedWhenInUse {
                // When upgrading WhenInUse -> Always, tapping "Keep Only While Using"
                // does not fire `locationManagerDidChangeAuthorization`; observe the
                // system alert resign/reactivate cycle to resolve cleanly. If Core
                // Location ignores the upgrade (e.g. Allow Once or repeat upgrade),
                // no alert resign occurs, so a short watchdog resolves cleanly.
                let center = NotificationCenter.default
                self.resignToken = center.addObserver(
                    forName: UIApplication.willResignActiveNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor in
                        self?.sawPromptResign = true
                        self?.watchdogTask?.cancel()
                        self?.watchdogTask = nil
                    }
                }
                self.activeToken = center.addObserver(
                    forName: UIApplication.didBecomeActiveNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.sawPromptResign else { return }
                        let mapped = NuxSystemPermissionsProvider.mapLocationStatus(
                            self.manager.authorizationStatus,
                            accuracy: self.manager.accuracyAuthorization
                        )
                        self.finish(with: mapped)
                    }
                }
                self.watchdogTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    guard let self, !self.finished, !self.sawPromptResign else { return }
                    let mapped = NuxSystemPermissionsProvider.mapLocationStatus(
                        self.manager.authorizationStatus,
                        accuracy: self.manager.accuracyAuthorization
                    )
                    self.finish(with: mapped)
                }
            }
            if requestedAlways {
                self.manager.requestAlwaysAuthorization()
            } else {
                self.manager.requestWhenInUseAuthorization()
            }
        }
    }

    private func cancel() {
        let mapped = NuxSystemPermissionsProvider.mapLocationStatus(
            manager.authorizationStatus,
            accuracy: manager.accuracyAuthorization
        )
        finish(with: mapped)
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        let accuracy = manager.accuracyAuthorization
        Task { @MainActor in
            if status == .notDetermined {
                return
            }
            // Ignore the initial delegate echo when upgrading from WhenInUse to Always.
            if self.requestedAlways && self.initialStatus == .authorizedWhenInUse && status == .authorizedWhenInUse && !self.sawPromptResign {
                return
            }
            let mapped = NuxSystemPermissionsProvider.mapLocationStatus(status, accuracy: accuracy)
            self.finish(with: mapped)
        }
    }

    private func finish(with status: NuxLocationPermissionStatus) {
        guard !finished else { return }
        finished = true
        watchdogTask?.cancel()
        watchdogTask = nil
        let center = NotificationCenter.default
        if let resignToken {
            center.removeObserver(resignToken)
            self.resignToken = nil
        }
        if let activeToken {
            center.removeObserver(activeToken)
            self.activeToken = nil
        }
        manager.delegate = nil
        let cont = continuation
        continuation = nil
        retainedSelf = nil
        cont?.resume(returning: status)
    }
}

@MainActor
private final class BluetoothPermissionRequester: NSObject, CBCentralManagerDelegate {
    private var manager: CBCentralManager?
    private var continuation: CheckedContinuation<NuxPermissionStatus, Never>?
    private var retainedSelf: BluetoothPermissionRequester?

    static func request() async -> NuxPermissionStatus {
        await withCheckedContinuation { continuation in
            let requester = BluetoothPermissionRequester()
            requester.continuation = continuation
            requester.retainedSelf = requester
            requester.manager = CBCentralManager(delegate: requester, queue: .main)
        }
    }

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let auth = CBManager.authorization
        Task { @MainActor in
            guard auth != .notDetermined else { return }
            self.finish(with: NuxSystemPermissionsProvider.mapBluetoothStatus(auth))
        }
    }

    private func finish(with status: NuxPermissionStatus) {
        guard let continuation else { return }
        self.continuation = nil
        manager?.delegate = nil
        manager = nil
        retainedSelf = nil
        continuation.resume(returning: status)
    }
}

private final class LocalNetworkPermissionRequester: @unchecked Sendable {
    private static let defaultsKey = "ai.nuxie.nux.local_network_status"
    private let lock = NSLock()
    private var browser: NWBrowser?
    private var continuation: CheckedContinuation<NuxPermissionStatus, Never>?
    private var resignToken: (any NSObjectProtocol)?
    private var activeToken: (any NSObjectProtocol)?
    private var promptInFlight = false
    private var deferredPolicyDenied = false
    private var finished = false
    private let bonjourType: String

    private init(bonjourType: String) {
        self.bonjourType = bonjourType
    }

    static func cachedStatus() -> NuxPermissionStatus? {
        switch UserDefaults.standard.string(forKey: defaultsKey) {
        case "granted":
            return .granted
        case "denied":
            return .denied
        default:
            return nil
        }
    }

    private static func recordObservedStatus(_ status: NuxPermissionStatus) {
        switch status.state {
        case .granted:
            UserDefaults.standard.set("granted", forKey: defaultsKey)
        case .denied:
            UserDefaults.standard.set("denied", forKey: defaultsKey)
        case .unknown, .prompt:
            break
        }
    }

    static func request(bonjourType: String) async -> NuxPermissionStatus {
        let requester = LocalNetworkPermissionRequester(bonjourType: bonjourType)
        return await withTaskCancellationHandler {
            await requester.run()
        } onCancel: {
            requester.finish(with: .unknown)
        }
    }

    private func run() async -> NuxPermissionStatus {
        await withCheckedContinuation { continuation in
            lock.lock()
            if finished {
                lock.unlock()
                continuation.resume(returning: .unknown)
                return
            }
            self.continuation = continuation
            let center = NotificationCenter.default
            self.resignToken = center.addObserver(
                forName: UIApplication.willResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.handlePromptResign()
            }
            self.activeToken = center.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.handlePromptReactivate()
            }
            lock.unlock()

            startProbe(allowReprobeOnPolicyDenied: true)
        }
    }

    private func handlePromptResign() {
        lock.lock()
        promptInFlight = true
        lock.unlock()
    }

    private func handlePromptReactivate() {
        lock.lock()
        guard !finished, promptInFlight else {
            lock.unlock()
            return
        }
        promptInFlight = false
        let shouldReprobe = deferredPolicyDenied
        deferredPolicyDenied = false
        lock.unlock()

        if shouldReprobe {
            // Per Apple TN3179, an initial policyDenied while the system alert is up
            // can precede the user tapping Allow; re-probe once after reactivation.
            startProbe(allowReprobeOnPolicyDenied: false)
        }
    }

    private func startProbe(allowReprobeOnPolicyDenied: Bool) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        let previousBrowser = browser
        let parameters = NWParameters()
        parameters.includePeerToPeer = true
        let nextBrowser = NWBrowser(for: .bonjour(type: bonjourType, domain: nil), using: parameters)
        self.browser = nextBrowser
        lock.unlock()

        previousBrowser?.stateUpdateHandler = nil
        previousBrowser?.cancel()

        let queue = DispatchQueue(label: "ai.nuxie.nux.local-network-permission")
        nextBrowser.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.finish(with: .granted)
            case .waiting(let error), .failed(let error):
                if case .dns(let dnsErr) = error, dnsErr == kDNSServiceErr_PolicyDenied {
                    self.lock.lock()
                    let waitForReactivate = allowReprobeOnPolicyDenied && self.promptInFlight
                    if waitForReactivate {
                        self.deferredPolicyDenied = true
                    }
                    self.lock.unlock()
                    if !waitForReactivate {
                        self.finish(with: .denied)
                    }
                } else if case .failed = state {
                    self.finish(with: .unknown)
                }
            case .cancelled:
                break
            default:
                break
            }
        }
        nextBrowser.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stillPrompting = self.promptInFlight
            self.lock.unlock()
            // Never report `.granted` on an inconclusive timeout.
            if !stillPrompting {
                self.finish(with: .unknown)
            }
        }
    }

    private func finish(with status: NuxPermissionStatus) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let activeBrowser = browser
        browser = nil
        let resign = resignToken
        resignToken = nil
        let active = activeToken
        activeToken = nil
        let cont = continuation
        continuation = nil
        lock.unlock()

        let center = NotificationCenter.default
        if let resign { center.removeObserver(resign) }
        if let active { center.removeObserver(active) }
        activeBrowser?.stateUpdateHandler = nil
        activeBrowser?.cancel()
        Self.recordObservedStatus(status)
        cont?.resume(returning: status)
    }
}
#endif
