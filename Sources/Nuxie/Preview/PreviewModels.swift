import Foundation
#if canImport(UIKit) && os(iOS)
import UIKit
#endif

// MARK: - Runtime Mode

/// Active execution mode of the Nuxie SDK derived from the configured publishable API key
/// and any active or ended `PreviewSession` override.
public enum NuxieRuntimeMode: String, Equatable, Hashable, Sendable {
    /// Production channel (`pk_live_*`).
    case production = "production"
    /// Isolated ephemeral `PreviewSession` override (`ps:*`).
    case previewSession = "preview_session"
    /// Legacy Test API key (`pk_test_*`).
    case legacyTest = "legacy_test"

    /// Resolves the base channel mode for a publishable API key.
    public static func forPublishableKey(_ apiKey: String) -> NuxieRuntimeMode {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("pk_live_") {
            return .production
        }
        return .legacyTest
    }
}

// MARK: - Preview Session Domain Types

/// Pinning policy for a `PreviewSession` target (Draft build or Production release).
public enum PreviewPinMode: String, Codable, Equatable, Hashable, Sendable {
    case pinned = "pinned"
    case followHead = "follow_head"
}

/// Whether a `PreviewSession` targets a Draft or a Production release.
public enum PreviewTargetKind: String, Codable, Equatable, Hashable, Sendable {
    case draft = "draft"
    case production = "production"
}

/// Authoritative reason why a `PreviewSession` ended (`HTTP 410 preview_session_ended`).
public enum PreviewSessionEndedReason: Equatable, Hashable, Sendable, Codable {
    case expired
    case revoked
    case draftPublished
    case draftDiscarded
    case releaseSuperseded
    case platformMismatch
    case other(String)

