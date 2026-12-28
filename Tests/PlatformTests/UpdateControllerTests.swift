import FineTuneDomain
import Foundation
import Testing

@testable import FineTunePlatform

@MainActor
private final class StubReleaseFetcher: ReleaseUpdateFetching {
  var result: Result<ReleaseUpdateInfo, Error> = .failure(ReleaseUpdateError.noPublishedRelease)
  private(set) var calls = 0
  var onStop: (@MainActor () -> Void)?

  func fetchLatestRelease() async throws -> ReleaseUpdateInfo {
    calls += 1
    onStop?()
    return try result.get()
  }
}

/// Suspends exactly one caller; cancellation or `advance()` resumes it deterministically.
private final class SleepGate: @unchecked Sendable {
  private let lock = NSLock()
  private var suspended: CheckedContinuation<Void, Error>?
  private var cancelled = false
  private var pendingAdvances = 0

  func suspend(for duration: Duration) async throws {
    _ = duration
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (pending: CheckedContinuation<Void, Error>) in
        lock.lock()
        if cancelled {
          lock.unlock()
          pending.resume(throwing: CancellationError())
          return
        }
        if pendingAdvances > 0 {
          pendingAdvances -= 1
          lock.unlock()
          pending.resume()
          return
        }
        suspended = pending
        lock.unlock()
      }
    } onCancel: {
      lock.lock()
      cancelled = true
      let sleeping = suspended
      suspended = nil
      lock.unlock()
      sleeping?.resume(throwing: CancellationError())
    }
  }

  /// Simulates the interval elapsing: the scheduler wakes and schedules its next check.
  func advance() {
    lock.lock()
    if let sleeping = suspended {
      suspended = nil
      lock.unlock()
      sleeping.resume()
      return
    }
    pendingAdvances += 1
    lock.unlock()
  }
}

@MainActor
private final class InMemoryUpdateStateStore: UpdateCheckStateStore {
  var state: UpdateCheckState?
  var loadError: Error?
  var saveError: Error?
  private(set) var saved: [UpdateCheckState] = []

  func load() throws -> UpdateCheckState? {
    if let loadError { throw loadError }
    return state
  }

  func save(_ state: UpdateCheckState) throws {
    if let saveError { throw saveError }
    saved.append(state)
  }
}

private final class LockedClock: @unchecked Sendable {
  private let lock = NSLock()
  private var date = Date(timeIntervalSince1970: 1_000_000)

  var current: Date {
    get {
      lock.lock()
      defer { lock.unlock() }
      return date
    }
    set {
      lock.lock()
      date = newValue
      lock.unlock()
    }
  }
}

@Suite("Platform: update check controller", .timeLimit(.minutes(1)))
@MainActor
struct UpdateControllerTests {
  private let clock = LockedClock()
  private let sleeps = LockedValueList<Duration>()
  private let scheduled = CountSignal()

  /// Records the requested interval, then ends the scheduler loop without real time passing.
  private func endLoopSleep() -> @Sendable (Duration) async throws -> Void {
    let recorder = sleeps
    return { duration in
      recorder.append(duration)
      throw CancellationError()
    }
  }

  /// Suspends a scheduler on a resumable gate: `advance()` simulates the interval elapsing and
  /// cancellation ends the sleep, so tests never spin a hot MainActor loop.
  private func gatedSleep() -> (sleep: @Sendable (Duration) async throws -> Void, gate: SleepGate) {
    let recorder = sleeps
    let gate = SleepGate()
    let signal = scheduled
    return (
      { duration in
        recorder.append(duration)
        signal.emit()
        try await gate.suspend(for: duration)
      }, gate
    )
  }

  private func makeController(
    currentVersion: AppVersion = AppVersion("0.1.0")!,
    fetcher: StubReleaseFetcher,
    store: InMemoryUpdateStateStore,
    sleep: @escaping @Sendable (Duration) async throws -> Void,
    checkInterval: Duration = .seconds(24 * 60 * 60)
  ) -> AppUpdateController {
    AppUpdateController(
      currentVersion: currentVersion, fetcher: fetcher, store: store,
      now: { [clock] in clock.current }, sleep: sleep, checkInterval: checkInterval)
  }

