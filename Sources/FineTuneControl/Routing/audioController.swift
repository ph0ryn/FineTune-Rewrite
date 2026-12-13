import FineTuneDomain
import Observation

/// One synchronous desired-state entry point; only the separately owned native effects await.
@Observable @MainActor
public final class AudioController: AudioCommandHandling {
  let settingsStore: any AudioControlSettingsStore
  let runtime: (any AudioRoutingRuntime)?
  let profileLookup: @MainActor (String) -> AutoEQProfile?
  let readDefaultRoutingDecision: @MainActor () -> ControlDefaultOutputRoutingDecision
  let deviceCommand: (@MainActor (AudioCommand) throws -> Void)?
  public let volumeState: VolumeState
  public private(set) var applications: [AudioApplicationDescriptor] = []
  public private(set) var outputs: [AudioOutputDescriptor] = []
  public private(set) var defaultOutputUID: String?
  public private(set) var captureIntent: AudioCaptureIntent = .none
  public internal(set) var knownPermissionDenied = false
  @ObservationIgnored private var routeObservationStorage: [AudioRouteKey: AudioRouteObservation] =
    [:]
  /// Whole-dictionary storage exists for wholesale projections; production mutates one key so the
  /// dictionary keeps copy-on-write eligibility instead of snapshotting it on every meter tick.
  @ObservationIgnored public internal(set) var routeObservations:
    [AudioRouteKey: AudioRouteObservation]
  {
    get { routeObservationStorage }
    set { replaceRouteObservations(with: newValue) }
  }
  /// Meter updates are intentionally separate from route lifecycle/failure diagnostics.
  public private(set) var routePeakLevels: [AudioRouteKey: Float] = [:]
  public private(set) var routeDiagnosticRevision: UInt64 = 0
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
  /// Per-app meters stay outside the controller's observation graph: one app's 50 Hz peak change
  /// must not invalidate any other app's reader.
  @ObservationIgnored private var peakMeters: [String: AppPeakMeter] = [:]
  /// Newest-generation active peaks per app, so retired history is never rescanned.
  @ObservationIgnored private var peakProjections: [String: AppPeakProjection] = [:]
  /// Test instrumentation: route observations visited by the peak projection, proving the
  /// retired-history cost stays out of the hot path.
  @ObservationIgnored var peakProjectionRouteVisits = 0

  /// The only peaks a meter may publish: the newest generation seen for one app.
  /// A reference box keeps the 50 Hz update in place instead of copying a dictionary per tick.
  final class AppPeakProjection {
    var generation: UInt64
    var peaks: [AudioRouteKey: Float] = [:]

    init(generation: UInt64) { self.generation = generation }

    var peak: Float? { peaks.values.max() }
  }

  public init(
    settings: any AudioControlSettingsStore, runtime: (any AudioRoutingRuntime)?,
    profileLookup: @escaping @MainActor (String) -> AutoEQProfile?,
    readDefaultRoutingDecision: @escaping @MainActor () -> ControlDefaultOutputRoutingDecision,
    deviceCommand: (@MainActor (AudioCommand) throws -> Void)? = nil
  ) {
    settingsStore = settings
    self.runtime = runtime
    self.profileLookup = profileLookup
    self.readDefaultRoutingDecision = readDefaultRoutingDecision
    self.deviceCommand = deviceCommand
    volumeState = VolumeState(settingsManager: settings)
    if settings.appSettings.explicitUserCaptureEnabled {
      captureIntent = .userInitiated(sessionID: UInt64.random(in: 1...UInt64.max))
    }
  }

  /// Bound total retained retired diagnostics across long sessions with many ephemeral apps.
  private static let maxRetiredRouteObservations = 64

  /// One touched route: keep the dictionary copy-on-write buffer and re-project only this key.
  func setRouteObservation(_ observation: AudioRouteObservation, for key: AudioRouteKey) {
    let prior = routeObservationStorage[key]
    guard prior != observation else { return }
    routeObservationStorage[key] = observation
    if project(observation, previous: prior) { routeDiagnosticRevision &+= 1 }
    applyPeakProjection(observation)
  }

