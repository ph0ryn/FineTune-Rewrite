import FineTuneControl
import NativeAudio
import Testing

@testable import FineTunePlatform

/// One route driven by a scripted owner: no Core Audio object is created, retired, or released.
@Suite("Native route retirement and polling cadence", .timeLimit(.minutes(1)))
struct NativeRouteRetirementCadenceTests {
  @Test("Capture diagnostics sample sustained silence once per last audible callback")
  func captureDiagnostics() {
    var gate = CaptureSilenceDiagnostics()
    var timing = FTNativeTimingSnapshot()
    func sample() -> Bool { gate.shouldObserve(timing) }
    timing.enabled = true
    timing.sample_rate = 44100
    timing.zero_input_frames = 44099
    #expect(!sample())
    timing.zero_input_frames = 44100
    #expect(sample())
    timing.zero_input_frames *= 2
    #expect(!sample())
    timing.last_nonzero_host_ticks = 50
    #expect(sample())
    timing.enabled = false
    timing.last_nonzero_host_ticks = 60
    #expect(!sample())
  }

  private let key = AudioRouteKey(
    appIdentifier: "fixture.app", deviceUID: "fixture-output", generation: 3)

  @Test("A terminal retirement failure on the attempt halts every later automatic poll")
  @MainActor
  func terminalAttemptFailureHaltsPolling() async throws {
    let owner = ScriptedRouteOwner(
      pointer: try #require(OpaquePointer(bitPattern: 0x9000)),
      attemptResults: [FT_NATIVE_FAILED])
    let route = NativePreparedAudioRoute(key: key, owner: owner, initialRevision: 1)
    var phases: [AudioRoutePhase] = []
    route.onObservation = { phases.append($0.phase) }

    let receipt = await route.retire()
    #expect(receipt == .failed(nativeRouteFailure(ScriptedRouteOwner.cleanupFailure)))
    #expect(phases.last == .failed)
    #expect(route.pollingCadence == .stopped)

    route.tick(now: 10)
    route.tick(now: 10.5)
    #expect(owner.pollCount == 0)
  }

  @Test("A terminal retirement failure observed by a poll ends the 20ms retry loop")
  @MainActor
  func terminalPolledFailureHaltsPolling() async throws {
    let owner = ScriptedRouteOwner(
      pointer: try #require(OpaquePointer(bitPattern: 0x9001)),
      attemptResults: [FT_NATIVE_PENDING], pollResults: [FT_NATIVE_PENDING, FT_NATIVE_FAILED],
      snapshotPhases: [FT_NATIVE_RETIRING, FT_NATIVE_ROUTE_FAILED])
    let route = NativePreparedAudioRoute(key: key, owner: owner, initialRevision: 1)

    let receipt = await route.retire()
    #expect(receipt == .pending)
    route.tick(now: 1)
    #expect(owner.pollCount == 1)
    #expect(route.pollingCadence == .fast)

    // The second poll reports the terminal failure that Control retains for an explicit retry.
    route.tick(now: 1.1)
    #expect(owner.pollCount == 2)
    #expect(route.pollingCadence == .stopped)
    #expect(owner.retirementPolls == [true, true])

    // No further automatic HAL retirement: the failed attempt is not retried on the timer.
    route.tick(now: 1.2)
    route.tick(now: 1.3)
    #expect(owner.pollCount == 2)
  }

  @Test("Certified idle transport settles a committed route without claiming first audio")
  @MainActor
  func committedIdleTransport() throws {
    let meterActive = MeterObservationFlag(isActive: false)
    let owner = ScriptedRouteOwner(
      pointer: try #require(OpaquePointer(bitPattern: 0x9003)),
      attemptResults: [], pollResults: [FT_NATIVE_OK], snapshotPhases: [FT_NATIVE_COMMITTED])
    let route = NativePreparedAudioRoute(
      key: key, owner: owner, initialRevision: 1,
      readMeterObservationActive: { meterActive.isActive })
    var changes = 0
    var observations: [AudioRouteObservation] = []
    route.onPollingCadenceChange = { changes += 1 }
    route.onObservation = { observations.append($0) }
    route.tick(now: 1)
    #expect(route.pollingCadence == .fast)
    owner.transportArmed = true
    route.tick(now: 1.03)
    #expect(route.pollingCadence == .idle && changes == 1)
    route.tick(now: 1.06)
    #expect(owner.pollCount == 2)
    meterActive.isActive = true
    route.tick(now: 1.09)
    #expect(route.pollingCadence == .fast && owner.pollCount == 3)
    #expect(observations.map(\.phase) == [.committed])
    #expect(observations.last?.appliedRevision == nil && observations.last?.peakLevel == nil)
  }

