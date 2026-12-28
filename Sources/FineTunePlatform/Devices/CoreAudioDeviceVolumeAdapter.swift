import AudioToolbox
import FineTuneDomain
import Observation

/// One output owner: hardware readback, DDC observations and software preferences never share a curve.
@Observable @MainActor
public final class CoreAudioDeviceVolumeAdapter: DeviceVolumeProviding {
  public enum AdapterError: Error {
    case unsupportedBackend(VolumeControlTier)
    case invalidVolume(Float)
  }

  public private(set) var defaultDeviceID: AudioDeviceID = .unknown
  public private(set) var defaultDeviceUID: String?
  public private(set) var defaultInputDeviceUID: String?
  /// A failed read may retain last-good identity for display, never for follow-default effects.
  public var hasCurrentDefaultOutput: Bool {
    defaultDeviceUID != nil && defaultErrors[kAudioHardwarePropertyDefaultOutputDevice] == nil
  }
  /// Discovery and each role's default read have independent health; these are cached, observable reads.
  public var defaultOutputReadFailure: String? {
    defaultErrors[kAudioHardwarePropertyDefaultOutputDevice]?.localizedDescription
  }
  public var defaultInputReadFailure: String? {
    defaultErrors[kAudioHardwarePropertyDefaultInputDevice]?.localizedDescription
  }
  public private(set) var volumes: [AudioDeviceID: Float] = [:]
  public private(set) var muteStates: [AudioDeviceID: Bool] = [:]
  public private(set) var lastError: (any Error)?
  public var onLevelsChanged: (() -> Void)?
  private var automaticTiers: [AudioDeviceID: VolumeControlTier] = [:]
  @ObservationIgnored private var levelTiers: [AudioDeviceID: VolumeControlTier] = [:]
  private var writableVolumes: Set<AudioDeviceID> = []
  private var writableMutes: Set<AudioDeviceID> = []
  private var deviceErrors: [String: any Error] = [:]
  private var defaultErrors: [AudioObjectPropertySelector: any Error] = [:]
  private let deviceProvider: any AudioDeviceProviding
  private let settings: SettingsManager
  private let detectBackend: (@MainActor (AudioDeviceID) -> VolumeControlTier)?
  private let reader: any AudioDevicePropertyReading
  private let writer: any AudioDevicePropertyWriting
  private let observer: any AudioDevicePropertyObserving
  private let observationRetry: AudioObservationRetry
  private let ddc: (any DDCVolumeControlling)?
  private let resolveUID: @MainActor (String) throws -> AudioDeviceID
  @ObservationIgnored private var running = false
  @ObservationIgnored private var generation: UInt64 = 0
  @ObservationIgnored private var observations: [PropertyKey: DevicePropertyObservation] = [:]
  @ObservationIgnored private var listenerError: (any Error)?
  @ObservationIgnored private var unreadableHardware: Set<AudioDeviceID> = []

  private struct PropertyKey: Hashable {
    let object: AudioObjectID
    let selector: AudioObjectPropertySelector
    let scope: AudioObjectPropertyScope
  }

  /// One refresh-wide answer for the shared `VirtualMainVolume` capability probes.
  private enum VirtualMainVolumeProbe {
    case absent
    case settable(Bool)
    case failed(any Error)

    var isPresent: Bool {
      switch self {
      case .absent: false
      case .settable, .failed: true
      }
    }
  }

