import FineTuneDomain
import Observation

/// One synchronous desired-state entry point; only the separately owned native effects await.
@Observable @MainActor
public final class AudioController: AudioCommandHandling {
  let settingsStore: any AudioControlSettingsStore
  let runtime: (any AudioRoutingRuntime)?
  let planner: RoutePlanner
  let observationStore = RouteObservationStore()
  let readDefaultRoutingDecision: @MainActor () -> ControlDefaultOutputRoutingDecision
  let deviceCommand: (@MainActor (AudioCommand) throws -> Void)?
  public let volumeState: VolumeState
  public private(set) var applications: [AudioApplicationDescriptor] = []
  public private(set) var outputs: [AudioOutputDescriptor] = []
  public private(set) var defaultOutputUID: String?
  public private(set) var captureIntent: AudioCaptureIntent = .none
  public internal(set) var knownPermissionDenied = false
  public internal(set) var commandFailure: AudioRouteFailure?
  public internal(set) var applicationObservationFailure: AudioRouteFailure?
  public internal(set) var outputObservationFailure: AudioRouteFailure?
  /// Current app-scoped diagnostics survive teardown and clear only after that app commits a plan.
  public internal(set) var routeFailures: [String: AudioRouteFailure] = [:]
  /// Failed retirement operations whose owners have not acknowledged retirement.
  /// Unlike routeFailures/history, these remain relevant after capture stops or an app disappears.
  public internal(set) var unresolvedRetirementFailures: [AudioRouteKey: AudioRouteFailure] = [:]
  var hasApplications = false
  var hasOutputs = false
  /// O(1) identity lookups for the routing hot paths; rebuilt only when the inventory changes.
  @ObservationIgnored var applicationsByID: [String: AudioApplicationDescriptor] = [:]
  @ObservationIgnored var outputsByUID: [String: AudioOutputDescriptor] = [:]
  /// Last approved routing target this controller evaluated, for passive-snapshot short-circuits.
  @ObservationIgnored var observedRoutingDecision: ControlDefaultOutputRoutingDecision?
  var revision: UInt64 = 1
  var appRevisions: [String: UInt64] = [:]
  var generations: [String: UInt64] = [:]
  var plans: [String: AudioRoutePlan] = [:]
  var owned: [AudioRouteKey: ManagedAudioRoute] = [:]
  var active: [String: [String: AudioRouteKey]] = [:]
  var captureRetryFailures: [String: AudioCaptureRetryFailure] = [:]
  @ObservationIgnored var recoveryTasks: [String: Task<Void, Never>] = [:]
  @ObservationIgnored var exhaustedBindingPlans: [String: AudioRoutePlan] = [:]
  var captureRetryRevision: UInt64 = 0
  var routeRetryRevisions: [String: UInt64] = [:]
  @ObservationIgnored var inFlightPreparations: Set<AudioRouteWorkID> = []
  @ObservationIgnored var pendingReconciliations: [String: Bool] = [:]
  @ObservationIgnored var routingTaskIDs: [String: AudioRouteWorkID] = [:]
  @ObservationIgnored var routingTasks: [String: Task<Void, Never>] = [:]
  @ObservationIgnored var allRoutingTasks: [AudioRouteWorkID: Task<Void, Never>] = [:]
  @ObservationIgnored var updateTasks: [AudioRouteKey: Task<Void, Never>] = [:]
  @ObservationIgnored var retirementTasks: [AudioRouteKey: Task<Void, any Error>] = [:]
  @ObservationIgnored var armWaiters: [AudioRouteKey: CheckedContinuation<Void, any Error>] = [:]
  @ObservationIgnored var retirementWaiters: [AudioRouteKey: CheckedContinuation<Void, any Error>] =
    [:]

  public internal(set) var routeObservations: [AudioRouteKey: AudioRouteObservation] {
    get { observationStore.observations }
    set { observationStore.observations = newValue }
  }

  public var routeDiagnosticRevision: UInt64 { observationStore.diagnosticRevision }

  var peakProjectionRouteVisits: Int {
    get { observationStore.peakProjectionRouteVisits }
    set { observationStore.peakProjectionRouteVisits = newValue }
  }