  @Test("A settled route still publishes a cadence change after a flip to hidden")
  @MainActor
  func settledRoutePublishesWhenUnsettledAfterVisibilityFlip() throws {
    let meterActive = MeterObservationFlag(isActive: true)
    let owner = ScriptedRouteOwner(
      pointer: try #require(OpaquePointer(bitPattern: 0x9002)),
      attemptResults: [FT_NATIVE_OK],
      snapshotPhases: [FT_NATIVE_FIRST_APPLIED, FT_NATIVE_ACCEPTED])
    let route = NativePreparedAudioRoute(
      key: key, owner: owner, initialRevision: 1,
      readMeterObservationActive: { meterActive.isActive })
    var notifications = 0
    var phases: [AudioRoutePhase] = []
    route.onPollingCadenceChange = { notifications += 1 }
    route.onObservation = { phases.append($0.phase) }

    // The first poll settles the route while the mixer is visible, so only the meter keeps the
    // shared timer fast and the route's own published cadence becomes idle.
    route.tick(now: 1)
    #expect(phases.last == .firstApplied)
    #expect(notifications == 1)

    // The popover is hidden: the runtime reschedules from `pollingCadence` without a notification.
    meterActive.isActive = false
    #expect(route.pollingCadence == .idle)

    // A later accepted publication must reschedule even though the stale published cadence was
    // last observed while the popover was visible.
    route.tick(now: 2)
    #expect(phases.last == .accepted)
    #expect(notifications == 2)
    #expect(route.pollingCadence == .fast)
  }
}

private final class MeterObservationFlag: @unchecked Sendable {
  var isActive: Bool

  init(isActive: Bool) {
    self.isActive = isActive
  }
}

/// Substitutes the native route boundary. Scripted results are consumed in order; the last repeats.
private final class ScriptedRouteOwner: NativeRouteOwning, @unchecked Sendable {
  static let cleanupFailure = FTNativeError(
    kind: FT_NATIVE_FAILURE, operation: FT_NATIVE_DESTROY_IOPROC, code: -7302)

  let pointer: NativeRoutePointer
  private var attemptResults: [FTNativeResult]
  private var pollResults: [FTNativeResult]
  private var snapshotPhases: [FTNativePhase]
  var transportArmed = false
  private(set) var pollCount = 0
  private(set) var retirementPolls: [Bool] = []

  init(
    pointer: OpaquePointer, attemptResults: [FTNativeResult],
    pollResults: [FTNativeResult] = [], snapshotPhases: [FTNativePhase] = []
  ) {
    self.pointer = NativeRoutePointer(value: pointer)
    self.attemptResults = attemptResults
    self.pollResults = pollResults
    self.snapshotPhases = snapshotPhases
  }

  func cancel() {}

  @MainActor
  func perform(
    _ body: @escaping @Sendable (OpaquePointer) -> NativeRouteResult
  ) async -> NativeRouteResult {
    let result = nextResult(&attemptResults)
    return NativeRouteResult(
      result: result, snapshot: FTNativeRouteSnapshot(),
      failure: result == FT_NATIVE_FAILED ? Self.cleanupFailure : FTNativeError())
  }

  func fetchSnapshot(
    retire: Bool, diagnostics: Bool, completion: @escaping @Sendable (NativeRouteResult) -> Void
  ) {
    pollCount += 1
    retirementPolls.append(retire)
    var snapshot = FTNativeRouteSnapshot()
    snapshot.phase = nextPhase(&snapshotPhases)
    snapshot.transport_armed = transportArmed
    let result = nextResult(&pollResults)
    completion(
      NativeRouteResult(
        result: result, snapshot: snapshot,
        failure: result == FT_NATIVE_FAILED ? Self.cleanupFailure : FTNativeError()))
  }

  private func nextResult(_ values: inout [FTNativeResult]) -> FTNativeResult {
    guard values.count > 1 else { return values.first ?? FT_NATIVE_FAILED }
    return values.removeFirst()
  }

  private func nextPhase(_ values: inout [FTNativePhase]) -> FTNativePhase {
    guard values.count > 1 else { return values.first ?? FT_NATIVE_PREPARED }
    return values.removeFirst()
  }
}
