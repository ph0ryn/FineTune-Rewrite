import AudioToolbox
import FineTuneDomain
import Foundation
import Observation
import Testing

@testable import FineTunePlatform

private final class AdapterInvalidationCounter: @unchecked Sendable {
  var count = 0
}

@Suite("Actual output volume adapter DI")
@MainActor
struct DeviceVolumeAdapterDITests {
  @Test("Construction performs zero HAL reads and start owns only injected observations")
  func lifecycle() {
    let rig = OutputAdapterFixture()
    #expect(rig.hal.reads == 0 && rig.observer.active == 0)
    rig.adapter.start()
    #expect(rig.adapter.volumes[10] == 0.25 && rig.observer.active > 0)
    let callback = rig.observer.callbacks.first
    rig.adapter.stop()
    let reads = rig.hal.reads
    callback?()
    #expect(rig.hal.reads == reads && rig.observer.active == 0)
    #expect(rig.provider.starts == 0 && rig.provider.stops == 0)
  }

  @Test("A missing output listener recovers changed levels without restarting the other listeners")
  func recoverOutputSubscription() async throws {
    let clock = ManualTestClock()
    let rig = OutputAdapterFixture(
      retryClock: DeviceBackendClock { try await clock.sleep(for: $0) })
    let key = OutputHAL.Key(10, kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
    rig.observer.failedListener = key
    rig.adapter.start()
    defer { rig.adapter.stop() }
    #expect(rig.adapter.lastError != nil)
    let registered = rig.observer.active
    try await clock.waitForSleepCount(1)
    rig.hal.values[key] = Float(0.8)
    rig.observer.failedListener = nil
    try await awaitObservationChange(
      waitedFor: "output listener recovery", observing: { _ = rig.adapter.lastError },
      trigger: { await clock.advance(by: .seconds(2)) })
    #expect(rig.adapter.lastError == nil && rig.adapter.volumes[10] == 0.8)
    #expect(rig.observer.callbacks.count == registered + 1)
    let recovered = try #require(rig.observer.byKey[key])
    rig.hal.values[key] = Float(0.4)
    recovered()
    #expect(rig.adapter.volumes[10] == 0.4 && rig.hal.writes.isEmpty)
    rig.adapter.stop()
    #expect(rig.observer.active == 0)
  }

  @Test(
    "Output and default read failures recover independently of property notifications",
    arguments: [
      kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice,
      kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyMute,
    ])
  func recoverOutputRead(_ selector: AudioObjectPropertySelector) async throws {
    let clock = ManualTestClock()
    let rig = OutputAdapterFixture(
      retryClock: DeviceBackendClock { try await clock.sleep(for: $0) })
    rig.adapter.start()
    defer { rig.adapter.stop() }
    let registered = rig.observer.active
    let isDefault =
      selector == kAudioHardwarePropertyDefaultOutputDevice
      || selector == kAudioHardwarePropertyDefaultInputDevice
    let key = OutputHAL.Key(isDefault ? .system : 10, selector)
    let changed = try #require(rig.observer.byKey[key])
    rig.hal.failedReads.insert(key)
    changed()
    #expect(rig.adapter.lastError != nil)
    try await clock.waitForSleepCount(1)
    rig.hal.failedReads.remove(key)
    try await awaitObservationChange(
      waitedFor: "HAL read recovery", observing: { _ = rig.adapter.lastError },
      trigger: { await clock.advance(by: .seconds(2)) })
    #expect(rig.adapter.lastError == nil && rig.adapter.hasCurrentDefaultOutput)
    #expect(rig.adapter.defaultInputReadFailure == nil)
    #expect(rig.adapter.volumes[10] == 0.25 && rig.adapter.muteStates[10] == false)
    #expect(rig.observer.callbacks.count == registered && rig.hal.writes.isEmpty)
  }

  @Test("Default and output level changes during registration reach the first snapshot")
  func outputRegistrationRace() {
    let rig = OutputAdapterFixture()
    rig.provider.outputDevices.append(OutputProvider.device(11, "other"))
    rig.observer.onObserve = { [unowned rig] key in
      switch key.selector {
      case kAudioHardwarePropertyDefaultOutputDevice: rig.hal.values[key] = AudioDeviceID(11)
      case kAudioDevicePropertyMute: rig.hal.values[key] = UInt32(1)
      case kAudioHardwareServiceDeviceProperty_VirtualMainVolume: rig.hal.values[key] = Float(0.6)
      default: break
      }
    }
    rig.adapter.start()
    #expect(rig.adapter.defaultDeviceUID == "other")
    #expect(rig.adapter.volumes[10] == 0.6 && rig.adapter.muteStates[10] == true)
    #expect(rig.hal.reads == 4)
  }

  @Test("Level notifications include equal-valued backend changes and lost readbacks")
  func outputProcessingLevelInvalidation() throws {
    let rig = OutputAdapterFixture()
    rig.adapter.start()
    var changes = 0
    rig.adapter.onLevelsChanged = { changes += 1 }
    #expect(rig.adapter.outputProcessingGain(for: 10) == 1)
    rig.settings.setSoftwareDeviceVolume(for: "speaker", to: 0.25)
    rig.settings.setDeviceVolumeTierOverride(for: "speaker", to: .software)
    rig.adapter.refreshOutputDeviceStates()
    #expect(rig.adapter.outputProcessingGain(for: 10) == 0.25)
    #expect(changes == 1)
    rig.adapter.refreshOutputDeviceStates()
    #expect(changes == 1)
    rig.settings.setDeviceVolumeTierOverride(for: "speaker", to: nil)
    rig.adapter.refreshOutputDeviceStates()
    #expect(changes == 2)
    let volume = OutputHAL.Key(10, kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
    let changed = try #require(rig.observer.byKey[volume])
    rig.hal.failedReads.insert(volume)
    changed()
    #expect(rig.adapter.volumes[10] == nil && changes == 3)
    rig.hal.failedReads.remove(volume)
    changed()
    #expect(rig.adapter.volumes[10] == 0.25 && changes == 4)
    rig.hal.failedReads.insert(.init(10, kAudioDevicePropertyMute))
    rig.adapter.refreshOutputDeviceStates()
    #expect(rig.adapter.muteStates[10] == nil && changes == 5)
  }

  @Test(
    "Volume-only hardware remains controllable and publishes quantized readback, never the request")
  func volumeOnlyReadback() throws {
    let rig = OutputAdapterFixture()
    rig.hal.values[OutputHAL.Key(10, kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)] =
      nil
    rig.adapter.start()
    #expect(rig.adapter.canSetVolume(for: 10) && !rig.adapter.canSetMute(for: 10))
    #expect(rig.adapter.muteStates[10] == nil)
    rig.hal.volumeReadback = 0.4
    try rig.adapter.requestVolume(forUID: "speaker", to: 0.37)
    #expect(rig.adapter.volumes[10] == 0.4)
    #expect(rig.hal.writes.last?.key.scope == kAudioObjectPropertyScopeOutput)
  }

  @Test("A different failing device cannot make a successful target write fail")
  func perDeviceFailure() throws {
    let rig = OutputAdapterFixture()
    rig.provider.outputDevices.append(OutputProvider.device(11, "bad"))
    rig.hal.values[OutputHAL.Key(11, kAudioHardwareServiceDeviceProperty_VirtualMainVolume)] =
      Float(0.8)
    rig.hal.failedReads.insert(
      OutputHAL.Key(11, kAudioHardwareServiceDeviceProperty_VirtualMainVolume))
    rig.adapter.start()
    #expect(rig.adapter.deviceError(forUID: "bad") != nil)
    try rig.adapter.requestVolume(forUID: "speaker", to: 0.6)
    #expect(rig.adapter.volumes[10] == 0.6 && rig.adapter.deviceError(forUID: "speaker") == nil)
  }

  @Test("A removed UID cannot write a reused HAL ID")
  func removedUID() {
    let rig = OutputAdapterFixture()
    rig.adapter.start()
    rig.provider.outputDevices = [OutputProvider.device(10, "replacement")]
    #expect(throws: DeviceBackendError.unavailableDevice("speaker")) {
      try rig.adapter.requestVolume(forUID: "speaker", to: 0.6)
    }
    #expect(rig.hal.writes.isEmpty)
    let rebound = OutputAdapterFixture(resolvedID: 99)
    rebound.adapter.start()
    #expect(throws: DeviceBackendError.unavailableDevice("speaker")) {
      try rebound.adapter.requestVolume(forUID: "speaker", to: 0.6)
    }
    #expect(rebound.hal.writes.isEmpty)
  }

