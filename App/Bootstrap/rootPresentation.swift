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

  /// Running-app identity for one projection pass. Route diagnostics ask "is this app requested?"
  /// for every app that owns a failure or observation, so the answer must not rescan the whole
  /// application list per app.
  private struct RouteQuery {
    let captureIsActive: Bool
    let runningAppIDs: Set<String>
  }

  private func routeQuery() -> RouteQuery {
    let controller = graph.controller
    // With no active capture intent no route is requested, so skip the identity scan entirely.
    guard controller.captureIntent != .none else {
      return RouteQuery(captureIsActive: false, runningAppIDs: [])
    }
    return RouteQuery(
      captureIsActive: true,
      runningAppIDs: Set(controller.applications.filter(\.isRunning).map(\.identifier)))
  }

  func mixerSnapshot(includePeakLevels: Bool = true) -> MixerSnapshot {
    _ = revision
    let routeQuery = routeQuery()
    // One grouping per snapshot: every row diagnostic reads its own app slice, not the whole map.
    let routes = Self.routesByApp(graph.controller.routeObservations)
    let apps = applications(
      includePeakLevels: includePeakLevels, routes: routes, routeQuery: routeQuery)
    let visibleAppIDs = Set(apps.filter { !$0.isIgnored && ($0.isActive || $0.isPinned) }.map(\.id))
    let notice = captureNotice
    return MixerSnapshot(
      apps: apps, outputDevices: devices.outputDevices, inputDevices: devices.inputDevices,
      settings: graph.settings.appSettings, userPresets: graph.settings.getUserPresets(),
      error: error(
        excluding: notice?.message, excludingAppIDs: visibleAppIDs, includePermissionFailure: false,
        routes: routes, routeQuery: routeQuery),
      backend: devices.backend, captureNotice: notice)
  }

  func settingsSnapshot() -> SettingsSnapshot {
    _ = revision
    return SettingsSnapshot(
      settings: graph.settings.appSettings, isAccessibilityTrusted: accessibility.isTrusted,
      isMediaKeyOffline: mediaKeyStatus.isOffline,
      error: error(excluding: nil, routeQuery: routeQuery()),
      device: devices.backend)
  }

  private static func routesByApp(
    _ observations: [AudioRouteKey: AudioRouteObservation]
  ) -> [String: [AudioRouteObservation]] {
    var routes: [String: [AudioRouteObservation]] = [:]
    for observation in observations.values {
      routes[observation.key.appIdentifier, default: []].append(observation)
    }
    return routes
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

  private func applications(
    includePeakLevels: Bool, routes: [String: [AudioRouteObservation]], routeQuery: RouteQuery
  ) -> [MixerAppPresentation] {
    var rows = graph.engine.apps.map { app in
      application(
        identifier: app.persistenceIdentifier, name: app.name, icon: app.icon, isActive: true,
        includePeakLevels: includePeakLevels, routes: routes, routeQuery: routeQuery)
    }
    var included = Set(rows.map(\.id))
    for info in graph.settings.getPinnedAppInfo() + graph.settings.getIgnoredAppInfo()
    where included.insert(info.persistenceIdentifier).inserted {
      rows.append(
        application(
          identifier: info.persistenceIdentifier, name: info.displayName,
          icon: applicationIcon(info.bundleID), isActive: false,
          includePeakLevels: includePeakLevels, routes: routes, routeQuery: routeQuery
        ))
    }
    // Presentation has no alternate app-order policy: stable display name, then persistent identity.
    return rows.sorted { $0.name == $1.name ? $0.id < $1.id : $0.name < $1.name }
  }

  private func application(
    identifier: String, name: String, icon: NSImage?, isActive: Bool, includePeakLevels: Bool,
    routes: [String: [AudioRouteObservation]], routeQuery: RouteQuery
  ) -> MixerAppPresentation {
    let settings = graph.settings
    let savedUID = settings.getDeviceRouting(for: identifier)
    let selected =
      settings.getSelectedDeviceUIDs(for: identifier) ?? Set(savedUID.map { [$0] } ?? [])
    return MixerAppPresentation(
      id: identifier, name: name, icon: icon, isActive: isActive,
      gain: graph.controller.gain(for: identifier),
      isMuted: graph.controller.isMuted(for: identifier),
      boost: graph.controller.boost(for: identifier),
      selectionMode: settings.getDeviceSelectionMode(for: identifier) ?? .single,
      isFollowingDefault: settings.isFollowingDefault(for: identifier),
      selectedDeviceUIDs: selected,
      eqSettings: settings.getEQSettings(for: identifier), isPinned: settings.isPinned(identifier),
      isIgnored: settings.isIgnored(identifier),
      routeStatus: routeStatus(
        for: identifier, routes: routes[identifier] ?? [], routeQuery: routeQuery),
      peakLevel: includePeakLevels ? peakLevel(for: identifier, isActive: isActive) : nil)
  }

  func peakLevel(for identifier: String, isActive: Bool) -> Float? {
    // Inactive pinned rows render no meter: never subscribe them to the 50 Hz peak owner.
    guard isActive else { return nil }
    let controller = graph.controller
    let peakLevels = controller.routePeakLevels
    _ = controller.routeDiagnosticRevision
    guard graph.processes.observation.health == .healthy,
      graph.devices.observation.health == .healthy,
      controller.applicationObservationFailure == nil, controller.outputObservationFailure == nil
    else { return nil }
    // A single allocation-free pass: only the newest generation of this app contributes a peak.
    var generation: UInt64?
    var maximum: Float?
    for route in controller.routeObservations.values where route.key.appIdentifier == identifier {
      if let current = generation {
        guard route.key.generation >= current else { continue }
        if route.key.generation > current {
          generation = route.key.generation
          maximum = nil
        }
      } else {
        generation = route.key.generation
      }
      guard route.phase == .firstApplied, route.failure == nil, route.cleanupFailure == nil,
        let peak = peakLevels[route.key], peak.isFinite, peak >= 0
      else { continue }
      maximum = max(maximum ?? peak, peak)
    }
    return maximum
  }

  private func routeStatus(
    for identifier: String, routes: [AudioRouteObservation], routeQuery: RouteQuery
  ) -> String? {
    let messages = routeMessages(
      for: identifier, includePermissionFailure: false, routes: routes, routeQuery: routeQuery)
    return messages.isEmpty ? nil : messages.joined(separator: "\n")
  }

  private func isRouteRequested(for identifier: String, routeQuery: RouteQuery) -> Bool {
    routeQuery.captureIsActive && routeQuery.runningAppIDs.contains(identifier)
      && !graph.settings.isIgnored(identifier)
  }

  private func routeMessages(
    for identifier: String, includePermissionFailure: Bool = true,
    routes: [AudioRouteObservation], routeQuery: RouteQuery
  ) -> [String] {
    let controller = graph.controller
    let permissionIsShared =
      controller.knownPermissionDenied
      && controller.routeFailures[identifier]?.kind == .permissionDenied
    var messages =
      includePermissionFailure || !permissionIsShared
      ? [currentFailureMessage(for: identifier, observations: routes, routeQuery: routeQuery)]
        .compactMap { $0 } : []
    // Only an actual retirement acknowledgement resolves cleanup debt. A newer prepared or
    // committed route cannot release another owner's resources; retired diagnostics remain history.
    if routes.contains(where: { $0.phase != .retired && $0.cleanupFailure != nil })
      || controller.unresolvedRetirementFailures.keys.contains(where: {
        $0.appIdentifier == identifier
      })
    {
      messages.append(cleanupWarning)
    }
    let generation = routes.map(\.key.generation).max()
    if isRouteRequested(for: identifier, routeQuery: routeQuery), messages.isEmpty,
      routes.contains(where: {
        $0.key.generation == generation && $0.phase == .failed
          && $0.failure == nil && $0.cleanupFailure == nil
      })
    {
      messages.append(routeWarning)
    }
    var included: Set<String> = []
    return messages.filter { included.insert($0).inserted }
  }

  private func currentFailureMessage(
    for identifier: String, observations: [AudioRouteObservation], routeQuery: RouteQuery
  ) -> String? {
    let controller = graph.controller
    guard isRouteRequested(for: identifier, routeQuery: routeQuery),
      let failure = controller.routeFailures[identifier]
    else { return nil }
    let cleanupOnly =
      controller.unresolvedRetirementFailures.contains {
        $0.key.appIdentifier == identifier && $0.value == failure
      }
      || (!observations.contains { $0.failure == failure }
        && observations.contains { $0.cleanupFailure == failure })
    if cleanupOnly { return cleanupWarning }
    switch failure.kind {
    case .captureNotRequested: return nil
    case .permissionDenied:
      return "Allow audio recording for FineTune-Rewrite in System Settings."
    case .unsupported where failure.scope == .outputBinding:
      return "This output doesn’t support app audio processing. Choose another output."
    default: return routeWarning
    }
  }

  private func error(
    excluding notice: String?, excludingAppIDs: Set<String> = [],
    includePermissionFailure: Bool = true, routes: [String: [AudioRouteObservation]]? = nil,
    routeQuery: RouteQuery
  ) -> String? {
    let controller = graph.controller
    _ = controller.routeDiagnosticRevision
    let routes = routes ?? Self.routesByApp(controller.routeObservations)
    var messages: [String?] = [
      controller.commandFailure?.message, controller.applicationObservationFailure?.message,
      controller.outputObservationFailure?.message,
      graph.settings.lastLoadError, graph.settings.lastSaveError,
      graph.settings.lastLaunchAtLoginError, devices.lastError, lifecycle.lastError,
      applicationActivationFailure,
    ]
    let appIDs = Set(controller.routeFailures.keys)
      .union(controller.routeObservations.keys.map(\.appIdentifier))
      .union(controller.unresolvedRetirementFailures.keys.map(\.appIdentifier))
    // Visible rows own app-scoped warnings. Shared failures and debt without a visible row stay here.
    messages += appIDs.subtracting(excludingAppIDs).sorted().flatMap {
      routeMessages(
        for: $0, includePermissionFailure: includePermissionFailure, routes: routes[$0] ?? [],
        routeQuery: routeQuery)
    }
    if !native.unresolvedCleanupFailures.isEmpty { messages.append(cleanupWarning) }
    var included: Set<String> = []
    let visible = messages.compactMap { $0 }.filter {
      $0 != notice && included.insert($0).inserted
    }
    return visible.isEmpty ? nil : visible.joined(separator: "\n")
  }

  private var routeWarning: String {
    "FineTune couldn’t apply this app’s audio settings. Use Retry Audio in the mixer."
  }

  private var cleanupWarning: String {
    "An app’s audio controls couldn’t be reset. Use Retry Audio in the mixer."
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
