import Dispatch
import Foundation
import NativeAudio

/// A route's whole native boundary: one owned pointer plus the lane that serializes every native
/// call. Tests substitute an inert owner so route state machines never reach Core Audio.
protocol NativeRouteOwning: AnyObject, Sendable {
  var pointer: NativeRoutePointer { get }
  func cancel()
  @MainActor
  func perform(
    _ body: @escaping @Sendable (OpaquePointer) -> NativeRouteResult
  ) async -> NativeRouteResult
  func fetchSnapshot(
    retire: Bool, diagnostics: Bool, completion: @escaping @Sendable (NativeRouteResult) -> Void
  )
}

/// Sample once after a second of zero input. A nonzero callback between polls rearms
/// diagnostics even when neither poll observed a nonzero peak. Never used for routing.
struct CaptureSilenceDiagnostics {
  private var sampledAfter: UInt64?

  mutating func shouldObserve(_ timing: FTNativeTimingSnapshot) -> Bool {
    guard timing.enabled, timing.sample_rate > 0,
      Double(timing.zero_input_frames) >= timing.sample_rate,
      sampledAfter != timing.last_nonzero_host_ticks
    else { return false }
    sampledAfter = timing.last_nonzero_host_ticks
    return true
  }
}

/// Immutable pointer ownership is shareable; all blocking operations still use this route's lane.
/// Release happens only after the final Swift borrower disappears and native retirement succeeds.
final class NativeRouteOwner: NativeRouteOwning, @unchecked Sendable {
  let pointer: NativeRoutePointer
  let lane: DispatchQueue
  private let traceSilence: @Sendable (OpaquePointer) -> Void
  private var silence = CaptureSilenceDiagnostics()  // Accessed only on lane.
  let reportCleanup: @Sendable (FTNativeError) -> Void
  let reportRetired: @Sendable () -> Void
  let cleanupOwnerID: UUID
  let retirementPool: NativeRetirementPool

  init(
    pointer: NativeRoutePointer, lane: DispatchQueue, cleanupOwnerID: UUID,
    retirementPool: NativeRetirementPool,
    traceSilence: @escaping @Sendable (OpaquePointer) -> Void,
    reportCleanup: @escaping @Sendable (FTNativeError) -> Void,
    reportRetired: @escaping @Sendable () -> Void
  ) {
    self.traceSilence = traceSilence
    self.pointer = pointer
    self.lane = lane
    self.cleanupOwnerID = cleanupOwnerID
    self.retirementPool = retirementPool
    self.reportCleanup = reportCleanup
    self.reportRetired = reportRetired
  }

  @MainActor
  func perform(
    _ body: @escaping @Sendable (OpaquePointer) -> NativeRouteResult
  ) async -> NativeRouteResult {
    await withCheckedContinuation { continuation in
      lane.async { [self] in continuation.resume(returning: body(pointer.value)) }
    }
  }

  func cancel() { ft_native_route_cancel(pointer.value) }

  /// `ft_native_route_snapshot` is not a passive read: it drains the render command queue and
  /// copies callback statistics, and `NativeRuntime.cpp` documents it as serialized-lane-only
  /// ("never caller MainActor"). Steady-state polling therefore still hops through this owner's
  /// lane; only the finished value crosses back to the main queue.
  func fetchSnapshot(
    retire: Bool, diagnostics: Bool, completion: @escaping @Sendable (NativeRouteResult) -> Void
  ) {
    lane.async { [self] in
      var error = FTNativeError()
      let result = retire ? ft_native_route_retire(pointer.value, &error) : FT_NATIVE_OK
      var snapshot = FTNativeRouteSnapshot()
      let snapshotResult = ft_native_route_snapshot(pointer.value, &snapshot)
      let value = NativeRouteResult(
        result: snapshotResult == FT_NATIVE_OK ? result : FT_NATIVE_FAILED,
        snapshot: snapshot, failure: error,
        timing: nativeTimingSnapshot(pointer.value, enabled: diagnostics),
        invalidation: nativeInvalidationSnapshot(
          pointer.value,
          enabled: retire || snapshot.phase == FT_NATIVE_ROUTE_FAILED || diagnostics))
      if !retire, snapshotResult == FT_NATIVE_OK, snapshot.phase == FT_NATIVE_FIRST_APPLIED,
        let timing = value.timing, silence.shouldObserve(timing)
      {
        traceSilence(pointer.value)
      }
      DispatchQueue.main.async { completion(value) }
    }
  }

  deinit {
    ft_native_route_cancel(pointer.value)
    retirementPool.adopt(
      pointer, lane: lane, cleanupOwnerID: cleanupOwnerID,
      reportCleanup: reportCleanup, reportRetired: reportRetired)
  }
}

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