  @Test(
    "DDC consumes observed state, except the confirmed muted logical restore, without stealing callbacks"
  )
  func ddcProjection() {
    let rig = OutputAdapterFixture(ddc: true)
    var callbackCount = 0
    rig.ddc.onChange = { callbackCount += 1 }
    rig.ddc.states["speaker"] = DDCVolumeState(
      observedPercent: 50, requestedPercent: 80, isMuted: false, isApplying: true, error: nil)
    rig.adapter.start()
    #expect(rig.adapter.volumes[10] == 0.5 && rig.adapter.outputProcessingGain(for: 10) == 1)
    rig.ddc.states["speaker"] = DDCVolumeState(
      observedPercent: 0, requestedPercent: 75, isMuted: true, isApplying: false, error: nil)
    rig.adapter.refreshOutputDeviceStates()
    #expect(rig.adapter.volumes[10] == 0.75 && rig.adapter.muteStates[10] == true)
    rig.ddc.states["speaker"] = DDCVolumeState(
      observedPercent: nil, requestedPercent: 80, isMuted: false, isApplying: false,
      error: "Unavailable")
    rig.adapter.refreshOutputDeviceStates()
    #expect(rig.adapter.volumes[10] == nil && !rig.adapter.canSetVolume(for: 10))
    rig.ddc.onChange?()
    #expect(callbackCount == 1)
  }

