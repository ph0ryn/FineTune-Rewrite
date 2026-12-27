import AudioToolbox
import FineTuneDomain

@MainActor
public protocol AudioDeviceProviding: AnyObject {
  var outputDevices: [AudioDevice] { get }
  var inputDevices: [AudioDevice] { get }
  func device(for uid: String) -> AudioDevice?
  func inputDevice(for uid: String) -> AudioDevice?
  func start()
  func stop()
}

@MainActor
public protocol AudioProcessMonitoring: AnyObject {
  var activeApps: [AudioApp] { get }
  func start()
  func stop()
}

@MainActor
public protocol DeviceVolumeProviding: AnyObject {
  var defaultDeviceID: AudioDeviceID { get }
  var defaultDeviceUID: String? { get }
  var defaultInputDeviceUID: String? { get }
  var volumes: [AudioDeviceID: Float] { get }
  var muteStates: [AudioDeviceID: Bool] { get }
  var onVolumeChanged: ((AudioDeviceID, Float) -> Void)? { get set }
  var onMuteChanged: ((AudioDeviceID, Bool) -> Void)? { get set }
  @discardableResult func setDefaultInputDevice(_ deviceID: AudioDeviceID) -> Bool
  func setVolume(for deviceID: AudioDeviceID, to volume: Float)
  func setMute(for deviceID: AudioDeviceID, to muted: Bool)
  func outputVolumeBackend(for deviceID: AudioDeviceID) -> VolumeControlTier
  func autoDetectedOutputVolumeBackend(for deviceID: AudioDeviceID) -> VolumeControlTier
  func outputProcessingGain(for deviceID: AudioDeviceID) -> Float
  func refreshOutputDeviceStates()
  func start()
  func stop()
}

extension DeviceVolumeProviding {
  public func autoDetectedOutputVolumeBackend(for deviceID: AudioDeviceID) -> VolumeControlTier {
    outputVolumeBackend(for: deviceID)
  }
  public func outputProcessingGain(for deviceID: AudioDeviceID) -> Float {
    outputVolumeBackend(for: deviceID) == .software ? volumes[deviceID] ?? 1 : 1
  }
  public func refreshOutputDeviceStates() {}
}
