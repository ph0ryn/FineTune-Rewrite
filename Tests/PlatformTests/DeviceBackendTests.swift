import AudioToolbox
import FineTuneDomain
import FineTunePlatform
import Foundation
import Testing

@Suite("Device backend boundary", .timeLimit(.minutes(1)))
@MainActor
struct DeviceBackendTests {
  @Test("Input controls use input-scope scalar units and publish quantized readback")
  func inputScalarAndReadback() throws {
    let provider = BackendDeviceProvider()
    provider.inputDevices = [backendDevice("microphone", id: 101)]
    let hal = BackendHAL()
    hal.set(101, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, .input, Float(0.4))
    hal.set(101, kAudioDevicePropertyMute, .input, UInt32(0))
    hal.quantize = true
    let backend = InputDeviceBackend(
      deviceProvider: provider, reader: hal, writer: hal, observer: hal)
    #expect(hal.reads == 0 && hal.writes.isEmpty)
    backend.start()
    #expect(backend.states["microphone"]?.volume == 0.4)
    try backend.setVolume(forUID: "microphone", to: 0.63)
    #expect(backend.states["microphone"]?.volume == 0.625)
    #expect(hal.writes.last?.scope == kAudioObjectPropertyScopeInput)
    try backend.setMute(forUID: "microphone", to: true)
    #expect(backend.states["microphone"]?.isMuted == true)
    backend.stop()
  }