  public init(
    deviceProvider: any AudioDeviceProviding, settingsManager: SettingsManager,
    autoDetectedBackend: (@MainActor (AudioDeviceID) -> VolumeControlTier)? = nil,
    reader: any AudioDevicePropertyReading = CoreAudioDevicePropertyReader(),
    writer: any AudioDevicePropertyWriting = CoreAudioDevicePropertyWriter(),
    observer: any AudioDevicePropertyObserving = CoreAudioDevicePropertyObserver(),
    ddcController: (any DDCVolumeControlling)? = nil,
    retryClock: DeviceBackendClock = .continuous,
    resolveUID: @escaping @MainActor (String) throws -> AudioDeviceID = {
      try CoreAudioDeviceUIDResolver.resolve(uid: $0)
    }
  ) {
    self.deviceProvider = deviceProvider
    settings = settingsManager
    detectBackend = autoDetectedBackend
    self.reader = reader
    self.writer = writer
    self.observer = observer
    observationRetry = AudioObservationRetry(
      clock: ContinuousAudioObservationClock(clock: retryClock))
    ddc = ddcController
    self.resolveUID = resolveUID
  }

  public func canSetVolume(for deviceID: AudioDeviceID) -> Bool {
    writableVolumes.contains(deviceID)
  }
  public func canSetMute(for deviceID: AudioDeviceID) -> Bool { writableMutes.contains(deviceID) }
  public func deviceError(forUID uid: String) -> String? { deviceErrors[uid]?.localizedDescription }

  /// Projection-only: no live probe. Absence is unknown support, not an inferred hardware tier.
  /// An explicitly supplied detection policy is expected to be pure/precomputed.
  public func cachedAutomaticOutputVolumeBackend(for deviceID: AudioDeviceID) -> VolumeControlTier?
  {
    automaticTiers[deviceID] ?? detectBackend?(deviceID)
  }

  public func outputVolumeBackend(for deviceID: AudioDeviceID) -> VolumeControlTier {
    guard let device = deviceProvider.outputDevices.first(where: { $0.id == deviceID }) else {
      return autoDetectedOutputVolumeBackend(for: deviceID)
    }
    return outputVolumeBackend(for: device)
  }

  /// The already-resolved device form keeps a full refresh O(N), not O(N²) in list scans.
  private func outputVolumeBackend(for device: AudioDevice) -> VolumeControlTier {
    if let tier = settings.getDeviceVolumeTierOverride(for: device.uid) { return tier }
    return automaticTiers[device.id] ?? detectAutomaticBackend(for: device)
  }

  public func autoDetectedOutputVolumeBackend(for deviceID: AudioDeviceID) -> VolumeControlTier {
    if let tier = automaticTiers[deviceID] { return tier }
    guard let device = deviceProvider.outputDevices.first(where: { $0.id == deviceID }) else {
      return detectAutomaticBackend(for: deviceID)
    }
    return detectAutomaticBackend(for: device)
  }

  /// The already-resolved device form avoids one linear scan per output in a full refresh.
  private func detectAutomaticBackend(for device: AudioDevice) -> VolumeControlTier {
    detectAutomaticBackend(for: device, virtualMainVolume: { probeVirtualMainVolume(device.id) })
  }

  /// The probe is a lazy closure so an injected or DDC backend never pays for a query it skips.
  private func detectAutomaticBackend(
    for device: AudioDevice, virtualMainVolume: () -> VirtualMainVolumeProbe
  ) -> VolumeControlTier {
    if let detectBackend { return detectBackend(device.id) }
    if ddc?.states[device.uid] != nil { return .ddc }
    return detectHALBackend(for: device.id, virtualMainVolume: virtualMainVolume)
  }

  private func detectAutomaticBackend(for deviceID: AudioDeviceID) -> VolumeControlTier {
    if let detectBackend { return detectBackend(deviceID) }
    if let device = deviceProvider.outputDevices.first(where: { $0.id == deviceID }),
      ddc?.states[device.uid] != nil
    {
      return .ddc
    }
    return detectHALBackend(
      for: deviceID, virtualMainVolume: { probeVirtualMainVolume(deviceID) })
  }

  private func detectHALBackend(
    for deviceID: AudioDeviceID, virtualMainVolume: () -> VirtualMainVolumeProbe
  ) -> VolumeControlTier {
    switch virtualMainVolume() {
    case .absent, .settable(false): return .software
    // The property exists; unknown writability must not invent successful software capability.
    case .settable(true), .failed: return .hardware
    }
  }

