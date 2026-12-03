import AppKit
import FineTuneControl
import FineTuneDomain
import FineTunePlatform
import Observation

/// Read-through UI projection over Root's actual owners; no service lifecycle or audio state lives here.
@MainActor @Observable
final class RootPresentation {
  private let graph: ApplicationGraph
  private let devices: DeviceControlModel
  private let native: NativeAudioRoutingRuntime
  private let accessibility: any AccessibilityTrustProviding
  private let mediaKeyStatus: MediaKeyStatus
  private let lifecycle: LifecycleCoordinator
  private let hasCaptureUsageDescription: Bool
  private let applicationIcon: (String?) -> NSImage?
  var applicationActivationFailure: String?
  private var revision: UInt64 = 0

  init(
    graph: ApplicationGraph, devices: DeviceControlModel, native: NativeAudioRoutingRuntime,
    accessibility: any AccessibilityTrustProviding, mediaKeyStatus: MediaKeyStatus,
    lifecycle: LifecycleCoordinator, hasCaptureUsageDescription: Bool,
    applicationIcon: @escaping (String?) -> NSImage?
  ) {
    self.graph = graph
    self.devices = devices
    self.native = native
    self.accessibility = accessibility
    self.mediaKeyStatus = mediaKeyStatus
    self.lifecycle = lifecycle
    self.hasCaptureUsageDescription = hasCaptureUsageDescription
    self.applicationIcon = applicationIcon
  }

  /// Root calls this after a non-Observable diagnostic changes; snapshots still read the real owner.
  func invalidate() { revision &+= 1 }

  func mixerSnapshot(includePeakLevels: Bool = true) -> MixerSnapshot {
    _ = revision
    let apps = applications(includePeakLevels: includePeakLevels)
    let visibleAppIDs = Set(apps.filter { !$0.isIgnored && ($0.isActive || $0.isPinned) }.map(\.id))
    let notice = captureNotice
    return MixerSnapshot(
      apps: apps, outputDevices: devices.outputDevices, inputDevices: devices.inputDevices,
      settings: graph.settings.appSettings, userPresets: graph.settings.getUserPresets(),
      error: error(
        excluding: notice?.message, excludingAppIDs: visibleAppIDs, includePermissionFailure: false),
      backend: devices.backend, captureNotice: notice)
  }

  func settingsSnapshot() -> SettingsSnapshot {
    _ = revision
    return SettingsSnapshot(
      settings: graph.settings.appSettings, isAccessibilityTrusted: accessibility.isTrusted,
      isMediaKeyOffline: mediaKeyStatus.isOffline, error: error(excluding: nil),
      device: devices.backend)
  }

  var deviceActions: MixerDeviceActions {
    let controller = graph.controller
    return MixerDeviceActions(
      setDefault: { controller.perform(.setDefaultDevice(scope: $0.commandScope, uid: $1)) },
      setVolume: { controller.perform(.setDeviceGain(scope: $0.commandScope, uid: $1, gain: $2)) },
      setMute: { controller.perform(.setDeviceMuted(scope: $0.commandScope, uid: $1, muted: $2)) },
      setHidden: {
        controller.perform(.setDeviceHidden(scope: $0.commandScope, uid: $1, hidden: $2))
      },
      setPriority: {
        controller.perform(.setDevicePriority(scope: $0.commandScope, connectedUIDs: $1))
      },
      setIcon: { controller.perform(.setDeviceIcon(uid: $0, symbol: $1)) },
      setVolumeOverride: { controller.perform(.setDeviceVolumeOverride(uid: $0, tier: $1)) },
      stepVolume: {
        controller.perform(.stepDeviceVolume(scope: $0.commandScope, uid: $1, isUp: $2, shift: $3))
      })
  }

  private func applications(includePeakLevels: Bool) -> [MixerAppPresentation] {
    var rows = graph.engine.apps.map { app in
      application(
        rowID: app.instanceIdentifier, persistenceIdentifier: app.persistenceIdentifier,
        name: app.name, icon: app.icon, isActive: true,
        includePeakLevels: includePeakLevels)
    }
    // One inactive row per saved identity: every live instance already owns its own row above.
    var includedPersistenceIDs = Set(rows.map(\.persistenceIdentifier))
    for info in graph.settings.getPinnedAppInfo() + graph.settings.getIgnoredAppInfo()
    where includedPersistenceIDs.insert(info.persistenceIdentifier).inserted {
      rows.append(
        application(
          rowID: info.persistenceIdentifier, persistenceIdentifier: info.persistenceIdentifier,
          name: info.displayName, icon: applicationIcon(info.bundleID), isActive: false,
          includePeakLevels: includePeakLevels
        ))
    }
    // Presentation has no alternate app-order policy: stable display name, then live row identity.
    return rows.sorted { $0.name == $1.name ? $0.id < $1.id : $0.name < $1.name }
  }