  public init(
    settings: any AudioControlSettingsStore, runtime: (any AudioRoutingRuntime)?,
    profileLookup: @escaping @MainActor (String) -> AutoEQProfile?,
    readDefaultRoutingDecision: @escaping @MainActor () -> ControlDefaultOutputRoutingDecision,
    deviceCommand: (@MainActor (AudioCommand) throws -> Void)? = nil
  ) {
    settingsStore = settings
    self.runtime = runtime
    planner = RoutePlanner(settingsStore: settings, profileLookup: profileLookup)
    self.readDefaultRoutingDecision = readDefaultRoutingDecision
    self.deviceCommand = deviceCommand
    volumeState = VolumeState(settingsManager: settings)
    if settings.appSettings.explicitUserCaptureEnabled {
      captureIntent = .userInitiated(sessionID: UInt64.random(in: 1...UInt64.max))
    }
  }

  public func peakMeter(for appIdentifier: String) -> AppPeakMeter {
    observationStore.peakMeter(for: appIdentifier)
  }

  public var lastFailure: AudioRouteFailure? {
    commandFailure ?? applicationObservationFailure ?? outputObservationFailure ?? routeFailure
      ?? captureRetryFailure
  }

  public var routeFailure: AudioRouteFailure? {
    routeFailures.keys.min().flatMap { routeFailures[$0] }
  }

  /// A failed acquisition awaiting recovery, not an authorization status.
  /// Another app succeeding does not erase this failure; nil does not imply permission.
  public var captureRetryFailure: AudioRouteFailure? {
    captureRetryFailures.keys.min().flatMap { captureRetryFailures[$0]?.failure }
  }

  public var unavailableAutoEQProfiles: [String: String] {
    _ = revision
    return planner.unavailableAutoEQProfiles(for: outputs)
  }

  public func gain(for identifier: String) -> Float {
    if let app = app(identifier) { return volumeState.getVolume(for: app.processID) }
    return settingsStore.getVolume(for: identifier) ?? settingsStore.appSettings.defaultNewAppVolume
  }

  public func isMuted(for identifier: String) -> Bool {
    if let app = app(identifier) { return volumeState.getMute(for: app.processID) }
    return settingsStore.getMute(for: identifier) ?? false
  }

  public func boost(for identifier: String) -> BoostLevel {
    if let app = app(identifier) { return volumeState.getBoost(for: app.processID) }
    return settingsStore.getBoost(for: identifier) ?? .x1
  }

  /// Explicit choices, including disconnected devices, before any default-output fallback.
  public func selectedDeviceUIDs(for identifier: String) -> Set<String> {
    Set(planner.savedSelection(for: identifier, available: outputsByUID) ?? [])
  }

  public func activeDeviceUIDs(for identifier: String) -> Set<String> {
    Set(
      (active[identifier] ?? [:]).compactMap { uid, key in
        guard let observation = observationStore[key], observation.failure == nil,
          observation.phase == .committed || observation.phase == .firstApplied
        else { return nil }
        return uid
      })
  }

  /// Failure is not a successful empty enumeration. Preserve the last good identities and routes.
  public func observeApplications(_ values: [AudioApplicationDescriptor], failure: String? = nil) {
    if let failure {
      applicationObservationFailure = AudioRouteFailure(
        kind: .unavailable, stage: "applications", message: failure)
      cancelUnverifiedHandoffs()
      return
    }
    guard Set(values.map(\.identifier)).count == values.count,
      values.allSatisfy({ !$0.identifier.isEmpty && $0.processID > 0 })
    else {
      applicationObservationFailure = AudioRouteFailure(
        kind: .unsupported, stage: "applications",
        message: "Invalid canonical application observation.")
      cancelUnverifiedHandoffs()
      return
    }
    let previous = applications
    if hasApplications, values == previous, applicationObservationFailure == nil,
      !routingDecisionChanged()
    {
      return
    }
    observedRoutingDecision = readDefaultRoutingDecision()
    let previousByID = applicationsByID
    applications = values
    applicationsByID = Dictionary(uniqueKeysWithValues: values.map { ($0.identifier, $0) })
    hasApplications = true
    applicationObservationFailure = nil
    volumeState.cleanup(keeping: Set(values.map(\.processID)))
    for value in values {
      let prior = previousByID[value.identifier]
      if value.isRunning, prior?.isRunning == false {
        exhaustedBindingPlans[value.identifier] = nil
      }
      if prior?.processID != value.processID || prior?.processRevision != value.processRevision {
        volumeState.removeVolume(for: value.processID)
        restore(value)
      }
    }
    for vanished in previous where applicationsByID[vanished.identifier] == nil {
      stopRoutes(for: vanished.identifier, cancelPending: false)
    }
    reconcileAll()
  }

