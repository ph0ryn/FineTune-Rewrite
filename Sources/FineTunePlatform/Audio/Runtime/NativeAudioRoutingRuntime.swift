import Dispatch
import FineTuneControl
import Foundation
import NativeAudio
import os

/// MainActor resolution comes from the same shared process producer used by the UI/Control.
/// Construction is passive. No private process discovery, helper heuristic, permission query,
/// tap, aggregate or IOProc is performed until an explicitly requested preparation.
@MainActor
public final class NativeAudioRoutingRuntime: AudioRoutingRuntime {
  private let resolveApp: @MainActor (String, UInt64) throws -> AudioApp
  private let cleanupOwnerID: UUID
  private let retirementPool: NativeRetirementPool
  private let executePrepare: NativePrepareExecutor
  private var cleanupRetry: Task<Void, Never>?
  private var isPreparingNative = false
  private var preparationWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []
  private var activeRoutes: [WeakPreparedRoute] = []
  /// One main-queue timer for every route; per-route `DispatchSourceTimer`s previously duplicated
  /// the wakeup and each tick allocated a `Task` just to re-enter the MainActor.
  private var pollTimer: DispatchSourceTimer?
  private var pollInterval: DispatchTimeInterval = .milliseconds(250)
  private var pollLeeway: DispatchTimeInterval = .milliseconds(50)
  /// One environment read per process, not one per prepared route.
  private static let diagnosticsEnabled =
    ProcessInfo.processInfo.environment["FINETUNE_AUDIO_DIAGNOSTICS"] == "1"
  /// Enables 50Hz peak-meter polling when the mixer UI is visible; steady routes poll at 4Hz when hidden.
  public var isMeterObservationActive = false {
    didSet {
      guard isMeterObservationActive != oldValue else { return }
      refreshPollTimer()
    }
  }
  private static let diagnosticLogger = Logger(
    subsystem: "com.finetune-rewrite", category: "AudioRoute")
  /// Historical cleanup diagnostic, not evidence of currently unresolved cleanup debt.
  public private(set) var lastCleanupFailure: AudioRouteObservation?
  /// Current cleanup debt, removed only after that route's native release succeeds.
  public private(set) var unresolvedCleanupFailures: [AudioRouteKey: AudioRouteObservation] = [:]
  public var onCleanupFailure: (@MainActor (AudioRouteObservation) -> Void)?
  /// Notifies when keyed cleanup debt changes, including a matching successful release.
  public var onCleanupChange: (@MainActor () -> Void)?

  public convenience init(resolveApp: @escaping @MainActor (String, UInt64) throws -> AudioApp) {
    self.init(resolveApp: resolveApp, retirementPool: .shared, cleanupOwnerID: UUID())
  }

  init(
    resolveApp: @escaping @MainActor (String, UInt64) throws -> AudioApp,
    retirementPool: NativeRetirementPool, cleanupOwnerID: UUID,
    executePrepare: @escaping NativePrepareExecutor = NativeAudioRoutingRuntime
      .defaultExecutePrepare
  ) {
    self.resolveApp = resolveApp
    self.retirementPool = retirementPool
    self.cleanupOwnerID = cleanupOwnerID
    self.executePrepare = executePrepare
  }

  public func requestCleanupRetry() {
    guard cleanupRetry == nil else { return }
    let pool = retirementPool
    let id = cleanupOwnerID
    cleanupRetry = Task { [weak self] in
      await pool.retryFailed(cleanupOwnerID: id)
      self?.cleanupRetry = nil
    }
  }

