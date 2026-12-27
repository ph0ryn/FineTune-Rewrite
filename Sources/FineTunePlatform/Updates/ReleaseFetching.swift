import FineTuneDomain
import Foundation

public typealias ReleaseHTTPTransport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

/// Fetches the latest published release for comparison against the running version.
/// Checks run on the controller's main actor; tests inject their transport instead of the network.
@MainActor
public protocol ReleaseUpdateFetching {
  func fetchLatestRelease() async throws -> ReleaseUpdateInfo
}

/// User-facing update-check failures; no error is silently mapped to a fallback release.
enum ReleaseUpdateError: Error, Equatable, Sendable {
  case invalidResponse
  case rateLimited
  case noPublishedRelease
  case unexpectedStatus(Int)
  case draftOrPrerelease
  case insecureReleaseURL
  case unparseableTag(String)
  case malformedResponse

  var userMessage: String {
    switch self {
    case .invalidResponse: "The update check received an invalid response."
    case .rateLimited: "GitHub rate-limited the update check. Try again later."
    case .noPublishedRelease: "No published release is available yet."
    case .unexpectedStatus(let status): "The update check failed with HTTP status \(status)."
    case .draftOrPrerelease: "The latest release is a draft or prerelease."
    case .insecureReleaseURL: "The release metadata does not use a secure URL."
    case .unparseableTag(let tag): "The release tag “\(tag)” is not a parsable version."
    case .malformedResponse: "The release response could not be parsed."
    }
  }
}

/// The GitHub Releases check used in production. Tests inject a transport so the suite
/// stays completely offline.
@MainActor
public struct GitHubReleaseFetcher: ReleaseUpdateFetching {
  private static let endpoint =
    URL(string: "https://api.github.com/repos/ph0ryn/FineTune-Rewrite/releases/latest")!
  private let transport: ReleaseHTTPTransport
  private let userAgent: String

  /// The cacheless session the production transport downloads with; exposed so tests can
  /// assert its configuration without issuing a request.
  nonisolated static var session: URLSession { CachelessHTTPSession.shared }

  /// Downloads every release response through the cacheless session.
  private static let productionTransport: ReleaseHTTPTransport = {
    try await GitHubReleaseFetcher.session.data(for: $0)
  }

  public init(userAgent: String = "FineTune-Rewrite") {
    self.init(transport: Self.productionTransport, userAgent: userAgent)
  }

  public init(
    transport: @escaping ReleaseHTTPTransport,
    userAgent: String = "FineTune-Rewrite"
  ) {
    self.transport = transport
    self.userAgent = userAgent
  }

  public func fetchLatestRelease() async throws -> ReleaseUpdateInfo {
    var request = URLRequest(url: Self.endpoint)
    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
    let (data, response) = try await transport(request)
    guard let http = response as? HTTPURLResponse else {
      throw ReleaseUpdateError.invalidResponse
    }
    switch http.statusCode {
    case 200: break
    case 403, 429: throw ReleaseUpdateError.rateLimited
    case 404: throw ReleaseUpdateError.noPublishedRelease
    case let status: throw ReleaseUpdateError.unexpectedStatus(status)
    }
    let payload: GitHubReleasePayload
    do {
      payload = try JSONDecoder().decode(GitHubReleasePayload.self, from: data)
    } catch {
      throw ReleaseUpdateError.malformedResponse
    }
    guard !payload.draft, !payload.prerelease else {
      throw ReleaseUpdateError.draftOrPrerelease
    }
    guard let version = AppVersion(payload.tagName) else {
      throw ReleaseUpdateError.unparseableTag(payload.tagName)
    }
    guard let releaseURL = Self.httpsURL(payload.htmlURL) else {
      throw ReleaseUpdateError.insecureReleaseURL
    }
    return ReleaseUpdateInfo(
      version: version, tagName: payload.tagName, releaseURL: releaseURL,
      downloadURL: Self.downloadURL(in: payload.assets))
  }

  private static func httpsURL(_ value: String) -> URL? {
    guard let url = URL(string: value), url.scheme?.lowercased() == "https",
      let host = url.host, !host.isEmpty
    else { return nil }
    return url
  }

  /// The first `.dmg` asset, case-insensitive, reachable only over `https`.
  private static func downloadURL(in assets: [GitHubReleasePayload.Asset]) -> URL? {
    assets.lazy.compactMap { asset -> URL? in
      guard asset.name.lowercased().hasSuffix(".dmg") else { return nil }
      return httpsURL(asset.downloadURL)
    }.first
  }
}

private struct GitHubReleasePayload: Decodable {
  struct Asset: Decodable {
    let name: String
    let downloadURL: String

    enum CodingKeys: String, CodingKey {
      case name
      case downloadURL = "browser_download_url"
    }
  }

  let tagName: String
  let htmlURL: String
  let draft: Bool
  let prerelease: Bool
  let assets: [Asset]

  enum CodingKeys: String, CodingKey {
    case tagName = "tag_name"
    case htmlURL = "html_url"
    case draft
    case prerelease
    case assets
  }
}
