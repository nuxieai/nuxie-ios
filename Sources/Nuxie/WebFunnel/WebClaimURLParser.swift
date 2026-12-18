import Foundation

/// Parses and validates Web2App claim handoff URLs, claim tokens, and Web Surface Session URLs.
///
/// Raw tokens are never logged by helpers in this namespace.
package enum WebClaimURLParser {
    package static let minTokenLength = 16
    package static let maxTokenLength = 256
    package static let defaultQueryParameters = ["nuxie_claim", "deep_link_sub1"]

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

    /// Extracts a valid raw claim token from a Universal Link, canonical `/funnels/<id>/r/<token>`
    /// link, or MMP deferred deep link query parameter.
    package static func extractToken(
        from url: URL,
        claimQueryParameter: String? = nil
    ) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = components.scheme?.lowercased(),
              !scheme.isEmpty,
              !blockedSchemes.contains(scheme)
        else {
            return nil
        }

        // 1. Path-based Universal Link / App Link:
        //    - https://<host>/r/<token>
        //    - https://<host>/funnels/<appPlatformId>/r/<token>
        if scheme == "https" || scheme == "http",
           let host = components.host, !host.isEmpty {
            let encodedSegments = components.percentEncodedPath
                .split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            if encodedSegments.count == 2,
               encodedSegments[0] == "r",
               let decoded = decodeSinglePathSegment(encodedSegments[1]),
               let valid = validateToken(decoded) {
                return valid
            }
            if encodedSegments.count == 4,
               encodedSegments[0] == "funnels",
               let platformSegment = decodeSinglePathSegment(encodedSegments[1]),
               isSafeSegment(platformSegment),
               encodedSegments[2] == "r",
               let decoded = decodeSinglePathSegment(encodedSegments[3]),
               let valid = validateToken(decoded) {
                return valid
            }
        }

        // 2. Query-parameter claim link (MMP OneLink / Branch / custom scheme):
        //    Checks caller-specified parameter first, then `nuxie_claim`, then `deep_link_sub1`.
        guard let queryItems = components.queryItems, !queryItems.isEmpty else {
            return nil
        }

        var candidateParams: [String] = []
        if let custom = claimQueryParameter?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            candidateParams.append(custom)
        }
        for fallback in defaultQueryParameters where !candidateParams.contains(fallback) {
            candidateParams.append(fallback)
        }

        for paramName in candidateParams {
            for item in queryItems where item.name == paramName {
                if let rawValue = item.value, let valid = validateToken(rawValue) {
                    return valid
                }
            }
        }

        return nil
    }

    /// Validates and trims a raw claim token matching the backend base64url token format
    /// (`[A-Za-z0-9_-]{16,256}`).
    package static func validateToken(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= minTokenLength, trimmed.count <= maxTokenLength else {
            return nil
        }
        for byte in trimmed.utf8 {
            let isAlphaNum = (byte >= 0x30 && byte <= 0x39)
                || (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A)
            let isBase64UrlPunct = byte == 0x2D || byte == 0x5F // '-' or '_'
            if !isAlphaNum && !isBase64UrlPunct {
                return nil
            }
        }
        return trimmed
    }

    /// Validates that a URL is a safe web destination (`https`, or loopback `http` for local testing)
    /// without embedded credentials.
    package static func isSafeWebDestination(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty,
              components.user == nil,
              components.password == nil
        else {
            return false
        }
        if scheme == "https" {
            return true
        }
        if scheme == "http" {
            let lowerHost = host.lowercased()
            return lowerHost == "localhost"
                || lowerHost == "127.0.0.1"
                || lowerHost == "::1"
                || lowerHost == "[::1]"
        }
        return false
    }

    /// Validates `SAFE_SEGMENT` (`^[A-Za-z0-9_-]{1,128}$`) used for experience and platform IDs.
    package static func isSafeSegment(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= 128 else { return false }
        for byte in raw.utf8 {
            let isAlphaNum = (byte >= 0x30 && byte <= 0x39)
                || (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A)
            let isPunct = byte == 0x2D || byte == 0x5F // '-' or '_'
            if !isAlphaNum && !isPunct {
                return false
            }
        }
        return true
    }

    private static func decodeSinglePathSegment(_ encoded: String) -> String? {
        guard let decoded = encoded.removingPercentEncoding,
              !decoded.isEmpty,
              !decoded.contains("/"),
              !decoded.contains("\\")
        else {
            return nil
        }
        return decoded
    }
}