  private func probeVirtualMainVolume(_ deviceID: AudioDeviceID) -> VirtualMainVolumeProbe {
    let selector = kAudioHardwareServiceDeviceProperty_VirtualMainVolume
    let scope = kAudioObjectPropertyScopeOutput
    guard reader.hasProperty(deviceID, selector: selector, scope: scope) else { return .absent }
    do {
      return .settable(try reader.isPropertySettable(deviceID, selector: selector, scope: scope))
    } catch { return .failed(error) }
  }

  public func outputProcessingGain(for deviceID: AudioDeviceID) -> Float {
    outputVolumeBackend(for: deviceID) == .software ? volumes[deviceID] ?? 1 : 1
  }

  /// UID commands are the actual product entry. Legacy HAL-ID methods below retain source compatibility.
  public func requestVolume(forUID uid: String, to volume: Float) throws {
    do {
      guard volume.isFinite, (0...1).contains(volume) else {
        throw AdapterError.invalidVolume(volume)
      }
      let device = try currentOutput(uid)
      let tier = outputVolumeBackend(for: device.id)
      switch tier {
      case .hardware:
        try validateBinding(device)
        guard
          try canWrite(device.id, selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
        else { throw DeviceBackendError.unsupported("Output volume") }
        try writer.writeScalar(
          device.id, selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
          scope: kAudioObjectPropertyScopeOutput,
          value: DeviceVolumePolicy.storedVolume(volume, tier: .hardware))
      case .software:
        settings.setSoftwareDeviceVolume(for: uid, to: volume)
        settings.setSoftwareDeviceSavedVolume(for: uid, to: volume)
      case .ddc:
        guard let ddc else { throw AdapterError.unsupportedBackend(.ddc) }
        try ddc.requestVolume(forUID: uid, to: volume)
      }
      refreshDevice(device)
      if let error = deviceErrors[uid] { throw error }
      if tier == .hardware, volumes[device.id] == nil {
        throw DeviceBackendError.unsupported("Output volume readback")
      }
    } catch {
      record(error, uid: uid)
      throw error
    }
  }

  public func requestMute(forUID uid: String, to muted: Bool) throws {
    do {
      let device = try currentOutput(uid)
      let tier = outputVolumeBackend(for: device.id)
      switch tier {
      case .hardware:
        try validateBinding(device)
        guard try canWrite(device.id, selector: kAudioDevicePropertyMute) else {
          throw DeviceBackendError.unsupported("Output mute")
        }
        try writer.writeScalar(
          device.id, selector: kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput,
          value: UInt32(muted ? 1 : 0))
      case .software:
        settings.setSoftwareDeviceMuteState(for: uid, to: muted)
      case .ddc:
        guard let ddc else { throw AdapterError.unsupportedBackend(.ddc) }
        try ddc.requestMute(forUID: uid, to: muted)
      }
      refreshDevice(device)
      if let error = deviceErrors[uid] { throw error }
      if tier == .hardware, muteStates[device.id] != muted {
        throw DeviceBackendError.operationFailed(
          "The output device did not confirm the requested mute state.")
      }
    } catch {
      record(error, uid: uid)
      throw error
    }
  }

  public func setVolume(for deviceID: AudioDeviceID, to volume: Float) {
    do { try requestVolume(forUID: uid(for: deviceID), to: volume) } catch { lastError = error }
  }
  public func setMute(for deviceID: AudioDeviceID, to muted: Bool) {
    do { try requestMute(forUID: uid(for: deviceID), to: muted) } catch { lastError = error }
  }

  /// Output policy owns the acknowledgement deadline. HAL may still report the prior UID.
  public func requestDefaultOutput(_ id: AudioDeviceID) throws {
    _ = try writeDefault(id, input: false)
  }

  @discardableResult public func setDefaultInputDevice(_ deviceID: AudioDeviceID) -> Bool {
    setDefault(deviceID, input: true)
  }

  public func start() {
    guard !running else { return }
    running = true
    generation &+= 1
    refreshOutputDeviceStates()
  }
  public func stop() {
    observationRetry.cancel()
    running = false
    generation &+= 1
    for observation in observations.values { observation.cancel() }
    observations.removeAll()
  }
  isolated deinit { for observation in observations.values { observation.cancel() } }

  public func refreshOutputDeviceStates() {
    let devices = deviceProvider.outputDevices
    // One refresh-wide capability answer per device: backend detection, readback and observation
    // reconciliation all consume the same VirtualMainVolume probe instead of repeating it.
    var probedVirtualMainVolume: [AudioDeviceID: VirtualMainVolumeProbe] = [:]
    func virtualVolumeProbe(_ deviceID: AudioDeviceID) -> VirtualMainVolumeProbe {
      if let cached = probedVirtualMainVolume[deviceID] { return cached }
      let probe = probeVirtualMainVolume(deviceID)
      probedVirtualMainVolume[deviceID] = probe
      return probe
    }
    listenerError = running ? reconcileObservations(virtualVolumeProbe: virtualVolumeProbe) : nil
    readDefaults()
    var detected: [AudioDeviceID: VolumeControlTier] = [:]
    detected.reserveCapacity(devices.count)
    for device in devices {
      detected[device.id] = detectAutomaticBackend(
        for: device, virtualMainVolume: { virtualVolumeProbe(device.id) })
    }
    if automaticTiers != detected { automaticTiers = detected }
    var nextTiers: [AudioDeviceID: VolumeControlTier] = [:]
    var nextVolumes: [AudioDeviceID: Float] = [:]
    var nextMutes: [AudioDeviceID: Bool] = [:]
    var nextVolumeWrites: Set<AudioDeviceID> = []
    var nextMuteWrites: Set<AudioDeviceID> = []
    var errors: [String: any Error] = [:]
    unreadableHardware.removeAll(keepingCapacity: true)
    for device in devices {
      let tier =
        settings.getDeviceVolumeTierOverride(for: device.uid) ?? detected[device.id] ?? .software
      nextTiers[device.id] = tier
      let state = readDeviceState(
        for: device, tier: tier, virtualMainVolume: { virtualVolumeProbe(device.id) })
      if let value = state.volume { nextVolumes[device.id] = value }
      if let value = state.muted { nextMutes[device.id] = value }
      if state.volumeWritable { nextVolumeWrites.insert(device.id) }
      if state.muteWritable { nextMuteWrites.insert(device.id) }
      if let error = state.error {
        errors[device.uid] = error
        if tier == .hardware { unreadableHardware.insert(device.id) }
      }
    }
    // Equality guards keep an unchanged refresh out of the observation graph entirely.
    let volumeChanged = volumes != nextVolumes
    let muteChanged = muteStates != nextMutes
    let tierChanged = levelTiers != nextTiers
    if volumeChanged { volumes = nextVolumes }
    if muteChanged { muteStates = nextMutes }
    if tierChanged { levelTiers = nextTiers }
    if writableVolumes != nextVolumeWrites { writableVolumes = nextVolumeWrites }
    if writableMutes != nextMuteWrites { writableMutes = nextMuteWrites }
    if !Self.sameErrors(deviceErrors, errors) { deviceErrors = errors }
    let nextLastError = listenerError ?? defaultErrors.values.first ?? firstDeviceError()
    if !Self.sameError(lastError, nextLastError) { lastError = nextLastError }
    updateObservationRetry()
    if volumeChanged || muteChanged || tierChanged { onLevelsChanged?() }
  }

  private func updateObservationRetry() {
    guard running, listenerError != nil || !defaultErrors.isEmpty || !unreadableHardware.isEmpty
    else {
      observationRetry.cancel()
      return
    }
    observationRetry.start { [weak self] result in
      switch result {
      case .success: self?.refreshOutputDeviceStates()
      case .failure(let error): self?.lastError = error
      }
    }
  }

  /// Single-device readback for HAL volume/mute callbacks and local write confirmation.
  /// Topology, tier overrides and the observation set stay owned by `refreshOutputDeviceStates()`.
  private func refreshDevice(_ device: AudioDevice) {
    let oldVolume = volumes[device.id]
    let oldMute = muteStates[device.id]
    let tier = outputVolumeBackend(for: device)
    let tierChanged = levelTiers.updateValue(tier, forKey: device.id) != tier
    let state = readDeviceState(for: device, tier: tier)
    if let value = state.volume {
      volumes[device.id] = value
    } else {
      volumes.removeValue(forKey: device.id)
    }
    if let value = state.muted {
      muteStates[device.id] = value
    } else {
      muteStates.removeValue(forKey: device.id)
    }
    if state.volumeWritable {
      writableVolumes.insert(device.id)
    } else {
      writableVolumes.remove(device.id)
    }
    if state.muteWritable {
      writableMutes.insert(device.id)
    } else {
      writableMutes.remove(device.id)
    }
    deviceErrors[device.uid] = state.error
    lastError = listenerError ?? defaultErrors.values.first ?? firstDeviceError()
    if tier == .hardware && state.error != nil {
      unreadableHardware.insert(device.id)
    } else {
      unreadableHardware.remove(device.id)
    }
    updateObservationRetry()
    if tierChanged || volumes[device.id] != oldVolume || muteStates[device.id] != oldMute {
      onLevelsChanged?()
    }
  }

  private struct DeviceReadState {
    var volume: Float?
    var muted: Bool?
    var volumeWritable = false
    var muteWritable = false
    var error: (any Error)?
  }

  /// Exactly one `hasProperty`/`isPropertySettable` pair per property, not the previous repeats.
  private func readDeviceState(for device: AudioDevice, tier: VolumeControlTier) -> DeviceReadState
  {
    readDeviceState(
      for: device, tier: tier, virtualMainVolume: { probeVirtualMainVolume(device.id) })
  }

  private func readDeviceState(
    for device: AudioDevice, tier: VolumeControlTier,
    virtualMainVolume: () -> VirtualMainVolumeProbe
  ) -> DeviceReadState {
    var state = DeviceReadState()
    switch tier {
    case .hardware:
      do {
        let probe = virtualMainVolume()
        let selector =
          probe.isPresent
          ? kAudioHardwareServiceDeviceProperty_VirtualMainVolume
          : kAudioDevicePropertyVolumeScalar
        let isPresent =
          probe.isPresent
          || reader.hasProperty(
            device.id, selector: selector, scope: kAudioObjectPropertyScopeOutput)
        if isPresent {
          let value = try reader.readScalar(
            device.id, selector: selector, scope: kAudioObjectPropertyScopeOutput,
            initial: Float(0))
          guard value.isFinite, (0...1).contains(value) else {
            throw DeviceBackendError.operationFailed("The output returned an invalid volume.")
          }
          state.volume = value
          // The writable control is always the documented virtual-main selector.
          if try canWrite(device.id, virtualMainVolume: probe) { state.volumeWritable = true }
        }
      } catch { state.error = error }
      do {
        if reader.hasProperty(
          device.id, selector: kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput)
        {
          let value = try reader.readScalar(
            device.id, selector: kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput,
            initial: UInt32(0))
          state.muted = value != 0
          // The support check above already proved the property exists.
          if try reader.isPropertySettable(
            device.id, selector: kAudioDevicePropertyMute,
            scope: kAudioObjectPropertyScopeOutput)
          {
            state.muteWritable = true
          }
        }
      } catch { state.error = state.error ?? error }
    case .software:
      state.volume = settings.getSoftwareDeviceVolume(for: device.uid) ?? 1
      state.muted = settings.getSoftwareDeviceMuteState(for: device.uid)
      state.volumeWritable = true
      state.muteWritable = true
    case .ddc:
      if let ddcState = ddc?.states[device.uid], let observed = ddcState.observedPercent {
        let percent =
          ddcState.isMuted && observed == 0
          ? ddcState.requestedPercent ?? observed : observed
        state.volume = Float(percent) / 100
        state.muted = ddcState.isMuted
        state.volumeWritable = true
        state.muteWritable = true
        if let message = ddcState.error {
          state.error = DeviceBackendError.operationFailed(message)
        }
      } else {
        state.error = DeviceBackendError.operationFailed(
          ddc?.states[device.uid]?.error
            ?? "DDC volume is not currently available for this output.")
      }
    }
    return state
  }

  private func currentOutput(_ uid: String) throws -> AudioDevice {
    guard let device = deviceProvider.outputDevices.first(where: { $0.uid == uid }),
      device.id.isValid
    else {
      throw DeviceBackendError.unavailableDevice(uid)
    }
    return device
  }
  private func uid(for id: AudioDeviceID) throws -> String {
    guard let uid = deviceProvider.outputDevices.first(where: { $0.id == id })?.uid else {
      throw DeviceBackendError.unavailableDevice("HAL output \(id)")
    }
    return uid
  }
  private func validateBinding(_ device: AudioDevice) throws {
    guard try resolveUID(device.uid) == device.id else {
      throw DeviceBackendError.unavailableDevice(device.uid)
    }
  }
  private func canWrite(_ id: AudioDeviceID, selector: AudioObjectPropertySelector) throws -> Bool {
    guard reader.hasProperty(id, selector: selector, scope: kAudioObjectPropertyScopeOutput) else {
      return false
    }
    return try reader.isPropertySettable(
      id, selector: selector, scope: kAudioObjectPropertyScopeOutput)
  }
  private func canWrite(
    _ id: AudioDeviceID, virtualMainVolume probe: VirtualMainVolumeProbe
  ) throws -> Bool {
    switch probe {
    case .absent: return false
    case .settable(let isSettable): return isSettable
    case .failed(let error): throw error
    }
  }
  private func record(_ error: any Error, uid: String) {
    deviceErrors[uid] = error
    lastError = error
  }

  /// Preserves first-error-by-output-order after a single-device readback leaves others untouched.
  private func firstDeviceError() -> (any Error)? {
    for device in deviceProvider.outputDevices {
      if let error = deviceErrors[device.uid] { return error }
    }
    return nil
  }

  private func readDefaults() {
    // Build the next defaults/errors first so a no-op refresh never touches observable storage.
    var nextInputUID = defaultInputDeviceUID
    var nextOutputID = defaultDeviceID
    var nextOutputUID = defaultDeviceUID
    var nextErrors: [AudioObjectPropertySelector: any Error] = [:]
    for input in [false, true] {
      let selector =
        input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice
      do {
        let id = try reader.readScalar(
          AudioObjectID.system, selector: selector, scope: kAudioObjectPropertyScopeGlobal,
          initial: AudioDeviceID.unknown)
        let devices = input ? deviceProvider.inputDevices : deviceProvider.outputDevices
        let uid = devices.first { $0.id == id }?.uid
        guard !id.isValid || uid != nil else {
          throw DeviceBackendError.unavailableDevice("Current default audio device")
        }
        if input {
          nextInputUID = uid
        } else {
          nextOutputID = id
          nextOutputUID = uid
        }
      } catch { nextErrors[selector] = error }
    }
    if defaultInputDeviceUID != nextInputUID { defaultInputDeviceUID = nextInputUID }
    if defaultDeviceID != nextOutputID { defaultDeviceID = nextOutputID }
    if defaultDeviceUID != nextOutputUID { defaultDeviceUID = nextOutputUID }
    if !Self.sameErrors(defaultErrors, nextErrors) { defaultErrors = nextErrors }
  }

  private func writeDefault(_ id: AudioDeviceID, input: Bool) throws -> String {
    let selector =
      input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice
    let devices = input ? deviceProvider.inputDevices : deviceProvider.outputDevices
    guard let device = devices.first(where: { $0.id == id }), id.isValid else {
      throw DeviceBackendError.unavailableDevice("HAL device \(id)")
    }
    try validateBinding(device)
    guard
      try reader.isPropertySettable(
        .system, selector: selector, scope: kAudioObjectPropertyScopeGlobal)
    else { throw DeviceBackendError.unsupported("Default audio device selection") }
    try writer.writeScalar(
      .system, selector: selector, scope: kAudioObjectPropertyScopeGlobal, value: id)
    refreshOutputDeviceStates()
    if let error = defaultErrors[selector] { throw error }
    return device.uid
  }

  private func setDefault(_ id: AudioDeviceID, input: Bool) -> Bool {
    do {
      let requestedUID = try writeDefault(id, input: input)
      let observed = input ? defaultInputDeviceUID : defaultDeviceUID
      guard observed == requestedUID else {
        throw DeviceBackendError.operationFailed(
          "The system did not confirm the requested default audio device.")
      }
      return true
    } catch {
      lastError = error
      return false
    }
  }

  private func reconcileObservations(
    virtualVolumeProbe: (AudioDeviceID) -> VirtualMainVolumeProbe
  ) -> (any Error)? {
    var wanted: Set<PropertyKey> = []
    var failure: (any Error)?
    for selector in [
      kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice,
    ] {
      if reader.hasProperty(.system, selector: selector, scope: kAudioObjectPropertyScopeGlobal) {
        wanted.insert(
          PropertyKey(object: .system, selector: selector, scope: kAudioObjectPropertyScopeGlobal))
      }
    }
    for device in deviceProvider.outputDevices {
      let hasVirtualMainVolume = virtualVolumeProbe(device.id).isPresent
      for selector in [
        kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyVolumeScalar,
        kAudioDevicePropertyMute,
      ] {
        let isPresent =
          selector == kAudioHardwareServiceDeviceProperty_VirtualMainVolume
          ? hasVirtualMainVolume
          : reader.hasProperty(
            device.id, selector: selector, scope: kAudioObjectPropertyScopeOutput)
        if isPresent {
          wanted.insert(
            PropertyKey(
              object: device.id, selector: selector, scope: kAudioObjectPropertyScopeOutput))
        }
      }
    }
    for key in Set(observations.keys).subtracting(wanted) {
      observations.removeValue(forKey: key)?.cancel()
    }
    let epoch = generation
    for key in wanted where observations[key] == nil {
      do {
        let observedKey = key
        observations[key] = try observer.observe(
          key.object, selector: key.selector, scope: key.scope
        ) { [weak self] in
          guard let self, self.running, self.generation == epoch else { return }
          self.handleObservationChange(observedKey)
        }
      } catch { failure = failure ?? error }
    }
    return failure
  }

  /// Device volume/mute callbacks re-read only that device; defaults still require a full refresh.
  private func handleObservationChange(_ key: PropertyKey) {
    guard key.object != AudioObjectID.system,
      let device = deviceProvider.outputDevices.first(where: { $0.id == key.object })
    else {
      refreshOutputDeviceStates()
      return
    }
    refreshDevice(device)
  }

  /// Errors are not Equatable; their observable projections are their localized descriptions.
  private static func sameErrors<Key: Hashable>(
    _ lhs: [Key: any Error], _ rhs: [Key: any Error]
  ) -> Bool {
    lhs.count == rhs.count
      && lhs.allSatisfy { key, error in
        guard let other = rhs[key] else { return false }
        return error.localizedDescription == other.localizedDescription
      }
  }

  private static func sameError(_ lhs: (any Error)?, _ rhs: (any Error)?) -> Bool {
    switch (lhs, rhs) {
    case (nil, nil): return true
    case (let lhs?, let rhs?): return lhs.localizedDescription == rhs.localizedDescription
    default: return false
    }
  }
}