    public init(rawValue: String) {
        switch rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "expired":
            self = .expired
        case "revoked":
            self = .revoked
        case "draft_published":
            self = .draftPublished
        case "draft_discarded":
            self = .draftDiscarded
        case "release_superseded":
            self = .releaseSuperseded
        case "platform_mismatch":
            self = .platformMismatch
        default:
            let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            self = trimmed.isEmpty ? .revoked : .other(trimmed)
        }
    }

    public var rawValue: String {
        switch self {
        case .expired: return "expired"
        case .revoked: return "revoked"
        case .draftPublished: return "draft_published"
        case .draftDiscarded: return "draft_discarded"
        case .releaseSuperseded: return "release_superseded"
        case .platformMismatch: return "platform_mismatch"
        case .other(let value): return value
        }
    }

    /// Human-readable explanation displayed in the blocking ended sheet.
    public var displayMessage: String {
        switch self {
        case .expired:
            return "This preview session has expired."
        case .revoked:
            return "This preview session was revoked."
        case .draftPublished:
            return "The previewed Draft has been published."
        case .draftDiscarded:
            return "The previewed Draft was discarded."
        case .releaseSuperseded:
            return "The pinned Production release has been superseded by a newer release."
        case .platformMismatch:
            return "This preview session does not match this app platform or channel."
        case .other(let reason):
            return "This preview session ended (\(reason))."
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self.init(rawValue: raw)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Remote W25 preview command envelope returned on `/v1/preview/heartbeat`, `/v1/sync`, and `/v1/wait`.
public struct PreviewCommand: Codable, Equatable, Hashable, Sendable {
    public let kind: String
    public let experienceId: String
    public let pushSeq: Int

    public init(kind: String = "show_experience", experienceId: String, pushSeq: Int) {
        self.kind = kind
        self.experienceId = experienceId
        self.pushSeq = pushSeq
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case experienceId = "experience_id"
        case pushSeq = "push_seq"
    }
}

/// Combined W25 preview push command metadata extracted from response bodies or headers.
package struct PreviewCommandMetadata: Equatable, Sendable {
    package let pushSeq: Int
    package let lastPushedExperienceId: String?
    package let initialExperienceId: String?
    package let previewCommand: PreviewCommand?

    package init(
        pushSeq: Int = 0,
        lastPushedExperienceId: String? = nil,
        initialExperienceId: String? = nil,
        previewCommand: PreviewCommand? = nil
    ) {
        self.pushSeq = max(0, pushSeq)
        self.lastPushedExperienceId = Self.nonEmpty(lastPushedExperienceId)
        self.initialExperienceId = Self.nonEmpty(initialExperienceId)
        self.previewCommand = previewCommand
    }

    /// Effective monotonic `push_seq` across top-level metadata and any `show_experience` command.
    package var effectivePushSeq: Int {
        let commandSeq = (previewCommand?.kind == "show_experience") ? max(0, previewCommand?.pushSeq ?? 0) : 0
        return max(pushSeq, commandSeq)
    }

    /// Resolves the pushed `show_experience` command if a positive `push_seq` and experience ID are present.
    package var showExperienceCommand: (experienceId: String, pushSeq: Int)? {
        if let command = previewCommand,
           command.kind == "show_experience",
           command.pushSeq > 0,
           let expId = Self.nonEmpty(command.experienceId) {
            return (expId, command.pushSeq)
        }
        if pushSeq > 0, let expId = lastPushedExperienceId {
            return (expId, pushSeq)
        }
        return nil
    }

    /// Merges two optional preview command envelopes, keeping the higher monotonic `push_seq`
    /// (preferring `rhs` on ties so newer responses win) while preserving non-nil identifiers
    /// and never pairing a nested command from an older `push_seq` with a newer sequence.
    package static func merge(
        _ lhs: PreviewCommandMetadata?,
        _ rhs: PreviewCommandMetadata?
    ) -> PreviewCommandMetadata? {
        guard let lhs else { return rhs }
        guard let rhs else { return lhs }
        let useRight = rhs.effectivePushSeq >= lhs.effectivePushSeq
        let primary = useRight ? rhs : lhs
        let secondary = useRight ? lhs : rhs
        let seq = max(lhs.effectivePushSeq, rhs.effectivePushSeq)
        let sameSeq = lhs.effectivePushSeq == rhs.effectivePushSeq
        let lastExp: String?
        if sameSeq {
            lastExp = primary.showExperienceCommand?.experienceId
                ?? primary.lastPushedExperienceId
                ?? secondary.showExperienceCommand?.experienceId
                ?? secondary.lastPushedExperienceId
        } else {
            lastExp = primary.showExperienceCommand?.experienceId
                ?? primary.lastPushedExperienceId
        }
        let command: PreviewCommand?
        if let primaryCommand = primary.previewCommand {
            command = primaryCommand
        } else if let winner = primary.showExperienceCommand {
            command = PreviewCommand(experienceId: winner.experienceId, pushSeq: winner.pushSeq)
        } else if sameSeq {
            command = secondary.previewCommand
        } else {
            command = nil
        }
        return PreviewCommandMetadata(
            pushSeq: seq,
            lastPushedExperienceId: lastExp,
            initialExperienceId: rhs.initialExperienceId ?? lhs.initialExperienceId,
            previewCommand: command
        )
    }

    /// Returns `true` when `newer` already covers every actionable push or initial-experience
    /// signal carried by `self`, avoiding redundant delivery after a follow-up `/v1/sync`.
    package func isCoveredBy(_ newer: PreviewCommandMetadata?) -> Bool {
        guard let newer else { return false }
        if let ownCommand = showExperienceCommand {
            guard let newerCommand = newer.showExperienceCommand else { return false }
            return newerCommand.pushSeq >= ownCommand.pushSeq
        }
        if initialExperienceId != nil {
            return newer.initialExperienceId != nil || newer.showExperienceCommand != nil
        }
        return true
    }

    private static func nonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// Public metadata describing an active or ended `PreviewSession`.
/// The raw bearer `sessionToken` is intentionally excluded from this public value type.
public struct PreviewSessionInfo: Codable, Equatable, Hashable, Sendable {
    public let sessionId: String
    public let targetKind: PreviewTargetKind
    public let draftId: String?
    public let draftName: String?
    public let draftSlug: String?
    public let targetReleaseId: String?
    public let pinMode: PreviewPinMode
    public let buildId: String?
    public let stateGeneration: Int
    public let clockOffsetSecs: Int64
    public let expiresAt: Date
    public let initialExperienceId: String?
    public let lastPushedExperienceId: String?
    public let pushSeq: Int
    public let deviceName: String?

    public init(
        sessionId: String,
        draftId: String? = nil,
        draftName: String? = nil,
        draftSlug: String? = nil,
        targetReleaseId: String? = nil,
        pinMode: PreviewPinMode = .followHead,
        buildId: String? = nil,
        stateGeneration: Int = 1,
        clockOffsetSecs: Int64 = 0,
        expiresAt: Date,
        initialExperienceId: String? = nil,
        lastPushedExperienceId: String? = nil,
        pushSeq: Int = 0,
        deviceName: String? = nil
    ) {
        self.sessionId = sessionId
        self.targetKind = (draftId?.isEmpty == false) ? .draft : .production
        self.draftId = draftId
        self.draftName = draftName
        self.draftSlug = draftSlug
        self.targetReleaseId = targetReleaseId
        self.pinMode = pinMode
        self.buildId = buildId
        self.stateGeneration = max(1, stateGeneration)
        self.clockOffsetSecs = clockOffsetSecs
        self.expiresAt = expiresAt
        self.initialExperienceId = initialExperienceId
        self.lastPushedExperienceId = lastPushedExperienceId
        self.pushSeq = max(0, pushSeq)
        self.deviceName = deviceName
    }

    /// Server runtime namespace for this session and generation (`ps:<session_id>_g<gen>`).
    public var namespace: String {
        "ps:\(sessionId)_g\(stateGeneration)"
    }

    /// Compact label for the Preview Pill badge.
    public var badgeTitle: String {
        switch targetKind {
        case .draft:
            if let draftName, !draftName.isEmpty {
                return "Draft · \(draftName)"
            }
            if let draftSlug, !draftSlug.isEmpty {
                return "Draft · \(draftSlug)"
            }
            return "Draft"
        case .production:
            return "Production"
        }
    }
}

/// Lifecycle state of the SDK's `PreviewSession` overlay.
public enum PreviewSessionState: Equatable, Sendable {
    /// Normal channel mode (`.production` or `.legacyTest`).
    case inactive
    /// Active isolated `PreviewSession` (`ps:*`).
    case active(PreviewSessionInfo)
    /// Fail-closed ended state (`HTTP 410 preview_session_ended`).
    /// Live API fallback is blocked until the user explicitly exits or reconnects.
    case ended(session: PreviewSessionInfo?, reason: PreviewSessionEndedReason)

    public var isActive: Bool {
        if case .active = self { return true }
        return false
    }

    public var isEnded: Bool {
        if case .ended = self { return true }
        return false
    }

    public var isPreviewMode: Bool {
        if case .inactive = self { return false }
        return true
    }

    public var session: PreviewSessionInfo? {
        switch self {
        case .inactive:
            return nil
        case .active(let info):
            return info
        case .ended(let info, _):
            return info
        }
    }

    public var endedReason: PreviewSessionEndedReason? {
        if case .ended(_, let reason) = self {
            return reason
        }
        return nil
    }
}

/// Result of a simulated purchase executed via `POST /v1/preview/simulate-purchase`.
public struct SimulatedPurchaseResult: Equatable, Sendable {
    public let now: Date
    public let recorded: String
    public let productId: String
    public let transactionId: String
    public let simulated: Bool

    public init(
        now: Date,
        recorded: String,
        productId: String,
        transactionId: String,
        simulated: Bool = true
    ) {
        self.now = now
        self.recorded = recorded
        self.productId = productId
        self.transactionId = transactionId
        self.simulated = simulated
    }
}

/// Outcome of routing an incoming URL through `NuxieSDK.shared.handleDeepLink(_:)`.
public enum NuxieDeepLinkResult: Equatable, Sendable {
    /// The URL started or reconnected a Host-App `PreviewSession`.
    case previewSession(PreviewSessionInfo)
    /// The URL redeemed a Web2App or Web Surface Session return claim token.
    case webClaim(WebClaimRedemptionResult)
}

/// Errors thrown by PreviewSession APIs.
public enum PreviewSessionError: LocalizedError, Equatable, Sendable {
    case notConfigured
    case previewDisabledInBuild
    case userCancelled
    case invalidPreviewURL
    case invalidBootstrapToken
    case overrideDisabled(message: String)
    case draftBuildRequired(message: String)
    case sessionRequired(message: String)
    case sessionEnded(PreviewSessionEndedReason)
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "Nuxie SDK is not configured."
        case .previewDisabledInBuild:
            return "Preview sessions are disabled in this build."
        case .userCancelled:
            return "Preview session was cancelled."
        case .invalidPreviewURL:
            return "URL does not carry a valid Nuxie preview token."
        case .invalidBootstrapToken:
            return "Preview bootstrap token is empty or invalid."
        case .overrideDisabled(let message):
            return message
        case .draftBuildRequired(let message):
            return message
        case .sessionRequired(let message):
            return message
        case .sessionEnded(let reason):
            return reason.displayMessage
        case .networkError(let message):
            return message
        }
    }
}

// MARK: - Device Name Sanitization (`preview.rs::sanitize_device_name`)

/// Unicode-safe device name sanitizer matching `apps/nuxie-device/src/preview.rs::sanitize_device_name`
/// byte-for-byte: strips control characters, collapses whitespace runs, trims edges, and caps at
/// 64 Unicode scalar values without splitting surrogate pairs or multi-byte UTF-8 sequences.
package enum PreviewDeviceName {
    package static let maxScalarCount = 64

    package static func sanitize(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var cleaned = String()
        cleaned.unicodeScalars.reserveCapacity(raw.unicodeScalars.count)
        for scalar in raw.unicodeScalars {
            if scalar.properties.generalCategory == .control {
                cleaned.unicodeScalars.append(" ")
            } else {
                cleaned.unicodeScalars.append(scalar)
            }
        }
        let tokens = cleaned.unicodeScalars
            .split(whereSeparator: { $0.properties.isWhitespace })
            .map { String(String.UnicodeScalarView($0)) }
        guard !tokens.isEmpty else { return nil }
        let collapsed = tokens.joined(separator: " ")
        let truncated = String(collapsed.unicodeScalars.prefix(maxScalarCount))
        let finalName = truncated.trimmingCharacters(in: .whitespacesAndNewlines)
        return finalName.isEmpty ? nil : finalName
    }

    @MainActor
    package static func currentPlatformDeviceName() -> String? {
        #if canImport(UIKit) && os(iOS)
        return sanitize(UIDevice.current.name)
        #elseif os(macOS)
        return sanitize(Host.current().localizedName ?? "Mac")
        #else
        return nil
        #endif
    }
}

// MARK: - Wire Models (`/v1/preview/*`)

package enum PreviewWireHeaders {
    package static let previewSession = "X-Nuxie-Preview-Session"
    package static let urlSchemes = "X-Nuxie-URL-Schemes"
    package static let originPushSeq = "x-nuxie-preview-push-seq"
    package static let originLastExperience = "x-nuxie-preview-last-experience"
    package static let originInitialExperience = "x-nuxie-preview-initial-experience"
}

package struct PreviewRedeemRequest: Codable, Equatable, Sendable {
    package let key: String
    package let bootstrapToken: String
    package let installId: String?
    package let deviceName: String?

    package init(
        key: String,
        bootstrapToken: String,
        installId: UUID? = nil,
        deviceName: String? = nil
    ) {
        self.key = key
        self.bootstrapToken = bootstrapToken
        self.installId = installId?.uuidString.lowercased()
        self.deviceName = PreviewDeviceName.sanitize(deviceName)
    }

    private enum CodingKeys: String, CodingKey {
        case key
        case bootstrapToken = "bootstrap_token"
        case installId = "install_id"
        case deviceName = "device_name"
    }
}

package struct PreviewRedeemResponse: Codable, Equatable, Sendable {
    package let sessionToken: String
    package let sessionId: String
    package let draftId: String?
    package let draftName: String?
    package let draftSlug: String?
    package let targetReleaseId: String?
    package let pinMode: PreviewPinMode
    package let buildId: String?
    package let stateGeneration: Int
    package let clockOffsetSecs: Int64
    package let expiresAt: Date
    package let initialExperienceId: String?
    package let lastPushedExperienceId: String?
    package let pushSeq: Int
    package let deviceName: String?

    package init(
        sessionToken: String,
        sessionId: String,
        draftId: String? = nil,
        draftName: String? = nil,
        draftSlug: String? = nil,
        targetReleaseId: String? = nil,
        pinMode: PreviewPinMode = .followHead,
        buildId: String? = nil,
        stateGeneration: Int = 1,
        clockOffsetSecs: Int64 = 0,
        expiresAt: Date,
        initialExperienceId: String? = nil,
        lastPushedExperienceId: String? = nil,
        pushSeq: Int = 0,
        deviceName: String? = nil
    ) {
        self.sessionToken = sessionToken
        self.sessionId = sessionId
        self.draftId = draftId
        self.draftName = draftName
        self.draftSlug = draftSlug
        self.targetReleaseId = targetReleaseId
        self.pinMode = pinMode
        self.buildId = buildId
        self.stateGeneration = stateGeneration
        self.clockOffsetSecs = clockOffsetSecs
        self.expiresAt = expiresAt
        self.initialExperienceId = initialExperienceId
        self.lastPushedExperienceId = lastPushedExperienceId
        self.pushSeq = pushSeq
        self.deviceName = deviceName
    }

    private enum CodingKeys: String, CodingKey {
        case sessionToken = "session_token"
        case sessionId = "session_id"
        case draftId = "draft_id"
        case draftName = "draft_name"
        case draftSlug = "draft_slug"
        case targetReleaseId = "target_release_id"
        case pinMode = "pin_mode"
        case buildId = "build_id"
        case stateGeneration = "state_generation"
        case clockOffsetSecs = "clock_offset_secs"
        case expiresAt = "expires_at"
        case initialExperienceId = "initial_experience_id"
        case lastPushedExperienceId = "last_pushed_experience_id"
        case pushSeq = "push_seq"
        case deviceName = "device_name"
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.sessionToken = try container.decode(String.self, forKey: .sessionToken)
        self.sessionId = try container.decode(String.self, forKey: .sessionId)
        self.draftId = try container.decodeIfPresent(String.self, forKey: .draftId)
        self.draftName = try container.decodeIfPresent(String.self, forKey: .draftName)
        self.draftSlug = try container.decodeIfPresent(String.self, forKey: .draftSlug)
        self.targetReleaseId = try container.decodeIfPresent(String.self, forKey: .targetReleaseId)
        self.pinMode = try container.decodeIfPresent(PreviewPinMode.self, forKey: .pinMode) ?? .followHead
        self.buildId = try container.decodeIfPresent(String.self, forKey: .buildId)
        self.stateGeneration = try container.decodeIfPresent(Int.self, forKey: .stateGeneration) ?? 1
        self.clockOffsetSecs = try container.decodeIfPresent(Int64.self, forKey: .clockOffsetSecs) ?? 0
        self.expiresAt = try container.decode(Date.self, forKey: .expiresAt)
        self.initialExperienceId = try container.decodeIfPresent(String.self, forKey: .initialExperienceId)
        self.lastPushedExperienceId = try container.decodeIfPresent(String.self, forKey: .lastPushedExperienceId)
        self.pushSeq = try container.decodeIfPresent(Int.self, forKey: .pushSeq) ?? 0
        self.deviceName = try container.decodeIfPresent(String.self, forKey: .deviceName)
    }

    package var sessionInfo: PreviewSessionInfo {
        PreviewSessionInfo(
            sessionId: sessionId,
            draftId: draftId,
            draftName: draftName,
            draftSlug: draftSlug,
            targetReleaseId: targetReleaseId,
            pinMode: pinMode,
            buildId: buildId,
            stateGeneration: stateGeneration,
            clockOffsetSecs: clockOffsetSecs,
            expiresAt: expiresAt,
            initialExperienceId: initialExperienceId,
            lastPushedExperienceId: lastPushedExperienceId,
            pushSeq: pushSeq,
            deviceName: deviceName
        )
    }

    package var commandMetadata: PreviewCommandMetadata {
        PreviewCommandMetadata(
            pushSeq: pushSeq,
            lastPushedExperienceId: lastPushedExperienceId,
            initialExperienceId: initialExperienceId
        )
    }
}

package struct PreviewHeartbeatResponse: Codable, Equatable, Sendable {
    package let sessionId: String
    package let status: String
    package let draftId: String?
    package let targetReleaseId: String?
    package let pinMode: PreviewPinMode
    package let stateGeneration: Int
    package let clockOffsetSecs: Int64
    package let deviceName: String?
    package let expiresAt: Date
    package let pushSeq: Int
    package let lastPushedExperienceId: String?
    package let initialExperienceId: String?
    package let previewCommand: PreviewCommand?

    package init(
        sessionId: String,
        status: String = "active",
        draftId: String? = nil,
        targetReleaseId: String? = nil,
        pinMode: PreviewPinMode = .followHead,
        stateGeneration: Int = 1,
        clockOffsetSecs: Int64 = 0,
        deviceName: String? = nil,
        expiresAt: Date,
        pushSeq: Int = 0,
        lastPushedExperienceId: String? = nil,
        initialExperienceId: String? = nil,
        previewCommand: PreviewCommand? = nil
    ) {
        self.sessionId = sessionId
        self.status = status
        self.draftId = draftId
        self.targetReleaseId = targetReleaseId
        self.pinMode = pinMode
        self.stateGeneration = stateGeneration
        self.clockOffsetSecs = clockOffsetSecs
        self.deviceName = deviceName
        self.expiresAt = expiresAt
        self.pushSeq = pushSeq
        self.lastPushedExperienceId = lastPushedExperienceId
        self.initialExperienceId = initialExperienceId
        self.previewCommand = previewCommand
    }

    private enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case status
        case draftId = "draft_id"
        case targetReleaseId = "target_release_id"
        case pinMode = "pin_mode"
        case stateGeneration = "state_generation"
        case clockOffsetSecs = "clock_offset_secs"
        case deviceName = "device_name"
        case expiresAt = "expires_at"
        case pushSeq = "push_seq"
        case lastPushedExperienceId = "last_pushed_experience_id"
        case initialExperienceId = "initial_experience_id"
        case previewCommand = "preview_command"
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.sessionId = try container.decode(String.self, forKey: .sessionId)
        self.status = try container.decodeIfPresent(String.self, forKey: .status) ?? "active"
        self.draftId = try container.decodeIfPresent(String.self, forKey: .draftId)
        self.targetReleaseId = try container.decodeIfPresent(String.self, forKey: .targetReleaseId)
        self.pinMode = try container.decodeIfPresent(PreviewPinMode.self, forKey: .pinMode) ?? .followHead
        self.stateGeneration = try container.decodeIfPresent(Int.self, forKey: .stateGeneration) ?? 1
        self.clockOffsetSecs = try container.decodeIfPresent(Int64.self, forKey: .clockOffsetSecs) ?? 0
        self.deviceName = try container.decodeIfPresent(String.self, forKey: .deviceName)
        self.expiresAt = try container.decode(Date.self, forKey: .expiresAt)
        self.pushSeq = try container.decodeIfPresent(Int.self, forKey: .pushSeq) ?? 0
        self.lastPushedExperienceId = try container.decodeIfPresent(String.self, forKey: .lastPushedExperienceId)
        self.initialExperienceId = try container.decodeIfPresent(String.self, forKey: .initialExperienceId)
        self.previewCommand = try container.decodeIfPresent(PreviewCommand.self, forKey: .previewCommand)
    }

    package var commandMetadata: PreviewCommandMetadata {
        PreviewCommandMetadata(
            pushSeq: pushSeq,
            lastPushedExperienceId: lastPushedExperienceId,
            initialExperienceId: initialExperienceId,
            previewCommand: previewCommand
        )
    }
}

