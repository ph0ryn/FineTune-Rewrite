import FineTuneControl
import Foundation
import NativeAudio
import os

@MainActor
final class NativePreparedAudioRoute: PreparedAudioRoute {
  /// One shared runtime timer polls every route; each route declares how often it needs a poll.
  enum PollingCadence {
    case fast, idle, stopped
  }

  let key: AudioRouteKey
  var onObservation: (@MainActor (AudioRouteObservation) -> Void)?
  /// Set by the owning runtime so a cadence transition can reschedule the shared timer.
  var onPollingCadenceChange: (@MainActor () -> Void)?
  private let owner: any NativeRouteOwning
  private let readMeterObservationActive: @MainActor () -> Bool
  private var pollInFlight = false
  private var cancelled = false
  private var retiring = false
  private var retired = false
  private var epoch: UInt64 = 0
  private var sequence: UInt64 = 0
  private var deliveredSequence: UInt64 = 0
  private var latestFullRevision: UInt64
  private var lastObservation: AudioRouteObservation?
  private var transportArmed = false
  private var lastPollUptime: TimeInterval = 0
  private var lastPublishedCadence: PollingCadence = .fast
  private static let fastPollInterval: TimeInterval = 0.020
  private static let idlePollInterval: TimeInterval = 0.250
  /// Absorbs timer leeway without polling twice in one scheduled period.
  private static let pollSlop: TimeInterval = 0.004
  private var lastDiagnosticTime: TimeInterval?
  private var lastDiagnosticPhase: FTNativePhase?
  private var didTraceInvalidation = false
  private var didTraceFailure = false

  init(
    key: AudioRouteKey, owner: any NativeRouteOwning, initialRevision: UInt64,
    readMeterObservationActive: @escaping @MainActor () -> Bool = { true }
  ) {
    self.key = key
    self.owner = owner
    self.latestFullRevision = initialRevision
    self.readMeterObservationActive = readMeterObservationActive
  }

  deinit {
    owner.cancel()  // Admission only. NativeRouteOwner schedules all destruction on its NRT lane.
  }

  func startMuted(state: AudioOutputState) async throws -> AudioRouteObservation {
    try await perform(.startMuted, state: state)
  }

  func commit(state: AudioOutputState) async throws -> AudioRouteObservation {
    try await perform(.commit, state: state)
  }

  func update(state: AudioOutputState) async throws -> AudioRouteObservation {
    try await perform(.update, state: state)
  }

  func requestLevels(_ levels: AudioOutputLevels) {
    guard !cancelled && !retiring && !retired else { return }
    let native = FTNativeLevels(
      revision: levels.revision, target_gain: levels.effectiveGain, muted: levels.isMuted,
      loudness_volume: levels.effectiveLoudnessVolume)
    guard ft_native_route_request_levels(owner.pointer.value, native) == FT_NATIVE_OK else {
      let failure = AudioRouteFailure(
        stage: "levels", message: "Unable to publish the requested audio levels.")
      emit(
        AudioRouteObservation(key: key, phase: .failed, failure: failure), sequence: nextSequence())
      return
    }
  }

  func cancel() {
    cancelled = true
    epoch &+= 1
    owner.cancel()
    publishCadenceIfNeeded()
  }

  func retire() async -> AudioRetirementResult {
    if retired { return .retired }
    cancel()
    retiring = true
    publishCadenceIfNeeded()
    let operationSequence = nextSequence()
    let diagnostics = NativeAudioDiagnostics.isEnabled
    let routeKey = key
    let result = await owner.perform { pointer in
      var error = FTNativeError()
      if diagnostics { Self.traceHAL(pointer, key: routeKey, operation: "before-retire") }
      let result = ft_native_route_retire(pointer, &error)
      var snapshot = FTNativeRouteSnapshot()
      _ = ft_native_route_snapshot(pointer, &snapshot)
      return NativeRouteResult(
        result: result, snapshot: snapshot, failure: error,
        timing: nativeTimingSnapshot(pointer, enabled: diagnostics),
        invalidation: nativeInvalidationSnapshot(pointer, enabled: true))
    }
    trace(result, operation: "retire", force: true)
    return receiveRetirement(result, sequence: operationSequence)
  }

