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

    #if os(iOS) && !targetEnvironment(macCatalyst)
    public init(
        windowSceneProvider: (@MainActor @Sendable () -> UIWindowScene?)? = nil,
        passkeyRelyingPartyIdentifier: String? = nil
    ) {
        self.windowSceneProvider = windowSceneProvider
        self.hasCustomWindowSceneProvider = windowSceneProvider != nil
        self.passkeyRelyingPartyIdentifier = passkeyRelyingPartyIdentifier
    }

    package func binding(
        windowSceneProvider: @escaping @MainActor @Sendable () -> UIWindowScene?
    ) -> NuxDefaultAuthAdapter {
        NuxDefaultAuthAdapter(
            windowSceneProvider: windowSceneProvider,
            passkeyRelyingPartyIdentifier: passkeyRelyingPartyIdentifier
        )
    }
    #else
    public init(passkeyRelyingPartyIdentifier: String? = nil) {
        self.passkeyRelyingPartyIdentifier = passkeyRelyingPartyIdentifier
    }
    #endif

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

    public func biometricCapability() async -> NuxBiometricCapability {
        #if canImport(LocalAuthentication)
        let context = LAContext()
        var error: NSError?
        let available = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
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
        let localizedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Verify your identity"
            : reason
        return await withCheckedContinuation { continuation in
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
        #else
        return .unavailable
        #endif
    }

    public func signInWithApple(scopes: [NuxAuthScope]) async -> NuxAuthCredential {
        #if os(iOS) && !targetEnvironment(macCatalyst) && canImport(AuthenticationServices)
        return await MainActor.run {
            let provider = ASAuthorizationAppleIDProvider()
            let request = provider.createRequest()
            var requestedScopes: [ASAuthorization.Scope] = []
            if scopes.contains(.email) { requestedScopes.append(.email) }
            if scopes.contains(.fullName) { requestedScopes.append(.fullName) }
            if !requestedScopes.isEmpty {
                request.requestedScopes = requestedScopes
            }
            return request
        }.performAppleAuthorization(anchorProvider: { [weak self] in
            self?.resolvePresentationAnchor() ?? ASPresentationAnchor()
        })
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
        let challengeData = (challenge.flatMap { Data(base64Encoded: $0) ?? $0.data(using: .utf8) }) ?? Data()
        return await performPasskeyAssertion(
            relyingPartyIdentifier: rpID,
            challenge: challengeData,
            anchorProvider: { [weak self] in self?.resolvePresentationAnchor() ?? ASPresentationAnchor() }
        )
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
        return await withCheckedContinuation { continuation in
            Task { @MainActor in
                let coordinator = NuxWebAuthCoordinator(
                    anchorProvider: { [weak self] in self?.resolvePresentationAnchor() ?? ASPresentationAnchor() },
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
                if !session.start() {
                    coordinator.finish(callbackURL: nil, error: nil)
                }
            }
        }
        #else
        return NuxWebAuthResult(status: .failed, callbackURL: nil)
        #endif
    }

    #if os(iOS) && !targetEnvironment(macCatalyst)
    @MainActor
    private func resolvePresentationAnchor() -> ASPresentationAnchor {
        if let scene = windowSceneProvider?() {
            if let keyWindow = scene.windows.first(where: \.isKeyWindow) {
                return keyWindow
            }
            if let first = scene.windows.first {
                return first
            }
        }
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            if let keyWindow = windowScene.windows.first(where: \.isKeyWindow) {
                return keyWindow
            }
            if let first = windowScene.windows.first {
                return first
            }
        }
        return ASPresentationAnchor()
    }
    #endif
}

#if os(iOS) && !targetEnvironment(macCatalyst) && canImport(AuthenticationServices)
@MainActor
private final class NuxAppleAuthCoordinator: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    private let anchorProvider: @MainActor () -> ASPresentationAnchor
    private var continuation: CheckedContinuation<NuxAuthCredential, Never>?
    private var controller: ASAuthorizationController?
    private let provider: NuxAuthProvider
    private var selfRetain: NuxAppleAuthCoordinator?

    init(
        provider: NuxAuthProvider,
        anchorProvider: @escaping @MainActor () -> ASPresentationAnchor,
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
            result = NuxAuthCredential(
                status: .completed,
                provider: .passkey,
                token: passkey.rawAuthenticatorData.base64EncodedString(),
                email: nil,
                displayName: nil
            )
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

private extension ASAuthorizationAppleIDRequest {
    func performAppleAuthorization(
        anchorProvider: @escaping @MainActor () -> ASPresentationAnchor
    ) async -> NuxAuthCredential {
        await withCheckedContinuation { continuation in
            Task { @MainActor in
                let coordinator = NuxAppleAuthCoordinator(
                    provider: .apple,
                    anchorProvider: anchorProvider,
                    continuation: continuation
                )
                coordinator.start(request: self)
            }
        }
    }
}

@available(iOS 16.0, *)
private func performPasskeyAssertion(
    relyingPartyIdentifier: String,
    challenge: Data,
    anchorProvider: @escaping @MainActor () -> ASPresentationAnchor
) async -> NuxAuthCredential {
    await withCheckedContinuation { continuation in
        Task { @MainActor in
            let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(
                relyingPartyIdentifier: relyingPartyIdentifier
            )
            let request = provider.createCredentialAssertionRequest(challenge: challenge)
            let coordinator = NuxAppleAuthCoordinator(
                provider: .passkey,
                anchorProvider: anchorProvider,
                continuation: continuation
            )
            coordinator.start(request: request)
        }
    }
}

@MainActor
private final class NuxWebAuthCoordinator: NSObject, ASWebAuthenticationPresentationContextProviding {
    private let anchorProvider: @MainActor () -> ASPresentationAnchor
    private var continuation: CheckedContinuation<NuxWebAuthResult, Never>?
    private var session: ASWebAuthenticationSession?
    private var selfRetain: NuxWebAuthCoordinator?

    init(
        anchorProvider: @escaping @MainActor () -> ASPresentationAnchor,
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

    nonisolated func finish(callbackURL: URL?, error: Error?) {
        Task { @MainActor in
            guard let continuation = self.continuation else { return }
            self.continuation = nil
            self.session = nil
            self.selfRetain = nil
            if let callbackURL {
                continuation.resume(returning: NuxWebAuthResult(status: .completed, callbackURL: callbackURL.absoluteString))
            } else if let webError = error as? ASWebAuthenticationSessionError,
                      webError.code == .canceledLogin {
                continuation.resume(returning: NuxWebAuthResult(status: .canceled, callbackURL: nil))
            } else {
                continuation.resume(returning: NuxWebAuthResult(status: .failed, callbackURL: nil))
            }
        }
    }
}
#endif