package struct PreviewResetRequest: Codable, Equatable, Sendable {
    package let resetClock: Bool

    package init(resetClock: Bool = true) {
        self.resetClock = resetClock
    }

    private enum CodingKeys: String, CodingKey {
        case resetClock = "reset_clock"
    }
}

package struct PreviewResetResponse: Codable, Equatable, Sendable {
    package let sessionId: String
    package let stateGeneration: Int
    package let namespace: String?
    package let clockOffsetSecs: Int64
    package let buildId: String?
    package let pushSeq: Int
    package let lastPushedExperienceId: String?
    package let expiresAt: Date?

    package init(
        sessionId: String,
        stateGeneration: Int,
        namespace: String? = nil,
        clockOffsetSecs: Int64 = 0,
        buildId: String? = nil,
        pushSeq: Int = 0,
        lastPushedExperienceId: String? = nil,
        expiresAt: Date? = nil
    ) {
        self.sessionId = sessionId
        self.stateGeneration = stateGeneration
        self.namespace = namespace
        self.clockOffsetSecs = clockOffsetSecs
        self.buildId = buildId
        self.pushSeq = pushSeq
        self.lastPushedExperienceId = lastPushedExperienceId
        self.expiresAt = expiresAt
    }

    private enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case stateGeneration = "state_generation"
        case namespace
        case clockOffsetSecs = "clock_offset_secs"
        case buildId = "build_id"
        case pushSeq = "push_seq"
        case lastPushedExperienceId = "last_pushed_experience_id"
        case expiresAt = "expires_at"
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.sessionId = try container.decode(String.self, forKey: .sessionId)
        self.stateGeneration = try container.decode(Int.self, forKey: .stateGeneration)
        self.namespace = try container.decodeIfPresent(String.self, forKey: .namespace)
        self.clockOffsetSecs = try container.decodeIfPresent(Int64.self, forKey: .clockOffsetSecs) ?? 0
        self.buildId = try container.decodeIfPresent(String.self, forKey: .buildId)
        self.pushSeq = try container.decodeIfPresent(Int.self, forKey: .pushSeq) ?? 0
        self.lastPushedExperienceId = try container.decodeIfPresent(String.self, forKey: .lastPushedExperienceId)
        self.expiresAt = try container.decodeIfPresent(Date.self, forKey: .expiresAt)
    }

    package var commandMetadata: PreviewCommandMetadata {
        PreviewCommandMetadata(
            pushSeq: pushSeq,
            lastPushedExperienceId: lastPushedExperienceId,
            initialExperienceId: nil
        )
    }
}

