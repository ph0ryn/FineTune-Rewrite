import FineTuneDomain

/// Stateless route target selection, idle prewarm policy, and DSP state synthesis.
@MainActor
struct RoutePlanner {
  let settingsStore: any AudioControlSettingsStore
  let profileLookup: @MainActor (String) -> AutoEQProfile?

  private func orderedUIDs(_ values: Set<String>) -> [String] {
    if values.count <= 1 { return Array(values) }
    let priority = settingsStore.devicePriorityOrder
    var ranks: [String: Int] = [:]
    ranks.reserveCapacity(priority.count)
    for (index, uid) in priority.enumerated() where ranks[uid] == nil { ranks[uid] = index }
    return values.sorted {
      let lhs = ranks[$0] ?? Int.max
      let rhs = ranks[$1] ?? Int.max
      return lhs == rhs ? $0 < $1 : lhs < rhs
    }
  }

  func selection(
    _ values: Set<String>, mode: DeviceSelectionMode,
    available: [String: AudioOutputDescriptor]
  ) -> [String] {
    let ordered = orderedUIDs(values)
    guard mode == .single, ordered.count > 1 else { return ordered }
    // Match the output a single route would use. With every choice offline, retain one
    // explicit UID so reconnecting it still restores the user's selection.
    return [ordered.first { available[$0] != nil } ?? ordered[0]]
  }

  /// An absent explicit selection follows the policy-approved default.
  func savedSelection(
    for identifier: String, available: [String: AudioOutputDescriptor]
  ) -> [String]? {
    guard !settingsStore.isFollowingDefault(for: identifier) else { return nil }
    let values =
      settingsStore.getSelectedDeviceUIDs(for: identifier)
      ?? Set(settingsStore.getDeviceRouting(for: identifier).map { [$0] } ?? [])
    return selection(
      values, mode: settingsStore.getDeviceSelectionMode(for: identifier) ?? .single,
      available: available)
  }

  func targetOutputs(
    for identifier: String, available: [String: AudioOutputDescriptor],
    defaultRoutingUID: String?, observedDefaultUID: String?
  ) -> (followsDefault: Bool, outputs: [AudioOutputDescriptor]) {
    guard let selected = savedSelection(for: identifier, available: available) else {
      return (true, defaultRoutingUID.flatMap { available[$0] }.map { [$0] } ?? [])
    }
    var chosen = selected.compactMap { available[$0] }
    if chosen.isEmpty, let fallback = observedDefaultUID.flatMap({ available[$0] }) {
      chosen = [fallback]
    }
    return (false, chosen)
  }

  /// Prewarm an idle app only when raw audio would differ from FineTune's configured output.
  func shouldPrewarm(
    identifier: String, followsDefault: Bool, outputs: [AudioOutputDescriptor],
    gain: Float, isMuted: Bool, boost: BoostLevel
  ) -> Bool {
    if !followsDefault { return true }
    if isMuted || gain != 1 || boost != .x1 { return true }
    let eq = settingsStore.getEQSettings(for: identifier)
    if eq.isEnabled && !eq.isFlat { return true }
    let settings = settingsStore.appSettings
    if settings.loudnessCompensationEnabled || settings.loudnessEqualizationEnabled { return true }
    return outputs.contains { output in
      if output.processingGain != 1 || (output.isMuted == true && !output.muteHandledByHardware) {
        return true
      }
      guard output.supportsAutoEQ,
        let selection = settingsStore.getAutoEQSelection(for: output.uid), selection.isEnabled
      else { return false }
      return profileLookup(selection.profileID) != nil
    }
  }

  func makeOutputState(
    identifier: String, output: AudioOutputDescriptor, revision: UInt64,
    gain: Float, isMuted: Bool, boost: BoostLevel
  ) throws -> AudioOutputState {
    let profile: AutoEQProfile?
    if output.supportsAutoEQ, let selection = settingsStore.getAutoEQSelection(for: output.uid),
      selection.isEnabled
    {
      profile = profileLookup(selection.profileID)
    } else {
      profile = nil
    }
    let settings = settingsStore.appSettings
    if settings.loudnessCompensationEnabled && output.volume == nil {
      throw AudioRouteFailure(
        kind: .unavailable, stage: "loudness",
        message: "The unboosted device volume is unavailable for \(output.uid).")
    }
    var loudness = LoudnessEqualizerSettings()
    loudness.enabled = settings.loudnessEqualizationEnabled
    return AudioOutputState(
      revision: revision,
      effectiveGain: gain * boost.rawValue * output.processingGain,
      isMuted: isMuted || output.isMuted == true,
      processing: TapInitialState(
        eqSettings: settingsStore.getEQSettings(for: identifier), autoEQProfile: profile,
        autoEQPreampEnabled: settingsStore.autoEQPreampEnabled,
        // Unity is only an unused input while loudness is disabled, never an observed scalar.
        loudnessVolume: gain * (output.volume ?? 1),
        loudnessCompensationEnabled: settings.loudnessCompensationEnabled,
        loudnessEqualizerSettings: loudness))
  }

  func makeLevels(
    output: AudioOutputDescriptor, fallbackVolume: Float?, revision: UInt64,
    gain: Float, isMuted: Bool, boost: BoostLevel
  ) -> AudioOutputLevels {
    AudioOutputLevels(
      revision: revision,
      effectiveGain: gain * boost.rawValue * output.processingGain,
      isMuted: isMuted || output.isMuted == true,
      effectiveLoudnessVolume: gain * (output.volume ?? fallbackVolume ?? 1))
  }

  func unavailableAutoEQProfiles(for outputs: [AudioOutputDescriptor]) -> [String: String] {
    Dictionary(
      uniqueKeysWithValues: outputs.compactMap { output in
        guard output.supportsAutoEQ,
          let selection = settingsStore.getAutoEQSelection(for: output.uid), selection.isEnabled,
          profileLookup(selection.profileID) == nil
        else { return nil }
        return (output.uid, selection.profileID)
      })
  }
}