  public func observeOutputs(
    _ values: [AudioOutputDescriptor], defaultUID: String?, failure: String? = nil
  ) {
    if let failure {
      outputObservationFailure = AudioRouteFailure(
        kind: .unavailable, stage: "outputs", message: failure)
      cancelUnverifiedHandoffs()
      return
    }
    guard Set(values.map(\.uid)).count == values.count,
      values.allSatisfy({
        !$0.uid.isEmpty && $0.processingGain.isFinite && (0...1).contains($0.processingGain)
          && ($0.volume == nil || ($0.volume!.isFinite && (0...1).contains($0.volume!)))
      })
    else {
      outputObservationFailure = AudioRouteFailure(
        kind: .unsupported, stage: "outputs", message: "Invalid output observation.")
      cancelUnverifiedHandoffs()
      return
    }
    if hasOutputs, outputs == values, defaultOutputUID == defaultUID,
      outputObservationFailure == nil, !routingDecisionChanged()
    {
      return
    }
    observedRoutingDecision = readDefaultRoutingDecision()
    outputs = values
    outputsByUID = Dictionary(uniqueKeysWithValues: values.map { ($0.uid, $0) })
    defaultOutputUID = defaultUID
    hasOutputs = true
    outputObservationFailure = nil
    changed(applications.map(\.identifier))
  }

