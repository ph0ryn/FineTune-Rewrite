import FineTuneControl
import FineTuneDomain
import FineTunePlatform

/// UI callbacks over the Root's actual Control owner; no wishes or effects queue live here.
@MainActor
struct RootBindings {
  let controller: AudioController
  let settings: SettingsManager

  /// A Mixer row id is a live `instanceIdentifier` for active rows and the persisted
  /// `persistenceIdentifier` for inactive rows. Resolve it into the durable settings key plus the
  /// live instance when one still exists.
  ///
  /// A row that is neither live nor persisted is a stale exited instance: forwarding its own id as
  /// `instanceID` is ignored by Control instead of writing settings under a dead identity.
  func resolveRow(_ rowID: String) -> (identifier: String, instanceID: String?) {
    if let app = controller.applications.first(where: { $0.id == rowID }) {
      return (app.identifier, app.id)
    }
    if settings.isPinned(rowID) || settings.isIgnored(rowID) {
      return (rowID, nil)
    }
    return (rowID, rowID)
  }

  func appActions(activate: @escaping (String) -> Void) -> MixerAppActions {
    MixerAppActions(
      setVolume: {
        let target = resolveRow($0)
        editGain(identifier: target.identifier, instanceID: target.instanceID, gain: $1)
      },
      setMute: {
        let target = resolveRow($0)
        controller.perform(
          .setMuted(identifier: target.identifier, muted: $1, instanceID: target.instanceID))
      },
      setBoost: {
        let target = resolveRow($0)
        controller.perform(
          .setBoost(identifier: target.identifier, boost: $1, instanceID: target.instanceID))
      },
      followDefault: {
        let target = resolveRow($0)
        controller.perform(
          .followDefault(identifier: target.identifier, instanceID: target.instanceID))
      },
      setRoute: {
        let target = resolveRow($0)
        controller.perform(
          .setRoute(
            identifier: target.identifier, mode: $1, uids: $2, instanceID: target.instanceID))
      },
      setPinned: {
        let target = resolveRow($0)
        controller.perform(
          .setPinned(identifier: target.identifier, pinned: $1, instanceID: target.instanceID))
      },
      setIgnored: {
        let target = resolveRow($0)
        controller.perform(
          .setIgnored(identifier: target.identifier, ignored: $1, instanceID: target.instanceID))
      },
      setEQ: {
        let target = resolveRow($0)
        controller.perform(
          .setEQ(identifier: target.identifier, settings: $1, instanceID: target.instanceID))
      },
      stepVolume: {
        let target = resolveRow($0)
        controller.perform(
          .stepVolume(
            identifier: target.identifier, isUp: $1, shift: $2, instanceID: target.instanceID))
      },
      // Saved preset metadata does not alter already copied active EQ or native execution.
      createPreset: { settings.createUserPreset(name: $0, settings: $1) },
      renamePreset: { settings.updateUserPreset(id: $0, name: $1) },
      deletePreset: { settings.deleteUserPreset(id: $0) }, activate: activate)
  }

  func resetAllSettings() {
    controller.perform(.resetAllSettings)
  }

  func updateSettings(_ settings: AppSettings) {
    controller.perform(.updateAppSettings(settings))
  }

  func editGain(identifier: String, instanceID: String? = nil, gain: Float) {
    controller.perform(.editGain(identifier: identifier, gain: gain, instanceID: instanceID))
  }
}
