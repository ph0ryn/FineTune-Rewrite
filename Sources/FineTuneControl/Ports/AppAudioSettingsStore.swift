import FineTuneDomain

/// The saved preferences needed by process volume/mute/boost state, independent of files and OS services.
@MainActor
public protocol AppAudioSettingsStore: AnyObject {
  var appSettings: AppSettings { get }
  func getVolume(for identifier: String) -> Float?
  func setVolume(for identifier: String, to volume: Float)
  func getMute(for identifier: String) -> Bool?
  func setMute(for identifier: String, to muted: Bool)
  func getBoost(for identifier: String) -> BoostLevel?
  func setBoost(for identifier: String, to boost: BoostLevel)
}
