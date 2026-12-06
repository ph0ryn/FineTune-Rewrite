import Foundation
import Testing

@testable import FineTunePlatform

/// Production transports download large one-shot payloads, so their session must keep
/// response bodies and cookies out of the shared caches that outlive each fetch.
@Suite("Platform: cacheless HTTP transport sessions")
struct HTTPTransportSessionTests {
  private func expectCacheless(
    _ configuration: URLSessionConfiguration, transport: String,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    #expect(
      configuration.urlCache == nil, "\(transport) must not configure a URL cache",
      sourceLocation: sourceLocation)
    #expect(
      configuration.httpCookieStorage == nil, "\(transport) must not use cookie storage",
      sourceLocation: sourceLocation)
    #expect(
      configuration.httpShouldSetCookies == false, "\(transport) must not set cookies",
      sourceLocation: sourceLocation)
    #expect(
      configuration.requestCachePolicy == .reloadIgnoringLocalCacheData,
      "\(transport) must ignore cached responses", sourceLocation: sourceLocation)
  }

  @Test("The AutoEQ profile transport downloads with a cacheless session")
  func profileTransportUsesCachelessSession() {
    expectCacheless(
      URLSessionProfileTransport.session.configuration, transport: "URLSessionProfileTransport")
  }

  @Test("The GitHub release fetcher downloads with a cacheless session")
  func releaseFetcherUsesCachelessSession() {
    expectCacheless(GitHubReleaseFetcher.session.configuration, transport: "GitHubReleaseFetcher")
  }

  @Test("Both production transports share the one cacheless session")
  func productionTransportsShareOneSession() {
    #expect(URLSessionProfileTransport.session === GitHubReleaseFetcher.session)
    #expect(URLSessionProfileTransport.session === CachelessHTTPSession.shared)
  }
}
