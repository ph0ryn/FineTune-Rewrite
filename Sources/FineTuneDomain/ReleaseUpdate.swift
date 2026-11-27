import Foundation

/// A published release described by the update feed and rendered by the Settings Updates tab.
public struct ReleaseUpdateInfo: Equatable, Sendable {
  public let version: AppVersion
  public let tagName: String
  public let releaseURL: URL
  public let downloadURL: URL?

  public init(version: AppVersion, tagName: String, releaseURL: URL, downloadURL: URL?) {
    self.version = version
    self.tagName = tagName
    self.releaseURL = releaseURL
    self.downloadURL = downloadURL
  }
}

/// The observable result of an update check; no popups or notifications are derived from it.
public enum UpdateCheckStatus: Equatable, Sendable {
  case idle
  case upToDate
  case available(ReleaseUpdateInfo)
  case failed(String)
}