  private func application(
    rowID: String, persistenceIdentifier: String, name: String, icon: NSImage?, isActive: Bool,
    includePeakLevels: Bool
  ) -> MixerAppPresentation {
    let settings = graph.settings
    let controller = graph.controller
    let savedUID = settings.getDeviceRouting(for: persistenceIdentifier)
    let selected =
      settings.getSelectedDeviceUIDs(for: persistenceIdentifier)
      ?? Set(savedUID.map { [$0] } ?? [])
    return MixerAppPresentation(
      id: rowID, persistenceIdentifier: persistenceIdentifier, name: name, icon: icon,
      isActive: isActive,
      // Runtime gain/mute/boost belong to one live process owner; an inactive row has only prefs.
      gain: isActive
        ? controller.gain(forInstance: rowID) : controller.gain(for: persistenceIdentifier),
      isMuted: isActive
        ? controller.isMuted(forInstance: rowID) : controller.isMuted(for: persistenceIdentifier),
      boost: isActive
        ? controller.boost(forInstance: rowID) : controller.boost(for: persistenceIdentifier),
      selectionMode: settings.getDeviceSelectionMode(for: persistenceIdentifier) ?? .single,
      isFollowingDefault: settings.isFollowingDefault(for: persistenceIdentifier),
      selectedDeviceUIDs: selected,
      eqSettings: settings.getEQSettings(for: persistenceIdentifier),
      isPinned: settings.isPinned(persistenceIdentifier),
      isIgnored: settings.isIgnored(persistenceIdentifier),
      // Routes, diagnostics, and meters are keyed by the live row identity.
      routeStatus: routeStatus(for: rowID),
      peakLevel: includePeakLevels ? peakLevel(for: rowID, isActive: isActive) : nil)
  }

  /// Reads one live instance only; an inactive row identity has no route telemetry.
  func peakLevel(for rowID: String, isActive: Bool) -> Float? {
    let controller = graph.controller
    let peakLevels = controller.routePeakLevels
    _ = controller.routeDiagnosticRevision
    guard isActive, graph.processes.observation.health == .healthy,
      graph.devices.observation.health == .healthy,
      controller.applicationObservationFailure == nil, controller.outputObservationFailure == nil
    else { return nil }
    let routes = controller.routeObservations.values.filter { $0.key.appIdentifier == rowID }
    guard let generation = routes.map(\.key.generation).max() else { return nil }
    return routes.compactMap { route -> Float? in
      guard route.key.generation == generation, route.phase == .firstApplied,
        route.failure == nil, route.cleanupFailure == nil,
        let peak = peakLevels[route.key], peak.isFinite, peak >= 0
      else { return nil }
      return peak
    }.max()
  }

  private func routeStatus(for rowID: String) -> String? {
    let messages = routeMessages(for: rowID, includePermissionFailure: false)
    return messages.isEmpty ? nil : messages.joined(separator: "\n")
  }

  private func isRouteRequested(for rowID: String) -> Bool {
    guard graph.controller.captureIntent != .none else { return false }
    guard let app = graph.controller.applications.first(where: { $0.id == rowID }) else {
      return false
    }
    return app.isRunning && !graph.settings.isIgnored(app.identifier)
  }

  private func routeMessages(for rowID: String, includePermissionFailure: Bool = true)
    -> [String]
  {
    let controller = graph.controller
    let observations = controller.routeObservations.values.filter {
      $0.key.appIdentifier == rowID
    }
    let permissionIsShared =
      controller.knownPermissionDenied
      && controller.routeFailures[rowID]?.kind == .permissionDenied
    var messages =
      includePermissionFailure || !permissionIsShared
      ? [currentFailureMessage(for: rowID)].compactMap { $0 } : []
    // Only an actual retirement acknowledgement resolves cleanup debt. A newer prepared or
    // committed route cannot release another owner's resources; retired diagnostics remain history.
    messages += observations.filter { $0.phase != .retired }
      .sorted { ($0.key.deviceUID, $0.key.generation) < ($1.key.deviceUID, $1.key.generation) }
      .compactMap { $0.cleanupFailure.map { failureMessage($0, isCleanup: true) } }
    messages += controller.unresolvedRetirementFailures
      .filter { $0.key.appIdentifier == rowID }
      .sorted { ($0.key.deviceUID, $0.key.generation) < ($1.key.deviceUID, $1.key.generation) }
      .map { failureMessage($0.value, isCleanup: true) }
    let generation = observations.map(\.key.generation).max()
    if isRouteRequested(for: rowID), messages.isEmpty,
      observations.contains(where: {
        $0.key.generation == generation && $0.phase == .failed
          && $0.failure == nil && $0.cleanupFailure == nil
      })
    {
      messages.append("Audio routing failed.")
    }
    var included: Set<String> = []
    return messages.filter { included.insert($0).inserted }
  }

