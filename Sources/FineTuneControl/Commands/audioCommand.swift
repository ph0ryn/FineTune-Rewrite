import FineTuneDomain

/// Normalized user operations. Applying these to desired/store state is synchronous.
/// `instanceID` addresses one live process owner; nil addresses the durable identifier, fanning
/// out across every live instance of that app and saving preferences for inactive targets.
public enum AudioCommand: Equatable, Sendable {
  case setGain(identifier: String, gain: Float, instanceID: String? = nil)
  /// A UI slider edit also unmutes, without changing the independent boost.
  case editGain(identifier: String, gain: Float, instanceID: String? = nil)
  case setMuted(identifier: String, muted: Bool, instanceID: String? = nil)
  case toggleMuted(identifier: String, instanceID: String? = nil)
  case setBoost(identifier: String, boost: BoostLevel, instanceID: String? = nil)
  case setEQ(identifier: String, settings: EQSettings, instanceID: String? = nil)
  case followDefault(identifier: String, instanceID: String? = nil)
  case setRoute(
    identifier: String, mode: DeviceSelectionMode, uids: Set<String>, instanceID: String? = nil)
  case setPinned(identifier: String, pinned: Bool, instanceID: String? = nil)
  case setIgnored(identifier: String, ignored: Bool, instanceID: String? = nil)
  case stepVolume(identifier: String, isUp: Bool, shift: Bool, instanceID: String? = nil)
  /// URL-only slider delta. Active targets only; mute is unchanged.
  case stepSlider(identifier: String, delta: Float, instanceID: String? = nil)
  /// URL-only single-output selection. Inactive targets are unchanged.
  case setOutputDevice(identifier: String, uid: String, instanceID: String? = nil)
  /// nil resets all active targets; an explicit identity also saves inactive preferences.
  case resetGainAndMute(identifier: String?)
  /// Only the confirmed reset UI dispatches this destructive preference operation.
  case resetAllSettings
  case updateAppSettings(AppSettings)
  case setAutoEQSelection(deviceUID: String, selection: AutoEQSelection?)
  case setAutoEQPreampEnabled(Bool)
  case setAutoEQFavorite(profileID: String, favorite: Bool)
  case profileAvailabilityChanged(profileID: String)
  case requestCaptureStart
  case stopCapture
  case setDefaultDevice(scope: AudioDeviceScope, uid: String)
  /// UI editing applies the gain and unmutes the device.
  case setDeviceGain(scope: AudioDeviceScope, uid: String, gain: Float)
  /// Raw/media gain changes preserve the independent mute state.
  case setRawDeviceGain(scope: AudioDeviceScope, uid: String, gain: Float)
  case setDeviceMuted(scope: AudioDeviceScope, uid: String, muted: Bool)
  case stepDeviceVolume(scope: AudioDeviceScope, uid: String, isUp: Bool, shift: Bool)
  case setDeviceHidden(scope: AudioDeviceScope, uid: String, hidden: Bool)
  case setDevicePriority(scope: AudioDeviceScope, connectedUIDs: [String])
  case setDeviceIcon(uid: String, symbol: String?)
  case setDeviceVolumeOverride(uid: String, tier: VolumeControlTier?)
}

/// The command handler owns asynchronous native effects after synchronous desired-state mutation.
@MainActor
public protocol AudioCommandHandling: AnyObject {
  func perform(_ command: AudioCommand)
}
