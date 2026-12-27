import FineTuneDomain
import Foundation
import Observation
import Testing

@testable import FineTunePlatform

private final class SettingsInvalidationCounter: @unchecked Sendable {
  var count = 0
}

// Independently authored tests of the new storage/service boundary (MIT).
@Suite("Persistence boundary", .timeLimit(.minutes(1)))
@MainActor
struct PersistenceTests {
  @MainActor
  private final class LoginSpy: LaunchAtLoginService {
    enum Failure: Error { case unavailable }
    var isEnabled = false
    var requests: [Bool] = []
    var fails = false

    func setEnabled(_ enabled: Bool) throws {
      requests.append(enabled)
      if fails { throw Failure.unavailable }
      isEnabled = enabled
    }
  }

  /// Records the debounce interval SettingsManager asks the injected sleeper to wait for, so the
  /// test can verify the scheduled delay itself rather than assuming it inside the closure.
  private actor DebounceRequestRecorder {
    private(set) var lastRequestedInterval: Duration?

    func record(_ interval: Duration) {
      lastRequestedInterval = interval
    }
  }

  private func temporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("FineTunePersistence-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
  }

  @Test("Direct binding and explicit update deliver the same single login request")
  func bindingForwardsExactlyOnce() throws {
    let firstDirectory = try temporaryDirectory()
    let secondDirectory = try temporaryDirectory()
    defer {
      try? FileManager.default.removeItem(at: firstDirectory)
      try? FileManager.default.removeItem(at: secondDirectory)
    }
    let firstSpy = LoginSpy()
    let secondSpy = LoginSpy()
    let direct = SettingsManager(directory: firstDirectory, launchAtLoginService: firstSpy)
    let explicit = SettingsManager(directory: secondDirectory, launchAtLoginService: secondSpy)
    var preferences = direct.appSettings
    preferences.launchAtLogin = true
    preferences.defaultNewAppVolume = 0.42
    direct.appSettings = preferences
    explicit.updateAppSettings(preferences)
    direct.appSettings = preferences
    #expect(firstSpy.requests == [true])
    #expect(secondSpy.requests == [true])
    #expect(direct.appSettings == explicit.appSettings)
    #expect(direct.isLaunchAtLoginEnabled)
    direct.flushSync()
    let readback = SettingsManager(directory: firstDirectory, launchAtLoginService: LoginSpy())
    #expect(readback.appSettings == preferences)
  }

