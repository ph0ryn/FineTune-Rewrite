import FineTuneDomain
import Foundation
import Observation

/// Owns the update-check state rendered by the Settings Updates tab. Checks are
/// triggered explicitly or by one scheduled task; no popups or notifications.
@MainActor
@Observable
public final class AppUpdateController {
  public private(set) var status: UpdateCheckStatus = .idle
  public private(set) var automaticallyChecks: Bool
  public private(set) var lastChecked: Date?
  public private(set) var isChecking = false

  @ObservationIgnored private let currentVersion: AppVersion
  @ObservationIgnored private let fetcher: any ReleaseUpdateFetching
  @ObservationIgnored private let store: any UpdateCheckStateStore
  @ObservationIgnored private let now: @Sendable () -> Date
  @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
  @ObservationIgnored private let checkInterval: Duration
  // Internal seams: tests await or cancel these exact tasks instead of polling real time.
  @ObservationIgnored private(set) var checkTask: Task<Void, Never>?
  @ObservationIgnored private(set) var scheduleTask: Task<Void, Never>?
  @ObservationIgnored private var started = false
  @ObservationIgnored private var lastAutomaticAttempt: Date?

  public init(
    currentVersion: AppVersion,
    fetcher: any ReleaseUpdateFetching,
    store: any UpdateCheckStateStore,
    now: @escaping @Sendable () -> Date = { Date() },
    sleep: @escaping @Sendable (Duration) async throws -> Void = {
      try await Task.sleep(for: $0)
    },
    checkInterval: Duration = .seconds(24 * 60 * 60)
  ) {
    precondition(checkInterval > .zero)
    self.currentVersion = currentVersion
    self.fetcher = fetcher
    self.store = store
    self.now = now
    self.sleep = sleep
    self.checkInterval = checkInterval
    automaticallyChecks = true
    do {
      if let state = try store.load() {
        automaticallyChecks = state.automaticallyChecks
        lastChecked = state.lastChecked
      }
    } catch {
      status = .failed("Couldn’t read the saved update check state. \(String(describing: error))")
    }
  }

  isolated deinit {
    scheduleTask?.cancel()
    checkTask?.cancel()
  }

  /// A duplicate request while a check is in flight is ignored; the in-flight result wins.
  public func checkNow() {
    guard !isChecking else { return }
    isChecking = true
    checkTask?.cancel()
    checkTask = Task { await performCheck() }
  }

  public func setAutomaticChecks(_ enabled: Bool) {
    automaticallyChecks = enabled
    _ = persist(checkedAt: lastChecked)
    if enabled {
      if started { startSchedule() }
    } else {
      scheduleTask?.cancel()
      scheduleTask = nil
    }
  }

  public func start() {
    guard !started else { return }
    started = true
    guard automaticallyChecks else { return }
    startSchedule()
  }

  public func stop() {
    started = false
    scheduleTask?.cancel()
    scheduleTask = nil
    checkTask?.cancel()
    checkTask = nil
    if isChecking { lastAutomaticAttempt = nil }
    isChecking = false
  }

  private func performCheck() async {
    // stop() releases the old task's guard synchronously. A new request may already own it.
    defer { if !Task.isCancelled { isChecking = false } }
    guard !Task.isCancelled else { return }
    do {
      let info = try await fetcher.fetchLatestRelease()
      guard !Task.isCancelled else { return }
      let checkedAt = now()
      guard persist(checkedAt: checkedAt) else { return }
      lastChecked = checkedAt
      status = info.version > currentVersion ? .available(info) : .upToDate
    } catch is CancellationError {
      return
    } catch {
      guard !Task.isCancelled else { return }
      status = .failed(Self.failureMessage(error))
    }
  }

  private func persist(checkedAt: Date?) -> Bool {
    do {
      try store.save(
        UpdateCheckState(automaticallyChecks: automaticallyChecks, lastChecked: checkedAt))
      return true
    } catch {
      status = .failed("Couldn’t save the update check state. \(String(describing: error))")
      return false
    }
  }

  private func startSchedule() {
    scheduleTask?.cancel()
    let initialDelay = checkIfDue()
    scheduleTask = Task { [weak self, sleep] in
      var delay = initialDelay
      while !Task.isCancelled {
        do { try await sleep(delay) } catch { return }
        guard !Task.isCancelled, let self else { return }
        delay = self.checkIfDue()
      }
    }
  }

  /// A manual success can move the deadline while the timer sleeps. A failed automatic
  /// attempt limits retries in this session without changing the saved success date.
  private func checkIfDue() -> Duration {
    let date = now()
    if let latest = [lastChecked, lastAutomaticAttempt].compactMap({ $0 }).max() {
      let elapsed = Duration.seconds(max(0, date.timeIntervalSince(latest)))
      if elapsed < checkInterval { return checkInterval - elapsed }
    }
    if !isChecking {
      lastAutomaticAttempt = date
      checkNow()
    }
    return checkInterval
  }

  private static func failureMessage(_ error: Error) -> String {
    if let updateError = error as? ReleaseUpdateError { return updateError.userMessage }
    return "Couldn’t check for updates. \(error.localizedDescription)"
  }
}
