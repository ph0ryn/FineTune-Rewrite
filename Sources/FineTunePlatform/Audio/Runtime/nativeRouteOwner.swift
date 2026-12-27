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
  /// copies callback statistics, so polling hops through this owner's serialized lane.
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