  @Test("Partial input capability is explicit; unsupported mute never writes")
  func partialInputCapability() throws {
    let provider = BackendDeviceProvider()
    provider.inputDevices = [backendDevice("volume-only", id: 102)]
    let hal = BackendHAL()
    hal.set(102, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, .input, Float(0.6))
    let backend = InputDeviceBackend(
      deviceProvider: provider, reader: hal, writer: hal, observer: hal)
    backend.refresh()
    let state = try #require(backend.states["volume-only"])
    #expect(state.canSetVolume && !state.canSetMute)
    #expect(state.volume == 0.6 && state.isMuted == nil)
    #expect(throws: DeviceBackendError.unsupported("Input mute")) {
      try backend.setMute(forUID: "volume-only", to: true)
    }
    #expect(hal.writes.isEmpty)
  }

  @Test("Invalid, missing, and failed input requests do not fabricate an observed value")
  func inputFailures() throws {
    let provider = BackendDeviceProvider()
    provider.inputDevices = [backendDevice("mic", id: 103)]
    let hal = BackendHAL()
    hal.set(103, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, .input, Float(0.2))
    let backend = InputDeviceBackend(
      deviceProvider: provider, reader: hal, writer: hal, observer: hal)
    backend.refresh()
    #expect(throws: DeviceBackendError.self) { try backend.setVolume(forUID: "mic", to: .nan) }
    #expect(throws: DeviceBackendError.unavailableDevice("missing")) {
      try backend.setVolume(forUID: "missing", to: 0.8)
    }
    #expect(hal.writes.isEmpty)
    hal.writeFailure = DeviceBackendError.osStatus(-50)
    #expect(throws: DeviceBackendError.osStatus(-50)) {
      try backend.setVolume(forUID: "mic", to: 0.8)
    }
    #expect(backend.states["mic"]?.volume == 0.2)
    #expect(backend.lastError != nil)
  }

  @Test("A different input's failed read does not turn a successful targeted write into failure")
  func independentInputFailures() throws {
    let provider = BackendDeviceProvider()
    provider.inputDevices = [backendDevice("good", id: 105), backendDevice("bad", id: 106)]
    let hal = BackendHAL()
    hal.set(105, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, .input, Float(0.2))
    hal.set(106, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, .input, Float.infinity)
    let backend = InputDeviceBackend(
      deviceProvider: provider, reader: hal, writer: hal, observer: hal)
    backend.refresh()
    try backend.setVolume(forUID: "good", to: 0.6)
    #expect(backend.states["good"]?.volume == 0.6)
    #expect(backend.states["good"]?.error == nil)
    #expect(backend.states["bad"]?.error != nil)
  }

  @Test("Input and system-sound controls publish changes made during listener registration")
  func controlsReadAfterRegistration() {
    let provider = BackendDeviceProvider()
    provider.inputDevices = [backendDevice("mic", id: 105)]
    provider.outputDevices = [backendDevice("main", id: 201), backendDevice("alerts", id: 202)]
    let hal = BackendHAL()
    hal.set(105, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, .input, Float(0.2))
    hal.set(105, kAudioDevicePropertyMute, .input, UInt32(0))
    hal.set(.system, kAudioHardwarePropertyDefaultSystemOutputDevice, .global, AudioDeviceID(201))
    hal.onObserve = { [unowned hal] key in
      switch key.selector {
      case kAudioDevicePropertyMute: hal.values[key] = UInt32(1)
      case kAudioHardwarePropertyDefaultSystemOutputDevice: hal.values[key] = AudioDeviceID(202)
      default: hal.values[key] = Float(0.6)
      }
    }
    let input = InputDeviceBackend(
      deviceProvider: provider, reader: hal, writer: hal, observer: hal)
    let system = SystemSoundBackend(
      deviceProvider: provider, reader: hal, writer: hal, observer: hal)
    input.start()
    system.start()
    #expect(input.states["mic"]?.volume == 0.6 && input.states["mic"]?.isMuted == true)
    #expect(system.outputUID == "alerts")
    #expect(hal.reads == 3)
    input.stop()
    system.stop()
  }

  @Test("Input and system sounds recover failed subscriptions without a topology change")
  func recoverDeviceSubscriptions() async throws {
    let provider = BackendDeviceProvider()
    provider.inputDevices = [backendDevice("mic", id: 105)]
    provider.outputDevices = [backendDevice("main", id: 201), backendDevice("alerts", id: 202)]
    let hal = BackendHAL()
    hal.set(105, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, .input, Float(0.2))
    hal.set(105, kAudioDevicePropertyMute, .input, UInt32(0))
    hal.set(.system, kAudioHardwarePropertyDefaultSystemOutputDevice, .global, AudioDeviceID(201))
    let inputClock = ManualTestClock()
    let systemClock = ManualTestClock()
    let input = InputDeviceBackend(
      deviceProvider: provider, reader: hal, writer: hal, observer: hal,
      retryClock: DeviceBackendClock { try await inputClock.sleep(for: $0) })
    let system = SystemSoundBackend(
      deviceProvider: provider, reader: hal, writer: hal, observer: hal,
      retryClock: DeviceBackendClock { try await systemClock.sleep(for: $0) })
    defer {
      input.stop()
      system.stop()
    }
    hal.failedListeners = [
      kAudioDevicePropertyMute, kAudioHardwarePropertyDefaultSystemOutputDevice,
    ]
    input.start()
    system.start()
    #expect(hal.activeObservations == 1)
    #expect(input.lastError != nil && system.lastError != nil)
    try await inputClock.waitForSleepCount(1)
    try await systemClock.waitForSleepCount(1)
    await inputClock.advance(by: .seconds(2))
    try await inputClock.waitForSleepCount(2)
    #expect(hal.activeObservations == 1)

    hal.failedListeners = []
    hal.set(105, kAudioDevicePropertyMute, .input, UInt32(1))
    hal.set(.system, kAudioHardwarePropertyDefaultSystemOutputDevice, .global, AudioDeviceID(202))
    try await awaitObservationChange(
      waitedFor: "input subscription recovery", observing: { _ = input.lastError },
      trigger: { await inputClock.advance(by: .seconds(2)) })
    try await awaitObservationChange(
      waitedFor: "system sound subscription recovery", observing: { _ = system.lastError },
      trigger: { await systemClock.advance(by: .seconds(2)) })
    #expect(input.lastError == nil && system.lastError == nil)
    #expect(input.states["mic"]?.isMuted == true && system.outputUID == "alerts")
    #expect(hal.activeObservations == 3 && hal.callbacks.count == 3)
    #expect(hal.writes.isEmpty)
  }

  @Test(
    "A temporarily unreadable input recovers with or without another notification",
    arguments: [true, false])
  func inputReadRecovery(notified: Bool) async throws {
    let provider = BackendDeviceProvider()
    provider.inputDevices = [backendDevice("mic", id: 106)]
    let hal = BackendHAL()
    hal.set(106, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, .input, Float.infinity)
    let clock = ManualTestClock()
    let input = InputDeviceBackend(
      deviceProvider: provider, reader: hal, writer: hal, observer: hal,
      retryClock: DeviceBackendClock { try await clock.sleep(for: $0) })
    input.start()
    defer { input.stop() }
    #expect(input.lastError != nil && input.states["mic"]?.volume == nil)
    let changed = try #require(hal.callbacks.first)
    hal.set(106, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, .input, Float(0.7))
    if notified {
      changed()
    } else {
      try await clock.waitForSleepCount(1)
      try await awaitObservationChange(
        waitedFor: "input read recovery", observing: { _ = input.lastError },
        trigger: { await clock.advance(by: .seconds(2)) })
    }
    #expect(input.states["mic"]?.volume == 0.7)
    #expect(input.states["mic"]?.error == nil && input.lastError == nil)
    #expect(hal.activeObservations == 1 && hal.writes.isEmpty)
  }

  @Test("System sounds select the system-output property without changing regular default")
  func systemSoundsAreIndependent() throws {
    let provider = BackendDeviceProvider()
    provider.outputDevices = [backendDevice("main", id: 201), backendDevice("alerts", id: 202)]
    let hal = BackendHAL()
    hal.set(.system, kAudioHardwarePropertyDefaultOutputDevice, .global, AudioDeviceID(201))
    hal.set(.system, kAudioHardwarePropertyDefaultSystemOutputDevice, .global, AudioDeviceID(201))
    let backend = SystemSoundBackend(
      deviceProvider: provider, reader: hal, writer: hal, observer: hal)
    #expect(hal.reads == 0)
    backend.start()
    try backend.setOutput(forUID: "alerts")
    #expect(backend.outputUID == "alerts")
    #expect(hal.writes.last?.selector == kAudioHardwarePropertyDefaultSystemOutputDevice)
    let regular: AudioDeviceID = try hal.readScalar(
      .system, selector: kAudioHardwarePropertyDefaultOutputDevice,
      scope: kAudioObjectPropertyScopeGlobal, initial: AudioDeviceID.unknown)
    #expect(regular == 201)
    backend.stop()
  }

  @Test(
    "Unreadable system output invalidates the old target and notifies same-UID recovery",
    arguments: [true, false])
  func systemSoundObservationRecovery(notified: Bool) async throws {
    let provider = BackendDeviceProvider()
    provider.outputDevices = [backendDevice("alerts", id: 202)]
    let hal = BackendHAL()
    let selector = kAudioHardwarePropertyDefaultSystemOutputDevice
    hal.set(.system, selector, .global, AudioDeviceID(202))
    let clock = ManualTestClock()
    let backend = SystemSoundBackend(
      deviceProvider: provider, reader: hal, writer: hal, observer: hal,
      retryClock: DeviceBackendClock { try await clock.sleep(for: $0) })
    var observations: [SystemSoundBackend.OutputChange] = []
    backend.onOutputChanged = { observations.append($0) }
    backend.start()
    defer { backend.stop() }
    let changed = try #require(hal.callbacks.first)
    hal.set(.system, selector, .global, "read error")
    changed()
    #expect(backend.outputUID == nil && backend.lastError != nil && !backend.canSetOutput)
    hal.set(.system, selector, .global, AudioDeviceID(202))
    if notified {
      changed()
    } else {
      try await clock.waitForSleepCount(1)
      try await awaitObservationChange(
        waitedFor: "system sound read recovery", observing: { _ = backend.lastError },
        trigger: { await clock.advance(by: .seconds(2)) })
    }
    #expect(backend.outputUID == "alerts" && backend.lastError == nil)
    #expect(observations == [.readback("alerts"), .readback(nil), .recovered("alerts")])
    #expect(hal.activeObservations == 1 && hal.writes.isEmpty)
  }

  @Test("Unsupported or failed system-output writes remain observable and do not fake a selection")
  func systemSoundFailure() throws {
    let provider = BackendDeviceProvider()
    provider.outputDevices = [backendDevice("main", id: 203), backendDevice("other", id: 204)]
    let hal = BackendHAL()
    hal.set(
      .system, kAudioHardwarePropertyDefaultSystemOutputDevice, .global, AudioDeviceID(203),
      settable: false)
    let backend = SystemSoundBackend(
      deviceProvider: provider, reader: hal, writer: hal, observer: hal)
    backend.refresh()
    #expect(!backend.canSetOutput)
    #expect(throws: DeviceBackendError.unsupported("System sound output")) {
      try backend.setOutput(forUID: "other")
    }
    #expect(backend.outputUID == "main" && hal.writes.isEmpty)
    hal.set(.system, kAudioHardwarePropertyDefaultSystemOutputDevice, .global, AudioDeviceID(203))
    hal.writeFailure = DeviceBackendError.osStatus(-50)
    #expect(throws: DeviceBackendError.osStatus(-50)) { try backend.setOutput(forUID: "other") }
    #expect(backend.outputUID == "main" && backend.lastError != nil)
  }

  @Test("Alert writes debounce to the latest rounded percent and confirm the observed readback")
  func alertDebounceAndReadback() async throws {
    let clock = ManualTestClock()
    let scripts = BackendScriptSpy(percent: 20)
    let backend = AlertVolumeBackend(
      scriptRunner: scripts, clock: DeviceBackendClock { try await clock.sleep(for: $0) })
    var requests: [Task<Void, any Error>] = []
    try await withFailureCleanup(
      operation: {
        #expect(await scripts.calls.isEmpty)
        await backend.refresh()
        #expect(backend.observedVolume == 0.2)
        let first = Task { try await backend.setVolume(0.376) }
        requests.append(first)
        try await clock.waitForSleepCount(1)
        let second = Task { try await backend.setVolume(0.444) }
        requests.append(second)
        try await clock.waitForSleepCount(2)
        await clock.advance(by: .milliseconds(100))
        try await second.value
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(backend.observedVolume == 0.44 && !backend.isApplying)
        // The write and its confirming readback share one interpreter launch.
        #expect(
          await scripts.calls == [
            "get alert volume of (get volume settings)",
            "set volume alert volume 44\nget alert volume of (get volume settings)",
          ])
        try await backend.setVolume(0.44)
        #expect(await scripts.calls.count == 2)
        backend.stop()
      },
      cleanup: { await cleanUpAlertRequests(backend: backend, clock: clock, requests: requests) })
  }

  @Test("Alert command success without matching readback is not reported as applied")
  func alertUnconfirmedWrite() async throws {
    let clock = ManualTestClock()
    let scripts = BackendScriptSpy(percent: 20, ignoreWrites: true)
    let backend = AlertVolumeBackend(
      scriptRunner: scripts, clock: DeviceBackendClock { try await clock.sleep(for: $0) })
    var requests: [Task<Void, any Error>] = []
    try await withFailureCleanup(
      operation: {
        await backend.refresh()
        let request = Task { try await backend.setVolume(0.7) }
        requests.append(request)
        try await clock.waitForSleepCount(1)
        await clock.advance(by: .milliseconds(100))
        await #expect(
          throws: DeviceBackendError.operationFailed(
            "The system did not confirm the requested alert volume."
          )
        ) { try await request.value }
        #expect(backend.observedVolume == 0.2)
        #expect(backend.requestedVolume == 0.7 && backend.lastError != nil)
        #expect(!backend.isApplying)
        backend.stop()
      },
      cleanup: { await cleanUpAlertRequests(backend: backend, clock: clock, requests: requests) })
  }

  @Test("A synchronous termination restore cancels an outstanding debounced mute")
  func terminationSupersedesAlertWrite() async throws {
    let clock = ManualTestClock()
    let scripts = BackendScriptSpy(percent: 80)
    let backend = AlertVolumeBackend(
      scriptRunner: scripts, clock: DeviceBackendClock { try await clock.sleep(for: $0) })
    let mute = Task { try await backend.setVolume(0) }
    try await withFailureCleanup(
      operation: {
        try await clock.waitForSleepCount(1)
        #expect(backend.restoreForTermination(0.8))
        await clock.advance(by: .milliseconds(100))
        await #expect(throws: CancellationError.self) { try await mute.value }
        #expect(backend.observedVolume == 0.8 && !backend.isApplying)
        #expect(await scripts.calls.isEmpty)
      }, cleanup: { await cleanUpAlertRequests(backend: backend, clock: clock, requests: [mute]) })
  }

  @Test("Stopping an alert request cancels its pending write without executing a script")
  func alertStopAndValidation() async throws {
    let clock = ManualTestClock()
    let scripts = BackendScriptSpy(percent: 20)
    let backend = AlertVolumeBackend(
      scriptRunner: scripts, clock: DeviceBackendClock { try await clock.sleep(for: $0) })
    var requests: [Task<Void, any Error>] = []
    try await withFailureCleanup(
      operation: {
        await #expect(throws: DeviceBackendError.self) { try await backend.setVolume(.nan) }
        let request = Task { try await backend.setVolume(0.7) }
        requests.append(request)
        try await clock.waitForSleepCount(1)
        backend.stop()
        await #expect(throws: CancellationError.self) { try await request.value }
        #expect(await scripts.calls.isEmpty)
        #expect(backend.observedVolume == nil && !backend.isApplying)
      },
      cleanup: { await cleanUpAlertRequests(backend: backend, clock: clock, requests: requests) })
  }

  @Test("Input listener cancellation is idempotent and old callbacks cannot publish")
  func inputLifecycle() {
    let provider = BackendDeviceProvider()
    provider.inputDevices = [backendDevice("mic", id: 104)]
    let hal = BackendHAL()
    hal.set(104, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, .input, Float(0.2))
    let backend = InputDeviceBackend(
      deviceProvider: provider, reader: hal, writer: hal, observer: hal)
    backend.start()
    backend.start()
    #expect(hal.activeObservations == 1)
    let oldCallback = hal.callbacks.first
    backend.stop()
    backend.stop()
    #expect(hal.activeObservations == 0)
    let readCount = hal.reads
    oldCallback?()
    #expect(hal.reads == readCount)
    provider.inputDevices = []
    backend.start()
    #expect(backend.states.isEmpty)
    backend.stop()
  }

  private func cleanUpAlertRequests(
    backend: AlertVolumeBackend,
    clock: ManualTestClock,
    requests: [Task<Void, any Error>]
  ) async {
    backend.stop()
    for request in requests { request.cancel() }
    await clock.cancelAllSleeps()
    for request in requests { _ = await request.result }
  }
}

