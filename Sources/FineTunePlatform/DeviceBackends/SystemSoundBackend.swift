import AudioToolbox
import Foundation
import Observation

/// The system-sound destination is distinct from the normal default audio output.
@MainActor @Observable
public final class SystemSoundBackend {
  public enum OutputChange: Equatable, Sendable {
    case readback(String?)
    case externalSelection(String)
    case recovered(String)
  }

  public private(set) var outputUID: String?
  public private(set) var canSetOutput = false
  public private(set) var lastError: (any Error)?
  public var onOutputChanged: ((OutputChange) -> Void)?

  private let devices: any AudioDeviceProviding
  private let reader: any AudioDevicePropertyReading
  private let writer: any AudioDevicePropertyWriting
  private let observer: any AudioDevicePropertyObserving
  private let observationRetry: AudioObservationRetry
  private var observation: DevicePropertyObservation?
  private var generation: UInt64 = 0
  private var running = false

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
    guard !running else { return }
    running = true
    generation &+= 1
    refresh()
  }

  private func observeIfNeeded() throws {
    guard running, observation == nil else { return }
    let epoch = generation
    observation = try observer.observe(
      .system, selector: kAudioHardwarePropertyDefaultSystemOutputDevice,
      scope: kAudioObjectPropertyScopeGlobal
    ) { [weak self] in
      guard let self, self.running, self.generation == epoch else { return }
      self.refresh(fromObservation: true)
    }
  }

  public func stop() {
    observationRetry.cancel()
    running = false
    generation &+= 1
    observation?.cancel()
    observation = nil
  }

  isolated deinit { observation?.cancel() }

  public func refresh() {
    refresh(fromObservation: false)
  }

  private func refresh(fromObservation: Bool) {
    let supported = hasProperty
    do {
      guard supported else {
        throw DeviceBackendError.unsupported("System sound output")
      }
      var observerFailure: (any Error)?
      do {
        try observeIfNeeded()
      } catch {
        observerFailure = error
      }
      let id = try reader.readScalar(
        AudioObjectID.system, selector: kAudioHardwarePropertyDefaultSystemOutputDevice,
        scope: kAudioObjectPropertyScopeGlobal, initial: AudioDeviceID.unknown)
      let observed = devices.outputDevices.first { $0.id == id }?.uid
      guard !id.isValid || observed != nil else {
        throw DeviceBackendError.unavailableDevice("Current system sound output")
      }
      canSetOutput = try reader.isPropertySettable(
        .system, selector: kAudioHardwarePropertyDefaultSystemOutputDevice,
        scope: kAudioObjectPropertyScopeGlobal)
      let previous = outputUID
      outputUID = observed
      lastError = observerFailure
      if previous != observed {
        if fromObservation, let observed {
          onOutputChanged?(previous == nil ? .recovered(observed) : .externalSelection(observed))
        } else {
          onOutputChanged?(.readback(observed))
        }
      }
    } catch {
      canSetOutput = false
      lastError = error
      if outputUID != nil {
        outputUID = nil
        onOutputChanged?(.readback(nil))
      }
    }
    if running && supported && lastError != nil {
      observationRetry.start { [weak self] result in
        switch result {
        case .success: self?.refresh(fromObservation: true)
        case .failure(let error): self?.lastError = error
        }
      }
    } else {
      observationRetry.cancel()
    }
  }

  /// Throws if the OS rejected the selection. A subsequent observation failure remains visible
  /// in lastError without undoing the caller's choice to leave follow-default mode.
  public func setOutput(forUID uid: String) throws {
    do {
      guard let device = devices.device(for: uid), device.id.isValid else {
        throw DeviceBackendError.unavailableDevice(uid)
      }
      guard hasProperty,
        try reader.isPropertySettable(
          .system, selector: kAudioHardwarePropertyDefaultSystemOutputDevice,
          scope: kAudioObjectPropertyScopeGlobal)
      else { throw DeviceBackendError.unsupported("System sound output") }
      try writer.writeScalar(
        .system, selector: kAudioHardwarePropertyDefaultSystemOutputDevice,
        scope: kAudioObjectPropertyScopeGlobal, value: device.id)
    } catch {
      lastError = error
      throw error
    }
    refresh()
  }

  private var hasProperty: Bool {
    reader.hasProperty(
      .system, selector: kAudioHardwarePropertyDefaultSystemOutputDevice,
      scope: kAudioObjectPropertyScopeGlobal)
  }
}
