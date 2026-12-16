import Foundation

/// The Experience on screen that takes the addresses of links the app
/// opened ([`NuxieSDK.navigate(to:)`]).
@MainActor
package protocol ExperienceAddressTaker: AnyObject {
  /// Hands `address` to the Experience, and says whether it took it.
  func navigate(to address: String) -> Bool
}

/// The addresses of links the app opened: the one rule that turns a URL
/// into an address, and the one slot for the Experience that takes them.
package enum ExperienceAddresses {
  /// The Experience on screen that takes addresses, while one does. Held
  /// weakly: the Experience fills it while it shows and clears it when it
  /// ends, and a freed one leaves it empty. In a shipped app nothing fills
  /// it.
  @MainActor package static weak var onScreen: (any ExperienceAddressTaker)?

  /// The address of `url`: its path, then `?` and its query when it has
  /// one, as written, never percent-decoded. The Experience's routes decode
  /// each segment themselves.
  ///
  /// - For `http` and `https`, the path is the URL's own: no scheme, host,
  ///   port, user or fragment. An empty path is `/`.
  /// - For any other scheme, the host is the first segment, so
  ///   `myapp://plans/annual?x=1` gives `/plans/annual?x=1` and `myapp://`
  ///   gives `/`. The port, user and fragment are dropped.
  package static func address(of url: URL) -> String {
    guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "/" }
    let scheme = parts.scheme?.lowercased()
    var path = parts.percentEncodedPath
    if scheme != "http", scheme != "https", let host = parts.percentEncodedHost, !host.isEmpty {
      path = "/" + host + path
    }
    if !path.hasPrefix("/") {
      path = "/" + path
    }
    guard let query = parts.percentEncodedQuery else { return path }
    return path + "?" + query
  }
}