  /// Removes superseded retired observations in place without touching the active peak hot path.
  func pruneRetiredRouteObservations(for identifier: String, preserving keptKey: AudioRouteKey?) {
    var latestRetiredGeneration: UInt64?
    var latestRetiredFailureGeneration: UInt64?
    var latestRetiredCleanupFailureGeneration: UInt64?
    var activeCommittedGeneration: UInt64?
    for (key, observation) in routeObservationStorage where key.appIdentifier == identifier {
      if observation.phase == .retired, owned[key] == nil {
        latestRetiredGeneration = max(latestRetiredGeneration ?? 0, key.generation)
        if observation.cleanupFailure != nil {
          latestRetiredCleanupFailureGeneration = max(
            latestRetiredCleanupFailureGeneration ?? 0, key.generation)
        } else if observation.failure != nil {
          latestRetiredFailureGeneration = max(latestRetiredFailureGeneration ?? 0, key.generation)
        }
      } else if observation.phase == .committed || observation.phase == .firstApplied,
        observation.failure == nil, observation.cleanupFailure == nil
      {
        activeCommittedGeneration = max(activeCommittedGeneration ?? 0, key.generation)
      }
    }
    var toRemove: [AudioRouteKey] = []
    for (key, observation) in routeObservationStorage
    where key.appIdentifier == identifier && observation.phase == .retired && owned[key] == nil
      && key != keptKey
    {
      if observation.cleanupFailure != nil {
        if let latest = latestRetiredCleanupFailureGeneration, key.generation < latest {
          toRemove.append(key)
        }
      } else if observation.failure != nil {
        if let latest = latestRetiredFailureGeneration, key.generation < latest {
          toRemove.append(key)
        }
      } else if let latest = latestRetiredGeneration, key.generation < latest {
        toRemove.append(key)
      } else if let committed = activeCommittedGeneration, key.generation < committed {
        toRemove.append(key)
      }
    }
    removeRetiredObservations(toRemove)

    var retiredCandidates: [(key: AudioRouteKey, observation: AudioRouteObservation)] = []
    var totalRetired = 0
    for (key, observation) in routeObservationStorage
    where observation.phase == .retired && owned[key] == nil {
      totalRetired += 1
      if key != keptKey { retiredCandidates.append((key, observation)) }
    }
    guard totalRetired > Self.maxRetiredRouteObservations else { return }
    retiredCandidates.sort { lhs, rhs in
      let lhsVanished =
        applicationsByID[lhs.key.appIdentifier] == nil
        && routeFailures[lhs.key.appIdentifier] == nil
      let rhsVanished =
        applicationsByID[rhs.key.appIdentifier] == nil
        && routeFailures[rhs.key.appIdentifier] == nil
      if lhsVanished != rhsVanished { return lhsVanished }
      let lhsClean = lhs.observation.failure == nil && lhs.observation.cleanupFailure == nil
      let rhsClean = rhs.observation.failure == nil && rhs.observation.cleanupFailure == nil
      if lhsClean != rhsClean { return lhsClean }
      if lhs.key.generation != rhs.key.generation { return lhs.key.generation < rhs.key.generation }
      if lhs.key.appIdentifier != rhs.key.appIdentifier {
        return lhs.key.appIdentifier < rhs.key.appIdentifier
      }
      return lhs.key.deviceUID < rhs.key.deviceUID
    }
    let excess = totalRetired - Self.maxRetiredRouteObservations
    removeRetiredObservations(retiredCandidates.prefix(excess).map(\.key))
  }

  private func removeRetiredObservations(_ keys: [AudioRouteKey]) {
    guard !keys.isEmpty else { return }
    var touchedApps: Set<String> = []
    for key in keys {
      routeObservationStorage.removeValue(forKey: key)
      if routePeakLevels[key] != nil { routePeakLevels[key] = nil }
      if let projection = peakProjections[key.appIdentifier] {
        projection.peaks.removeValue(forKey: key)
        touchedApps.insert(key.appIdentifier)
      }
    }
    for appIdentifier in touchedApps
    where applicationsByID[appIdentifier] == nil
      && !routeObservationStorage.keys.contains(where: { $0.appIdentifier == appIdentifier })
    {
      peakProjections.removeValue(forKey: appIdentifier)
    }
  }

  /// Wholesale replacement supports projections and tests; production routes mutate one key.
  private func replaceRouteObservations(
    with values: [AudioRouteKey: AudioRouteObservation]
  ) {
    let previous = routeObservationStorage
    routeObservationStorage = values
    var diagnosticsChanged = false
    for key in previous.keys where values[key] == nil {
      if routePeakLevels[key] != nil { routePeakLevels[key] = nil }
      diagnosticsChanged = true
    }
    for (key, observation) in values where previous[key] != observation {
      diagnosticsChanged = project(observation, previous: previous[key]) || diagnosticsChanged
    }
    if diagnosticsChanged { routeDiagnosticRevision &+= 1 }
    rebuildPeakProjections()
  }

