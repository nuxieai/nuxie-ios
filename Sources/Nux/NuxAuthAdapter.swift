import Foundation
#if canImport(AuthenticationServices)
import AuthenticationServices
#endif
#if canImport(LocalAuthentication)
import LocalAuthentication
#endif
#if os(iOS) && !targetEnvironment(macCatalyst)
import UIKit
#endif

/// Terminal status returned by native credential sign-in calls in `nux/auth`.
public enum NuxAuthStatus: String, Equatable, Hashable, Sendable, CaseIterable {
    case completed
    case canceled
    case failed
    case unavailable
}

/// Identity provider returned by `nux/auth` `AuthCredential`.
public enum NuxAuthProvider: String, Equatable, Hashable, Sendable, CaseIterable {
    case apple
    case google
    case passkey
}

/// Optional scopes requested by `signInWithApple(scopes:)`.
public enum NuxAuthScope: String, Equatable, Hashable, Sendable, CaseIterable {
    case email
    case fullName = "full_name"
}

/// Result returned by `signInWithApple`, `signInWithGoogle`, and `authenticatePasskey`.
public struct NuxAuthCredential: Equatable, Hashable, Sendable {
    public let status: NuxAuthStatus
    public let provider: NuxAuthProvider
    public let token: String?
    public let email: String?
    public let displayName: String?

    public init(
        status: NuxAuthStatus,
        provider: NuxAuthProvider,
        token: String? = nil,
        email: String? = nil,
        displayName: String? = nil
    ) {
        self.status = status
        self.provider = provider
        self.token = token
        self.email = email
        self.displayName = displayName
    }

    package var orderedPrimerFields: [NuxValue] {
        [
            .string(status.rawValue),
            .string(provider.rawValue),
            token.map(NuxValue.string) ?? .null,
            email.map(NuxValue.string) ?? .null,
            displayName.map(NuxValue.string) ?? .null,
        ]
    }
}

/// Terminal status returned by `authenticateWeb(...)`.
public enum NuxWebAuthStatus: String, Equatable, Hashable, Sendable, CaseIterable {
    case completed
    case canceled
    case failed
}

/// Result returned by `nux/auth` `authenticateWeb(url:callbackScheme:ephemeral:)`.
public struct NuxWebAuthResult: Equatable, Hashable, Sendable {
    public let status: NuxWebAuthStatus
    public let callbackURL: String?

    public init(status: NuxWebAuthStatus, callbackURL: String? = nil) {
        self.status = status
        self.callbackURL = callbackURL
    }

    package var orderedPrimerFields: [NuxValue] {
        [
            .string(status.rawValue),
            callbackURL.map(NuxValue.string) ?? .null,
        ]
    }
}

/// Hardware biometric modality reported by `biometricCapability()`.
public enum NuxBiometricKind: String, Equatable, Hashable, Sendable, CaseIterable {
    case none
    case faceID = "face_id"
    case touchID = "touch_id"
    case fingerprint
    case face
    case biometric
}

/// Capability returned by `nux/auth` `biometricCapability()`.
public struct NuxBiometricCapability: Equatable, Hashable, Sendable {
    public let kind: NuxBiometricKind
    public let available: Bool

    public init(kind: NuxBiometricKind, available: Bool) {
        self.kind = kind
        self.available = available
    }

    public static let unavailable = NuxBiometricCapability(kind: .none, available: false)

    package var orderedPrimerFields: [NuxValue] {
        [
            .string(kind.rawValue),
            .bool(available),
        ]
    }
}

/// Terminal status returned by `nux/auth` `authenticateBiometric(reason:allowPasscode:)`.
public enum NuxBiometricStatus: String, Equatable, Hashable, Sendable, CaseIterable {
    case authenticated
    case canceled
    case fallback
    case failed
    case unavailable
}

/// Host adapter servicing `nux/auth` client externs.
public protocol NuxAuthAdapter: Sendable {
    func biometricCapability() async -> NuxBiometricCapability
    func signInWithApple(scopes: [NuxAuthScope]) async -> NuxAuthCredential
    func signInWithGoogle(autoSelect: Bool) async -> NuxAuthCredential
    func authenticatePasskey(challenge: String?) async -> NuxAuthCredential
    func authenticateWeb(url: URL, callbackScheme: String, ephemeral: Bool) async -> NuxWebAuthResult
    func authenticateBiometric(reason: String, allowPasscode: Bool) async -> NuxBiometricStatus
}

