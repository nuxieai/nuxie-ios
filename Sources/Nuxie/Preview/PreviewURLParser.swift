import Foundation

/// Parses and validates Nuxie `PreviewSession` Universal Links, custom URL scheme deep links,
/// and manual dev-menu bootstrap tokens.
///
/// Supported URL shapes:
/// - Custom URL scheme minted by backend (`app-preview-session-service.ts`):
///   `<scheme>://nuxie-preview?token=<bootstrap_token>`
///   `<scheme>://preview?token=<bootstrap_token>`
///   `nuxie-preview://?token=<bootstrap_token>`
/// - Universal Links:
///   `https://<host>/preview?token=<bootstrap_token>`
///   `https://<host>/nuxie-preview?token=<bootstrap_token>`
///   (and `http://localhost` / `http://127.0.0.1` / `http://[::1]` for local development)
///
/// Raw bootstrap tokens are never logged.
package enum PreviewURLParser {
    package static let maxBootstrapTokenBytes = 512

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

    private static let acceptedTokenQueryParams = [
        "token",
        "bootstrap_token",
        "nuxie_preview_token",
    ]

    /// Extracts a validated bootstrap token from a preview deep link or Universal Link.
    package static func extractBootstrapToken(from url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = components.scheme?.lowercased(),
              !scheme.isEmpty,
              !blockedSchemes.contains(scheme)
        else {
            return nil
        }

        let host = components.host?.lowercased() ?? ""
        let pathSegments = components.path
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { $0.lowercased() }

        let isRecognizedPreviewRoute: Bool
        if scheme == "https" || scheme == "http" {
            guard !host.isEmpty,
                  components.user == nil,
                  components.password == nil
            else {
                return nil
            }
            if scheme == "http" {
                let isLoopback = host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
                guard isLoopback else { return nil }
            }
            isRecognizedPreviewRoute = pathSegments == ["preview"]
                || pathSegments == ["nuxie-preview"]
                || pathSegments.last == "nuxie-preview"
                || (components.queryItems?.contains(where: { $0.name == "nuxie_preview_token" }) == true)
        } else {
            // Custom scheme: e.g. `myapp://nuxie-preview?token=...`,
            // `nuxie-preview://nuxie-preview?token=...`, `nuxie-preview://?token=...`,
            // `myapp://preview?token=...`, or `myapp://.../nuxie-preview?token=...`.
            isRecognizedPreviewRoute = host == "nuxie-preview"
                || host == "preview"
                || scheme == "nuxie-preview"
                || pathSegments == ["nuxie-preview"]
                || pathSegments == ["preview"]
                || (components.queryItems?.contains(where: { $0.name == "nuxie_preview_token" }) == true)
        }

        guard isRecognizedPreviewRoute, let queryItems = components.queryItems, !queryItems.isEmpty else {
            return nil
        }

        for paramName in acceptedTokenQueryParams {
            for item in queryItems where item.name == paramName {
                if let rawValue = item.value, let valid = validateBootstrapToken(rawValue) {
                    return valid
                }
            }
        }
        return nil
    }

    /// Validates a manual dev-menu token or deep-link token matching `apps/nuxie-device/src/preview.rs`:
    /// trimmed, non-empty, `<= 512` UTF-8 bytes, and containing no NUL or control characters.
    /// Also accepts a pasted full preview URL in dev-menu inputs.
    package static func validateBootstrapToken(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("://"), let url = URL(string: trimmed) {
            return extractBootstrapToken(from: url)
        }
        guard trimmed.utf8.count <= maxBootstrapTokenBytes else { return nil }
        for scalar in trimmed.unicodeScalars {
            if scalar.value == 0 || scalar.properties.generalCategory == .control || scalar.properties.isWhitespace {
                return nil
            }
        }
        return trimmed
    }
}