  /// The isolated newest-generation meter for one app. Reading `peakLevel` subscribes only to
  /// that app; nil means no healthy first-applied route and zero means measured silence.
  public func peakMeter(for appIdentifier: String) -> AppPeakMeter {
    if let meter = peakMeters[appIdentifier] { return meter }
    let meter = AppPeakMeter()
    peakMeters[appIdentifier] = meter
    meter.publish(peakProjections[appIdentifier]?.peak)
    return meter
  }

  /// One observation plus its derived meter in O(active routes for that app), independent of how
  /// much retired diagnostic history the app keeps.
  private func applyPeakProjection(_ observation: AudioRouteObservation) {
    let appIdentifier = observation.key.appIdentifier
    let generation = observation.key.generation
    let projection: AppPeakProjection
    if let existing = peakProjections[appIdentifier] {
      // A newer generation replaces the whole projection; an older one cannot affect the maximum.
      guard generation >= existing.generation else { return }
      if generation > existing.generation {
        existing.generation = generation
        existing.peaks.removeAll(keepingCapacity: true)
      }
      projection = existing
    } else {
      projection = AppPeakProjection(generation: generation)
      peakProjections[appIdentifier] = projection
    }
    projection.peaks[observation.key] = Self.projectedPeak(observation)
    peakProjectionRouteVisits += projection.peaks.count
    // A background app has no visible meter, so it never pays for the aggregate maximum.
    if let meter = peakMeters[appIdentifier] { meter.publish(projection.peak) }
  }

  /// Wholesale assignment (projections and tests) may remove the newest generation, so the
  /// per-app projections are rebuilt from the complete value instead of guessed per key.
  private func rebuildPeakProjections() {
    peakProjectionRouteVisits += routeObservationStorage.count
    var next: [String: AppPeakProjection] = [:]
    for (key, observation) in routeObservationStorage {
      let projection: AppPeakProjection
      if let existing = next[key.appIdentifier] {
        if key.generation > existing.generation {
          existing.generation = key.generation
          existing.peaks.removeAll(keepingCapacity: true)
        }
        projection = existing
      } else {
        projection = AppPeakProjection(generation: key.generation)
        next[key.appIdentifier] = projection
      }
      if key.generation == projection.generation {
        projection.peaks[key] = Self.projectedPeak(observation)
      }
    }
    peakProjections = next
    for (appIdentifier, meter) in peakMeters {
      meter.publish(next[appIdentifier]?.peak)
    }
  }

  /// RootPresentation.peakLevel's route-derived predicate, without the App-owned health gates.
  private static func projectedPeak(_ observation: AudioRouteObservation) -> Float? {
    guard observation.phase == .firstApplied, observation.failure == nil,
      observation.cleanupFailure == nil, let peak = observation.peakLevel, peak.isFinite, peak >= 0
    else { return nil }
    return peak
  }

  /// Projects one observation and reports whether its lifecycle diagnostics changed. The caller
  /// owns the revision bump, so a wholesale assignment invalidates observers once, not once per key.
  @discardableResult
  private func project(
    _ observation: AudioRouteObservation, previous: AudioRouteObservation?
  ) -> Bool {
    let projectedPeak = observation.phase == .retired ? nil : observation.peakLevel
    if routePeakLevels[observation.key] != projectedPeak {
      routePeakLevels[observation.key] = projectedPeak
    }
    return !Self.sameRouteDiagnostics(previous, observation)
  }