  @Test("Software tiny gain is preserved and hardware never applies that gain twice")
  func softwareAndHardwareGain() throws {
    let rig = OutputAdapterFixture()
    rig.settings.setDeviceVolumeTierOverride(for: "speaker", to: .software)
    rig.adapter.start()
    try rig.adapter.requestVolume(forUID: "speaker", to: 0.0039)
    #expect(rig.adapter.volumes[10] == 0.0039)
    #expect(rig.adapter.outputProcessingGain(for: 10) == 0.0039)
    #expect(rig.hal.writes.isEmpty)
    rig.settings.setDeviceVolumeTierOverride(for: "speaker", to: .hardware)
    rig.adapter.refreshOutputDeviceStates()
    #expect(rig.adapter.outputProcessingGain(for: 10) == 1)
  }

  @Test("Same-UID default read health is observable per role and recovery retains display identity")
  func defaultReadHealth() {
    let rig = OutputAdapterFixture()
    rig.adapter.start()
    let inputKey = OutputHAL.Key(.system, kAudioHardwarePropertyDefaultInputDevice)
    let outputKey = OutputHAL.Key(.system, kAudioHardwarePropertyDefaultOutputDevice)
    func refresh(_ change: () -> Void) {
      change()
      rig.adapter.refreshOutputDeviceStates()
    }
    #expect(
      rig.adapter.defaultOutputReadFailure == nil && rig.adapter.defaultInputReadFailure == nil)
    refresh { rig.hal.failedReads.insert(inputKey) }
    #expect(
      rig.adapter.defaultOutputReadFailure == nil && rig.adapter.defaultInputReadFailure != nil)
    #expect(
      rig.adapter.defaultDeviceUID == "speaker" && rig.adapter.defaultInputDeviceUID == "microphone"
    )
    refresh { rig.hal.failedReads = [outputKey] }
    #expect(
      rig.adapter.defaultOutputReadFailure != nil && rig.adapter.defaultInputReadFailure == nil)
    #expect(!rig.adapter.hasCurrentDefaultOutput)
    refresh { rig.hal.failedReads.removeAll() }
    #expect(
      rig.adapter.defaultOutputReadFailure == nil && rig.adapter.defaultInputReadFailure == nil)
    #expect(
      rig.adapter.hasCurrentDefaultOutput && rig.adapter.defaultInputDeviceUID == "microphone")
    #expect(rig.hal.writes.isEmpty)
  }

  @Test("Output policy can await a delayed default without publishing a premature failure")
  func delayedDefaultOutput() throws {
    let rig = OutputAdapterFixture()
    rig.provider.outputDevices.append(OutputProvider.device(11, "other"))
    rig.adapter.start()
    rig.hal.ignoreWrites = true
    try rig.adapter.requestDefaultOutput(11)
    #expect(rig.adapter.defaultDeviceUID == "speaker")
    #expect(rig.adapter.lastError == nil)
    rig.hal.values[.init(.system, kAudioHardwarePropertyDefaultOutputDevice)] = AudioDeviceID(11)
    rig.adapter.refreshOutputDeviceStates()
    #expect(rig.adapter.defaultDeviceUID == "other")
    #expect(rig.hal.writes.count == 1)
  }

  @Test("Default input writes use global scope and success requires actual target readback")
  func defaultReadback() {
    let rig = OutputAdapterFixture()
    rig.provider.inputDevices.append(OutputProvider.device(21, "other-mic"))
    rig.adapter.start()
    rig.hal.ignoreWrites = true
    #expect(!rig.adapter.setDefaultInputDevice(21))
    #expect(rig.adapter.defaultInputDeviceUID == "microphone")
    #expect(
      rig.hal.writes.last?.key == OutputHAL.Key(.system, kAudioHardwarePropertyDefaultInputDevice))
  }
  @Test("One refresh probes VirtualMainVolume once for detection, readback, and observations")
  func virtualMainVolumeProbeIsDeduplicated() {
    let rig = OutputAdapterFixture()
    rig.adapter.start()
    let before = rig.hal.counts
    rig.adapter.refreshOutputDeviceStates()
    let delta = rig.hal.counts - before
    #expect(delta.virtualMainVolumeHasProperty == 1)
    #expect(delta.virtualMainVolumeSettable == 1)
    // VirtualMainVolume 1, mute 2, default output/input 2, volume scalar 1.
    #expect(delta.hasProperty == 6)
    #expect(delta.isSettable == 2)
    #expect(delta.reads == 4)
  }

  @Test("A software output pays one absent VirtualMainVolume probe per refresh")
  func absentVirtualMainVolumeProbeIsDeduplicated() {
    let rig = OutputAdapterFixture()
    rig.provider.outputDevices.append(OutputProvider.device(11, "usb"))
    rig.adapter.start()
    let before = rig.hal.counts
    rig.adapter.refreshOutputDeviceStates()
    let delta = rig.hal.counts - before
    #expect(delta.virtualMainVolumeHasProperty == 2)
    #expect(delta.virtualMainVolumeSettable == 1)
  }

  @Test("An unchanged refresh invalidates no observable adapter state")
  func unchangedRefreshIsObservationFree() {
    let rig = OutputAdapterFixture()
    rig.adapter.start()
    let reads: [() -> Void] = [
      { _ = rig.adapter.volumes },
      { _ = rig.adapter.muteStates },
      { _ = rig.adapter.defaultDeviceUID },
      { _ = rig.adapter.defaultInputDeviceUID },
      { _ = rig.adapter.defaultDeviceID },
      { _ = rig.adapter.defaultOutputReadFailure },
      { _ = rig.adapter.defaultInputReadFailure },
      { _ = rig.adapter.lastError },
      { _ = rig.adapter.canSetVolume(for: 10) },
      { _ = rig.adapter.canSetMute(for: 10) },
      { _ = rig.adapter.cachedAutomaticOutputVolumeBackend(for: 10) },
      { _ = rig.adapter.deviceError(forUID: "speaker") },
    ]
    for read in reads {
      let invalidations = AdapterInvalidationCounter()
      withObservationTracking {
        read()
      } onChange: {
        invalidations.count += 1
      }
      rig.adapter.refreshOutputDeviceStates()
      #expect(invalidations.count == 0)
    }

    // The same observation does report a real change, so the assertion above is meaningful.
    let changed = AdapterInvalidationCounter()
    rig.hal.values[
      OutputHAL.Key(10, kAudioHardwareServiceDeviceProperty_VirtualMainVolume)] = Float(0.75)
    withObservationTracking {
      _ = rig.adapter.volumes
    } onChange: {
      changed.count += 1
    }
    rig.adapter.refreshOutputDeviceStates()
    #expect(changed.count == 1)
    #expect(rig.adapter.volumes[10] == 0.75)
  }
}

