import Foundation

/// Persisted update-check preferences, separate from the `SavedSettings` schema.
public struct UpdateCheckState: Codable, Equatable, Sendable {
  public var automaticallyChecks: Bool
  public var lastChecked: Date?

  public init(automaticallyChecks: Bool = true, lastChecked: Date? = nil) {
    self.automaticallyChecks = automaticallyChecks
    self.lastChecked = lastChecked
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    automaticallyChecks =
      try container.decodeIfPresent(Bool.self, forKey: .automaticallyChecks) ?? true
    lastChecked = try container.decodeIfPresent(Date.self, forKey: .lastChecked)
  }
}

@MainActor
public protocol UpdateCheckStateStore {
  func load() throws -> UpdateCheckState?
  func save(_ state: UpdateCheckState) throws
}

/// Persists `update-state.json` inside the storage directory the composition root
/// passes explicitly; it never opens global defaults or the saved-settings namespace.
@MainActor
public struct FileUpdateCheckStateStore: UpdateCheckStateStore {
  private let url: URL

  public init(directory: URL) {
    url = directory.appendingPathComponent("update-state.json")
  }

  public func load() throws -> UpdateCheckState? {
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    return try JSONDecoder().decode(UpdateCheckState.self, from: Data(contentsOf: url))
  }

  public func save(_ state: UpdateCheckState) throws {
    let data = try JSONEncoder().encode(state)
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: .atomic)
  }
}