  @Test("Loading a login preference never registers it as a side effect")
  func initializationDoesNotWriteToOS() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    var saved = SavedSettings()
    saved.appSettings.launchAtLogin = true
    try JSONEncoder().encode(saved).write(to: directory.appendingPathComponent("settings.json"))
    let spy = LoginSpy()
    let manager = SettingsManager(directory: directory, launchAtLoginService: spy)
    #expect(manager.appSettings.launchAtLogin)
    #expect(spy.requests.isEmpty)
    #expect(manager.lastLoadError == nil)
  }

  @Test("A failed login request remains observable without losing the saved preference")
  func loginFailureIsObservable() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let spy = LoginSpy()
    spy.fails = true
    let manager = SettingsManager(directory: directory, launchAtLoginService: spy)
    manager.appSettings.launchAtLogin = true
    #expect(spy.requests == [true])
    #expect(manager.appSettings.launchAtLogin)
    #expect(manager.lastLaunchAtLoginError != nil)
    #expect(!manager.isLaunchAtLoginEnabled)
  }

  @Test("Explicit flush writes gain units, routing and mute into the isolated directory")
  func flushReadback() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let manager = SettingsManager(directory: directory, launchAtLoginService: LoginSpy())
    manager.setVolume(for: "app", to: 0.25)
    manager.setBoost(for: "app", to: .x4)
    manager.setMute(for: "app", to: true)
    manager.setDeviceRouting(for: "app", deviceUID: "output")
    manager.setSelectedDeviceUIDs(for: "app", to: ["output", "other"])
    manager.flushSync()
    let loaded = SettingsManager(directory: directory, launchAtLoginService: LoginSpy())
    #expect(loaded.getVolume(for: "app") == 0.25)
    #expect(loaded.getBoost(for: "app") == .x4)
    #expect(loaded.getMute(for: "app") == true)
    #expect(loaded.getDeviceRouting(for: "app") == "output")
    #expect(loaded.getSelectedDeviceUIDs(for: "app") == ["output", "other"])
    #expect(manager.lastSaveError == nil)
  }

  @Test("Alert silencing restore intent survives flush and is absent again after clearing")
  func alertSilencingRestoreIntent() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let manager = SettingsManager(directory: directory, launchAtLoginService: LoginSpy())
    #expect(manager.alertVolumeBeforeMuteSilencing == nil)
    manager.setAlertVolumeBeforeMuteSilencing(0.42)
    manager.flushSync()
    let loaded = SettingsManager(directory: directory, launchAtLoginService: LoginSpy())
    #expect(loaded.alertVolumeBeforeMuteSilencing == 0.42)
    loaded.setAlertVolumeBeforeMuteSilencing(nil)
    loaded.flushSync()
    let cleared = SettingsManager(directory: directory, launchAtLoginService: LoginSpy())
    #expect(cleared.alertVolumeBeforeMuteSilencing == nil)
  }

  /// Injects the manual clock as the debounce wait and records the interval the manager requests,
  /// so a sleeper that ignores the requested delay cannot make the assertion pass.
  private func debouncedManager(
    directory: URL, clock: ManualTestClock, recorder: DebounceRequestRecorder
  ) -> SettingsManager {
    SettingsManager(
      directory: directory, launchAtLoginService: LoginSpy(),
      debounceSleep: { interval in
        await recorder.record(interval)
        try await clock.sleep(for: interval)
      })
  }

  private func cleanUpDebouncedSave(
    manager: SettingsManager,
    clock: ManualTestClock,
    additionalTasks: [Task<Void, Never>] = []
  ) async {
    var tasks = additionalTasks
    if let currentSave = manager.saveTask { tasks.append(currentSave) }
    for task in tasks { task.cancel() }
    await clock.cancelAllSleeps()
    for task in tasks { await task.value }
  }

  @Test("Debounced changes persist the latest snapshot rather than the first scheduled value")
  func debounceReadback() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let clock = ManualTestClock()
    let recorder = DebounceRequestRecorder()
    let manager = debouncedManager(directory: directory, clock: clock, recorder: recorder)
    var supersededSaveForCleanup: Task<Void, Never>?
    var replacementSaveForCleanup: Task<Void, Never>?
    try await withFailureCleanup(
      operation: {
        manager.setVolume(for: "app", to: 0.1)
        // Park the initial debounce before superseding it, so the next cumulative count observation
        // cannot be satisfied by the initial sleeper's registration.
        try await clock.waitForSleepCount(1)
        let supersededSave = manager.saveTask
        supersededSaveForCleanup = supersededSave
        manager.setVolume(for: "app", to: 0.7)
        let replacementSave = manager.saveTask
        replacementSaveForCleanup = replacementSave
        // Registrations are counted cumulatively; count 2 is the surviving replacement sleeper.
        try await clock.waitForSleepCount(2)
        let requestedInterval = await recorder.lastRequestedInterval
        #expect(requestedInterval == .milliseconds(500))
        let file = directory.appendingPathComponent("settings.json")
        // The superseded change is parked in the injected wait; no earlier write reached disk.
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let pendingWrite = try #require(manager.saveTask)
        replacementSaveForCleanup = pendingWrite
        await clock.advance(by: .milliseconds(500))
        try await withMainActorTimeout(
          waitedFor: "the replacement settings write",
          onTimeout: { await clock.cancelAllSleeps() },
          operation: { await pendingWrite.value })
        if let supersededSave {
          try await withMainActorTimeout(
            waitedFor: "the superseded settings write",
            onTimeout: { await clock.cancelAllSleeps() },
            operation: { await supersededSave.value })
        }
        #expect(manager.lastSaveError == nil)
        let loaded = SettingsManager(directory: directory, launchAtLoginService: LoginSpy())
        #expect(loaded.getVolume(for: "app") == 0.7)
      },
      cleanup: {
        await cleanUpDebouncedSave(
          manager: manager, clock: clock,
          additionalTasks: [supersededSaveForCleanup, replacementSaveForCleanup].compactMap { $0 })
      })
  }

  @Test("An identical write is not a settings mutation: no invalidation, no rescheduled save")
  func identicalWriteIsInert() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let manager = SettingsManager(directory: directory, launchAtLoginService: LoginSpy())
    manager.flushSync()
    manager.setVolume(for: "app", to: 0.5)
    let pendingSave = manager.saveTask
    #expect(pendingSave != nil)

    let invalidations = SettingsInvalidationCounter()
    withObservationTracking {
      _ = manager.appSettings
      _ = manager.getVolume(for: "app")
    } onChange: {
      invalidations.count += 1
    }
    manager.updateAppSettings(manager.appSettings)
    manager.setVolume(for: "app", to: 0.5)
    manager.setVolume(for: "app", to: 0.5)
    #expect(invalidations.count == 0)
    // The already scheduled debounced write survives; a no-op never cancels it.
    #expect(manager.saveTask != nil)
    pendingSave?.cancel()

    let realChangeInvalidations = SettingsInvalidationCounter()
    withObservationTracking {
      _ = manager.getVolume(for: "app")
    } onChange: {
      realChangeInvalidations.count += 1
    }
    manager.setVolume(for: "app", to: 0.75)
    #expect(realChangeInvalidations.count == 1)
    #expect(manager.getVolume(for: "app") == 0.75)
  }

  @Test("Malformed input is backed up byte-for-byte and its load error remains observable")
  func malformedBackup() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("settings.json")
    let invalid = Data("{not-json".utf8)
    try invalid.write(to: file)
    let manager = SettingsManager(directory: directory, launchAtLoginService: LoginSpy())
    #expect(manager.lastLoadError != nil)
    #expect(manager.getVolume(for: "app") == nil)
    #expect(try Data(contentsOf: file) == invalid)
    #expect(
      try Data(contentsOf: directory.appendingPathComponent("settings.backup.json")) == invalid)
    manager.setVolume(for: "app", to: 0.5)
    manager.flushSync()
    let loaded = SettingsManager(directory: directory, launchAtLoginService: LoginSpy())
    #expect(loaded.getVolume(for: "app") == 0.5)
    #expect(loaded.lastLoadError == nil)
  }

  @Test("A type error is not mistaken for an absent optional key")
  func wrongTypeIsObservable() throws {
    #expect(throws: DecodingError.self) {
      try JSONDecoder().decode(SavedSettings.self, from: Data(#"{"appVolumes":false}"#.utf8))
    }
    #expect(throws: DecodingError.self) {
      try JSONDecoder().decode(
        SavedSettings.self, from: Data(#"{"appSettings":{"hudStyle":"future"}}"#.utf8))
    }
  }

  @Test("Unknown version integers follow the original known-key decoder, not a new migration gate")
  func unknownVersionPreserved() throws {
    let input = Data(#"{"version":999,"appVolumes":{"app":0.25},"newKey":true}"#.utf8)
    let decoded = try JSONDecoder().decode(SavedSettings.self, from: input)
    #expect(decoded.version == 999)
    #expect(decoded.appVolumes["app"] == 0.25)
    let roundtrip = try JSONDecoder().decode(
      SavedSettings.self, from: JSONEncoder().encode(decoded))
    #expect(roundtrip.version == 999)
    #expect(roundtrip.appVolumes["app"] == 0.25)
  }

  @Test("Encoding failure is observable and does not replace the last valid file")
  func saveFailureIsObservable() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let manager = SettingsManager(directory: directory, launchAtLoginService: LoginSpy())
    manager.setVolume(for: "app", to: 0.25)
    manager.flushSync()
    let file = directory.appendingPathComponent("settings.json")
    let before = try Data(contentsOf: file)
    manager.setVolume(for: "app", to: .infinity)
    manager.flushSync()
    #expect(manager.lastSaveError != nil)
    #expect(try Data(contentsOf: file) == before)
    manager.setVolume(for: "app", to: 0.5)
    manager.flushSync()
    #expect(manager.lastSaveError == nil)
  }

  @Test("Failed invalid-file backup blocks both explicit and debounced replacement writes")
  func failedBackupPreservesOriginalFile() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("settings.json")
    let original = Data("{not-json".utf8)
    try original.write(to: file)
    // A directory at the backup destination makes atomic backup fail while the
    // original file remains writable: this is not just a read-only volume test.
    try FileManager.default.createDirectory(
      at: directory.appendingPathComponent("settings.backup.json"),
      withIntermediateDirectories: true)

    let explicit = SettingsManager(directory: directory, launchAtLoginService: LoginSpy())
    let clock = ManualTestClock()
    let recorder = DebounceRequestRecorder()
    let debounced = debouncedManager(directory: directory, clock: clock, recorder: recorder)
    var explicitSaveForCleanup: Task<Void, Never>?
    var pendingSaveForCleanup: Task<Void, Never>?
    try await withFailureCleanup(
      operation: {
        #expect(explicit.lastLoadError != nil)
        explicit.setVolume(for: "app", to: 0.5)
        explicitSaveForCleanup = explicit.saveTask
        explicit.flushSync()
        if let explicitSave = explicitSaveForCleanup { await explicitSave.value }
        #expect(try Data(contentsOf: file) == original)
        #expect(explicit.lastSaveError != nil)

        // A fresh manager starts with no save error, so observing one proves that the
        // debounced writer itself ran and was rejected by the load-failure write guard.
        #expect(debounced.lastSaveError == nil)
        debounced.setVolume(for: "app", to: 0.7)
        pendingSaveForCleanup = debounced.saveTask
        try await clock.waitForSleepCount(1)
        let requestedInterval = await recorder.lastRequestedInterval
        #expect(requestedInterval == .milliseconds(500))
        #expect(debounced.lastSaveError == nil)
        let pendingSave = try #require(debounced.saveTask)
        pendingSaveForCleanup = pendingSave
        await clock.advance(by: .milliseconds(500))
        try await withMainActorTimeout(
          waitedFor: "the debounced settings write",
          onTimeout: { await clock.cancelAllSleeps() },
          operation: { await pendingSave.value })
        #expect(debounced.lastSaveError != nil)
        #expect(try Data(contentsOf: file) == original)
      },
      cleanup: {
        await cleanUpDebouncedSave(
          manager: debounced, clock: clock,
          additionalTasks: [explicitSaveForCleanup, pendingSaveForCleanup].compactMap { $0 })
      })
  }

  @Test("An inaccessible settings path cannot be treated as a new installation")
  func inaccessibleSettingsPath() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.appendingPathComponent("config")
    // A non-directory parent produces an I/O error even when the test has elevated permissions.
    try Data().write(to: directory)
    let manager = SettingsManager(directory: directory, launchAtLoginService: LoginSpy())
    #expect(manager.lastLoadError != nil)

    try FileManager.default.removeItem(at: directory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appendingPathComponent("settings.json")
    let original = Data(#"{"version":12,"appVolumes":{"app":0.25}}"#.utf8)
    try original.write(to: file)
    manager.setVolume(for: "another", to: 0.5)
    manager.flushSync()
    #expect(manager.lastSaveError != nil)
    #expect(try Data(contentsOf: file) == original)
  }

  @Test("Missing-file initialization does not create files or call the login service")
  func missingFileHasNoSideEffects() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let spy = LoginSpy()
    let manager = SettingsManager(directory: directory, launchAtLoginService: spy)
    #expect(manager.lastLoadError == nil)
    #expect(
      !FileManager.default.fileExists(
        atPath: directory.appendingPathComponent("settings.json").path))
    #expect(spy.requests.isEmpty)
  }

  @Test("Reset writes the current schema version even when loaded settings carried an older one")
  func resetReplacesLoadedVersion() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("settings.json")
    try Data(#"{"version":9,"appVolumes":{"app":0.25}}"#.utf8).write(to: file)

    let manager = SettingsManager(directory: directory, launchAtLoginService: LoginSpy())
    let loaded = try JSONDecoder().decode(SavedSettings.self, from: Data(contentsOf: file))
    #expect(loaded.version == 9)

    manager.resetAllSettings()
    manager.flushSync()
    let saved = try JSONDecoder().decode(SavedSettings.self, from: Data(contentsOf: file))
    #expect(saved.version == SavedSettings().version)
    #expect(saved.version != 9)
    #expect(saved.appVolumes.isEmpty)
  }

  @Test("Reset clears storage fields and requests unregister through the injected service")
  func resetUsesInjectedService() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let spy = LoginSpy()
    let manager = SettingsManager(directory: directory, launchAtLoginService: spy)
    manager.appSettings.launchAtLogin = true
    manager.setDeviceIconOverride(for: "output", to: "headphones")
    manager.createUserPreset(name: "A", settings: .flat)
    manager.setAutoEQSelection(
      for: "output", to: AutoEQSelection(profileID: "profile", isEnabled: true))
    manager.resetAllSettings()
    manager.flushSync()
    #expect(spy.requests == [true, false])
    let data = try Data(contentsOf: directory.appendingPathComponent("settings.json"))
    let saved = try JSONDecoder().decode(SavedSettings.self, from: data)
    #expect(saved == SavedSettings())
  }

  @Test("A stale debounced completion cannot resurrect an error after a newer flush succeeds")
  func staleFailureAfterFlushIsIgnored() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("settings.json")
    let clock = ManualTestClock()
    let recorder = DebounceRequestRecorder()
    let manager = debouncedManager(directory: directory, clock: clock, recorder: recorder)
    var pendingSaveForCleanup: Task<Void, Never>?
    try await withFailureCleanup(
      operation: {
        // A directory at the file path fails the debounced atomic write without a load-time backup.
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        manager.setVolume(for: "app", to: 0.1)
        let staleGeneration = manager.saveGeneration
        let pendingSave = try #require(manager.saveTask)
        pendingSaveForCleanup = pendingSave
        try await clock.waitForSleepCount(1)
        await clock.advance(by: .milliseconds(500))
        try await withMainActorTimeout(
          waitedFor: "the failing debounced settings write",
          onTimeout: { await clock.cancelAllSleeps() },
          operation: { await pendingSave.value })
        // The debounced write itself reported its failure through the generation it was given.
        let staleError = try #require(manager.lastSaveError)

        // A newer explicit flush reports its own outcome for the whole manager.
        try FileManager.default.removeItem(at: file)
        manager.flushSync()
        #expect(manager.lastSaveError == nil)

        // The older completion returns to the MainActor after the flush and must be discarded.
        manager.applySaveOutcome(staleError, generation: staleGeneration)
        #expect(manager.lastSaveError == nil)
      },
      cleanup: {
        await cleanUpDebouncedSave(
          manager: manager, clock: clock,
          additionalTasks: [pendingSaveForCleanup].compactMap { $0 })
      })
  }

  @Test("A stale debounced success cannot mask a newer flush failure")
  func staleSuccessAfterFlushFailureIsIgnored() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("settings.json")
    let clock = ManualTestClock()
    let recorder = DebounceRequestRecorder()
    let manager = debouncedManager(directory: directory, clock: clock, recorder: recorder)
    var pendingSaveForCleanup: Task<Void, Never>?
    try await withFailureCleanup(
      operation: {
        manager.setVolume(for: "app", to: 0.1)
        let staleGeneration = manager.saveGeneration
        let pendingSave = try #require(manager.saveTask)
        pendingSaveForCleanup = pendingSave
        try await clock.waitForSleepCount(1)
        await clock.advance(by: .milliseconds(500))
        try await withMainActorTimeout(
          waitedFor: "the successful debounced settings write",
          onTimeout: { await clock.cancelAllSleeps() },
          operation: { await pendingSave.value })
        #expect(manager.lastSaveError == nil)

        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        manager.flushSync()
        let flushError = try #require(manager.lastSaveError)

        manager.applySaveOutcome(nil, generation: staleGeneration)
        #expect(manager.lastSaveError == flushError)
      },
      cleanup: {
        await cleanUpDebouncedSave(
          manager: manager, clock: clock,
          additionalTasks: [pendingSaveForCleanup].compactMap { $0 })
      })
  }

  @Test("A parent directory removed after the first write is recreated for the next write")
  func removedParentDirectoryIsRecreated() throws {
    let parent = try temporaryDirectory()
    let directory = parent.appendingPathComponent("settings", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: parent) }
    let manager = SettingsManager(directory: directory, launchAtLoginService: LoginSpy())
    manager.setVolume(for: "app", to: 0.25)
    manager.flushSync()
    #expect(manager.lastSaveError == nil)

    try FileManager.default.removeItem(at: directory)
    manager.setVolume(for: "app", to: 0.5)
    manager.flushSync()
    #expect(manager.lastSaveError == nil)
    let loaded = SettingsManager(directory: directory, launchAtLoginService: LoginSpy())
    #expect(loaded.getVolume(for: "app") == 0.5)
  }
}