package struct PreviewSimulatePurchaseRequest: Codable, Equatable, Sendable {
    package let install: String
    package let productId: String
    package let transactionId: String?
    package let facts: Int64?

    package init(
        install: UUID,
        productId: String,
        transactionId: String? = nil,
        facts: Int64? = nil
    ) {
        self.install = install.uuidString.lowercased()
        self.productId = productId
        self.transactionId = transactionId
        self.facts = facts
    }

    private enum CodingKeys: String, CodingKey {
        case install
        case productId = "product_id"
        case transactionId = "transaction_id"
        case facts
    }
}

package struct PreviewSimulatePurchaseResponse: Codable, Equatable, Sendable {
    package let now: Date
    package let recorded: String
    package let productId: String
    package let transactionId: String
    package let simulated: Bool
    package let facts: SyncFacts?

    package init(
        now: Date,
        recorded: String = "new",
        productId: String,
        transactionId: String,
        simulated: Bool = true,
        facts: SyncFacts? = nil
    ) {
        self.now = now
        self.recorded = recorded
        self.productId = productId
        self.transactionId = transactionId
        self.simulated = simulated
        self.facts = facts
    }

    private enum CodingKeys: String, CodingKey {
        case now
        case recorded
        case productId = "product_id"
        case transactionId = "transaction_id"
        case simulated
        case facts
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.now = try container.decodeIfPresent(Date.self, forKey: .now) ?? Date()
        self.recorded = try container.decodeIfPresent(String.self, forKey: .recorded) ?? "new"
        self.productId = try container.decode(String.self, forKey: .productId)
        self.transactionId = try container.decode(String.self, forKey: .transactionId)
        self.simulated = try container.decodeIfPresent(Bool.self, forKey: .simulated) ?? true
        self.facts = try container.decodeIfPresent(SyncFacts.self, forKey: .facts)
    }

    package var publicResult: SimulatedPurchaseResult {
        SimulatedPurchaseResult(
            now: now,
            recorded: recorded,
            productId: productId,
            transactionId: transactionId,
            simulated: simulated
        )
    }
}