private func backendDevice(_ uid: String, id: AudioDeviceID) -> AudioDevice {
  AudioDevice(id: id, uid: uid, name: uid, icon: nil, supportsAutoEQ: false)
}

@MainActor
private final class BackendDeviceProvider: AudioDeviceProviding {
  var outputDevices: [AudioDevice] = []
  var inputDevices: [AudioDevice] = []
  func device(for uid: String) -> AudioDevice? { outputDevices.first { $0.uid == uid } }
  func inputDevice(for uid: String) -> AudioDevice? { inputDevices.first { $0.uid == uid } }
  func start() {}
  func stop() {}
}

nonisolated private final class BackendHAL: AudioDevicePropertyReading, AudioDevicePropertyWriting,
  AudioDevicePropertyObserving
{
  struct Key: Hashable {
    let object: AudioObjectID
    let selector: AudioObjectPropertySelector
    let scope: AudioObjectPropertyScope
  }
  var values: [Key: Any] = [:]
  var writable: Set<Key> = []
  var reads = 0
  var writes: [Key] = []
  var writeFailure: (any Error)?
  var quantize = false
  @MainActor var callbacks: [@MainActor @Sendable () -> Void] = []
  @MainActor var activeObservations = 0
  var onObserve: (@MainActor (Key) -> Void)?
  var failedListeners: Set<AudioObjectPropertySelector> = []

  func set<Value>(
    _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
    _ scope: AudioScope, _ value: Value, settable: Bool = true
  ) {
    let key = Key(object: object, selector: selector, scope: scope.propertyScope)
    values[key] = value
    if settable { writable.insert(key) }
  }

  func readScalar<Value: BitwiseCopyable>(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope, initial: Value
  ) throws -> Value {
    reads += 1
    guard let value = values[Key(object: object, selector: selector, scope: scope)] as? Value else {
      throw DeviceBackendError.operationFailed("Unexpected HAL read in a unit test.")
    }
    return value
  }

  func readArray<Value: BitwiseCopyable>(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope, initial: Value
  ) throws -> [Value] {
    throw DeviceBackendError.operationFailed("Unexpected HAL array read in a unit test.")
  }

  func hasProperty(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope
  ) -> Bool { values[Key(object: object, selector: selector, scope: scope)] != nil }

  func isPropertySettable(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope
  ) throws -> Bool { writable.contains(Key(object: object, selector: selector, scope: scope)) }

  @MainActor
  func writeScalar<Value: BitwiseCopyable>(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope, value: Value
  ) throws {
    if let writeFailure { throw writeFailure }
    let key = Key(object: object, selector: selector, scope: scope)
    writes.append(key)
    if quantize, let scalar = value as? Float {
      values[key] = (scalar * 16).rounded() / 16
    } else {
      values[key] = value
    }
  }

  @MainActor
  func observe(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope, onChange: @escaping @MainActor @Sendable () -> Void
  ) throws -> DevicePropertyObservation {
    if failedListeners.contains(selector) { throw ObservationTestError.registration }
    activeObservations += 1
    onObserve?(Key(object: object, selector: selector, scope: scope))
    callbacks.append(onChange)
    return DevicePropertyObservation { [weak self] in self?.activeObservations -= 1 }
  }
}