/// Default iOS authentication adapter backed by `LocalAuthentication` (`LAContext`)
/// and `AuthenticationServices` (`ASAuthorizationController`, `ASWebAuthenticationSession`).
///
/// `signInWithGoogle` returns `.unavailable` by default because Google Sign-In
/// requires host-app client credentials; apps can override `NuxAuthAdapter` or
/// use `authenticateWeb` with an OAuth URL.
public final class NuxDefaultAuthAdapter: NuxAuthAdapter, @unchecked Sendable {
    #if os(iOS) && !targetEnvironment(macCatalyst)
    private let windowSceneProvider: (@MainActor @Sendable () -> UIWindowScene?)?
    package let hasCustomWindowSceneProvider: Bool
    #endif
    private let passkeyRelyingPartyIdentifier: String?
    private let infoPlistLookup: @Sendable (String) -> String?

    #if os(iOS) && !targetEnvironment(macCatalyst)
    public init(
        windowSceneProvider: (@MainActor @Sendable () -> UIWindowScene?)? = nil,
        passkeyRelyingPartyIdentifier: String? = nil
    ) {
        self.windowSceneProvider = windowSceneProvider
        self.hasCustomWindowSceneProvider = windowSceneProvider != nil
        self.passkeyRelyingPartyIdentifier = passkeyRelyingPartyIdentifier
        self.infoPlistLookup = { key in
            Bundle.main.object(forInfoDictionaryKey: key) as? String
        }
    }

    package init(
        windowSceneProvider: (@MainActor @Sendable () -> UIWindowScene?)? = nil,
        passkeyRelyingPartyIdentifier: String? = nil,
        infoPlistLookup: @escaping @Sendable (String) -> String?
    ) {
        self.windowSceneProvider = windowSceneProvider
        self.hasCustomWindowSceneProvider = windowSceneProvider != nil
        self.passkeyRelyingPartyIdentifier = passkeyRelyingPartyIdentifier
        self.infoPlistLookup = infoPlistLookup
    }

    package func binding(
        windowSceneProvider: @escaping @MainActor @Sendable () -> UIWindowScene?
    ) -> NuxDefaultAuthAdapter {
        NuxDefaultAuthAdapter(
            windowSceneProvider: windowSceneProvider,
            passkeyRelyingPartyIdentifier: passkeyRelyingPartyIdentifier,
            infoPlistLookup: infoPlistLookup
        )
    }
    #else
    public init(passkeyRelyingPartyIdentifier: String? = nil) {
        self.passkeyRelyingPartyIdentifier = passkeyRelyingPartyIdentifier
        self.infoPlistLookup = { key in
            Bundle.main.object(forInfoDictionaryKey: key) as? String
        }
    }

    package init(
        passkeyRelyingPartyIdentifier: String? = nil,
        infoPlistLookup: @escaping @Sendable (String) -> String?
    ) {
        self.passkeyRelyingPartyIdentifier = passkeyRelyingPartyIdentifier
        self.infoPlistLookup = infoPlistLookup
    }
    #endif

    package func hasFaceIDUsageDescription() -> Bool {
        guard let raw = infoPlistLookup("NSFaceIDUsageDescription") else { return false }
        return !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    package static func validatedAuthURL(from raw: String) -> URL? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    /// Decodes a Base64URL (padded or unpadded) or standard Base64 WebAuthn challenge.
    /// Returns `nil` when the input is nil, empty, or not valid Base64/Base64URL.
    package static func decodeWebAuthnChallenge(_ raw: String?) -> Data? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var normalized = trimmed
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = normalized.count % 4
        if remainder == 1 {
            return nil
        }
        if remainder > 0 {
            normalized.append(String(repeating: "=", count: 4 - remainder))
        }
        guard let decoded = Data(base64Encoded: normalized), !decoded.isEmpty else {
            return nil
        }
        return decoded
    }

    package static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public func biometricCapability() async -> NuxBiometricCapability {
        #if canImport(LocalAuthentication)
        let context = LAContext()
        var error: NSError?
        let available = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        if context.biometryType == .faceID && !hasFaceIDUsageDescription() {
            return .unavailable
        }
        let kind: NuxBiometricKind
        switch context.biometryType {
        case .faceID:
            kind = .faceID
        case .touchID:
            kind = .touchID
        default:
            kind = available ? .biometric : .none
        }
        return NuxBiometricCapability(kind: kind, available: available)
        #else
        return .unavailable
        #endif
    }