  private static func sameRouteDiagnostics(
    _ lhs: AudioRouteObservation?, _ rhs: AudioRouteObservation
  ) -> Bool {
    guard let lhs else { return false }
    return lhs.key == rhs.key && lhs.phase == rhs.phase
      && lhs.acceptedRevision == rhs.acceptedRevision
      && lhs.appliedRevision == rhs.appliedRevision
      && lhs.failure == rhs.failure && lhs.cleanupFailure == rhs.cleanupFailure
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
    return Dictionary(
      uniqueKeysWithValues: outputs.compactMap { output in
        guard output.supportsAutoEQ,
          let selection = settingsStore.getAutoEQSelection(for: output.uid), selection.isEnabled,
          profileLookup(selection.profileID) == nil
        else { return nil }
        return (output.uid, selection.profileID)
      })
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

  public func activeDeviceUIDs(for identifier: String) -> Set<String> {
    Set(
      (active[identifier] ?? [:]).compactMap { uid, key in
        guard let observation = routeObservations[key], observation.failure == nil,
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
      return
    }
    guard Set(values.map(\.identifier)).count == values.count,
      values.allSatisfy({ !$0.identifier.isEmpty && $0.processID > 0 })
    else {
      applicationObservationFailure = AudioRouteFailure(
        kind: .unsupported, stage: "applications",
        message: "Invalid canonical application observation.")
      return
    }
    let previous = applications
    // An identical observation cannot change state; a cleared failure or a changed approved
    // routing target still needs the reconciliation that observation notifications provide.
    if hasApplications, values == previous, applicationObservationFailure == nil,
      !routingDecisionChanged()
    {
      return
    }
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
      return
    }
    // An identical observation cannot change state; a cleared failure or a changed approved
    // routing target still needs the reconciliation that observation notifications provide.
    if hasOutputs, outputs == values, defaultOutputUID == defaultUID,
      outputObservationFailure == nil, !routingDecisionChanged()
    {
      return
    }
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
        settingsStore.setDeviceSelectionMode(for: identifier, to: mode)
        settingsStore.setSelectedDeviceUIDs(for: identifier, to: uids)
        if let first = orderedUIDs(uids).first {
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
        var planner = VolumeKeyPlanner()
        if let change = planner.plan(
          event: isUp ? .volumeUp(isRepeat: false) : .volumeDown(isRepeat: false), tier: .software,
          currentGain: gain(for: identifier), currentMute: isMuted(for: identifier),
          step: settingsStore.appSettings.volumeHotkeyStep, nowNanoseconds: 0,
          stepMultiplier: shift ? 2 : 1)
        {
          if let value = change.gain { try setGain(value, identifier: identifier, unmute: false) }
          if let muted = change.mute { setMute(muted, identifier: identifier) }
        }
      case .stepSlider(let identifier, let delta):
        guard app(identifier) != nil else { return }
        guard delta.isFinite else { throw invalidCommand("The slider delta must be finite.") }
        try setGain(
          VolumeMapping.sliderToGain(
            max(0, min(1, VolumeMapping.gainToSlider(gain(for: identifier)) + Double(delta)))),
          identifier: identifier, unmute: false)
      case .setOutputDevice(let identifier, let uid):
        guard app(identifier) != nil else { return }
        perform(.setRoute(identifier: identifier, mode: .single, uids: [uid]))
      case .resetGainAndMute(let identifier):
        for id in identifier.map({ [$0] }) ?? applications.map(\.identifier) {
          try setGain(1, identifier: id, unmute: true)
        }
      case .resetAllSettings:
        suspend()
        settingsStore.resetAllSettings()
        volumeState.cleanup(keeping: [])
        for application in applications { restore(application) }
        revision &+= 1
      case .updateAppSettings(let settings):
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
        // An explicit retry must also rebuild routes that still look healthy locally: a stale
        // owner can keep its committed observation while the OS side is broken. Forcing every
        // app mirrors a device switch, which only recovers because the UID changes.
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
          // A successful user selection is an explicit retry only for following apps.
          // The device policy supplies the approved UID before its OS observation arrives.
          changed(
            applications.map(\.identifier).filter { settingsStore.isFollowingDefault(for: $0) },
            explicitRetry: true)
        }
      }
    } catch { commandFailure = failure(error, stage: "command") }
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
    // Superseded preparation remains owned too: a late return must retire before shutdown finishes.
    await waitForCurrentWork()
    for (key, task) in Array(retirementTasks) {
      do { try await task.value } catch {
        routeFailures[key.appIdentifier] = failure(error, stage: "retire")
      }
    }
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
  func orderedUIDs(_ values: Set<String>) -> [String] {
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
  func invalidCommand(_ message: String) -> AudioRouteFailure {
    AudioRouteFailure(kind: .unsupported, stage: "command", message: message)
  }
  func failure(_ error: any Error, stage: String) -> AudioRouteFailure {
    error as? AudioRouteFailure
      ?? AudioRouteFailure(stage: stage, message: String(describing: error))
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
    // A late start/commit may finish after retirement installed its progress monitor. Repeating
    // admission cancellation would stop that monitor and strand a PENDING native retirement.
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
