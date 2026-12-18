import Foundation

// MARK: - Shared Web Surface Value Types

/// Navigation mode applied when a hosted web surface returns control to a native route.
public enum WebReturnMode: String, Equatable, Sendable, Codable {
    case push
    case replace
    case go
}

/// Server-side lifecycle state reported by `GET /v1/web/sessions/:id/status`.
public enum WebSessionLifecycleStatus: String, Equatable, Sendable, Codable {
    case prepared
    case opened
    case completed
    case cancelled
    case expired
}

/// A strictly `Sendable`, lossless JSON value carried in cross-surface web session state.
public indirect enum WebJSONValue: Equatable, Sendable, Codable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([WebJSONValue])
    case object([String: WebJSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let intValue = try? container.decode(Int.self) {
            self = .int(intValue)
        } else if let doubleValue = try? container.decode(Double.self) {
            guard doubleValue.isFinite else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Non-finite number cannot be decoded as WebJSONValue"
                )
            }
            self = .double(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let arrayValue = try? container.decode([WebJSONValue].self) {
            self = .array(arrayValue)
        } else if let objectValue = try? container.decode([String: WebJSONValue].self) {
            self = .object(objectValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value for WebJSONValue"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            guard value.isFinite else {
                throw EncodingError.invalidValue(
                    value,
                    EncodingError.Context(
                        codingPath: encoder.codingPath,
                        debugDescription: "Non-finite Double cannot be encoded as JSON"
                    )
                )
            }
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    /// Encodes a state map into a compact UTF-8 JSON object string, or `""` when empty.
    package static func encodeJSONObject(_ state: [String: WebJSONValue]) -> String {
        guard !state.isEmpty else { return "" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(state) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Returns `true` when every nested numeric value is finite and valid for JSON encoding.
    package var isValidJSON: Bool {
        switch self {
        case .null, .bool, .int, .string:
            return true
        case .double(let value):
            return value.isFinite
        case .array(let elements):
            return elements.allSatisfy(\.isValidJSON)
        case .object(let entries):
            return entries.values.allSatisfy(\.isValidJSON)
        }
    }
}

// MARK: - Claim Redemption Models

/// Feature access summary returned by `POST /v1/web/claims/redeem` for the claimed web purchase.
public struct WebClaimFeatureAccess: Equatable, Sendable {
    /// Whether this feature is currently active from the claimed purchase.
    public let active: Bool

    /// Whether an unlimited allowance covers this feature.
    public let unlimited: Bool

    /// Metered balance granted by the claimed purchase, when applicable.
    public let balance: Int?

    /// Expiration timestamp for the granted access, or `nil` for lifetime access.
    public let endsAt: Date?

    public init(
        active: Bool,
        unlimited: Bool = false,
        balance: Int? = nil,
        endsAt: Date? = nil
    ) {
        self.active = active
        self.unlimited = unlimited
        self.balance = balance
        self.endsAt = endsAt
    }
}

/// Sanitized web funnel context carried from a hosted web flow into the native app.
public struct WebClaimContext: Equatable, Sendable {
    /// Originating web Experience ID, if recorded.
    public let experienceId: String?

    /// Purchased catalog product ID, if recorded.
    public let productId: String?

    /// Target post-purchase screen identifier, if recorded.
    public let returnScreen: String?

    /// Quiz or onboarding answers captured on the web funnel.
    public let quizAnswers: [String: AppActionValue]

    /// Attribution metadata (for example, `utm_source`, `utm_campaign`) captured on web entry.
    public let attribution: [String: String]

    /// Flattened scalar representation of top-level `web_context` keys.
    public let values: [String: AppActionValue]

    public init(
        experienceId: String? = nil,
        productId: String? = nil,
        returnScreen: String? = nil,
        quizAnswers: [String: AppActionValue] = [:],
        attribution: [String: String] = [:],
        values: [String: AppActionValue] = [:]
    ) {
        self.experienceId = experienceId
        self.productId = productId
        self.returnScreen = returnScreen
        self.quizAnswers = quizAnswers
        self.attribution = attribution
        self.values = values
    }
}

/// Authoritative server outcome for redeeming a Web2App or Web Surface Session return claim token.
public struct WebClaimRedemptionResult: Equatable, Sendable {
    /// Redemption status returned by the server (for example, `"redeemed"`).
    public let status: String

    /// Identity reconciliation outcome (for example, `"merged"`, `"purchase_moved"`, or `"same_person"`).
    public let outcome: String

    /// Claim kind (`"web_claim"` or `"web_session_return"`).
    public let kind: String

    /// Surviving person UUID on the Nuxie backend, when resolved.
    public let personId: String?

    /// Verified customer email associated with the claimed purchase, if available.
    public let verifiedEmail: String?

    /// Stripe customer ID (`cus_*`) associated with the claimed purchase, if available.
    public let stripeCustomerId: String?

    /// Entitlement flags scoped to the claimed web purchase.
    public let entitlements: [String: Bool]

    /// Feature access details scoped to the claimed web purchase.
    public let features: [String: WebClaimFeatureAccess]

    /// Customer properties returned alongside the claim (such as quiz responses).
    public let customerProperties: [String: WebJSONValue]

    /// Originating web funnel context (quiz answers, attribution, experience metadata), when present.
    public let webContext: WebClaimContext?

    /// Canonical authored Experience ID associated with this return handoff, when present.
    public let authoredExperienceId: String?

    /// Native route name to resume onto when crossing `surface="web" -> native`.
    public let returnRoute: String?

    /// Named route parameters for `returnRoute`, when present.
    public let returnParams: [String: String]?

    /// Stack navigation mode to apply when resuming `returnRoute`, when present.
    public let returnMode: WebReturnMode?

    /// Updated persisted Experience state returned from the hosted web surface, when present.
    public let persistedState: [String: WebJSONValue]?

    /// Associated Web Surface Session ID (`wss_*`) when returning from an App-to-Web session.
    public let sessionId: String?

    /// Whether the hosted web surface session ended in cancellation rather than completion.
    public let cancelled: Bool

    /// Convenience flag indicating whether this claim returned from a Web Surface Session.
    public var isWebSessionReturn: Bool {
        kind == "web_session_return"
    }

    public init(
        status: String,
        outcome: String,
        kind: String,
        personId: String? = nil,
        verifiedEmail: String? = nil,
        stripeCustomerId: String? = nil,
        entitlements: [String: Bool] = [:],
        features: [String: WebClaimFeatureAccess] = [:],
        customerProperties: [String: WebJSONValue] = [:],
        webContext: WebClaimContext? = nil,
        authoredExperienceId: String? = nil,
        returnRoute: String? = nil,
        returnParams: [String: String]? = nil,
        returnMode: WebReturnMode? = nil,
        persistedState: [String: WebJSONValue]? = nil,
        sessionId: String? = nil,
        cancelled: Bool = false
    ) {
        self.status = status
        self.outcome = outcome
        self.kind = kind
        self.personId = personId
        self.verifiedEmail = verifiedEmail
        self.stripeCustomerId = stripeCustomerId
        self.entitlements = entitlements
        self.features = features
        self.customerProperties = customerProperties
        self.webContext = webContext
        self.authoredExperienceId = authoredExperienceId
        self.returnRoute = returnRoute
        self.returnParams = returnParams
        self.returnMode = returnMode
        self.persistedState = persistedState
        self.sessionId = sessionId
        self.cancelled = cancelled
    }
}

// MARK: - Web Surface Session Models

/// Parameters for preparing a pre-staged App-to-Web surface session (`POST /v1/web/sessions/prepare`).
public struct WebSessionRequest: Equatable, Sendable {
    /// Authored Experience identifier (`[A-Za-z0-9_-]{1,128}`), required with `targetRoute` unless `experienceId` is provided.
    public let authoredExperienceId: String?

    /// Platform-scoped Experience identifier (`[A-Za-z0-9_-]{1,128}`), accepted as an alternative to `authoredExperienceId`.
    public let experienceId: String?

    /// Optional published Experience version identifier to validate against the live hosted release.
    public let experienceVersionId: String?

    /// Declared `surface="web"` route name to render inside the hosted web Experience.
    public let targetRoute: String?

    /// Named route parameters for `targetRoute`.
    public let targetParams: [String: String]?

    /// Raw query string (without leading `?`) passed to `targetRoute`.
    public let targetQuery: String?

    /// Serializable persisted Experience state carried from native onto the hosted web surface.
    public let persistedState: [String: WebJSONValue]?

    /// Optional product identifier or Stripe price alias from the App's web catalog.
    public let productId: String?

    /// Optional BCP-47 locale tag for the hosted web screen.
    public let locale: String?

    /// Optional customer email prefilled into hosted checkout or forms.
    public let customerEmail: String?

    public init(
        authoredExperienceId: String? = nil,
        experienceId: String? = nil,
        experienceVersionId: String? = nil,
        targetRoute: String? = nil,
        targetParams: [String: String]? = nil,
        targetQuery: String? = nil,
        persistedState: [String: WebJSONValue]? = nil,
        productId: String? = nil,
        locale: String? = nil,
        customerEmail: String? = nil
    ) {
        self.authoredExperienceId = authoredExperienceId
        self.experienceId = experienceId
        self.experienceVersionId = experienceVersionId
        self.targetRoute = targetRoute
        self.targetParams = targetParams
        self.targetQuery = targetQuery
        self.persistedState = persistedState
        self.productId = productId
        self.locale = locale
        self.customerEmail = customerEmail
    }
}

/// Internal identity scope captured when the SDK prepares a `WebSession`.
package struct WebSessionScope: Equatable, Sendable {
    package let coreInstanceId: UUID
    package let installId: UUID
    package let distinctId: String
    package let personGeneration: UInt64

    package init(
        coreInstanceId: UUID,
        installId: UUID,
        distinctId: String,
        personGeneration: UInt64
    ) {
        self.coreInstanceId = coreInstanceId
        self.installId = installId
        self.distinctId = distinctId
        self.personGeneration = personGeneration
    }
}

/// Pre-staged App-to-Web surface session returned by `POST /v1/web/sessions/prepare`.
public struct WebSession: Equatable, Sendable {
    /// Server-assigned Web Surface Session identifier (`wss_*`).
    public let sessionId: String

    /// Short-lived hosted session URL (`https://<slug>.nuxie.app/s/<token>`) to open in the browser.
    public let sessionUrl: URL

    /// Timestamp after which the session URL can no longer start a hosted web surface session.
    public let expiresAt: Date

    /// Optional pre-created Stripe Checkout Session ID (`cs_*`) when pre-staged by the server.
    public let precreatedStripeSessionId: String?

    /// Identity and install scope recorded when prepared by `WebFunnelService` (excluded from public equality).
    package let preparedScope: WebSessionScope?

    public init(
        sessionId: String,
        sessionUrl: URL,
        expiresAt: Date,
        precreatedStripeSessionId: String? = nil
    ) {
        self.sessionId = sessionId
        self.sessionUrl = sessionUrl
        self.expiresAt = expiresAt
        self.precreatedStripeSessionId = precreatedStripeSessionId
        self.preparedScope = nil
    }

    package init(
        sessionId: String,
        sessionUrl: URL,
        expiresAt: Date,
        precreatedStripeSessionId: String? = nil,
        preparedScope: WebSessionScope?
    ) {
        self.sessionId = sessionId
        self.sessionUrl = sessionUrl
        self.expiresAt = expiresAt
        self.precreatedStripeSessionId = precreatedStripeSessionId
        self.preparedScope = preparedScope
    }

    public static func == (lhs: WebSession, rhs: WebSession) -> Bool {
        lhs.sessionId == rhs.sessionId
            && lhs.sessionUrl == rhs.sessionUrl
            && lhs.expiresAt == rhs.expiresAt
            && lhs.precreatedStripeSessionId == rhs.precreatedStripeSessionId
    }
}

/// Lifecycle snapshot returned by `GET /v1/web/sessions/:id/status`.
public struct WebSessionStatus: Equatable, Sendable {
    /// Server-assigned Web Surface Session identifier (`wss_*`).
    public let sessionId: String

    /// Current lifecycle state of the hosted web session.
    public let status: WebSessionLifecycleStatus

    /// Authored Experience identifier associated with the session, when present.
    public let authoredExperienceId: String?

    /// Target hosted web route originally opened by the session, when present.
    public let targetRoute: String?

    /// Target native route to resume onto upon completion, when present.
    public let returnRoute: String?

    /// Named route parameters for `returnRoute`, when present.
    public let returnParams: [String: String]?

    /// Navigation mode to apply when resuming `returnRoute`, when present.
    public let returnMode: WebReturnMode?

    /// Updated persisted Experience state committed by the hosted web surface, when present.
    public let persistedState: [String: WebJSONValue]?

    /// Claim token minted for redemption during foreground reconciliation, when available.
    public let claimToken: String?

    /// Completion timestamp recorded by the server, when completed.
    public let completedAt: Date?

    /// Session expiration timestamp.
    public let expiresAt: Date

    public init(
        sessionId: String,
        status: WebSessionLifecycleStatus,
        authoredExperienceId: String? = nil,
        targetRoute: String? = nil,
        returnRoute: String? = nil,
        returnParams: [String: String]? = nil,
        returnMode: WebReturnMode? = nil,
        persistedState: [String: WebJSONValue]? = nil,
        claimToken: String? = nil,
        completedAt: Date? = nil,
        expiresAt: Date
    ) {
        self.sessionId = sessionId
        self.status = status
        self.authoredExperienceId = authoredExperienceId
        self.targetRoute = targetRoute
        self.returnRoute = returnRoute
        self.returnParams = returnParams
        self.returnMode = returnMode
        self.persistedState = persistedState
        self.claimToken = claimToken
        self.completedAt = completedAt
        self.expiresAt = expiresAt
    }
}

// MARK: - Errors

/// Structured error surfaced by Web2App claim redemption and Web Surface Session APIs.
public struct WebFunnelError: LocalizedError, Equatable, Sendable {
    /// Stable machine-readable error code (server error code or client validation/transport code).
    public let code: String

    /// Human-readable error message.
    public let message: String

    /// HTTP status code when returned by the Nuxie API.
    public let statusCode: Int?

    /// Self-serve subscription portal URL (`/manage`) when returned for expired/used claims.
    public let manageURL: URL?

    /// Server-supplied retry hint in seconds when present (`Retry-After`).
    public let retryAfter: TimeInterval?

    /// Whether retrying the operation later may succeed.
    public let isRetryable: Bool

    public var errorDescription: String? {
        message
    }

    public init(
        code: String,
        message: String,
        statusCode: Int? = nil,
        manageURL: URL? = nil,
        retryAfter: TimeInterval? = nil,
        isRetryable: Bool = false
    ) {
        self.code = code
        self.message = message
        self.statusCode = statusCode
        self.manageURL = manageURL
        self.retryAfter = retryAfter
        self.isRetryable = isRetryable
    }
}