@MainActor
private final class OutputAdapterFixture {
  let directory: URL
  let provider = OutputProvider()
  let hal = OutputHAL()
  let observer = OutputObserver()
  let ddc = OutputDDC()
  let settings: SettingsManager
  let adapter: CoreAudioDeviceVolumeAdapter

  init(
    ddc enabled: Bool = false, resolvedID: AudioDeviceID? = nil,
    retryClock: DeviceBackendClock = .continuous
  ) {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "output-DI-\(UUID().uuidString)", isDirectory: true)
    settings = SettingsManager(directory: directory, launchAtLoginService: OutputLogin())
    adapter = CoreAudioDeviceVolumeAdapter(
      deviceProvider: provider, settingsManager: settings,
      autoDetectedBackend: { _ in enabled ? .ddc : .hardware }, reader: hal, writer: hal,
      observer: observer, ddcController: enabled ? ddc : nil,
      retryClock: retryClock,
      resolveUID: { [provider] uid in
        guard let device = provider.device(for: uid) ?? provider.inputDevice(for: uid) else {
          throw DeviceBackendError.unavailableDevice(uid)
        }
        return resolvedID ?? device.id
      })
  }

  deinit { try? FileManager.default.removeItem(at: directory) }
}

@MainActor
private final class OutputProvider: AudioDeviceProviding {
  var outputDevices = [device(10, "speaker")]
  var inputDevices = [device(20, "microphone")]
  var starts = 0
  var stops = 0
  var onDeviceDisconnected: ((String, String) -> Void)?
  var onDeviceConnected: ((String, String) -> Void)?
  var onInputDeviceDisconnected: ((String, String) -> Void)?
  var onInputDeviceConnected: ((String, String) -> Void)?
  func device(for uid: String) -> AudioDevice? { outputDevices.first { $0.uid == uid } }
  func inputDevice(for uid: String) -> AudioDevice? { inputDevices.first { $0.uid == uid } }
  func start() { starts += 1 }
  func stop() { stops += 1 }
  static func device(_ id: AudioDeviceID, _ uid: String) -> AudioDevice {
    AudioDevice(id: id, uid: uid, name: uid, icon: nil, supportsAutoEQ: false)
  }
}

