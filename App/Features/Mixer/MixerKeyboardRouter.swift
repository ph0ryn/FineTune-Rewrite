import FineTuneDomain

/// Pure dispatcher for keyboard effects emitted by `MixerKeyboardState`.
@MainActor
enum MixerKeyboardRouter {
  static func perform(
    _ effect: MixerKeyboardEffect,
    scope: inout MixerDeviceScope,
    expandedAppID: inout String?,
    bindings: MixerBindings
  ) {
    switch effect {
    case .none: break
    case .close: bindings.actions.close()
    case .switchDeviceTab: scope = scope == .output ? .input : .output
    case .adjust(let row, let isUp, let shift):
      switch row {
      case .app(let id): bindings.actions.app.stepVolume(id, isUp, shift)
      case .device(let uid): bindings.actions.device.stepVolume(scope, uid, isUp, shift)
      }
    case .activate(let row):
      switch row {
      case .device(let uid): bindings.actions.device.setDefault(scope, uid)
      case .app(let id): expandedAppID = expandedAppID == id ? nil : id
      }
    case .toggleMute(let row):
      switch row {
      case .app(let id):
        if let app = bindings.visibleApps(editing: false).first(where: { $0.id == id }) {
          bindings.actions.app.setMute(id, !app.isMuted)
        }
      case .device(let uid): bindings.toggleDeviceMute(scope: scope, uid: uid)
      }
    case .setPercentage(let row, let percentage):
      let fraction = Double(percentage) / 100
      switch row {
      case .app(let id): bindings.actions.app.setVolume(id, VolumeMapping.sliderToGain(fraction))
      case .device(let uid):
        if let device = bindings.devices(scope: scope, editing: false).first(where: {
          $0.id == uid
        }) {
          bindings.actions.device.setVolume(
            scope, uid, DeviceRow.sliderToVolume(fraction, backend: device.backend))
        }
      }
    }
  }
}
