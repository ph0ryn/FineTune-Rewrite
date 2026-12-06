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
      try createDirectory(directory)
    }
    do {
      try data.write(to: url, options: .atomic)
    } catch {
      // The parent can disappear after the first successful write (temporary-directory cleanup, a
      // removed volume). Recreate it and retry once; every other failure is reported unchanged.
      guard Self.isMissingParent(error, directory: directory) else { throw error }
      directoryCreation.created = false
      try createDirectory(directory)
      try data.write(to: url, options: .atomic)
    }
  }

  private func createDirectory(_ directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    directoryCreation.created = true
  }

  /// Only `ENOENT` while writing means a path component (the parent) vanished: Foundation reports it
  /// as `NSCocoaErrorDomain`/`NSFileNoSuchFileError` or as the underlying POSIX error. A parent that
  /// is already gone is the same condition reported by another code, so it is accepted too.
  private static func isMissingParent(_ error: any Error, directory: URL) -> Bool {
    let failure = error as NSError
    if failure.domain == NSCocoaErrorDomain, failure.code == NSFileNoSuchFileError { return true }
    if failure.domain == NSPOSIXErrorDomain, failure.code == ENOENT { return true }
    if let underlying = failure.userInfo[NSUnderlyingErrorKey] as? NSError,
      underlying.domain == NSPOSIXErrorDomain, underlying.code == ENOENT
    {
      return true
    }
    return !FileManager.default.fileExists(atPath: directory.path)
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
