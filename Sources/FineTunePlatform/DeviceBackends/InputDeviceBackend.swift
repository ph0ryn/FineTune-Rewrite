import AudioToolbox
import Foundation
import Observation

public struct InputDeviceState: Equatable, Sendable {
  public var volume: Float?
  public var isMuted: Bool?
  public var canSetVolume: Bool
  public var canSetMute: Bool
  public var error: String?
}

/// Input controls are linear HAL scalars, never the output software-gain curve.
@MainActor @Observable
public final class InputDeviceBackend {
  public private(set) var states: [String: InputDeviceState] = [:]
  public private(set) var lastError: (any Error)?
  public private(set) var isRunning = false

  private let devices: any AudioDeviceProviding
  private let reader: any AudioDevicePropertyReading
  private let writer: any AudioDevicePropertyWriting
  private let observer: any AudioDevicePropertyObserving
  private let observationRetry: AudioObservationRetry
  private var generation: UInt64 = 0
  private var observations: [PropertyKey: DevicePropertyObservation] = [:]
  private var failures: [String: any Error] = [:]

  private struct PropertyKey: Hashable {
    let device: AudioDeviceID
    let selector: AudioObjectPropertySelector
  }

  public init(
    deviceProvider: any AudioDeviceProviding, reader: any AudioDevicePropertyReading,
    writer: any AudioDevicePropertyWriting, observer: any AudioDevicePropertyObserving,
    retryClock: DeviceBackendClock = .continuous
  ) {
    devices = deviceProvider
    self.reader = reader
    self.writer = writer
    self.observer = observer
    observationRetry = AudioObservationRetry(
      clock: ContinuousAudioObservationClock(clock: retryClock))
  }

  public func start() {
    guard !isRunning else { return }
    isRunning = true
    generation &+= 1
    refresh()
  }

  public func stop() {
    observationRetry.cancel()
    isRunning = false
    generation &+= 1
    for observation in observations.values { observation.cancel() }
    observations.removeAll()
  }

  isolated deinit { for observation in observations.values { observation.cancel() } }

  public func refresh() {
    var next: [String: InputDeviceState] = [:]
    var wanted: Set<PropertyKey> = []
    var errors: [String: any Error] = [:]
    for device in devices.inputDevices {
      let result = readState(for: device, wanted: &wanted)
      errors[device.uid] = result.error
      next[device.uid] = result.state
    }
    states = next
    failures = errors
    lastError = errors.values.first
    for key in Set(observations.keys).subtracting(wanted) {
      observations.removeValue(forKey: key)?.cancel()
    }
    updateObservationRetry()
  }

  /// One device only: HAL callbacks and local write confirmation never rescan the input list.
  private func refreshDevice(_ device: AudioDevice) {
    var wanted: Set<PropertyKey> = []
    let result = readState(for: device, wanted: &wanted)
    states[device.uid] = result.state
    failures[device.uid] = result.error
    lastError = result.error ?? failures.values.first
    updateObservationRetry()
  }

  private func updateObservationRetry() {
    guard isRunning, !failures.isEmpty else {
      observationRetry.cancel()
      return
    }
    observationRetry.start { [weak self] result in
      switch result {
      case .success: self?.refresh()
      case .failure(let error): self?.lastError = error
      }
    }
  }