  private func release(_ tag: String) -> ReleaseUpdateInfo {
    ReleaseUpdateInfo(
      version: AppVersion(tag)!, tagName: tag,
      releaseURL: URL(string: "https://github.com/ph0ryn/FineTune-Rewrite/releases/tag/\(tag)")!,
      downloadURL: URL(string: "https://github.com/example/FineTuneRewrite.dmg"))
  }

  @Test("A manual check against a newer release is available and persisted")
  func manualCheckAvailable() async throws {
    let fetcher = StubReleaseFetcher()
    fetcher.result = .success(release("v0.2.0"))
    let store = InMemoryUpdateStateStore()
    let controller = makeController(
      fetcher: fetcher, store: store, sleep: endLoopSleep())
    controller.checkNow()
    await controller.checkTask?.value
    #expect(controller.isChecking == false)
    #expect(controller.status == .available(release("v0.2.0")))
    #expect(controller.lastChecked == clock.current)
    #expect(
      store.saved == [UpdateCheckState(automaticallyChecks: true, lastChecked: clock.current)])
  }

  @Test("A check against the running version reports up to date")
  func manualCheckUpToDate() async throws {
    let fetcher = StubReleaseFetcher()
    fetcher.result = .success(release("0.1.0"))
    let controller = makeController(
      fetcher: fetcher, store: InMemoryUpdateStateStore(), sleep: endLoopSleep())
    controller.checkNow()
    await controller.checkTask?.value
    #expect(controller.status == .upToDate)
  }

  @Test("A duplicate request while a check is in flight is ignored")
  func duplicateCheckSuppressed() async throws {
    let fetcher = StubReleaseFetcher()
    fetcher.result = .success(release("v0.2.0"))
    let controller = makeController(
      fetcher: fetcher, store: InMemoryUpdateStateStore(), sleep: endLoopSleep())
    controller.checkNow()
    controller.checkNow()
    await controller.checkTask?.value
    #expect(fetcher.calls == 1)
  }

  @Test("A failed check surfaces the message without overwriting lastChecked")
  func failurePreservesLastChecked() async throws {
    let fetcher = StubReleaseFetcher()
    fetcher.result = .success(release("v0.2.0"))
    let store = InMemoryUpdateStateStore()
    let controller = makeController(
      fetcher: fetcher, store: store, sleep: endLoopSleep())
    controller.checkNow()
    await controller.checkTask?.value
    let checkedAt = clock.current

    clock.current = checkedAt.addingTimeInterval(60)
    fetcher.result = .failure(ReleaseUpdateError.rateLimited)
    controller.checkNow()
    await controller.checkTask?.value
    #expect(controller.status == .failed("GitHub rate-limited the update check. Try again later."))
    #expect(controller.lastChecked == checkedAt)
    #expect(store.saved.count == 1, "A failure must not persist a new check time")
  }

  @Test("An unsaved check keeps the last durable date and exposes the storage error")
  func failedCheckPersistence() async {
    struct SaveFailure: Error {}
    let fetcher = StubReleaseFetcher()
    fetcher.result = .success(release("0.2.0"))
    let store = InMemoryUpdateStateStore()
    let earlier = clock.current.addingTimeInterval(-3600)
    store.state = UpdateCheckState(lastChecked: earlier)
    store.saveError = SaveFailure()
    let controller = makeController(fetcher: fetcher, store: store, sleep: endLoopSleep())
    controller.checkNow()
    await controller.checkTask?.value
    #expect(controller.lastChecked == earlier)
    #expect(controller.status == .failed("Couldn’t save the update check state. SaveFailure()"))
    store.saveError = nil
    controller.checkNow()
    await controller.checkTask?.value
    #expect(controller.lastChecked == clock.current)
    #expect(controller.status == .available(release("0.2.0")))
  }

  @Test("A cancelled completion cannot clear a replacement check's in-flight guard")
  func restartedCheckRetainsOwnership() async {
    let fetcher = StubReleaseFetcher()
    fetcher.result = .success(release("0.2.0"))
    let controller = makeController(
      fetcher: fetcher, store: InMemoryUpdateStateStore(), sleep: endLoopSleep())
    fetcher.onStop = {
      if fetcher.calls == 1 {
        controller.stop()
        controller.checkNow()
      } else {
        #expect(controller.isChecking)
      }
    }
    defer { fetcher.onStop = nil }
    controller.checkNow()
    await controller.checkTask?.value
    await controller.checkTask?.value
    #expect(fetcher.calls == 2 && !controller.isChecking)
  }

  @Test("An unparseable tag fails through the fetcher's explicit message")
  func unparseableTagFailure() async throws {
    let fetcher = StubReleaseFetcher()
    fetcher.result = .failure(ReleaseUpdateError.unparseableTag("autobuild-42"))
    let controller = makeController(
      fetcher: fetcher, store: InMemoryUpdateStateStore(), sleep: endLoopSleep())
    controller.checkNow()
    await controller.checkTask?.value
    #expect(
      controller.status == .failed("The release tag “autobuild-42” is not a parsable version."))
  }

  @Test("Start checks immediately when the last check is missing")
  func startChecksImmediatelyWithoutHistory() async throws {
    let fetcher = StubReleaseFetcher()
    fetcher.result = .success(release("v0.2.0"))
    let controller = makeController(
      fetcher: fetcher, store: InMemoryUpdateStateStore(), sleep: endLoopSleep())
    controller.start()
    await controller.checkTask?.value
    await controller.scheduleTask?.value
    #expect(fetcher.calls == 1)
    #expect(controller.status == .available(release("v0.2.0")))
    #expect(sleeps.all == [.seconds(24 * 60 * 60)], "The periodic schedule still starts")
  }

  @Test("Start checks immediately when the last check is older than the interval")
  func startChecksWhenStale() async throws {
    let fetcher = StubReleaseFetcher()
    fetcher.result = .success(release("0.1.0"))
    let store = InMemoryUpdateStateStore()
    store.state = UpdateCheckState(
      automaticallyChecks: true, lastChecked: clock.current.addingTimeInterval(-25 * 60 * 60))
    let controller = makeController(
      fetcher: fetcher, store: store, sleep: endLoopSleep())
    controller.start()
    await controller.checkTask?.value
    #expect(fetcher.calls == 1)
    #expect(controller.status == .upToDate)
  }

  @Test("Start schedules periodic checks at the interval without an immediate check")
  func startSchedulesIntervalWhenRecent() async throws {
    let fetcher = StubReleaseFetcher()
    let store = InMemoryUpdateStateStore()
    store.state = UpdateCheckState(automaticallyChecks: true, lastChecked: clock.current)
    let controller = makeController(
      fetcher: fetcher, store: store, sleep: endLoopSleep())
    controller.start()
    await controller.scheduleTask?.value
    #expect(fetcher.calls == 0)
    #expect(sleeps.all == [.seconds(24 * 60 * 60)])
    #expect(controller.scheduleTask != nil)
  }

  @Test(
    "A clock correction cannot postpone an elapsed update deadline",
    arguments: [true, false])
  func futureCheckDate(incorrectAtLaunch: Bool) async throws {
    let fetcher = StubReleaseFetcher()
    fetcher.result = .success(release("0.2.0"))
    let store = InMemoryUpdateStateStore()
    let day: TimeInterval = 24 * 3600
    store.state = UpdateCheckState(
      lastChecked: clock.current.addingTimeInterval(incorrectAtLaunch ? 8 * day : 0))
    let (sleep, gate) = gatedSleep()
    let controller = makeController(fetcher: fetcher, store: store, sleep: sleep)
    controller.start()
    defer { controller.stop() }
    try await scheduled.wait(waitedFor: "initial interval")
    #expect(sleeps.all == [.seconds(day)] && fetcher.calls == 0)
    clock.current = clock.current.addingTimeInterval(incorrectAtLaunch ? day : -7 * day)
    gate.advance()
    try await scheduled.wait(forCount: 2, waitedFor: "next interval after clock correction")
    await controller.checkTask?.value
    #expect(fetcher.calls == 1 && controller.lastChecked == clock.current)
    #expect(sleeps.all.last == .seconds(day))
  }

  @Test("Only the remaining interval is scheduled, including after a manual success")
  func manualCheckMovesNextDeadline() async throws {
    let fetcher = StubReleaseFetcher()
    fetcher.result = .success(release("0.2.0"))
    let store = InMemoryUpdateStateStore()
    store.state = UpdateCheckState(lastChecked: clock.current.addingTimeInterval(-23 * 3600))
    let (sleep, gate) = gatedSleep()
    let controller = makeController(fetcher: fetcher, store: store, sleep: sleep)
    controller.start()
    defer { controller.stop() }
    try await scheduled.wait(waitedFor: "first update check deadline")
    #expect(sleeps.all == [.seconds(3600)])
    controller.checkNow()
    await controller.checkTask?.value
    clock.current = clock.current.addingTimeInterval(3600)
    gate.advance()
    try await scheduled.wait(forCount: 2, waitedFor: "rescheduled deadline")
    await controller.checkTask?.value
    #expect(sleeps.all.last == .seconds(23 * 3600))
    #expect(fetcher.calls == 1)
  }

  @Test("Enabling overdue automatic checks runs once, even after a failed attempt")
  func enabledWhenOverdue() async {
    let fetcher = StubReleaseFetcher()
    let store = InMemoryUpdateStateStore()
    store.state = UpdateCheckState(automaticallyChecks: false)
    let controller = makeController(fetcher: fetcher, store: store, sleep: endLoopSleep())
    controller.start()
    controller.setAutomaticChecks(true)
    await controller.checkTask?.value
    #expect(fetcher.calls == 1 && controller.lastChecked == nil)
    controller.setAutomaticChecks(false)
    controller.setAutomaticChecks(true)
    await controller.checkTask?.value
    #expect(fetcher.calls == 1)
    controller.stop()
  }

  @Test("A suspended schedule does not retain its controller")
  func schedulerLifetime() async throws {
    let store = InMemoryUpdateStateStore()
    store.state = UpdateCheckState(lastChecked: clock.current)
    let (sleep, _) = gatedSleep()
    var controller: AppUpdateController? = makeController(
      fetcher: StubReleaseFetcher(), store: store, sleep: sleep)
    weak var observed = controller
    controller?.start()
    let task = try #require(controller?.scheduleTask)
    try await scheduled.wait(waitedFor: "update schedule sleep")
    controller = nil
    #expect(observed == nil && task.isCancelled)
    task.cancel()
    await task.value
  }

  @Test("Start with automatic checks disabled neither checks nor schedules")
  func startRespectsDisabledAutomatic() async throws {
    let fetcher = StubReleaseFetcher()
    let store = InMemoryUpdateStateStore()
    store.state = UpdateCheckState(automaticallyChecks: false, lastChecked: nil)
    let controller = makeController(
      fetcher: fetcher, store: store, sleep: endLoopSleep())
    controller.start()
    await Task.yield()
    #expect(fetcher.calls == 0)
    #expect(controller.scheduleTask == nil)
    #expect(sleeps.all.isEmpty)
  }

  @Test("Toggling automatic checks off cancels the schedule immediately")
  func toggleOffCancelsSchedule() async throws {
    let fetcher = StubReleaseFetcher()
    let store = InMemoryUpdateStateStore()
    store.state = UpdateCheckState(automaticallyChecks: true, lastChecked: clock.current)
    let (sleep, _) = gatedSleep()
    let controller = makeController(fetcher: fetcher, store: store, sleep: sleep)
    controller.start()
    let scheduled = try #require(controller.scheduleTask)
    controller.setAutomaticChecks(false)
    _ = await scheduled.value
    #expect(scheduled.isCancelled)
    #expect(controller.scheduleTask == nil)
    #expect(controller.automaticallyChecks == false)
    #expect(
      store.saved.last == UpdateCheckState(automaticallyChecks: false, lastChecked: clock.current))
  }

  @Test("Toggling automatic checks back on resumes scheduling when started")
  func toggleOnResumesSchedule() async throws {
    let fetcher = StubReleaseFetcher()
    let store = InMemoryUpdateStateStore()
    store.state = UpdateCheckState(automaticallyChecks: true, lastChecked: clock.current)
    let (sleep, _) = gatedSleep()
    let controller = makeController(fetcher: fetcher, store: store, sleep: sleep)
    controller.start()
    controller.setAutomaticChecks(false)
    #expect(controller.scheduleTask == nil)
    controller.setAutomaticChecks(true)
    let resumed = try #require(controller.scheduleTask)
    #expect(!resumed.isCancelled)
    controller.stop()
  }

  @Test("A failed state load surfaces the failure and keeps defaults")
  func loadFailureSurfaces() async throws {
    struct LoadFailure: Error {}
    let fetcher = StubReleaseFetcher()
    let store = InMemoryUpdateStateStore()
    store.loadError = LoadFailure()
    let controller = makeController(
      fetcher: fetcher, store: store, sleep: endLoopSleep())
    #expect(controller.automaticallyChecks)
    #expect(controller.lastChecked == nil)
    #expect(
      controller.status == .failed("Couldn’t read the saved update check state. LoadFailure()"))
  }

  @Test("Stop cancels the schedule and any in-flight check")
  func stopCancelsTasks() async throws {
    let fetcher = StubReleaseFetcher()
    fetcher.result = .success(release("v0.2.0"))
    let (sleep, _) = gatedSleep()
    let controller = makeController(
      fetcher: fetcher, store: InMemoryUpdateStateStore(), sleep: sleep)
    controller.start()
    let check = try #require(controller.checkTask)
    let scheduled = try #require(controller.scheduleTask)
    controller.stop()
    #expect(controller.scheduleTask == nil)
    #expect(controller.checkTask == nil)
    #expect(!controller.isChecking)
    #expect(scheduled.isCancelled)
    _ = await check.value
    #expect(fetcher.calls == 0, "A cancelled check must not reach the fetcher")
    #expect(controller.status == .idle)
    #expect(controller.lastChecked == nil)
  }

  @Test("The schedule fires a periodic check when the simulated interval elapses")
  func scheduleFiresPeriodically() async throws {
    let fetcher = StubReleaseFetcher()
    fetcher.result = .success(release("v0.2.0"))
    let (sleep, gate) = gatedSleep()
    let controller = makeController(
      fetcher: fetcher, store: InMemoryUpdateStateStore(), sleep: sleep)
    controller.start()
    await controller.checkTask?.value
    #expect(fetcher.calls == 1)

    clock.current = clock.current.addingTimeInterval(24 * 3600)
    gate.advance()
    try await scheduled.wait(forCount: 2, waitedFor: "next periodic check")
    await controller.checkTask?.value
    #expect(fetcher.calls == 2)
    #expect(controller.status == .available(release("v0.2.0")))
    controller.stop()
  }

  @Test("An inaccessible update state path is a load error")
  func inaccessibleUpdatePath() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data().write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let store = FileUpdateCheckStateStore(directory: file)
    #expect(throws: CocoaError.self) { try store.load() }
  }

  @Test("The file store round-trips state and defaults to automatic checks")
  func fileStorePersistence() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "FineTuneUpdateState-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = FileUpdateCheckStateStore(directory: directory)
    #expect(try store.load() == nil)
    let checked = Date(timeIntervalSince1970: 1_700_000_000)
    try store.save(UpdateCheckState(automaticallyChecks: false, lastChecked: checked))
    #expect(
      try FileUpdateCheckStateStore(directory: directory).load()
        == UpdateCheckState(automaticallyChecks: false, lastChecked: checked))

    let decoderJSON = Data(#"{"lastChecked": null}"#.utf8)
    #expect(
      try JSONDecoder().decode(UpdateCheckState.self, from: decoderJSON)
        == UpdateCheckState(automaticallyChecks: true, lastChecked: nil))
  }
}