  public func prepare(_ request: AudioRouteRequest) async throws -> any PreparedAudioRoute {
    guard case .userInitiated(let session) = request.captureIntent, session != 0 else {
      throw AudioRouteFailure(
        kind: .captureNotRequested, stage: "prepare",
        message: "Enable live audio processing before starting this route.")
    }
    await cleanupRetry?.value
    try await acquirePreparationSlot()
    defer { releasePreparationSlot() }
    // The observed process group can disappear while waiting for the preparation slot.
    // No capture was attempted, so a new binding can safely replace this one.
    let app: AudioApp
    do {
      app = try resolveApp(request.key.appIdentifier, request.processRevision)
    } catch AudioAppObservationResolutionError.unavailable {
      throw AudioRouteFailure(
        kind: .bindingChanged, stage: "resolveProcess", message: "The selected app is unavailable.")
    } catch AudioAppObservationResolutionError.bindingChanged {
      throw AudioRouteFailure(
        kind: .bindingChanged, stage: "resolveProcess",
        message: "The app's process group changed. Prepare a new audio route.")
    } catch let failure as AudioRouteFailure {
      throw failure
    } catch {
      throw AudioRouteFailure(
        stage: "resolveProcess", message: "Unable to resolve the app's process group: \(error)")
    }
    let objects = app.processObjectIDs  // Copy values only; no AudioApp/NSImage crosses the lane.
    guard !objects.isEmpty else {
      throw AudioRouteFailure(
        kind: .bindingChanged, stage: "resolveProcess",
        message: "The selected app has no current audio process.")
    }
    guard !Task.isCancelled else { throw cancelledPreparation() }
    let lane = DispatchQueue(label: "FineTune.NativeAudio.Route", qos: .userInitiated)
    let diagnosticsEnabled = Self.diagnosticsEnabled
    let reportCleanup: @Sendable (FTNativeError) -> Void = { [weak self] error in
      let failure = nativeRouteFailure(error)
      Task { @MainActor [weak self] in self?.recordCleanup(request.key, failure: failure) }
    }
    let reportRetired: @Sendable () -> Void = { [weak self] in
      Task { @MainActor [weak self] in self?.recordRetired(request.key) }
    }
    let packet = await executePrepare(request, objects, session, diagnosticsEnabled, lane)
    if packet.snapshot.cleanup_failure.kind != FT_NATIVE_NO_FAILURE {
      recordCleanup(request.key, failure: nativeRouteFailure(packet.snapshot.cleanup_failure))
    }
    if packet.result != FT_NATIVE_OK || Task.isCancelled {
      let failure = nativeRouteFailure(packet.failure)
      if packet.result != FT_NATIVE_OK {
        let error = packet.failure
        if diagnosticsEnabled {
          Self.diagnosticLogger.notice(
            "prepare failed app=\(request.key.appIdentifier, privacy: .public) output=\(request.key.deviceUID, privacy: .public) generation=\(request.key.generation) failure=\(error.kind.rawValue)/\(error.operation.rawValue)/\(error.code)"
          )
        } else {
          Self.diagnosticLogger.error(
            "prepare failed app=\(request.key.appIdentifier, privacy: .private) output=\(request.key.deviceUID, privacy: .private) generation=\(request.key.generation) failure=\(error.kind.rawValue)/\(error.operation.rawValue)/\(error.code)"
          )
        }
      }
      if let invalidation = packet.invalidation {
        let detail = nativeInvalidationDescription(invalidation)
        Self.diagnosticLogger.notice(
          "invalidation app=\(request.key.appIdentifier, privacy: .public) output=\(request.key.deviceUID, privacy: .public) generation=\(request.key.generation) operation=prepare \(detail, privacy: .public)"
        )
      }
      if let pointer = packet.pointer {
        ft_native_route_cancel(pointer.value)
        retirementPool.adopt(
          pointer, lane: lane, cleanupOwnerID: cleanupOwnerID,
          reportCleanup: reportCleanup, reportRetired: reportRetired)
      }
      if Task.isCancelled { throw cancelledPreparation() }
      throw failure
    }
    guard let pointer = packet.pointer else {
      throw AudioRouteFailure(
        stage: "prepare", message: "Native audio returned success without an owned route.")
    }
    let owner = NativeRouteOwner(
      pointer: pointer, lane: lane, cleanupOwnerID: cleanupOwnerID, retirementPool: retirementPool,
      traceSilence: { [key = request.key] in
        NativePreparedAudioRoute.traceHAL($0, key: key, operation: "zero-input")
      },
      reportCleanup: reportCleanup, reportRetired: reportRetired)
    let route = NativePreparedAudioRoute(
      key: request.key, owner: owner, initialRevision: request.initialState.revision,
      readMeterObservationActive: { [weak self] in self?.isMeterObservationActive ?? false })
    route.onPollingCadenceChange = { [weak self] in self?.refreshPollTimer() }
    activeRoutes.removeAll { $0.value == nil }
    activeRoutes.append(WeakPreparedRoute(value: route))
    refreshPollTimer()
    return route
  }

  /// Fast cadence uses a 5ms leeway at 20ms; settled routes coalesce at 250ms with 50ms leeway.
  private func refreshPollTimer() {
    activeRoutes.removeAll { $0.value == nil }
    var needsFastPoll = false
    var hasActiveRoute = false
    for entry in activeRoutes {
      guard let route = entry.value else { continue }
      switch route.pollingCadence {
      case .fast:
        needsFastPoll = true
        hasActiveRoute = true
      case .idle:
        hasActiveRoute = true
      case .stopped:
        break
      }
    }
    guard hasActiveRoute else {
      stopPollTimer()
      return
    }
    let interval: DispatchTimeInterval = needsFastPoll ? .milliseconds(20) : .milliseconds(250)
    let leeway: DispatchTimeInterval = needsFastPoll ? .milliseconds(5) : .milliseconds(50)
    if let pollTimer {
      guard interval != pollInterval || leeway != pollLeeway else { return }
      pollInterval = interval
      pollLeeway = leeway
      pollTimer.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
      return
    }
    let source = DispatchSource.makeTimerSource(queue: .main)
    source.schedule(deadline: .now(), repeating: interval, leeway: leeway)
    source.setEventHandler { [weak self] in
      MainActor.assumeIsolated { self?.handleTimerTick() }
    }
    source.resume()
    pollTimer = source
    pollInterval = interval
    pollLeeway = leeway
  }