    public func authenticateBiometric(reason: String, allowPasscode: Bool) async -> NuxBiometricStatus {
        #if canImport(LocalAuthentication)
        let context = LAContext()
        if !allowPasscode {
            context.localizedFallbackTitle = ""
        }
        var preflightError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &preflightError) else {
            return .unavailable
        }
        if context.biometryType == .faceID && !hasFaceIDUsageDescription() {
            return .unavailable
        }
        let localizedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Verify your identity"
            : reason
        let cancelBox = NuxBiometricCancelBox(context: context)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if cancelBox.isCancelled {
                    continuation.resume(returning: .canceled)
                    return
                }
                context.evaluatePolicy(
                    .deviceOwnerAuthenticationWithBiometrics,
                    localizedReason: localizedReason
                ) { success, error in
                    if success {
                        continuation.resume(returning: .authenticated)
                        return
                    }
                    guard let laError = error as? LAError else {
                        continuation.resume(returning: .failed)
                        return
                    }
                    switch laError.code {
                    case .userCancel, .appCancel, .systemCancel:
                        continuation.resume(returning: .canceled)
                    case .userFallback:
                        continuation.resume(returning: .fallback)
                    case .biometryNotAvailable, .biometryNotEnrolled, .passcodeNotSet:
                        continuation.resume(returning: .unavailable)
                    default:
                        continuation.resume(returning: .failed)
                    }
                }
            }
        } onCancel: {
            cancelBox.cancel()
        }
        #else
        return .unavailable
        #endif
    }

    public func signInWithApple(scopes: [NuxAuthScope]) async -> NuxAuthCredential {
        #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(AuthenticationServices)
        let cancelBox = NuxAuthorizationCancelBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Task { @MainActor [weak self] in
                    guard let self, let initialAnchor = self.resolvePresentationAnchor() else {
                        continuation.resume(returning: NuxAuthCredential(status: .unavailable, provider: .apple))
                        return
                    }
                    let provider = ASAuthorizationAppleIDProvider()
                    let request = provider.createRequest()
                    var requestedScopes: [ASAuthorization.Scope] = []
                    if scopes.contains(.email) { requestedScopes.append(.email) }
                    if scopes.contains(.fullName) { requestedScopes.append(.fullName) }
                    if !requestedScopes.isEmpty {
                        request.requestedScopes = requestedScopes
                    }
                    let coordinator = NuxAuthAuthorizationCoordinator(
                        provider: .apple,
                        anchorProvider: { [weak self] in
                            self?.resolvePresentationAnchor() ?? initialAnchor
                        },
                        continuation: continuation
                    )
                    if cancelBox.attach(coordinator) {
                        coordinator.cancel()
                        return
                    }
                    coordinator.start(request: request)
                }
            }
        } onCancel: {
            cancelBox.cancel()
        }
        #else
        return NuxAuthCredential(status: .unavailable, provider: .apple)
        #endif
    }

    public func signInWithGoogle(autoSelect: Bool) async -> NuxAuthCredential {
        NuxAuthCredential(status: .unavailable, provider: .google)
    }

    public func authenticatePasskey(challenge: String?) async -> NuxAuthCredential {
        #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(AuthenticationServices)
        guard #available(iOS 16.0, *),
              let rpID = passkeyRelyingPartyIdentifier,
              !rpID.isEmpty else {
            return NuxAuthCredential(status: .unavailable, provider: .passkey)
        }
        guard let challengeData = Self.decodeWebAuthnChallenge(challenge) else {
            return NuxAuthCredential(status: .failed, provider: .passkey)
        }
        let cancelBox = NuxAuthorizationCancelBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Task { @MainActor [weak self] in
                    guard let self, let initialAnchor = self.resolvePresentationAnchor() else {
                        continuation.resume(returning: NuxAuthCredential(status: .unavailable, provider: .passkey))
                        return
                    }
                    let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(
                        relyingPartyIdentifier: rpID
                    )
                    let request = provider.createCredentialAssertionRequest(challenge: challengeData)
                    let coordinator = NuxAuthAuthorizationCoordinator(
                        provider: .passkey,
                        anchorProvider: { [weak self] in
                            self?.resolvePresentationAnchor() ?? initialAnchor
                        },
                        continuation: continuation
                    )
                    if cancelBox.attach(coordinator) {
                        coordinator.cancel()
                        return
                    }
                    coordinator.start(request: request)
                }
            }
        } onCancel: {
            cancelBox.cancel()
        }
        #else
        return NuxAuthCredential(status: .unavailable, provider: .passkey)
        #endif
    }

    public func authenticateWeb(
        url: URL,
        callbackScheme: String,
        ephemeral: Bool
    ) async -> NuxWebAuthResult {
        let trimmedScheme = callbackScheme.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedScheme.isEmpty else {
            return NuxWebAuthResult(status: .failed, callbackURL: nil)
        }
        #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(AuthenticationServices)
        let cancelBox = NuxWebAuthCancelBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Task { @MainActor [weak self] in
                    guard let self, let initialAnchor = self.resolvePresentationAnchor() else {
                        continuation.resume(returning: NuxWebAuthResult(status: .failed, callbackURL: nil))
                        return
                    }
                    let coordinator = NuxWebAuthCoordinator(
                        anchorProvider: { [weak self] in
                            self?.resolvePresentationAnchor() ?? initialAnchor
                        },
                        continuation: continuation
                    )
                    let session = ASWebAuthenticationSession(
                        url: url,
                        callbackURLScheme: trimmedScheme
                    ) { callbackURL, error in
                        coordinator.finish(callbackURL: callbackURL, error: error)
                    }
                    session.presentationContextProvider = coordinator
                    session.prefersEphemeralWebBrowserSession = ephemeral
                    coordinator.retainSession(session)
                    if cancelBox.attach(coordinator) {
                        coordinator.cancel()
                        return
                    }
                    if !session.start() {
                        coordinator.finish(callbackURL: nil, error: nil)
                    }
                }
            }
        } onCancel: {
            cancelBox.cancel()
        }
        #else
        return NuxWebAuthResult(status: .failed, callbackURL: nil)
        #endif
    }

    #if os(iOS) && !targetEnvironment(macCatalyst)
    @MainActor
    private func resolveWindowScene() -> UIWindowScene? {
        if let windowSceneProvider {
            guard let provided = windowSceneProvider(),
                  provided.activationState == .foregroundActive else {
                return nil
            }
            return provided
        }
        let foregroundScenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
        if let keyScene = foregroundScenes.first(where: { $0.windows.contains(where: \.isKeyWindow) }) {
            return keyScene
        }
        return foregroundScenes.first
    }

    @MainActor
    private func resolvePresentationAnchor() -> ASPresentationAnchor? {
        guard let scene = resolveWindowScene() else {
            return nil
        }
        return scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first
    }
    #endif
}