  public func perform(_ command: AudioCommand) {
    commandFailure = nil
    do {
      switch command {
      case .setGain(let identifier, let value):
        try setGain(value, identifier: identifier, unmute: false)
      case .editGain(let identifier, let value):
        try setGain(value, identifier: identifier, unmute: true)
      case .setMuted(let identifier, let muted): setMute(muted, identifier: identifier)
      case .toggleMuted(let identifier): setMute(!isMuted(for: identifier), identifier: identifier)
      case .setBoost(let identifier, let value):
        if let app = app(identifier) {
          volumeState.setBoost(for: app.processID, to: value, identifier: identifier)
        } else {
          settingsStore.setBoost(for: identifier, to: value)
        }
        changed([identifier])
      case .setEQ(let identifier, let settings):
        settingsStore.setEQSettings(settings, for: identifier)
        changed([identifier])
      case .followDefault(let identifier):
        settingsStore.setFollowDefault(for: identifier)
        changed([identifier], explicitRetry: true)
      case .setRoute(let identifier, let mode, let uids):
        let selected = planner.selection(uids, mode: mode, available: outputsByUID)
        settingsStore.setDeviceSelectionMode(for: identifier, to: mode)
        if let first = selected.first {
          settingsStore.setSelectedDeviceUIDs(for: identifier, to: Set(selected))
          settingsStore.setDeviceRouting(for: identifier, deviceUID: first)
        } else {
          settingsStore.setFollowDefault(for: identifier)
        }
        if let app = app(identifier) { restore(app) }
        changed([identifier], explicitRetry: true)
      case .setPinned(let identifier, let pinned):
        let current = app(identifier)
        try settingsStore.setAppPinned(
          identifier, pinned: pinned, displayName: current?.displayName, bundleID: current?.bundleID
        )
      case .setIgnored(let identifier, let ignored):
        let current = app(identifier)
        try settingsStore.setAppIgnored(
          identifier, ignored: ignored, displayName: current?.displayName,
          bundleID: current?.bundleID)
        if let current {
          volumeState.removeVolume(for: current.processID)
          restore(current)
        }
        changed([identifier])
      case .stepVolume(let identifier, let isUp, let shift):
        var keyPlanner = VolumeKeyPlanner()
        if let change = keyPlanner.plan(
          event: isUp ? .volumeUp(isRepeat: false) : .volumeDown(isRepeat: false), tier: .software,
          currentGain: gain(for: identifier), currentMute: isMuted(for: identifier),
          step: settingsStore.appSettings.volumeHotkeyStep, nowNanoseconds: 0,
          stepMultiplier: shift ? 2 : 1)
        {
          if let value = change.gain { try setGain(value, identifier: identifier, unmute: false) }
          if let muted = change.mute { setMute(muted, identifier: identifier) }
        }
      case .stepSlider(let identifier, let delta):
        guard try isActiveURLTarget(identifier) else { return }
        guard delta.isFinite else { throw invalidCommand("The slider delta must be finite.") }
        try setGain(
          VolumeMapping.sliderToGain(
            max(0, min(1, VolumeMapping.gainToSlider(gain(for: identifier)) + Double(delta)))),
          identifier: identifier, unmute: false)
      case .setOutputDevice(let identifier, let uid):
        guard try isActiveURLTarget(identifier) else { return }
        perform(.setRoute(identifier: identifier, mode: .single, uids: [uid]))
      case .resetGainAndMute(let identifier):
        if let identifier {
          try setGain(1, identifier: identifier, unmute: true)
        } else {
          if let applicationObservationFailure { throw applicationObservationFailure }
          for application in applications where application.isRunning {
            try setGain(1, identifier: application.identifier, unmute: true)
          }
        }
      case .resetAllSettings:
        suspend()
        settingsStore.resetAllSettings()
        volumeState.cleanup(keeping: [])
        for application in applications { restore(application) }
        revision &+= 1
      case .updateAppSettings(let settings):
        guard (0...1).contains(settings.defaultNewAppVolume) else {
          throw invalidCommand("Default app gain must be finite and within 0...1.")
        }
        let oldWish = settingsStore.appSettings.explicitUserCaptureEnabled
        settingsStore.updateAppSettings(settings)
        if oldWish != settings.explicitUserCaptureEnabled {
          if settings.explicitUserCaptureEnabled { resume() } else { suspend() }
        }
        changed(applications.map(\.identifier))
      case .setAutoEQSelection(let uid, let selection):
        settingsStore.setAutoEQSelection(for: uid, to: selection)
        changed(applications.map(\.identifier))
      case .setAutoEQPreampEnabled(let enabled):
        settingsStore.autoEQPreampEnabled = enabled
        changed(applications.map(\.identifier))
      case .setAutoEQFavorite(let profileID, let favorite):
        settingsStore.setAutoEQFavorite(profileID: profileID, favorite: favorite)
      case .profileAvailabilityChanged:
        changed(applications.map(\.identifier))
      case .requestCaptureStart:
        captureRetryRevision &+= 1
        captureRetryFailures.removeAll()
        var settings = settingsStore.appSettings
        settings.explicitUserCaptureEnabled = true
        settingsStore.updateAppSettings(settings)
        if captureIntent == .none || knownPermissionDenied {
          knownPermissionDenied = false
          captureIntent = .userInitiated(sessionID: UInt64.random(in: 1...UInt64.max))
        }
        runtime?.requestCleanupRetry()
        retryFailedRetirements()
        reconcileAll(force: true, explicitRetry: true)
      case .stopCapture:
        var settings = settingsStore.appSettings
        settings.explicitUserCaptureEnabled = false
        settingsStore.updateAppSettings(settings)
        suspend()
      default:
        guard let deviceCommand else {
          throw AudioRouteFailure(
            kind: .unavailable, stage: "device-command",
            message: "The device command backend is unavailable.")
        }
        try deviceCommand(command)
        if case .setDefaultDevice(.output, _) = command {
          changed(
            applications.map(\.identifier).filter { settingsStore.isFollowingDefault(for: $0) },
            explicitRetry: true)
        }
      }
    } catch { commandFailure = .wrapping(error, stage: "command") }
  }