  private func perform(
    _ action: NativeRouteAction, state: AudioOutputState
  ) async throws -> AudioRouteObservation {
    guard !cancelled && !retiring && !retired && state.revision >= latestFullRevision else {
      throw cancellationFailure()
    }
    latestFullRevision = state.revision
    if NativeAudioDiagnostics.isEnabled {
      NativeAudioDiagnostics.logger.notice(
        "request app=\(self.key.appIdentifier, privacy: .public) output=\(self.key.deviceUID, privacy: .public) generation=\(self.key.generation) action=\(String(describing: action), privacy: .public) revision=\(state.revision) gain=\(state.effectiveGain) muted=\(state.isMuted)"
      )
    }
    // This MainActor is the sole hot-lane producer. A late full state cannot replace newer
    // hot levels; native revision checks ignore stale tuples. Plain C full calls also work.
    requestLevels(
      AudioOutputLevels(
        revision: state.revision, effectiveGain: state.effectiveGain, isMuted: state.isMuted,
        effectiveLoudnessVolume: state.processing.loudnessVolume))
    let operationSequence = nextSequence()
    let diagnostics = NativeAudioDiagnostics.isEnabled
    let routeKey = key
    let result = await owner.perform { pointer in
      withNativeRuntimeState(state) { native in
        var error = FTNativeError()
        let result: FTNativeResult
        switch action {
        case .startMuted: result = ft_native_route_start_muted(pointer, native, &error)
        case .commit:
          result = ft_native_route_commit(pointer, native, &error)
          if diagnostics { Self.traceHAL(pointer, key: routeKey, operation: "after-commit") }
        case .update: result = ft_native_route_update(pointer, native, &error)
        }
        var snapshot = FTNativeRouteSnapshot()
        _ = ft_native_route_snapshot(pointer, &snapshot)
        return NativeRouteResult(
          result: result, snapshot: snapshot, failure: error,
          timing: nativeTimingSnapshot(pointer, enabled: diagnostics),
          invalidation: nativeInvalidationSnapshot(
            pointer, enabled: result == FT_NATIVE_FAILED || diagnostics))
      }
    }
    trace(result, operation: String(describing: action), force: true)
    guard !cancelled && !retiring && !retired else { throw cancellationFailure() }
    if result.result != FT_NATIVE_OK {
      let failure = nativeRouteFailure(result.failure)
      let observation = AudioRouteObservation(
        key: key, phase: .failed,
        acceptedRevision: result.snapshot.accepted_revision == 0
          ? nil : result.snapshot.accepted_revision,
        appliedRevision: result.snapshot.applied_revision == 0
          ? nil : result.snapshot.applied_revision,
        failure: failure,
        cleanupFailure: result.snapshot.cleanup_failure.kind == FT_NATIVE_NO_FAILURE
          ? nil : nativeRouteFailure(result.snapshot.cleanup_failure))
      emit(observation, sequence: operationSequence)
      throw failure
    }
    let observation = nativeRouteObservation(
      key: key, snapshot: result.snapshot, phase: action == .update ? .accepted : nil)
    emit(observation, sequence: operationSequence, armed: result.snapshot.transport_armed)
    return observation
  }

  nonisolated static func traceHAL(
    _ pointer: OpaquePointer, key: AudioRouteKey, operation: String
  ) {
    var hal = FTNativeHALObservation()
    guard ft_native_route_observe_hal(pointer, &hal) == FT_NATIVE_OK else { return }
    NativeAudioDiagnostics.logger.notice(
      "hal app=\(key.appIdentifier, privacy: .public) output=\(key.deviceUID, privacy: .public) generation=\(key.generation) operation=\(operation, privacy: .public) aggregate=\(hal.aggregate_id) tap=\(hal.tap_id) subTap=\(hal.sub_tap_id) physical=\(hal.physical_id) tapStatus=\(hal.tap_status) aggregateStatus=\(hal.aggregate_status) activeOutputStatus=\(hal.active_output_status) configuredClockMatches=\(hal.configured_clock_matches) effectiveClockMatches=\(hal.effective_clock_matches) activeOutputMatches=\(hal.active_output_matches) drift=\(hal.drift_compensation) driftQuality=\(hal.drift_quality) bufferCapacity=\(hal.buffer_capacity) tapRate=\(hal.tap_rate) inputRate=\(hal.input_rate) outputRate=\(hal.output_rate)"
    )
  }

  /// Current polling need, derived from state so the runtime can coalesce all routes on one timer.
  var pollingCadence: PollingCadence {
    switch stateCadence {
    case .stopped: return .stopped
    case .fast: return .fast
    case .idle: return readMeterObservationActive() ? .fast : .idle
    }
  }

