import FineTuneDomain
import Foundation
import Testing

@testable import FineTunePlatform

private struct ReleasePayload: Encodable {
  var tagName: String
  var htmlURL: String
  var draft = false
  var prerelease = false
  var assets: [[String: String]]

  enum CodingKeys: String, CodingKey {
    case tagName = "tag_name"
    case htmlURL = "html_url"
    case draft
    case prerelease
    case assets
  }
}

/// Lock-based recorders keep the injectable transport closures Sendable without shared mutability.
final class LockedValueList<T>: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [T] = []

  func append(_ item: T) {
    lock.lock()
    items.append(item)
    lock.unlock()
  }

  var all: [T] {
    lock.lock()
    defer { lock.unlock() }
    return items
  }
}

@Suite("Platform: GitHub release fetcher", .timeLimit(.minutes(1)))
@MainActor
struct ReleaseFetcherTests {
  private let requestLog = LockedValueList<URLRequest>()

  private func transport(status: Int = 200, json: Data) -> ReleaseHTTPTransport {
    let log = requestLog
    return { request in
      log.append(request)
      let response = HTTPURLResponse(
        url: URL(string: "https://api.github.com/repos/ph0ryn/FineTune-Rewrite/releases/latest")!,
        statusCode: status, httpVersion: nil, headerFields: nil)!
      return (json, response)
    }
  }

  private func releaseData(
    tag: String = "v0.2.0",
    htmlURL: String = "https://github.com/ph0ryn/FineTune-Rewrite/releases/tag/v0.2.0",
    draft: Bool = false, prerelease: Bool = false,
    assets: [[String: String]] = []
  ) -> Data {
    try! JSONEncoder().encode(
      ReleasePayload(
        tagName: tag, htmlURL: htmlURL, draft: draft, prerelease: prerelease,
        assets: assets))
  }

  private func rejection(
    _ fetcher: GitHubReleaseFetcher, _ expected: ReleaseUpdateError
  ) async throws {
    do {
      _ = try await fetcher.fetchLatestRelease()
      Issue.record("Expected the fetch to be rejected")
    } catch let error as ReleaseUpdateError {
      #expect(error == expected)
    }
  }

  @Test("A successful release is parsed with its tag, page, and DMG asset")
  func successWithDMG() async throws {
    let json = releaseData(
      assets: [
        ["name": "checksums.txt", "browser_download_url": "https://example.com/checksums.txt"],
        [
          "name": "FineTuneRewrite.dmg",
          "browser_download_url": "https://github.com/example/FineTuneRewrite.dmg",
        ],
      ])
    let fetcher = GitHubReleaseFetcher(transport: transport(json: json))
    let info = try await fetcher.fetchLatestRelease()
    #expect(info.version == AppVersion("0.2.0"))
    #expect(info.tagName == "v0.2.0")
    #expect(
      info.releaseURL
        == URL(string: "https://github.com/ph0ryn/FineTune-Rewrite/releases/tag/v0.2.0"))
    #expect(info.downloadURL == URL(string: "https://github.com/example/FineTuneRewrite.dmg"))
  }

  @Test("The request sends the GitHub JSON accept header and a FineTune-Rewrite user agent")
  func requestHeaders() async throws {
    let fetcher = GitHubReleaseFetcher(
      transport: transport(json: releaseData()), userAgent: "FineTune-Rewrite/0.1.0")
    _ = try await fetcher.fetchLatestRelease()
    let request = try #require(requestLog.all.first)
    #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json")
    #expect(request.value(forHTTPHeaderField: "User-Agent") == "FineTune-Rewrite/0.1.0")
  }

  @Test("A release without a DMG asset has no download URL; .DMG matches case-insensitively")
  func downloadURLMatching() async throws {
    let noAsset = GitHubReleaseFetcher(transport: transport(json: releaseData()))
    #expect(try await noAsset.fetchLatestRelease().downloadURL == nil)
    let uppercase = GitHubReleaseFetcher(
      transport: transport(
        json: releaseData(
          assets: [
            [
              "name": "FineTuneRewrite.DMG",
              "browser_download_url": "https://github.com/example/FineTuneRewrite.DMG",
            ]
          ])))
    #expect(
      try await uppercase.fetchLatestRelease().downloadURL
        == URL(string: "https://github.com/example/FineTuneRewrite.DMG"))
  }

  @Test(
    "A download URL must use HTTPS and include a host",
    arguments: [
      "http://github.com/example/FineTuneRewrite.dmg", "https:release.dmg", "https:///release.dmg",
    ]
  )
  func insecureDownloadIgnored(url: String) async throws {
    let fetcher = GitHubReleaseFetcher(
      transport: transport(
        json: releaseData(
          assets: [
            [
              "name": "FineTuneRewrite.dmg",
              "browser_download_url": url,
            ]
          ])))
    #expect(try await fetcher.fetchLatestRelease().downloadURL == nil)
  }

  @Test("Draft and prerelease releases are rejected")
  func draftAndPrereleaseRejected() async throws {
    try await rejection(
      GitHubReleaseFetcher(transport: transport(json: releaseData(draft: true))),
      .draftOrPrerelease)
    try await rejection(
      GitHubReleaseFetcher(transport: transport(json: releaseData(prerelease: true))),
      .draftOrPrerelease)
  }

  @Test(
    "A release page must use HTTPS and include a host",
    arguments: ["http://github.com/example/release", "https:release", "https:///release"]
  )
  func insecureReleasePageRejected(url: String) async throws {
    try await rejection(
      GitHubReleaseFetcher(
        transport: transport(json: releaseData(htmlURL: url))),
      .insecureReleaseURL)
  }

  @Test("HTTP status errors map to user-facing failures")
  func statusErrors() async throws {
    try await rejection(
      GitHubReleaseFetcher(transport: transport(status: 403, json: Data())), .rateLimited)
    try await rejection(
      GitHubReleaseFetcher(transport: transport(status: 429, json: Data())), .rateLimited)
    try await rejection(
      GitHubReleaseFetcher(transport: transport(status: 404, json: Data())), .noPublishedRelease)
    try await rejection(
      GitHubReleaseFetcher(transport: transport(status: 500, json: Data())), .unexpectedStatus(500))
  }

  @Test("An unparseable release tag fails explicitly instead of falling back")
  func invalidTagRejected() async throws {
    try await rejection(
      GitHubReleaseFetcher(transport: transport(json: releaseData(tag: "autobuild-42"))),
      .unparseableTag("autobuild-42"))
  }

  @Test("Undecodable payloads are rejected as malformed")
  func malformedPayloadRejected() async throws {
    try await rejection(
      GitHubReleaseFetcher(transport: transport(json: Data("not json".utf8))),
      .malformedResponse)
  }
}
