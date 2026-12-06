import Foundation

/// The HTTP session behind production transports whose payloads are read once.
///
/// An AutoEQ `INDEX.md` or a GitHub release response is hundreds of kilobytes and is
/// consumed immediately after download. `URLSession.shared` copies every body into
/// `URLCache.shared`, which keeps it in memory for the rest of the process, so these
/// transports share one ephemeral session that stores no response bodies and no cookies.
enum CachelessHTTPSession {
  /// The single session shared by every production HTTP transport.
  static let shared: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    return URLSession(configuration: configuration)
  }()
}