nonisolated private final class OutputHAL: AudioDevicePropertyReading, AudioDevicePropertyWriting {
  struct Key: Hashable {
    let object: AudioObjectID
    let selector: AudioObjectPropertySelector
    let scope: AudioObjectPropertyScope
    init(
      _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
      _ scope: AudioObjectPropertyScope? = nil
    ) {
      self.object = object
      self.selector = selector
      self.scope =
        scope
        ?? (object == .system ? kAudioObjectPropertyScopeGlobal : kAudioObjectPropertyScopeOutput)
    }
  }
  struct Write {
    let key: Key
    let value: Any
  }
  struct Counts {
    var hasProperty = 0
    var virtualMainVolumeHasProperty = 0
    var isSettable = 0
    var virtualMainVolumeSettable = 0
    var reads = 0

    static func - (lhs: Counts, rhs: Counts) -> Counts {
      Counts(
        hasProperty: lhs.hasProperty - rhs.hasProperty,
        virtualMainVolumeHasProperty: lhs.virtualMainVolumeHasProperty
          - rhs.virtualMainVolumeHasProperty,
        isSettable: lhs.isSettable - rhs.isSettable,
        virtualMainVolumeSettable: lhs.virtualMainVolumeSettable
          - rhs.virtualMainVolumeSettable,
        reads: lhs.reads - rhs.reads)
    }
  }
  var values: [Key: Any] = [
    Key(.system, kAudioHardwarePropertyDefaultOutputDevice): AudioDeviceID(10),
    Key(.system, kAudioHardwarePropertyDefaultInputDevice): AudioDeviceID(20),
    Key(10, kAudioHardwareServiceDeviceProperty_VirtualMainVolume): Float(0.25),
    Key(10, kAudioDevicePropertyMute): UInt32(0),
  ]
  var failedReads: Set<Key> = []
  var volumeReadback: Float?
  var ignoreWrites = false
  private var hasPropertyCalls = 0
  private var virtualMainVolumeHasPropertyCalls = 0
  private var isSettableCalls = 0
  private var virtualMainVolumeSettableCalls = 0
  private var readScalarCalls = 0
  var counts: Counts {
    Counts(
      hasProperty: hasPropertyCalls,
      virtualMainVolumeHasProperty: virtualMainVolumeHasPropertyCalls,
      isSettable: isSettableCalls, virtualMainVolumeSettable: virtualMainVolumeSettableCalls,
      reads: readScalarCalls)
  }
  var reads: Int { readScalarCalls }
  var writes: [Write] = []
  func readScalar<Value: BitwiseCopyable>(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope,
    initial: Value
  ) throws -> Value {
    readScalarCalls += 1
    let key = Key(object, selector, scope)
    guard !failedReads.contains(key), let value = values[key] as? Value else {
      throw OutputFailure.read
    }
    return value
  }
  func readArray<Value: BitwiseCopyable>(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope,
    initial: Value
  ) throws -> [Value] { throw OutputFailure.read }
  func hasProperty(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope
  ) -> Bool {
    hasPropertyCalls += 1
    if selector == kAudioHardwareServiceDeviceProperty_VirtualMainVolume {
      virtualMainVolumeHasPropertyCalls += 1
    }
    return values[Key(object, selector, scope)] != nil
  }
  func isPropertySettable(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope
  ) throws -> Bool {
    isSettableCalls += 1
    if selector == kAudioHardwareServiceDeviceProperty_VirtualMainVolume {
      virtualMainVolumeSettableCalls += 1
    }
    return values[Key(object, selector, scope)] != nil
  }
  func writeScalar<Value: BitwiseCopyable>(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope,
    value: Value
  ) throws {
    let key = Key(object, selector, scope)
    writes.append(Write(key: key, value: value))
    if !ignoreWrites {
      values[key] =
        selector == kAudioHardwareServiceDeviceProperty_VirtualMainVolume
        ? volumeReadback ?? (value as? Float) : value
    }
  }
}