// MARK: - Fail-Closed Transport Directive Controller

/// Transport-layer directive consulted on EVERY non-redeem SDK request to attach
/// `X-Nuxie-Preview-Session` or fail closed when a preview session has ended.
package enum PreviewTransportDirective: Equatable, Sendable {
    /// Normal channel mode (Production / Staging / legacy Test).
    case none
    /// Active PreviewSession: attach `X-Nuxie-Preview-Session` header and `push_seq` on `/v1/wait`.
    case active(sessionToken: String, lastHandledPushSeq: Int)
    /// Fail-closed ended state: reject all non-redeem requests locally so zero calls leak to Production.
    case blockedEnded(reason: PreviewSessionEndedReason)
}

/// Thread-safe, lock-protected transport directive shared between `NuxieSDK` and `NuxieSyncApi`.
package final class PreviewTransportController: @unchecked Sendable {
    private let lock = NSLock()
    private var directive: PreviewTransportDirective = .none

    package init(initialDirective: PreviewTransportDirective = .none) {
        self.directive = initialDirective
    }

    package func currentDirective() -> PreviewTransportDirective {
        lock.withLock { directive }
    }

    package func activate(sessionToken: String, lastHandledPushSeq: Int) {
        lock.withLock {
            directive = .active(sessionToken: sessionToken, lastHandledPushSeq: max(0, lastHandledPushSeq))
        }
    }

    package func updateLastHandledPushSeq(_ pushSeq: Int) {
        lock.withLock {
            if case .active(let token, let current) = directive, pushSeq > current {
                directive = .active(sessionToken: token, lastHandledPushSeq: pushSeq)
            }
        }
    }

    package func markEnded(reason: PreviewSessionEndedReason) {
        lock.withLock {
            directive = .blockedEnded(reason: reason)
        }
    }

    package func clear() {
        lock.withLock {
            directive = .none
        }
    }
}
