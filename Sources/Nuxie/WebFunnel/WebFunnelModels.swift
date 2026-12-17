import Foundation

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

/// Sanitized web funnel context carried from web checkout into the native app.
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

/// Authoritative server outcome for redeeming a Web2App or Breakout return claim token.
public struct WebClaimRedemptionResult: Equatable, Sendable {
    /// Redemption status returned by the server (for example, `"redeemed"`).
    public let status: String

    /// Identity reconciliation outcome (for example, `"folded_web_person"` or `"attached_purchase"`).
    public let outcome: String

    /// Claim kind (for example, `"web_claim"` or `"breakout_return"`).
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

    /// Originating web funnel context (quiz answers, attribution, experience metadata), when present.
    public let webContext: WebClaimContext?

    /// Associated Breakout session ID when returning from an App2Web Breakout checkout.
    public let breakoutId: String?

    /// Convenience flag indicating whether this claim returned from an App2Web Breakout checkout.
    public var isBreakoutReturn: Bool {
        kind == "breakout_return"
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
        webContext: WebClaimContext? = nil,
        breakoutId: String? = nil
    ) {
        self.status = status
        self.outcome = outcome
        self.kind = kind
        self.personId = personId
        self.verifiedEmail = verifiedEmail
        self.stripeCustomerId = stripeCustomerId
        self.entitlements = entitlements
        self.features = features
        self.webContext = webContext
        self.breakoutId = breakoutId
    }
}

// MARK: - Breakout Checkout Models

/// Parameters for preparing a pre-staged App2Web Breakout checkout session.
public struct WebBreakoutRequest: Equatable, Sendable {
    /// Experience identifier rendered on the web checkout mirror (`[A-Za-z0-9_-]{1,128}`).
    public let experienceId: String

    /// Product identifier or Stripe price alias from the App's web catalog.
    public let productId: String

    /// Optional experiment variant identifier to mirror on the web page.
    public let variantId: String?

    /// Optional BCP-47 locale tag for the web checkout mirror.
    public let locale: String?

    /// Optional serializable screen state mirrored onto the Breakout web experience.
    public let screenState: [String: AppActionValue]

    /// Optional customer email prefilled into Stripe Embedded Checkout.
    public let customerEmail: String?

    public init(
        experienceId: String,
        productId: String,
        variantId: String? = nil,
        locale: String? = nil,
        screenState: [String: AppActionValue] = [:],
        customerEmail: String? = nil
    ) {
        self.experienceId = experienceId
        self.productId = productId
        self.variantId = variantId
        self.locale = locale
        self.screenState = screenState
        self.customerEmail = customerEmail
    }
}

/// Internal identity scope captured when the SDK prepares a `WebBreakoutSession`.
package struct WebBreakoutScope: Equatable, Sendable {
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

/// Pre-staged App2Web Breakout session returned by `POST /v1/web/breakouts/prepare`.
public struct WebBreakoutSession: Equatable, Sendable {
    /// Server-assigned Breakout session identifier.
    public let breakoutId: String

    /// Short-lived entry URL (`https://<slug>.nuxie.app/b/<entry_token>`) to open in the browser.
    public let entryURL: URL

    /// Timestamp after which the Breakout entry URL can no longer start a new checkout.
    public let expiresAt: Date

    /// Identity and install scope recorded when prepared by `WebFunnelService` (excluded from public equality).
    package let preparedScope: WebBreakoutScope?

    public init(
        breakoutId: String,
        entryURL: URL,
        expiresAt: Date
    ) {
        self.breakoutId = breakoutId
        self.entryURL = entryURL
        self.expiresAt = expiresAt
        self.preparedScope = nil
    }

    package init(
        breakoutId: String,
        entryURL: URL,
        expiresAt: Date,
        preparedScope: WebBreakoutScope?
    ) {
        self.breakoutId = breakoutId
        self.entryURL = entryURL
        self.expiresAt = expiresAt
        self.preparedScope = preparedScope
    }

    public static func == (lhs: WebBreakoutSession, rhs: WebBreakoutSession) -> Bool {
        lhs.breakoutId == rhs.breakoutId
            && lhs.entryURL == rhs.entryURL
            && lhs.expiresAt == rhs.expiresAt
    }
}

// MARK: - Errors

/// Structured error surfaced by Web2App claim redemption and App2Web Breakout APIs.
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