  /// Internal lifecycle stop, unlike the explicit user command, preserves the durable wish.
  public func suspend() {
    captureIntent = .none
    for identifier in Set(applications.map(\.identifier)).union(owned.keys.map(\.appIdentifier)) {
      stopRoutes(for: identifier)
    }
  }

  public func resume() {
    guard settingsStore.appSettings.explicitUserCaptureEnabled, !knownPermissionDenied else {
      return
    }
    if captureIntent == .none {
      captureIntent = .userInitiated(sessionID: UInt64.random(in: 1...UInt64.max))
    }
    reconcileAll()
  }

  /// Includes coalesced routing work; an idle replacement still waits for its armed callback.
  public func waitForCurrentWork() async {
    while !allRoutingTasks.isEmpty {
      for task in Array(allRoutingTasks.values) { await task.value }
    }
    for task in Array(updateTasks.values) { await task.value }
  }

  public func shutdown() async {
    suspend()
    await waitForCurrentWork()
    for (key, task) in Array(retirementTasks) {
      do { try await task.value } catch {
        routeFailures[key.appIdentifier] = .wrapping(error, stage: "retire")
      }
    }
  }

  /// Idle descriptors stay resident for routing. Active-only URL commands require live playback.
  private func isActiveURLTarget(_ identifier: String) throws -> Bool {
    if let applicationObservationFailure { throw applicationObservationFailure }
    return app(identifier)?.isRunning == true
  }

  func app(_ identifier: String) -> AudioApplicationDescriptor? {
    applicationsByID[identifier]
  }
  func restore(_ app: AudioApplicationDescriptor) {
    volumeState.restoreSavedState(for: app.processID, identifier: app.identifier)
  }
  func setGain(_ value: Float, identifier: String, unmute: Bool) throws {
    guard !identifier.isEmpty, value.isFinite, (0...1).contains(value) else {
      throw invalidCommand("App gain must be finite and within 0...1.")
    }
    let current = app(identifier)
    if let current {
      volumeState.setVolume(for: current.processID, to: value, identifier: identifier)
    } else {
      settingsStore.setVolume(for: identifier, to: value)
    }
    if unmute {
      if let current {
        if volumeState.getMute(for: current.processID) {
          volumeState.setMute(for: current.processID, to: false, identifier: identifier)
        }
      } else {
        settingsStore.setMute(for: identifier, to: false)
      }
    }
    changed([identifier])
  }
  func setMute(_ value: Bool, identifier: String) {
    if let app = app(identifier) {
      volumeState.setMute(for: app.processID, to: value, identifier: identifier)
    } else {
      settingsStore.setMute(for: identifier, to: value)
    }
    changed([identifier])
  }
  func invalidCommand(_ message: String) -> AudioRouteFailure {
    AudioRouteFailure(kind: .unsupported, stage: "command", message: message)
  }
}

@MainActor
final class AudioRetirementAttempt {
  let priorFailure: AudioRouteFailure?
  var failure: AudioRouteFailure?
  var isFinished = false

  init(priorFailure: AudioRouteFailure?, cleanupFailure: AudioRouteFailure?) {
    self.priorFailure = priorFailure
    self.failure = cleanupFailure
  }
}

@MainActor
final class ManagedAudioRoute {
  let handle: any PreparedAudioRoute
  let key: AudioRouteKey
  let processRevision: UInt64
  let sessionID: UInt64
  var output: AudioOutputDescriptor
  // Admission never reopens after Control has begun closing this owner.
  var isClosing = false
  var retirementAttempt: AudioRetirementAttempt?
  func cancel() {
    guard !isClosing else { return }
    isClosing = true
    handle.cancel()
  }
  init(
    handle: any PreparedAudioRoute, processRevision: UInt64, sessionID: UInt64,
    output: AudioOutputDescriptor
  ) {
    self.handle = handle
    key = handle.key
    self.processRevision = processRevision
    self.sessionID = sessionID
    self.output = output
  }
}