  private func stopPollTimer() {
    pollTimer?.cancel()
    pollTimer = nil
  }

  private func handleTimerTick() {
    activeRoutes.removeAll { $0.value == nil }
    guard !activeRoutes.isEmpty else {
      stopPollTimer()
      return
    }
    let now = ProcessInfo.processInfo.systemUptime
    for entry in activeRoutes { entry.value?.tick(now: now) }
  }

  isolated deinit {
    pollTimer?.cancel()
  }

  func recordCleanup(_ key: AudioRouteKey, failure: AudioRouteFailure) {
    let observation = AudioRouteObservation(key: key, phase: .failed, cleanupFailure: failure)
    let changed = unresolvedCleanupFailures[key] != observation
    unresolvedCleanupFailures[key] = observation
    if changed {
      Self.diagnosticLogger.error(
        "cleanup failed app=\(key.appIdentifier, privacy: .private) output=\(key.deviceUID, privacy: .private) generation=\(key.generation) stage=\(failure.stage, privacy: .public) code=\(failure.code ?? 0)"
      )
    }
    if observation != lastCleanupFailure {
      lastCleanupFailure = observation
      onCleanupFailure?(observation)
    }
    if changed { onCleanupChange?() }
  }

  /// Called only after the retirement pool has successfully released the native owner.
  func recordRetired(_ key: AudioRouteKey) {
    guard unresolvedCleanupFailures.removeValue(forKey: key) != nil else { return }
    onCleanupChange?()
  }

  private func acquirePreparationSlot() async throws {
    while isPreparingNative {
      guard !Task.isCancelled else { throw cancelledPreparation() }
      let waiterID = UUID()
      await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
          if !isPreparingNative || Task.isCancelled {
            continuation.resume()
          } else {
            preparationWaiters.append((id: waiterID, continuation: continuation))
          }
        }
      } onCancel: {
        Task { @MainActor [weak self] in
          self?.cancelPreparationWaiter(waiterID)
        }
      }
    }
    guard !Task.isCancelled else {
      wakeNextPreparationWaiterIfIdle()
      throw cancelledPreparation()
    }
    isPreparingNative = true
  }

  private func cancelPreparationWaiter(_ id: UUID) {
    guard let index = preparationWaiters.firstIndex(where: { $0.id == id }) else { return }
    let waiter = preparationWaiters.remove(at: index)
    waiter.continuation.resume()
  }

  private func releasePreparationSlot() {
    isPreparingNative = false
    wakeNextPreparationWaiterIfIdle()
  }

  private func wakeNextPreparationWaiterIfIdle() {
    guard !isPreparingNative, !preparationWaiters.isEmpty else { return }
    let next = preparationWaiters.removeFirst()
    next.continuation.resume()
  }

  private static func defaultExecutePrepare(
    _ request: AudioRouteRequest, _ objects: [UInt32], _ session: UInt64,
    _ diagnosticsEnabled: Bool, _ lane: DispatchQueue
  ) async -> NativePreparationPacket {
    await withCheckedContinuation { continuation in
      lane.async {
        let packet = withNativeRuntimeState(request.initialState) { initial in
          objects.withUnsafeBufferPointer { processes in
            request.key.deviceUID.withCString { uid in
              var native = FTNativeRouteRequest(
                output_uid: uid, process_objects: processes.baseAddress,
                process_count: UInt32(processes.count), process_revision: request.processRevision,
                route_generation: request.key.generation, capture_session: session,
                initial_state: initial.pointee)
              var pointer: OpaquePointer?
              var error = FTNativeError()
              var result = ft_native_route_prepare(&native, &pointer, &error)
              if result == FT_NATIVE_OK, let pointer, diagnosticsEnabled {
                result = ft_native_route_enable_timing(pointer, &error)
              }
              var snapshot = FTNativeRouteSnapshot()
              if let pointer { _ = ft_native_route_snapshot(pointer, &snapshot) }
              return NativePreparationPacket(
                result: result, pointer: pointer.map { NativeRoutePointer(value: $0) },
                snapshot: snapshot, failure: error,
                invalidation: pointer.flatMap {
                  nativeInvalidationSnapshot($0, enabled: diagnosticsEnabled)
                })
            }
          }
        }
        continuation.resume(returning: packet)
      }
    }
  }

  private func cancelledPreparation() -> AudioRouteFailure {
    AudioRouteFailure(kind: .cancelled, stage: "prepare", message: "The audio route was cancelled.")
  }
}

typealias NativePrepareExecutor =
  @Sendable (
    AudioRouteRequest, [UInt32], UInt64, Bool, DispatchQueue
  ) async -> NativePreparationPacket

private struct WeakPreparedRoute {
  weak var value: NativePreparedAudioRoute?
}

struct NativePreparationPacket: @unchecked Sendable {
  let result: FTNativeResult
  let pointer: NativeRoutePointer?
  let snapshot: FTNativeRouteSnapshot
  let failure: FTNativeError
  let invalidation: FTNativeInvalidationSnapshot?
}