@MainActor
private final class OutputObserver: AudioDevicePropertyObserving {
  var callbacks: [@MainActor @Sendable () -> Void] = []
  var byKey: [OutputHAL.Key: @MainActor @Sendable () -> Void] = [:]
  var onObserve: ((OutputHAL.Key) -> Void)?
  var failedListener: OutputHAL.Key?
  var active = 0
  func observe(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope,
    onChange: @escaping @MainActor @Sendable () -> Void
  ) throws -> DevicePropertyObservation {
    let key = OutputHAL.Key(object, selector, scope)
    if key == failedListener { throw OutputFailure.read }
    active += 1
    onObserve?(key)
    byKey[key] = onChange
    callbacks.append(onChange)
    return DevicePropertyObservation { [weak self] in self?.active -= 1 }
  }
}

@MainActor
private final class OutputDDC: DDCVolumeControlling {
  var states: [String: DDCVolumeState] = [:]
  var lastError: (any Error)?
  var onChange: (() -> Void)?
  func requestVolume(forUID uid: String, to volume: Float) throws {}
  func requestMute(forUID uid: String, to muted: Bool) throws {}
}

@MainActor
private final class OutputLogin: LaunchAtLoginService {
  var isEnabled = false
  func setEnabled(_ enabled: Bool) throws { isEnabled = enabled }
}
private enum OutputFailure: Error { case read }