  private func currentFailureMessage(for rowID: String) -> String? {
    let controller = graph.controller
    guard isRouteRequested(for: rowID), let failure = controller.routeFailures[rowID]
    else { return nil }
    let observations = controller.routeObservations.values.filter {
      $0.key.appIdentifier == rowID
    }
    let cleanupOnly =
      controller.unresolvedRetirementFailures.contains {
        $0.key.appIdentifier == rowID && $0.value == failure
      }
      || (!observations.contains { $0.failure == failure }
        && observations.contains { $0.cleanupFailure == failure })
    return failureMessage(failure, isCleanup: cleanupOnly)
  }

  private func error(
    excluding notice: String?, excludingAppIDs: Set<String> = [],
    includePermissionFailure: Bool = true
  ) -> String? {
    let controller = graph.controller
    _ = controller.routeDiagnosticRevision
    var messages: [String?] = [
      controller.commandFailure?.message, controller.applicationObservationFailure?.message,
      controller.outputObservationFailure?.message,
      graph.settings.lastLoadError, graph.settings.lastSaveError,
      graph.settings.lastLaunchAtLoginError, devices.lastError, lifecycle.lastError,
      applicationActivationFailure,
    ]
    let rowIDs = Set(controller.routeFailures.keys)
      .union(controller.routeObservations.keys.map(\.appIdentifier))
      .union(controller.unresolvedRetirementFailures.keys.map(\.appIdentifier))
    // Visible rows own app-scoped warnings. Shared failures and debt without a visible row stay here.
    messages += rowIDs.subtracting(excludingAppIDs).sorted().flatMap {
      routeMessages(for: $0, includePermissionFailure: includePermissionFailure)
    }
    messages += native.unresolvedCleanupFailures.values.sorted {
      let lhs = $0.key
      let rhs = $1.key
      if lhs.appIdentifier != rhs.appIdentifier { return lhs.appIdentifier < rhs.appIdentifier }
      if lhs.deviceUID != rhs.deviceUID { return lhs.deviceUID < rhs.deviceUID }
      return lhs.generation < rhs.generation
    }.compactMap { $0.cleanupFailure.map { failureMessage($0, isCleanup: true) } }
    var included: Set<String> = []
    let visible = messages.compactMap { $0 }.filter {
      $0 != notice && included.insert($0).inserted
    }
    return visible.isEmpty ? nil : visible.joined(separator: "\n")
  }

  private func failureMessage(_ failure: AudioRouteFailure, isCleanup: Bool = false) -> String {
    let stageLabel = isCleanup ? "cleanup stage" : "stage"
    if let code = failure.code {
      return "\(failure.message) (\(stageLabel): \(failure.stage), native code: \(code))"
    }
    return "\(failure.message) (\(stageLabel): \(failure.stage))"
  }

  private var captureNotice: MixerCaptureNotice? {
    if !hasCaptureUsageDescription {
      return MixerCaptureNotice(
        message:
          "Live audio is unavailable in this executable. Use the built FineTune-Rewrite app.",
        action: nil)
    }
    if graph.controller.captureIntent != .none, graph.controller.knownPermissionDenied {
      return MixerCaptureNotice(
        message:
          "Audio capture permission was denied. Review FineTune-Rewrite’s access in System Settings.",
        action: .openSettings)
    }
    // Per-app acquisition failures use the same row/global ownership as other route faults.
    // Retry is always available in the header; a second acquisition banner adds no recovery action.
    let controller = graph.controller
    let sharedFailure =
      controller.commandFailure ?? controller.applicationObservationFailure
      ?? controller.outputObservationFailure
    if let failure = sharedFailure,
      failure.kind == .unavailable || failure.kind == .unsupported
    {
      return MixerCaptureNotice(message: failure.message, action: nil)
    }
    if graph.controller.captureIntent == .none {
      return MixerCaptureNotice(
        message: "Enable live audio processing to control app audio.", action: .requestPermission)
    }
    return nil
  }
}

extension MixerDeviceScope {
  fileprivate var commandScope: AudioDeviceScope { self == .input ? .input : .output }
}
