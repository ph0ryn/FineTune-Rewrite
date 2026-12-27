import FineTuneDomain
import Observation

/// Runtime app volume/mute/boost state keyed by process number, persisted by app identity.
@Observable
@MainActor
public final class VolumeState {
  private struct State {
    var identifier: String
    var volume: Float
    var muted = false
    var boost: BoostLevel = .x1
  }

  private var states: [Int32: State] = [:]
  private let settingsManager: (any AppAudioSettingsStore)?

  public init(settingsManager: (any AppAudioSettingsStore)? = nil) {
    self.settingsManager = settingsManager
  }

  private var defaultVolume: Float { settingsManager?.appSettings.defaultNewAppVolume ?? 1 }

  public func getVolume(for process: Int32) -> Float { states[process]?.volume ?? defaultVolume }
  public func getMute(for process: Int32) -> Bool { states[process]?.muted ?? false }
  public func getBoost(for process: Int32) -> BoostLevel { states[process]?.boost ?? .x1 }

  public func setVolume(for process: Int32, to volume: Float, identifier: String? = nil) {
    update(process, identifier: identifier) {
      $0.volume = volume
    } save: { store, state in
      store.setVolume(for: state.identifier, to: state.volume)
    }
  }

  public func setMute(for process: Int32, to muted: Bool, identifier: String? = nil) {
    update(process, identifier: identifier) {
      $0.muted = muted
    } save: { store, state in
      store.setMute(for: state.identifier, to: state.muted)
    }
  }

  public func setBoost(for process: Int32, to boost: BoostLevel, identifier: String? = nil) {
    update(process, identifier: identifier) {
      $0.boost = boost
    } save: { store, state in
      store.setBoost(for: state.identifier, to: state.boost)
    }
  }

  public func removeVolume(for process: Int32) { states.removeValue(forKey: process) }

  public func cleanup(keeping processes: Set<Int32>) {
    guard states.keys.contains(where: { !processes.contains($0) }) else { return }
    states = states.filter { processes.contains($0.key) }
  }

  /// One observation write for a whole restore instead of a mutation per persisted field.
  public func restoreSavedState(for process: Int32, identifier: String) {
    var state = states[process] ?? State(identifier: identifier, volume: defaultVolume)
    state.identifier = identifier
    if let volume = settingsManager?.getVolume(for: identifier) { state.volume = volume }
    if let muted = settingsManager?.getMute(for: identifier) { state.muted = muted }
    if let boost = settingsManager?.getBoost(for: identifier) { state.boost = boost }
    states[process] = state
  }

  private func update(
    _ process: Int32, identifier: String?, change: (inout State) -> Void,
    save: (any AppAudioSettingsStore, State) -> Void
  ) {
    guard
      var state = states[process]
        ?? identifier.map({ State(identifier: $0, volume: defaultVolume) })
    else { return }
    if let identifier { state.identifier = identifier }
    change(&state)
    states[process] = state
    if let settingsManager { save(settingsManager, state) }
  }
}
