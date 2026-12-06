import Foundation

/// A small throwing file boundary; the observable adapter decides how failures are presented.
/// All writes are serialized by the caller's I/O queue, so the created-directory memo needs no lock.
struct SettingsFileStore: Sendable {
  let url: URL
  /// Debounced writes repeat every 500ms; one successful `createDirectory` is enough per process.
  private let directoryCreation = DirectoryCreationMemo()
  /// Per store, reused across writes: every manager owns its own serial I/O queue.
  private let encoder = EncoderMemo()

  init(directory: URL) {
    url = directory.appendingPathComponent("settings.json")
  }

  func load() throws -> SavedSettings? {
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    return try JSONDecoder().decode(SavedSettings.self, from: Data(contentsOf: url))
  }

  func backupInvalidFile() throws {
    let backupURL = url.deletingPathExtension().appendingPathExtension("backup.json")
    try Data(contentsOf: url).write(to: backupURL, options: .atomic)
  }

  func write(_ settings: SavedSettings) throws {
    let data = try encoder.value.encode(settings)
    let directory = url.deletingLastPathComponent()
    if !directoryCreation.created {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      directoryCreation.created = true
    }
    try data.write(to: url, options: .atomic)
  }
}

/// Owned by the single settings I/O queue; never read off that queue.
private final class DirectoryCreationMemo: @unchecked Sendable {
  var created = false
}

/// `JSONEncoder` is not thread-safe; one per store matches the one serial writer per store.
private final class EncoderMemo: @unchecked Sendable {
  let value = JSONEncoder()
}
