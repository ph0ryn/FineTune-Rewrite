import Dispatch
import Foundation
import NativeAudio

/// Failed/pending native owners remain owned, not timer-delayed or freed optimistically.
/// Native admission bounds the total to 256. This timer only rechecks a pending predicate;
/// failures are retained and reported, not retried in a tight or automatic failure loop.
final class NativeRetirementPool: @unchecked Sendable {
  typealias MonitorScheduler =
    @Sendable (
      _ queue: DispatchQueue, _ onTick: @escaping @Sendable () -> Void
    ) -> @Sendable () -> Void

  private static let timerScheduler: MonitorScheduler = { queue, onTick in
    let source = DispatchSource.makeTimerSource(queue: queue)
    // A retirement recheck is not latency-sensitive: coalesce with the kernel scheduler.
    source.schedule(
      deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(5))
    source.setEventHandler(handler: onTick)
    source.resume()
    return { source.cancel() }
  }

  static let shared = NativeRetirementPool()
  private let lane = DispatchQueue(label: "FineTune.NativeAudio.Retirement")
  private var entries: [ObjectIdentifier: Entry] = [:]
  private var cancelMonitor: (@Sendable () -> Void)?
  private let retireAndRelease: @Sendable (NativeRoutePointer) -> NativeRouteResult
  private let scheduleMonitor: MonitorScheduler

  init(
    retireAndRelease: @escaping @Sendable (NativeRoutePointer) -> NativeRouteResult =
      retireNativeOwner,
    scheduleMonitor: @escaping MonitorScheduler = timerScheduler
  ) {
    self.retireAndRelease = retireAndRelease
    self.scheduleMonitor = scheduleMonitor
  }

  deinit {
    cancelMonitor?()
  }

  private struct RetryWaiter {
    // ObjectIdentifier is valid only for this lifetime. Keep completed members alive until the
    // whole batch settles, so a later adoption cannot reuse an old member's address (ABA).
    let entries: [Entry]
    let continuation: CheckedContinuation<Void, Never>
  }
  private var retryWaiters: [RetryWaiter] = []

  func retryFailed(cleanupOwnerID: UUID) async {
    await withCheckedContinuation { continuation in
      lane.async { [self] in
        let selected = entries.filter { $0.value.cleanupOwnerID == cleanupOwnerID }
        guard !selected.isEmpty else {
          continuation.resume()
          return
        }
        // Rearm only failures from this factory. PENDING/in-flight entries keep their existing
        // operation and polling cadence; another explicit request merely joins their settlement.
        for entry in selected.values where entry.failed { entry.failed = false }
        retryWaiters.append(
          RetryWaiter(entries: Array(selected.values), continuation: continuation))
        beginMonitoring()
      }
    }
  }

  private func finishRetries() {
    for index in retryWaiters.indices.reversed()
    where retryWaiters[index].entries.allSatisfy({
      entries[ObjectIdentifier($0)] == nil || $0.failed
    }) {
      retryWaiters.remove(at: index).continuation.resume()
    }
  }

  private final class Entry: @unchecked Sendable {
    let pointer: NativeRoutePointer
    let lane: DispatchQueue
    let reportCleanup: @Sendable (FTNativeError) -> Void
    let reportRetired: @Sendable () -> Void
    let cleanupOwnerID: UUID
    var inFlight = false
    var failed = false
    init(
      _ pointer: NativeRoutePointer, lane: DispatchQueue, cleanupOwnerID: UUID,
      reportCleanup: @escaping @Sendable (FTNativeError) -> Void,
      reportRetired: @escaping @Sendable () -> Void
    ) {
      self.pointer = pointer
      self.lane = lane
      self.cleanupOwnerID = cleanupOwnerID
      self.reportCleanup = reportCleanup
      self.reportRetired = reportRetired
    }
  }

  func adopt(
    _ pointer: NativeRoutePointer, lane routeLane: DispatchQueue, cleanupOwnerID: UUID,
    reportCleanup: @escaping @Sendable (FTNativeError) -> Void,
    reportRetired: @escaping @Sendable () -> Void
  ) {
    lane.async { [self] in
      let entry = Entry(
        pointer, lane: routeLane, cleanupOwnerID: cleanupOwnerID,
        reportCleanup: reportCleanup, reportRetired: reportRetired)
      entries[ObjectIdentifier(entry)] = entry
      beginMonitoring()
    }
  }

  private func beginMonitoring() {
    guard cancelMonitor == nil else { return }
    cancelMonitor = scheduleMonitor(lane) { [weak self] in self?.service() }
  }

  private func service() {
    for (id, entry) in entries where !entry.inFlight && !entry.failed {
      entry.inFlight = true
      entry.lane.async { [self, entry] in
        let outcome = retireAndRelease(entry.pointer)
        lane.async { [self, entry] in
          entry.inFlight = false
          if outcome.result == FT_NATIVE_OK {
            entries.removeValue(forKey: id)
            entry.reportRetired()
          } else if outcome.result == FT_NATIVE_FAILED {
            entry.failed = true
            entry.reportCleanup(outcome.failure)
          }
          finishRetries()
          if !entries.values.contains(where: { !$0.failed }) {
            cancelMonitor?()
            cancelMonitor = nil
          }
        }
      }
    }
  }
}

private func retireNativeOwner(_ pointer: NativeRoutePointer) -> NativeRouteResult {
  var error = FTNativeError()
  var result = ft_native_route_retire(pointer.value, &error)
  if result == FT_NATIVE_OK { result = ft_native_route_release(pointer.value) }
  return NativeRouteResult(result: result, snapshot: FTNativeRouteSnapshot(), failure: error)
}