  /// This route's own cadence without the shared meter-observation term. The runtime reads
  /// `pollingCadence` live on every visibility flip, while cadence publication compares this value:
  /// a settled route must still notify when it becomes unsettled after a flip to hidden, otherwise
  /// the stale published cadence hides the change and the timer stays on the idle interval.
  private var stateCadence: PollingCadence {
    if retired { return .stopped }
    if cancelled && !retiring { return .stopped }
    guard !retiring, let lastObservation, lastObservation.failure == nil,
      lastObservation.cleanupFailure == nil
    else { return .fast }
    // A prewarmed app can stay silent indefinitely after its output clock starts.
    if lastObservation.phase == .firstApplied
      || (lastObservation.phase == .committed && transportArmed)
    {
      return .idle
    }
    return .fast
  }

  /// Called synchronously from the runtime's single main-queue timer; no per-tick actor hop.
  func tick(now: TimeInterval) {
    guard !pollInFlight && !retired && (!cancelled || retiring) else { return }
    let cadence = pollingCadence
    guard cadence != .stopped else { return }
    let interval = cadence == .fast ? Self.fastPollInterval : Self.idlePollInterval
    guard now >= lastPollUptime + interval - Self.pollSlop else { return }
    lastPollUptime = now
    pollInFlight = true
    let pollEpoch = epoch
    let operationSequence = nextSequence()
    let shouldRetire = retiring
    owner.fetchSnapshot(retire: shouldRetire, diagnostics: NativeAudioDiagnostics.isEnabled) {
      [weak self] result in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.pollInFlight = false
        guard pollEpoch == self.epoch else { return }
        self.trace(result, operation: shouldRetire ? "retire-poll" : "poll")
        if shouldRetire {
          _ = self.receiveRetirement(result, sequence: operationSequence)
        } else if !self.cancelled {
          self.emit(
            nativeRouteObservation(key: self.key, snapshot: result.snapshot),
            sequence: operationSequence, armed: result.snapshot.transport_armed)
        }
        self.publishCadenceIfNeeded()
      }
    }
  }

  private func publishCadenceIfNeeded() {
    let cadence = stateCadence
    guard cadence != lastPublishedCadence else { return }
    lastPublishedCadence = cadence
    onPollingCadenceChange?()
  }

  private func receiveRetirement(
    _ result: NativeRouteResult, sequence: UInt64
  ) -> AudioRetirementResult {
    if result.result == FT_NATIVE_OK {
      retired = true
      emit(
        nativeRetirementObservation(key: key, result: result),
        sequence: sequence)
      return .retired
    }
    if result.result == FT_NATIVE_PENDING {
      emit(
        nativeRetirementObservation(key: key, result: result),
        sequence: sequence)
      return .pending
    }
    // A terminal failure is retained by Control for an explicit retry; automatic HAL retirement
    // retries stop here. Clearing `retiring` stops this route's polling and, through the cadence
    // publication below, lets the shared timer settle instead of repeating retirement every 20ms.
    retiring = false
    let failure = nativeRouteFailure(result.failure)
    emit(
      nativeRetirementObservation(key: key, result: result),
      sequence: sequence)
    return .failed(failure)
  }

  // The first failure is logged at normal verbosity. Timing and periodic route snapshots are opt-in.
  private func trace(_ result: NativeRouteResult, operation: String, force: Bool = false) {
    if let invalidation = result.invalidation, !didTraceInvalidation {
      didTraceInvalidation = true
      let detail = nativeInvalidationDescription(invalidation)
      let app = NativeAudioDiagnostics.isEnabled ? key.appIdentifier : "<private>"
      let output = NativeAudioDiagnostics.isEnabled ? key.deviceUID : "<private>"
      NativeAudioDiagnostics.logger.notice(
        "invalidation app=\(app, privacy: .public) output=\(output, privacy: .public) generation=\(self.key.generation) \(detail, privacy: .public)"
      )
    }
    let error = result.result == FT_NATIVE_FAILED ? result.failure : result.snapshot.failure
    if error.kind != FT_NATIVE_CANCELLED,
      result.result == FT_NATIVE_FAILED || (!didTraceFailure && error.kind != FT_NATIVE_NO_FAILURE)
    {
      didTraceFailure = true
      NativeAudioDiagnostics.logger.error(
        "route failed app=\(self.key.appIdentifier, privacy: .private) output=\(self.key.deviceUID, privacy: .private) generation=\(self.key.generation) operation=\(operation, privacy: .public) failure=\(error.kind.rawValue)/\(error.operation.rawValue)/\(error.code)"
      )
    }
    guard NativeAudioDiagnostics.isEnabled else { return }
    let now = ProcessInfo.processInfo.systemUptime
    let snapshot = result.snapshot
    if !force, snapshot.phase == lastDiagnosticPhase,
      let lastDiagnosticTime, now - lastDiagnosticTime < 1
    {
      return
    }
    lastDiagnosticTime = now
    lastDiagnosticPhase = snapshot.phase
    NativeAudioDiagnostics.logger.notice(
      "route app=\(self.key.appIdentifier, privacy: .public) output=\(self.key.deviceUID, privacy: .public) generation=\(self.key.generation) operation=\(operation, privacy: .public) result=\(result.result.rawValue) phase=\(snapshot.phase.rawValue) callbacks=\(snapshot.callback_count) callbackErrors=\(snapshot.callback_error_count) accepted=\(snapshot.accepted_revision) applied=\(snapshot.applied_revision) peak=\(snapshot.peak) failure=\(snapshot.failure.kind.rawValue)/\(snapshot.failure.operation.rawValue)/\(snapshot.failure.code) cleanup=\(snapshot.cleanup_failure.kind.rawValue)/\(snapshot.cleanup_failure.operation.rawValue)/\(snapshot.cleanup_failure.code)"
    )
    guard let timing = result.timing else {
      NativeAudioDiagnostics.logger.error(
        "timing unavailable app=\(self.key.appIdentifier, privacy: .public) output=\(self.key.deviceUID, privacy: .public) generation=\(self.key.generation)"
      )
      return
    }
    NativeAudioDiagnostics.logger.notice(
      "timing app=\(self.key.appIdentifier, privacy: .public) output=\(self.key.deviceUID, privacy: .public) generation=\(self.key.generation) enabled=\(timing.enabled) rate=\(timing.sample_rate) validMask=\(timing.last_valid_mask) observed=\(timing.observed_callbacks) idle=\(timing.idle_callbacks) zeroInput=\(timing.zero_input_callbacks) zeroFrames=\(timing.zero_input_frames) lastNonzeroTicks=\(timing.last_nonzero_host_ticks) missingHost=\(timing.missing_now_host) missingInput=\(timing.missing_input_sample) missingOutput=\(timing.missing_output_sample) hostNonincreasing=\(timing.nonincreasing_now_host) hostGapsOver2Periods=\(timing.host_gaps_over_two_periods) inputJumps=\(timing.input_sample_jumps) outputJumps=\(timing.output_sample_jumps) processingOverPeriod=\(timing.callbacks_over_nominal_period) maxEntryGapNs=\(timing.max_callback_gap_ns) maxProcessingNs=\(timing.max_callback_duration_ns) maxHostGapNs=\(timing.max_now_host_gap_ns) maxInputStepErrorFrames=\(timing.max_input_step_error_frames) maxOutputStepErrorFrames=\(timing.max_output_step_error_frames) lastInputSample=\(timing.last_input_sample_time) lastOutputSample=\(timing.last_output_sample_time) lastIOOffsetFrames=\(timing.last_io_offset_frames) maxIOOffsetChangeFrames=\(timing.max_io_offset_change_frames) maxOutputDelta=\(timing.max_output_sample_delta) maxInputDelta=\(timing.max_input_sample_delta) outputDiscontinuities=\(timing.output_discontinuities) inputDiscontinuities=\(timing.input_discontinuities) inputOutputMismatches=\(timing.input_output_mismatches)"
    )
  }

  private func nextSequence() -> UInt64 {
    sequence &+= 1
    return sequence
  }

  private func emit(_ observation: AudioRouteObservation, sequence: UInt64, armed: Bool = false) {
    // Each caller takes a fresh, strictly increasing sequence. Drop late or repeated
    // deliveries so an older snapshot cannot overwrite a newer observation.
    guard sequence > deliveredSequence else { return }
    deliveredSequence = sequence
    if armed { transportArmed = true }
    if observation != lastObservation {
      lastObservation = observation
      onObservation?(observation)
    }
    publishCadenceIfNeeded()
  }

  private func cancellationFailure() -> AudioRouteFailure {
    AudioRouteFailure(kind: .cancelled, stage: "native", message: "The audio route was cancelled.")
  }
}
