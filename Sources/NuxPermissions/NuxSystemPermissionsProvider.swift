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
    public init() {}

    public func cameraStatus() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSCameraUsageDescription") else { return .unknown }
        return Self.mapAVStatus(AVCaptureDevice.authorizationStatus(for: .video))
        #else
        return .unknown
        #endif
    }

    public func requestCameraPermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSCameraUsageDescription") else { return .unknown }
        let granted = await AVCaptureDevice.requestAccess(for: .video)
        return granted ? .granted : .denied
        #else
        return .unknown
        #endif
    }

    public func microphoneStatus() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSMicrophoneUsageDescription") else { return .unknown }
        return Self.mapAVStatus(AVCaptureDevice.authorizationStatus(for: .audio))
        #else
        return .unknown
        #endif
    }

    public func requestMicrophonePermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSMicrophoneUsageDescription") else { return .unknown }
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        return granted ? .granted : .denied
        #else
        return .unknown
        #endif
    }

    public func photosStatus() async -> NuxLimitedPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSPhotoLibraryUsageDescription") else { return .unknown }
        return Self.mapPhotoStatus(PHPhotoLibrary.authorizationStatus(for: .readWrite))
        #else
        return .unknown
        #endif
    }

    public func requestPhotosPermission() async -> NuxLimitedPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSPhotoLibraryUsageDescription") else { return .unknown }
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        return Self.mapPhotoStatus(status)
        #else
        return .unknown
        #endif
    }

    public func photosAddOnlyStatus() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSPhotoLibraryAddUsageDescription") else { return .unknown }
        return Self.mapPhotoAddOnlyStatus(PHPhotoLibrary.authorizationStatus(for: .addOnly))
        #else
        return .unknown
        #endif
    }

    public func requestPhotosAddOnlyPermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSPhotoLibraryAddUsageDescription") else { return .unknown }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        return Self.mapPhotoAddOnlyStatus(status)
        #else
        return .unknown
        #endif
    }

    public func locationStatus() async -> NuxLocationPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSLocationWhenInUseUsageDescription") else { return .unknown }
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
        guard Self.hasInfoPlistKey("NSLocationWhenInUseUsageDescription") else { return .unknown }
        return await LocationPermissionRequester.request(always: false)
        #else
        return .unknown
        #endif
    }

    public func requestBackgroundLocationPermission() async -> NuxLocationPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSLocationWhenInUseUsageDescription"),
              Self.hasInfoPlistKey("NSLocationAlwaysAndWhenInUseUsageDescription") else {
            return .unknown
        }
        return await LocationPermissionRequester.request(always: true)
        #else
        return .unknown
        #endif
    }

    public func contactsStatus() async -> NuxLimitedPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSContactsUsageDescription") else { return .unknown }
        return Self.mapContactsStatus(CNContactStore.authorizationStatus(for: .contacts))
        #else
        return .unknown
        #endif
    }

    public func requestContactsPermission() async -> NuxLimitedPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSContactsUsageDescription") else { return .unknown }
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
        guard Self.hasCalendarUsageKey(writeOnly: writeOnly) else { return .unknown }
        return Self.mapEventKitStatus(EKEventStore.authorizationStatus(for: .event), writeOnlyAccepted: writeOnly)
        #else
        return .unknown
        #endif
    }

    public func requestCalendarPermission(access: NuxCalendarAccess?) async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let writeOnly = access == .writeOnly
        guard Self.hasCalendarUsageKey(writeOnly: writeOnly) else { return .unknown }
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
        guard Self.hasRemindersUsageKey() else { return .unknown }
        return Self.mapEventKitStatus(EKEventStore.authorizationStatus(for: .reminder), writeOnlyAccepted: false)
        #else
        return .unknown
        #endif
    }

    public func requestRemindersPermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasRemindersUsageKey() else { return .unknown }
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
        guard Self.hasInfoPlistKey("NSBluetoothAlwaysUsageDescription") else { return .unknown }
        return Self.mapBluetoothStatus(CBManager.authorization)
        #else
        return .unknown
        #endif
    }

    public func requestBluetoothPermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSBluetoothAlwaysUsageDescription") else { return .unknown }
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
        guard Self.hasInfoPlistKey("NSMotionUsageDescription"),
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
        guard Self.hasInfoPlistKey("NSMotionUsageDescription"),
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
        guard Self.hasInfoPlistKey("NSLocalNetworkUsageDescription") else { return .unknown }
        // Apple provides no non-prompting synchronous status getter for Local Network;
        // report `.prompt` when the app declares `NSLocalNetworkUsageDescription`.
        return .prompt
        #else
        return .unknown
        #endif
    }

    public func requestLocalNetworkPermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSLocalNetworkUsageDescription") else { return .unknown }
        let services = Bundle.main.object(forInfoDictionaryKey: "NSBonjourServices") as? [String]
        let bonjourType = services?.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            ?? "_nux._tcp"
        return await LocalNetworkPermissionRequester.request(bonjourType: bonjourType)
        #else
        return .unknown
        #endif
    }

    public func speechRecognitionStatus() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSSpeechRecognitionUsageDescription") else { return .unknown }
        return Self.mapSpeechStatus(SFSpeechRecognizer.authorizationStatus())
        #else
        return .unknown
        #endif
    }

    public func requestSpeechRecognitionPermission() async -> NuxPermissionStatus {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard Self.hasInfoPlistKey("NSSpeechRecognitionUsageDescription") else { return .unknown }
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
    private static func hasInfoPlistKey(_ key: String) -> Bool {
        Bundle.main.object(forInfoDictionaryKey: key) != nil
    }

    private static func hasCalendarUsageKey(writeOnly: Bool) -> Bool {
        if #available(iOS 17.0, *) {
            return writeOnly
                ? (hasInfoPlistKey("NSCalendarsWriteOnlyAccessUsageDescription") || hasInfoPlistKey("NSCalendarsUsageDescription"))
                : (hasInfoPlistKey("NSCalendarsFullAccessUsageDescription") || hasInfoPlistKey("NSCalendarsUsageDescription"))
        } else {
            return hasInfoPlistKey("NSCalendarsUsageDescription")
        }
    }

    private static func hasRemindersUsageKey() -> Bool {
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
    private var sawPromptResign = false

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
        return await withCheckedContinuation { continuation in
            let requester = LocationPermissionRequester(always: always, initialStatus: status)
            requester.continuation = continuation
            requester.retainedSelf = requester
            if always && status == .authorizedWhenInUse {
                // When upgrading WhenInUse -> Always, tapping "Keep Only While Using"
                // does not fire `locationManagerDidChangeAuthorization`; observe the
                // system alert resign/reactivate cycle to resolve cleanly.
                let center = NotificationCenter.default
                requester.resignToken = center.addObserver(
                    forName: UIApplication.willResignActiveNotification,
                    object: nil,
                    queue: .main
                ) { [weak requester] _ in
                    Task { @MainActor in
                        requester?.sawPromptResign = true
                    }
                }
                requester.activeToken = center.addObserver(
                    forName: UIApplication.didBecomeActiveNotification,
                    object: nil,
                    queue: .main
                ) { [weak requester] _ in
                    Task { @MainActor in
                        guard let requester, requester.sawPromptResign else { return }
                        let mapped = NuxSystemPermissionsProvider.mapLocationStatus(
                            requester.manager.authorizationStatus,
                            accuracy: requester.manager.accuracyAuthorization
                        )
                        requester.finish(with: mapped)
                    }
                }
            }
            if always {
                requester.manager.requestAlwaysAuthorization()
            } else {
                requester.manager.requestWhenInUseAuthorization()
            }
        }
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
        guard let continuation else { return }
        self.continuation = nil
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
        retainedSelf = nil
        continuation.resume(returning: status)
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
    private let lock = NSLock()
    private var browser: NWBrowser?
    private var continuation: CheckedContinuation<NuxPermissionStatus, Never>?
    private var finished = false

    static func request(bonjourType: String) async -> NuxPermissionStatus {
        let requester = LocalNetworkPermissionRequester()
        return await withTaskCancellationHandler {
            await requester.run(bonjourType: bonjourType)
        } onCancel: {
            requester.finish(with: .unknown)
        }
    }

    private func run(bonjourType: String) async -> NuxPermissionStatus {
        await withCheckedContinuation { continuation in
            lock.lock()
            if finished {
                lock.unlock()
                continuation.resume(returning: .unknown)
                return
            }
            self.continuation = continuation
            let parameters = NWParameters()
            parameters.includePeerToPeer = true
            let browser = NWBrowser(for: .bonjour(type: bonjourType, domain: nil), using: parameters)
            self.browser = browser
            lock.unlock()

            let queue = DispatchQueue(label: "ai.nuxie.nux.local-network-permission")
            browser.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    self?.finish(with: .granted)
                case .waiting(let error):
                    if case .dns(let dnsErr) = error, dnsErr == kDNSServiceErr_PolicyDenied {
                        self?.finish(with: .denied)
                    }
                case .failed(let error):
                    if case .dns(let dnsErr) = error, dnsErr == kDNSServiceErr_PolicyDenied {
                        self?.finish(with: .denied)
                    } else {
                        self?.finish(with: .unknown)
                    }
                case .cancelled:
                    self?.finish(with: .unknown)
                default:
                    break
                }
            }
            browser.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.finish(with: .granted)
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
        let cont = continuation
        continuation = nil
        lock.unlock()

        activeBrowser?.stateUpdateHandler = nil
        activeBrowser?.cancel()
        cont?.resume(returning: status)
    }
}
#endif
