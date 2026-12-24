import Foundation

/// Parsed preview bootstrap payload extracted from a Universal Link, custom URL scheme, or
/// pasted dev-menu preview URL (`Spec 7 §3.4`).
package struct ParsedPreviewLink: Equatable, Sendable {
    package let bootstrapToken: String
    package let experienceId: String?

    package init(bootstrapToken: String, experienceId: String? = nil) {
        self.bootstrapToken = bootstrapToken
        self.experienceId = experienceId
    }
}

/// Parses and validates Nuxie `PreviewSession` Universal Links, custom URL scheme deep links,
/// and manual dev-menu bootstrap tokens according to the canonical cross-SDK grammar (`Spec 7 §3.4`).
///
/// Raw bootstrap tokens are never logged.
package enum PreviewURLParser {
    package static let maxBootstrapTokenBytes = 512
    package static let maxExperienceIdBytes = 128

    private static let blockedSchemes: Set<String> = [
        "javascript",
        "data",
        "vbscript",
        "file",
        "content",
        "blob",
        "about",
        "intent",
        "android-app",
        "package",
    ]

    private static let acceptedTokenParams = [
        "token",
        "bootstrap_token",
        "nuxie_preview_token",
    ]

    private static let acceptedExperienceParams = [
        "exp",
        "experience_id",
    ]

    /// Parses a preview deep link or Universal Link into its validated bootstrap token and
    /// optional experience ID hint (`exp` / `experience_id`).
    ///
    /// - Rejects blocked schemes and ANY URL carrying userinfo (`user@` / `user:pass@`).
    /// - Inspects fragment parameters (`#...`) before query parameters (`?...`).
    /// - Enforces strict `^[A-Za-z0-9._~-]{1,512}$` for URL tokens and `^[A-Za-z0-9_-]{1,128}$`
    ///   for optional experience IDs without trimming whitespace.
    package static func parse(_ url: URL) -> ParsedPreviewLink? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = components.scheme?.lowercased(),
              !scheme.isEmpty,
              !blockedSchemes.contains(scheme),
              components.user == nil,
              components.password == nil
        else {
            return nil
        }

        let host = components.host?.lowercased() ?? ""
        let pathSegments = components.path
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        let lowerPathSegments = pathSegments.map { $0.lowercased() }

        let fragmentItems = parseKeyValuePairs(components.percentEncodedFragment)
        let queryItems = parseKeyValuePairs(components.percentEncodedQuery)
        let hasLoosePreviewTokenParam =
            fragmentItems.contains(where: { $0.name == "nuxie_preview_token" }) ||
            queryItems.contains(where: { $0.name == "nuxie_preview_token" })

        let matchesStrictPreviewRoute: Bool
        if scheme == "https" || scheme == "http" {
            guard !host.isEmpty else { return nil }
            if scheme == "http" {
                let isLoopback = host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
                guard isLoopback else { return nil }
            }
            let matchesPlatformBoundPreview =
                lowerPathSegments.count == 2 &&
                lowerPathSegments[0] == "nuxie-preview" &&
                isValidIdentifierSegment(pathSegments[1])
            matchesStrictPreviewRoute =
                lowerPathSegments == ["nuxie-preview"] ||
                matchesPlatformBoundPreview ||
                lowerPathSegments == ["preview"] ||
                lowerPathSegments == ["preview", "redeem"] ||
                lowerPathSegments == ["v1", "preview", "redeem"]
        } else {
            let emptyOrRedeemPath = lowerPathSegments.isEmpty || lowerPathSegments == ["redeem"]
            let matchesCustomHost =
                (host == "nuxie-preview" || host == "preview") && emptyOrRedeemPath
            let matchesLegacyScheme =
                scheme == "nuxie-preview" &&
                (host.isEmpty || host == "nuxie-preview" || host == "preview") &&
                emptyOrRedeemPath
            let matchesCustomPath =
                host.isEmpty && (
                    lowerPathSegments == ["nuxie-preview"] ||
                    lowerPathSegments == ["preview"] ||
                    lowerPathSegments == ["nuxie-preview", "redeem"] ||
                    lowerPathSegments == ["preview", "redeem"]
                )
            matchesStrictPreviewRoute =
                matchesCustomHost ||
                matchesLegacyScheme ||
                matchesCustomPath
        }

        guard matchesStrictPreviewRoute || hasLoosePreviewTokenParam else {
            return nil
        }

        // Fragment parameters always take precedence over query parameters (`Spec 7 §3.4`).
        // On non-preview routes, ONLY accept `nuxie_preview_token` (never generic `token` / `bootstrap_token`).
        let tokenKeys = matchesStrictPreviewRoute ? acceptedTokenParams : ["nuxie_preview_token"]
        let token = extractParam(from: fragmentItems, keys: tokenKeys, validator: isStrictURLToken)
            ?? extractParam(from: queryItems, keys: tokenKeys, validator: isStrictURLToken)
        guard let token else {
            return nil
        }

        let experienceId = extractParam(from: fragmentItems, keys: acceptedExperienceParams, validator: isValidExperienceId)
            ?? extractParam(from: queryItems, keys: acceptedExperienceParams, validator: isValidExperienceId)

        return ParsedPreviewLink(bootstrapToken: token, experienceId: experienceId)
    }

    /// Extracts a validated bootstrap token from a preview deep link or Universal Link.
    package static func extractBootstrapToken(from url: URL) -> String? {
        parse(url)?.bootstrapToken
    }

    /// Parses manual dev-menu / Reconnect sheet input (either a pasted full preview URL or a raw
    /// bootstrap token).
    package static func parseManualInput(_ raw: String) -> ParsedPreviewLink? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("://"), let url = URL(string: trimmed) {
            return parse(url)
        }
        guard isValidManualBootstrapToken(trimmed) else { return nil }
        return ParsedPreviewLink(bootstrapToken: trimmed, experienceId: nil)
    }

    /// Validates a manual dev-menu token or deep-link token matching `apps/nuxie-device/src/preview.rs`.
    /// Also accepts a pasted full preview URL in dev-menu inputs.
    package static func validateBootstrapToken(_ raw: String) -> String? {
        parseManualInput(raw)?.bootstrapToken
    }

    // MARK: - Helpers

    private static func parseKeyValuePairs(_ percentEncoded: String?) -> [(name: String, value: String)] {
        guard let percentEncoded, !percentEncoded.isEmpty else { return [] }
        var pairs: [(String, String)] = []
        for component in percentEncoded.split(separator: "&", omittingEmptySubsequences: true) {
            let parts = component.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let rawName = String(parts[0])
            let rawValue = parts.count > 1 ? String(parts[1]) : ""
            guard let name = decodeFormComponent(rawName),
                  let value = decodeFormComponent(rawValue) else {
                continue
            }
            pairs.append((name, value))
        }
        return pairs
    }

    private static func decodeFormComponent(_ raw: String) -> String? {
        raw.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
    }

    private static func extractParam(
        from items: [(name: String, value: String)],
        keys: [String],
        validator: (String) -> Bool
    ) -> String? {
        for key in keys {
            for item in items where item.name == key {
                if validator(item.value) {
                    return item.value
                }
            }
        }
        return nil
    }

    /// Strict `^[A-Za-z0-9._~-]{1,512}$` token validation for URL parameters (`Spec 7 §3.4`).
    private static func isStrictURLToken(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty, bytes.count <= maxBootstrapTokenBytes else { return false }
        for b in bytes {
            let isAlpha = (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
            let isDigit = (b >= 48 && b <= 57)
            let isAllowedPunct = b == 46 || b == 95 || b == 126 || b == 45 // . _ ~ -
            if !(isAlpha || isDigit || isAllowedPunct) {
                return false
            }
        }
        return true
    }

    /// Manual token input accepts non-empty `<= 512` UTF-8 bytes without whitespace or control chars.
    private static func isValidManualBootstrapToken(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= maxBootstrapTokenBytes else { return false }
        for scalar in value.unicodeScalars {
            if scalar.value == 0 || scalar.properties.generalCategory == .control || scalar.properties.isWhitespace {
                return false
            }
        }
        return true
    }

    /// Strict `^[A-Za-z0-9_-]{1,128}$` validation for `exp` / `experience_id` and `<appPlatformId>`.
    private static func isValidExperienceId(_ value: String) -> Bool {
        isValidIdentifierSegment(value)
    }

    private static func isValidIdentifierSegment(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty, bytes.count <= maxExperienceIdBytes else { return false }
        for b in bytes {
            let isAlpha = (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
            let isDigit = (b >= 48 && b <= 57)
            let isAllowedPunct = b == 95 || b == 45 // _ -
            if !(isAlpha || isDigit || isAllowedPunct) {
                return false
            }
        }
        return true
    }
}

/// Collects and filters registered app URL schemes across ALL `CFBundleURLTypes` entries
/// for `X-Nuxie-URL-Schemes` runtime auto-discovery (`Spec 7 §5.2`).
package enum PreviewURLSchemeCollector {
    package static let maxSchemes = 8

    private static let blockedSchemes: Set<String> = [
        "http",
        "https",
        "javascript",
        "data",
        "vbscript",
        "file",
        "content",
        "blob",
        "about",
        "intent",
        "android-app",
        "package",
        "nuxie-preview",
    ]

    private static let thirdPartyOAuthPrefixes: [String] = [
        "fb",
        "com.googleusercontent.apps.",
        "db-",
        "twitterkit-",
        "msauth.",
        "kakao",
        "line3rdp.",
        "vk",
        "tencent",
        "wx",
        "appcenter-",
        "branch",
    ]

    /// Extracts all valid, filtered, deduplicated, sorted custom URL schemes (cap 8) from an
    /// `Info.plist` dictionary (`Bundle.main.infoDictionary`).
    package static func collectSchemes(from infoDictionary: [String: Any]?) -> [String] {
        guard let urlTypes = infoDictionary?["CFBundleURLTypes"] as? [[String: Any]] else {
            return []
        }
        var rawCandidates: [String] = []
        for entry in urlTypes {
            if let schemes = entry["CFBundleURLSchemes"] as? [String] {
                rawCandidates.append(contentsOf: schemes)
            }
        }
        return filterSchemes(rawCandidates)
    }

    /// Formats the filtered schemes as a comma-separated `X-Nuxie-URL-Schemes` header value,
    /// or `nil` when no candidate custom schemes are registered.
    package static func collectHeaderValue(from infoDictionary: [String: Any]?) -> String? {
        let schemes = collectSchemes(from: infoDictionary)
        return schemes.isEmpty ? nil : schemes.joined(separator: ",")
    }

    package static func filterSchemes(_ rawCandidates: [String]) -> [String] {
        var unique = Set<String>()
        for raw in rawCandidates {
            let candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard isValidCandidateScheme(candidate) else { continue }
            unique.insert(candidate)
        }
        return Array(unique.sorted().prefix(maxSchemes))
    }

    private static func isValidCandidateScheme(_ scheme: String) -> Bool {
        let bytes = Array(scheme.utf8)
        guard bytes.count >= 2, bytes.count <= 32 else { return false }
        guard bytes[0] >= 97 && bytes[0] <= 122 else { return false } // leading a-z
        for b in bytes.dropFirst() {
            let isLower = b >= 97 && b <= 122
            let isDigit = b >= 48 && b <= 57
            let isPunct = b == 43 || b == 46 || b == 45 // + . -
            if !(isLower || isDigit || isPunct) {
                return false
            }
        }
        if blockedSchemes.contains(scheme) {
            return false
        }
        for prefix in thirdPartyOAuthPrefixes where scheme.hasPrefix(prefix) {
            return false
        }
        return true
    }
}