#if canImport(LocalAuthentication)
private final class NuxBiometricCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private let context: LAContext

    init(context: LAContext) {
        self.context = context
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
        context.invalidate()
    }
}
#endif

#if os(iOS) && !targetEnvironment(macCatalyst) && canImport(AuthenticationServices)
private final class NuxAuthorizationCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var coordinator: NuxAuthAuthorizationCoordinator?

    func attach(_ coordinator: NuxAuthAuthorizationCoordinator) -> Bool {
        lock.lock()
        let alreadyCancelled = cancelled
        if !alreadyCancelled {
            self.coordinator = coordinator
        }
        lock.unlock()
        return alreadyCancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let active = coordinator
        coordinator = nil
        lock.unlock()
        if let active {
            Task { @MainActor in
                active.cancel()
            }
        }
    }
}

@MainActor
private final class NuxAuthAuthorizationCoordinator: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    private let anchorProvider: @MainActor @Sendable () -> ASPresentationAnchor
    private var continuation: CheckedContinuation<NuxAuthCredential, Never>?
    private var controller: ASAuthorizationController?
    private let provider: NuxAuthProvider
    private var selfRetain: NuxAuthAuthorizationCoordinator?

    init(
        provider: NuxAuthProvider,
        anchorProvider: @escaping @MainActor @Sendable () -> ASPresentationAnchor,
        continuation: CheckedContinuation<NuxAuthCredential, Never>
    ) {
        self.provider = provider
        self.anchorProvider = anchorProvider
        self.continuation = continuation
        super.init()
        self.selfRetain = self
    }

    func start(request: ASAuthorizationRequest) {
        let controller = ASAuthorizationController(authorizationRequests: [request])
        controller.delegate = self
        controller.presentationContextProvider = self
        self.controller = controller
        controller.performRequests()
    }

    func cancel() {
        if #available(iOS 16.0, *) {
            controller?.cancel()
        }
        complete(with: NuxAuthCredential(status: .canceled, provider: provider))
    }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        anchorProvider()
    }

    func authorizationController(
        controller: ASAuthorizationController,
        didCompleteWithAuthorization authorization: ASAuthorization
    ) {
        let result: NuxAuthCredential
        if let apple = authorization.credential as? ASAuthorizationAppleIDCredential {
            let token = apple.identityToken.flatMap { String(data: $0, encoding: .utf8) }
            let formatter = PersonNameComponentsFormatter()
            let formattedName = apple.fullName.map { formatter.string(from: $0).trimmingCharacters(in: .whitespacesAndNewlines) }
            result = NuxAuthCredential(
                status: .completed,
                provider: .apple,
                token: token,
                email: apple.email,
                displayName: (formattedName?.isEmpty == false) ? formattedName : nil
            )
        } else if #available(iOS 16.0, *),
                  let passkey = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion {
            var payload: [String: String] = [
                "credential_id": NuxDefaultAuthAdapter.base64URLEncode(passkey.credentialID),
                "authenticator_data": NuxDefaultAuthAdapter.base64URLEncode(passkey.rawAuthenticatorData),
                "client_data_json": NuxDefaultAuthAdapter.base64URLEncode(passkey.rawClientDataJSON),
                "signature": NuxDefaultAuthAdapter.base64URLEncode(passkey.signature),
            ]
            if !passkey.userID.isEmpty {
                payload["user_id"] = NuxDefaultAuthAdapter.base64URLEncode(passkey.userID)
            }
            if let encoded = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
               let json = String(data: encoded, encoding: .utf8) {
                result = NuxAuthCredential(
                    status: .completed,
                    provider: .passkey,
                    token: json,
                    email: nil,
                    displayName: nil
                )
            } else {
                result = NuxAuthCredential(status: .failed, provider: .passkey)
            }
        } else {
            result = NuxAuthCredential(status: .failed, provider: provider)
        }
        complete(with: result)
    }

    func authorizationController(
        controller: ASAuthorizationController,
        didCompleteWithError error: Error
    ) {
        let authError = error as? ASAuthorizationError
        let status: NuxAuthStatus = (authError?.code == .canceled) ? .canceled : .failed
        complete(with: NuxAuthCredential(status: status, provider: provider))
    }

    private func complete(with credential: NuxAuthCredential) {
        guard let continuation else { return }
        self.continuation = nil
        self.controller = nil
        self.selfRetain = nil
        continuation.resume(returning: credential)
    }
}