  /// One `hasProperty`/`isPropertySettable` pass per property, shared by full and single refresh.
  private func readState(
    for device: AudioDevice, wanted: inout Set<PropertyKey>
  ) -> (state: InputDeviceState, error: (any Error)?) {
    var state = InputDeviceState(
      volume: nil, isMuted: nil, canSetVolume: false, canSetMute: false, error: nil)
    var failure: (any Error)?
    let volumeProperty = volumeSelector(for: device.id)
    let hasMute = reader.hasProperty(
      device.id, selector: kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeInput)
    // Listen before sampling. Even an unreadable property may signal its own recovery.
    if isRunning {
      for case let selector? in [volumeProperty, hasMute ? kAudioDevicePropertyMute : nil] {
        let key = PropertyKey(device: device.id, selector: selector)
        wanted.insert(key)
        do {
          try observeIfNeeded(key)
        } catch {
          failure = failure ?? error
        }
      }
    }
    do {
      if let selector = volumeProperty {
        let volume = try reader.readScalar(
          device.id, selector: selector, scope: kAudioObjectPropertyScopeInput, initial: Float(0))
        guard volume.isFinite, (0...1).contains(volume) else {
          throw DeviceBackendError.operationFailed("The input device returned an invalid volume.")
        }
        state.volume = volume
        // The writable control is always the documented virtual-main selector, not the read
        // fallback; the selector check above already proved it exists when it applies.
        if selector == kAudioHardwareServiceDeviceProperty_VirtualMainVolume {
          state.canSetVolume = try reader.isPropertySettable(
            device.id, selector: selector, scope: kAudioObjectPropertyScopeInput)
        }
      }
    } catch {
      failure = failure ?? error
    }
    do {
      if hasMute {
        let raw = try reader.readScalar(
          device.id, selector: kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeInput,
          initial: UInt32(0))
        state.isMuted = raw != 0
        state.canSetMute = try reader.isPropertySettable(
          device.id, selector: kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeInput)
      }
    } catch {
      failure = failure ?? error
    }
    state.error = failure?.localizedDescription
    return (state, failure)
  }

  public func setVolume(forUID uid: String, to volume: Float) throws {
    try attempt(uid: uid) {
      guard volume.isFinite, (0...1).contains(volume) else {
        throw DeviceBackendError.invalidVolume(volume)
      }
      let device = try currentDevice(uid)
      guard try canWrite(device.id, selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
      else { throw DeviceBackendError.unsupported("Input volume") }
      try writer.writeScalar(
        device.id, selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
        scope: kAudioObjectPropertyScopeInput, value: volume)
      refreshDevice(device)
      if let message = states[uid]?.error { throw DeviceBackendError.operationFailed(message) }
    }
  }

  public func setMute(forUID uid: String, to muted: Bool) throws {
    try attempt(uid: uid) {
      let device = try currentDevice(uid)
      guard try canWrite(device.id, selector: kAudioDevicePropertyMute) else {
        throw DeviceBackendError.unsupported("Input mute")
      }
      try writer.writeScalar(
        device.id, selector: kAudioDevicePropertyMute,
        scope: kAudioObjectPropertyScopeInput, value: UInt32(muted ? 1 : 0))
      refreshDevice(device)
      if let message = states[uid]?.error { throw DeviceBackendError.operationFailed(message) }
    }
  }

  private func attempt(uid: String, _ work: () throws -> Void) throws {
    do {
      try work()
    } catch {
      lastError = error
      failures[uid] = error
      states[uid]?.error = error.localizedDescription
      throw error
    }
  }

  private func currentDevice(_ uid: String) throws -> AudioDevice {
    guard let device = devices.inputDevice(for: uid), device.id.isValid else {
      throw DeviceBackendError.unavailableDevice(uid)
    }
    return device
  }

  private func volumeSelector(for id: AudioDeviceID) -> AudioObjectPropertySelector? {
    for selector in [
      kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyVolumeScalar,
    ] where reader.hasProperty(id, selector: selector, scope: kAudioObjectPropertyScopeInput) {
      return selector
    }
    return nil
  }

  private func canWrite(_ id: AudioDeviceID, selector: AudioObjectPropertySelector) throws -> Bool {
    guard reader.hasProperty(id, selector: selector, scope: kAudioObjectPropertyScopeInput) else {
      return false
    }
    return try reader.isPropertySettable(
      id, selector: selector, scope: kAudioObjectPropertyScopeInput)
  }

  private func observeIfNeeded(_ key: PropertyKey) throws {
    guard observations[key] == nil else { return }
    let epoch = generation
    observations[key] = try observer.observe(
      key.device, selector: key.selector, scope: kAudioObjectPropertyScopeInput
    ) { [weak self] in
      guard let self, self.isRunning, self.generation == epoch else { return }
      self.handleObservationChange(key)
    }
  }

  private func handleObservationChange(_ key: PropertyKey) {
    guard let device = devices.inputDevices.first(where: { $0.id == key.device }) else {
      refresh()
      return
    }
    refreshDevice(device)
  }
}