private actor BackendScriptSpy: DeviceScriptRunning {
  private var percent: Int
  private let ignoreWrites: Bool
  private let writeStatus: Int32
  private let readOverride: String?
  var calls: [String] = []

  init(
    percent: Int, ignoreWrites: Bool = false, writeStatus: Int32 = 0, readOverride: String? = nil
  ) {
    self.percent = percent
    self.ignoreWrites = ignoreWrites
    self.writeStatus = writeStatus
    self.readOverride = readOverride
  }

  nonisolated func runBlocking(script: String) -> DeviceScriptResult {
    DeviceScriptResult(status: 0, output: "")
  }

  func run(script: String) async throws -> DeviceScriptResult {
    calls.append(script)
    if script == "get alert volume of (get volume settings)" {
      return DeviceScriptResult(status: 0, output: readOverride ?? "\(percent)\n")
    }
    let prefix = "set volume alert volume "
    guard script.hasPrefix(prefix) else {
      return DeviceScriptResult(status: 1, output: "Unexpected unit-test script.")
    }
    // The production writer appends its readback request to the same interpreter launch.
    let lines = script.dropFirst(prefix.count).split(
      separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
    guard let requested = Int(lines[0]) else {
      return DeviceScriptResult(status: 1, output: "Unexpected unit-test script.")
    }
    if writeStatus != 0 { return DeviceScriptResult(status: writeStatus, output: "Script denied.") }
    if !ignoreWrites { percent = requested }
    if lines.count > 1, lines[1] == "get alert volume of (get volume settings)" {
      return DeviceScriptResult(status: 0, output: readOverride ?? "\(percent)\n")
    }
    return DeviceScriptResult(status: 0, output: "")
  }
}
