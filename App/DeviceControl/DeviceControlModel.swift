import AudioToolbox
import FineTuneControl
import FineTuneDomain
import FineTunePlatform
import Foundation
import Observation

/// App composition only. Root owns the device/output producers and their single-slot fanouts.
@MainActor @Observable
final class DeviceControlModel {
  private let settings: SettingsManager
  private let devices: any AudioDeviceProviding
  private let output: CoreAudioDeviceVolumeAdapter
  private let input: InputDeviceBackend
  private let systemSounds: SystemSoundBackend
  private let alertVolume: AlertVolumeBackend
  private let alertSilencing: SystemAlertSilencing
  private let bluetooth: BluetoothDeviceBackend
  private let ddc: DDCVolumeBackend
  /// Reused when Root constructs the actual inspector; projection never performs a metadata query.
  let inspectorReader: any AudioDevicePropertyReading
  private let selectPreferredInput: @MainActor (String) throws -> Void
  private let inputPreferencesDidChange: @MainActor () -> Void
  private let selectDefaultOutput: @MainActor (String) throws -> Void
  private let outputPreferencesDidChange: @MainActor () -> Void
  private let readOutputSelectionFailure: @MainActor () -> String?
  private var commandError: String?
  private var pendingSystemOutputSelection: String?
  private(set) var isRunning = false
  /// Presentation invalidation only. Calling a producer/refresh from this callback would form a loop.
  var onChange: (() -> Void)?
  @ObservationIgnored private var generation: UInt64 = 0
  @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]

  init(
    settings: SettingsManager, devices: any AudioDeviceProviding,
    output: CoreAudioDeviceVolumeAdapter, input: InputDeviceBackend,
    systemSounds: SystemSoundBackend, alertVolume: AlertVolumeBackend,
    bluetooth: BluetoothDeviceBackend, ddc: DDCVolumeBackend,
    reader: any AudioDevicePropertyReading,
    selectPreferredInput: @escaping @MainActor (String) throws -> Void,
    inputPreferencesDidChange: @escaping @MainActor () -> Void,
    selectDefaultOutput: @escaping @MainActor (String) throws -> Void,
    outputPreferencesDidChange: @escaping @MainActor () -> Void,
    readOutputSelectionFailure: @escaping @MainActor () -> String? = { nil }
  ) {
    self.settings = settings
    self.devices = devices
    self.output = output
    self.input = input
    self.systemSounds = systemSounds
    self.alertVolume = alertVolume
    self.alertSilencing = SystemAlertSilencing(
      alertVolume: alertVolume, settings: settings)
    self.bluetooth = bluetooth
    self.ddc = ddc
    inspectorReader = reader
    self.selectPreferredInput = selectPreferredInput
    self.inputPreferencesDidChange = inputPreferencesDidChange
    self.selectDefaultOutput = selectDefaultOutput
    self.outputPreferencesDidChange = outputPreferencesDidChange
    self.readOutputSelectionFailure = readOutputSelectionFailure
  }

  var lastError: String? {
    commandError ?? readOutputSelectionFailure() ?? output.lastError?.localizedDescription
      ?? input.lastError?.localizedDescription
      ?? systemSounds.lastError?.localizedDescription ?? alertVolume.lastError?.localizedDescription
      ?? alertSilencing.lastError
      ?? bluetooth.lastError?.localizedDescription ?? ddc.lastError?.localizedDescription
  }

  /// While the display coalesces writes, the next control edit starts from the user's last
  /// request. The adapter continues to publish only confirmed levels to the audio engine.
  private func controlLevels(for device: AudioDevice, tier: VolumeControlTier) -> (
    volume: Float?, muted: Bool?
  ) {
    if tier == .ddc, let state = ddc.states[device.uid], state.isApplying,
      state.observedPercent != nil
    {
      return (state.displayedVolume, settings.getDDCMuteState(for: device.uid))
    }
    return (output.volumes[device.id], output.muteStates[device.id])
  }

  var mediaKeyDevice: MediaKeyDeviceSnapshot? {
    guard isRunning, output.hasCurrentDefaultOutput, let uid = output.defaultDeviceUID,
      let device = devices.device(for: uid), device.id == output.defaultDeviceID
    else { return nil }
    let tier = output.outputVolumeBackend(for: device.id)
    let levels = controlLevels(for: device, tier: tier)
    guard let gain = levels.volume, levels.muted != nil || output.deviceError(forUID: uid) == nil
    else { return nil }
    return MediaKeyDeviceSnapshot(
      id: device.id, tier: tier, name: device.name, gain: gain, muted: levels.muted,
      canSetVolume: output.canSetVolume(for: device.id),
      canSetMute: output.canSetMute(for: device.id))
  }

  var outputDevices: [MixerDevicePresentation] {
    ordered(devices.outputDevices, priority: settings.devicePriorityOrder).map { device in
      let automatic = output.cachedAutomaticOutputVolumeBackend(for: device.id)
      // Until observation, hardware is only an inert numeric curve; no value/capability is invented.
      let selected = settings.getDeviceVolumeTierOverride(for: device.uid) ?? automatic ?? .hardware
      let levels = controlLevels(for: device, tier: selected)
      return MixerDevicePresentation(
        device: device, transport: device.transportType,
        isDefault: output.defaultDeviceUID == device.uid,
        volume: levels.volume, isMuted: levels.muted,
        backend: selected, automaticBackend: automatic,
        isHidden: settings.isOutputDeviceHidden(device.uid),
        iconOverride: settings.getDeviceIconOverride(for: device.uid),
        volumeOverride: settings.getDeviceVolumeTierOverride(for: device.uid),
        canSetVolume: output.canSetVolume(for: device.id),
        canSetMute: output.canSetMute(for: device.id),
        error: output.deviceError(forUID: device.uid))
    }
  }

  var inputDevices: [MixerDevicePresentation] {
    ordered(devices.inputDevices, priority: settings.inputDevicePriorityOrder).map { device in
      let state = input.states[device.uid]
      return MixerDevicePresentation(
        device: device, transport: device.transportType,
        isDefault: output.defaultInputDeviceUID == device.uid,
        volume: state?.volume, isMuted: state?.isMuted, backend: .hardware,
        automaticBackend: .hardware,
        isHidden: settings.isInputDeviceHidden(device.uid),
        iconOverride: settings.getDeviceIconOverride(for: device.uid), volumeOverride: nil,
        canSetVolume: state?.canSetVolume == true, canSetMute: state?.canSetMute == true,
        error: state?.error)
    }
  }

  var backend: DeviceSettingsPresentation {
    // The system-output menu needs identity and name only; projecting every row first would be
    // one full extra pass over the same device list.
    let outputs = ordered(devices.outputDevices, priority: settings.devicePriorityOrder)
    return DeviceSettingsPresentation(
      systemOutputUID: systemSounds.outputUID,
      systemOutputOptions: outputs.map {
        DeviceSystemOutputOption(uid: $0.uid, name: $0.name)
      },
      canSetSystemOutput: systemSounds.canSetOutput,
      followsDefault: settings.isSystemSoundsFollowingDefault,
      alertVolume: alertVolume.displayedVolume,
      canSetAlertVolume: alertVolume.observedVolume != nil,
      alertIsApplying: alertVolume.isApplying,
      alertVolumeSilenced: alertSilencing.isSilenced, error: lastError,
      bluetooth: BluetoothPresentation(
        isPoweredOn: bluetooth.isPoweredOn,
        paired: bluetooth.pairedDevices.map { peer in
          let phase: BluetoothConnectionState =
            switch bluetooth.connectionPhases[peer.id] ?? .idle {
            case .idle: .idle
            case .connecting: .connecting
            case .basebandConnected: .waitingForAudioDevice
            case .failed: .failed
            }
          return PairedBluetoothPresentation(
            id: peer.id, name: peer.name,
            iconSymbol: DeviceIconSymbol.iconSymbol(forName: peer.name, transport: .bluetooth),
            connectionState: phase, error: bluetooth.connectionErrors[peer.id])
        }, error: bluetooth.lastError?.localizedDescription))
  }

  var backendActions: DeviceSettingsActions {
    DeviceSettingsActions(
      setSystemOutput: { [weak self] uid in
        self?.attempt {
          guard let self else { return }
          try self.systemSounds.setOutput(forUID: uid)
          self.pendingSystemOutputSelection = nil
          self.settings.setSystemSoundsFollowDefault(false)
        }
      },
      setSystemFollowDefault: { [weak self] in
        self?.attempt {
          guard let self else { return }
          self.pendingSystemOutputSelection = nil
          self.settings.setSystemSoundsFollowDefault(true)
          try self.followDefaultIfNeeded()
        }
      },
      setAlertVolume: { [weak self] value in
        guard let self else { return }
        self.run { [alertVolume] in try await alertVolume.setVolume(value) }
      },
      refreshBluetooth: { [weak self] in
        guard let self else { return }
        self.run { [bluetooth] in await bluetooth.refresh() }
      },
      connectBluetooth: { [weak self] id in
        guard let self else { return }
        self.run { [bluetooth] in try await bluetooth.connect(id: id) }
      })
  }

  func start() {
    guard !isRunning else { return }
    isRunning = true
    generation &+= 1
    input.start()
    systemSounds.start()
    systemSounds.onOutputChanged = { [weak self] change in
      self?.systemOutputDidChange(change)
    }
    alertSilencing.start()
    reconcileAlertSilencing()
    bluetooth.start()
    ddc.start()
    attempt { try followDefaultIfNeeded() }
    trackChanges()
  }

  private func systemOutputDidChange(_ change: SystemSoundBackend.OutputChange) {
    if settings.isSystemSoundsFollowingDefault {
      switch change {
      case .externalSelection, .recovered:
        // The system-sound notification can precede a simultaneous regular-output change.
        if case .externalSelection(let uid) = change { pendingSystemOutputSelection = uid }
        output.refreshOutputDeviceStates()
        attempt { try followDefaultIfNeeded() }
      case .readback: break
      }
    }
    reconcileAlertSilencing()
  }

  func stop() async {
    isRunning = false
    generation &+= 1
    for task in tasks.values { task.cancel() }
    tasks.removeAll()
    pendingSystemOutputSelection = nil
    systemSounds.onOutputChanged = nil
    input.stop()
    systemSounds.stop()
    bluetooth.stop()
    await ddc.stop()
    await alertSilencing.stop()
    alertVolume.stop()
  }

  /// The AppKit will-terminate turn cannot await; alert silencing restores its OS value here.
  func prepareForTermination() {
    alertSilencing.prepareForTermination()
  }

  /// Joins the serial alert-silencing queue at lifecycle boundaries and in component tests.
  func awaitAlertSilencing() async {
    await alertSilencing.awaitTransitions()
  }

  /// A system-sounds mute that only exists inside the tap cannot silence OS alert sounds.
  func reconcileAlertSilencing() {
    guard isRunning else { return }
    alertSilencing.update(target: systemAlertSilencingTarget)
  }

  private var systemAlertSilencingTarget: SystemAlertSilencingTarget? {
    guard let uid = systemSounds.outputUID,
      let device = devices.outputDevices.first(where: { $0.uid == uid }),
      let isMuted = output.muteStates[device.id]
    else { return nil }
    return SystemAlertSilencingTarget(
      deviceUID: uid, tier: output.outputVolumeBackend(for: device.id), isMuted: isMuted)
  }

  isolated deinit { for task in tasks.values { task.cancel() } }

  /// Root has already refreshed its shared output owner and supplied its current healthy observation.
  func devicesDidChange() {
    guard isRunning else { return }
    input.refresh()
    systemSounds.refresh()
    ddc.devicesDidChange()
    attempt { try followDefaultIfNeeded() }
    reconcileAlertSilencing()
  }

  func settingsDidChange() {
    guard isRunning else { return }
    inputPreferencesDidChange()
    outputPreferencesDidChange()
    attempt { try followDefaultIfNeeded() }
    reconcileAlertSilencing()
  }

  /// UI, URL and keyboard all arrive through the same AudioController device-command hook.
  func perform(_ command: AudioCommand) throws {
    do {
      guard isRunning else {
        throw DeviceBackendError.operationFailed("Device controls are not running.")
      }
      commandError = nil
      switch command {
      case .setDefaultDevice(let scope, let uid):
        if scope == .input {
          try selectPreferredInput(uid)
        } else {
          try selectDefaultOutput(uid)
          try followDefaultIfNeeded()
        }
      case .setDeviceGain(let scope, let uid, let gain):
        try editVolume(scope: scope, uid: uid, gain: gain)
      case .setRawDeviceGain(let scope, let uid, let gain):
        try setRawVolume(scope: scope, uid: uid, gain: gain)
      case .setDeviceMuted(let scope, let uid, let muted):
        try setMute(scope: scope, uid: uid, muted: muted)
      case .stepDeviceVolume(let scope, let uid, let up, let shift):
        let row = (scope == .input ? inputDevices : outputDevices).first { $0.id == uid }
        guard let row, let gain = row.volume, row.canSetVolume else {
          throw DeviceBackendError.unsupported("Volume readback")
        }
        var planner = VolumeKeyPlanner()
        if let change = planner.plan(
          event: up ? .volumeUp(isRepeat: false) : .volumeDown(isRepeat: false), tier: row.backend,
          currentGain: gain, currentMute: row.canSetMute ? row.isMuted : nil,
          step: settings.appSettings.volumeHotkeyStep,
          nowNanoseconds: 0, stepMultiplier: shift ? 2 : 1)
        {
          if let muted = change.mute {
            try setMute(scope: scope, uid: uid, muted: muted)
          }
          if let gain = change.gain { try editVolume(scope: scope, uid: uid, gain: gain) }
        }
      case .setDeviceHidden(let scope, let uid, let hidden):
        if scope == .input {
          if hidden {
            settings.hideInputDevice(uid: uid)
          } else {
            settings.unhideInputDevice(uid: uid)
          }
        } else {
          if hidden {
            settings.hideOutputDevice(uid: uid)
          } else {
            settings.unhideOutputDevice(uid: uid)
          }
        }
      case .setDevicePriority(let scope, let connected):
        let current = (scope == .input ? devices.inputDevices : devices.outputDevices).map(\.uid)
        guard Set(connected) == Set(current), Set(connected).count == connected.count else {
          throw DeviceBackendError.operationFailed(
            "The connected device order changed. Try reordering again.")
        }
        if scope == .input {
          settings.mergeInputDevicePriorityOrder(
            oldPriority: settings.inputDevicePriorityOrder, connectedOrder: connected)
          inputPreferencesDidChange()
        } else {
          settings.mergeDevicePriorityOrder(
            oldPriority: settings.devicePriorityOrder, connectedOrder: connected)
          outputPreferencesDidChange()
        }
      case .setDeviceIcon(let uid, let symbol): settings.setDeviceIconOverride(for: uid, to: symbol)
      case .setDeviceVolumeOverride(let uid, let tier):
        settings.setDeviceVolumeTierOverride(for: uid, to: tier)
        if devices.device(for: uid) != nil { output.refreshOutputDeviceStates() }
      default: throw DeviceBackendError.unsupported("This device command")
      }
      reconcileAlertSilencing()
      onChange?()
    } catch {
      let message = (error as? AudioRouteFailure)?.message ?? error.localizedDescription
      commandError = message
      reconcileAlertSilencing()
      onChange?()
      if case .setDefaultDevice(.output, _) = command, !(error is AudioRouteFailure) {
        throw AudioRouteFailure(stage: "output-write", message: message)
      }
      throw error
    }
  }

  private func editVolume(scope: AudioDeviceScope, uid: String, gain: Float) throws {
    guard gain.isFinite, (0...1).contains(gain) else {
      throw DeviceBackendError.invalidVolume(gain)
    }
    let row = (scope == .input ? inputDevices : outputDevices).first { $0.id == uid }
    if gain > 0, row?.isMuted == true, row?.canSetMute == true {
      // Unmute/restore precedes the new edit, so DDC's old restore cannot overwrite that edit.
      try setMute(scope: scope, uid: uid, muted: false)
    }
    try setRawVolume(scope: scope, uid: uid, gain: gain)
  }
  private func setRawVolume(scope: AudioDeviceScope, uid: String, gain: Float) throws {
    // Raw planner results preserve mute. Each real backend validates UID/range and publishes readback.
    if scope == .input {
      try input.setVolume(forUID: uid, to: gain)
    } else {
      try output.requestVolume(forUID: uid, to: gain)
    }
  }
  private func setMute(scope: AudioDeviceScope, uid: String, muted: Bool) throws {
    if scope == .input {
      try input.setMute(forUID: uid, to: muted)
    } else {
      try output.requestMute(forUID: uid, to: muted)
    }
  }
  private func followDefaultIfNeeded() throws {
    guard settings.isSystemSoundsFollowingDefault, output.hasCurrentDefaultOutput,
      systemSounds.outputUID != nil || systemSounds.lastError == nil,
      let uid = output.defaultDeviceUID
    else { return }
    // Only compare the external selection once both roles can be read. A newer manual
    // choice or a different current system destination supersedes the pending selection.
    if let pending = pendingSystemOutputSelection {
      pendingSystemOutputSelection = nil
      if systemSounds.outputUID == pending {
        if pending != uid { settings.setSystemSoundsFollowDefault(false) }
        return
      }
    }
    guard systemSounds.outputUID != uid else { return }
    try systemSounds.setOutput(forUID: uid)
  }
  private func ordered(_ values: [AudioDevice], priority: [String]) -> [AudioDevice] {
    guard !priority.isEmpty else { return values }
    // One rank table replaces a firstIndex scan per comparison.
    var rank: [String: Int] = [:]
    rank.reserveCapacity(priority.count)
    for (index, uid) in priority.enumerated() where rank[uid] == nil { rank[uid] = index }
    return values.enumerated().sorted { left, right in
      let a = rank[left.element.uid] ?? priority.count
      let b = rank[right.element.uid] ?? priority.count
      return a == b ? left.offset < right.offset : a < b
    }.map(\.element)
  }
  private func attempt(_ operation: () throws -> Void) {
    guard isRunning else { return }
    do {
      commandError = nil
      try operation()
    } catch { commandError = error.localizedDescription }
    onChange?()
  }
  private func run(_ operation: @escaping @MainActor () async throws -> Void) {
    guard isRunning else { return }
    let epoch = generation
    let ticket = UUID()
    tasks[ticket] = Task { @MainActor [weak self] in
      guard self?.isRunning == true, self?.generation == epoch, !Task.isCancelled else { return }
      do { try await operation() } catch {
        // Alert/Bluetooth publish noncancelled failures in their observable state before throwing.
        // A second error latch here would resurrect superseded results and defeat BT's timed clear.
      }
      guard let self, self.isRunning, self.generation == epoch else { return }
      self.tasks[ticket] = nil
      self.onChange?()
    }
  }
  private func trackChanges() {
    let epoch = generation
    withObservationTracking {
      _ = output.volumes
      _ = output.muteStates
      _ = output.defaultDeviceUID
      _ = output.defaultInputDeviceUID
      _ = output.lastError
      _ = readOutputSelectionFailure()
      _ = input.states
      _ = input.lastError
      _ = systemSounds.outputUID
      _ = systemSounds.lastError
      _ = alertVolume.observedVolume
      _ = alertVolume.requestedVolume
      _ = alertVolume.isApplying
      _ = alertVolume.lastError
      _ = alertSilencing.isSilenced
      _ = alertSilencing.lastError
      _ = bluetooth.pairedDevices
      _ = bluetooth.connectionPhases
      _ = bluetooth.connectionErrors
      _ = bluetooth.isPoweredOn
      _ = bluetooth.lastError
      _ = ddc.states
      _ = ddc.lastError
    } onChange: { [weak self] in
      Task { @MainActor in
        guard let self, self.isRunning, self.generation == epoch else { return }
        self.trackChanges()
        self.onChange?()
      }
    }
  }
}