private final class NuxWebAuthCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var coordinator: NuxWebAuthCoordinator?

    func attach(_ coordinator: NuxWebAuthCoordinator) -> Bool {
        lock.lock()
        let alreadyCancelled = cancelled
        if !alreadyCancelled {
            self.coordinator = coordinator
        }
        lock.unlock()
        return alreadyCancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let active = coordinator
        coordinator = nil
        lock.unlock()
        if let active {
            Task { @MainActor in
                active.cancel()
            }
        }
    }
}

@MainActor
private final class NuxWebAuthCoordinator: NSObject, ASWebAuthenticationPresentationContextProviding {
    private let anchorProvider: @MainActor @Sendable () -> ASPresentationAnchor
    private var continuation: CheckedContinuation<NuxWebAuthResult, Never>?
    private var session: ASWebAuthenticationSession?
    private var selfRetain: NuxWebAuthCoordinator?

    init(
        anchorProvider: @escaping @MainActor @Sendable () -> ASPresentationAnchor,
        continuation: CheckedContinuation<NuxWebAuthResult, Never>
    ) {
        self.anchorProvider = anchorProvider
        self.continuation = continuation
        super.init()
        self.selfRetain = self
    }

    func retainSession(_ session: ASWebAuthenticationSession) {
        self.session = session
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchorProvider()
    }

    func cancel() {
        session?.cancel()
        complete(NuxWebAuthResult(status: .canceled, callbackURL: nil))
    }

    nonisolated func finish(callbackURL: URL?, error: Error?) {
        Task { @MainActor in
            if let callbackURL {
                self.complete(NuxWebAuthResult(status: .completed, callbackURL: callbackURL.absoluteString))
            } else if let webError = error as? ASWebAuthenticationSessionError,
                      webError.code == .canceledLogin {
                self.complete(NuxWebAuthResult(status: .canceled, callbackURL: nil))
            } else {
                self.complete(NuxWebAuthResult(status: .failed, callbackURL: nil))
            }
        }
    }

    private func complete(_ result: NuxWebAuthResult) {
        guard let continuation = self.continuation else { return }
        self.continuation = nil
        self.session = nil
        self.selfRetain = nil
        continuation.resume(returning: result)
    }
}
#endif
