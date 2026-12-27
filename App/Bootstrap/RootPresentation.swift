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

  private var diagnostics: DiagnosticMessageProjector {
    DiagnosticMessageProjector(
      controller: graph.controller,
      settings: graph.settings,
      devicesLastError: devices.lastError,
      lifecycleLastError: lifecycle.lastError,
      applicationActivationFailure: applicationActivationFailure,
      hasCaptureUsageDescription: hasCaptureUsageDescription,
      hasUnresolvedNativeCleanup: !native.unresolvedCleanupFailures.isEmpty)
  }

  private func routeQuery() -> DiagnosticMessageProjector.RouteQuery {
    let controller = graph.controller
    guard controller.captureIntent != .none else {
      return .init(captureIsActive: false, runningAppIDs: [])
    }
    return .init(
      captureIsActive: true,
      runningAppIDs: Set(controller.applications.filter(\.isRunning).map(\.identifier)))
  }

  func mixerSnapshot(includePeakLevels: Bool = true) -> MixerSnapshot {
    _ = revision
    let projector = diagnostics
    let routeQuery = routeQuery()
    let routes = Self.routesByApp(graph.controller.routeObservations)
    let apps = applications(
      includePeakLevels: includePeakLevels, routes: routes, routeQuery: routeQuery,
      diagnostics: projector)
    let visibleAppIDs = Set(apps.filter { !$0.isIgnored && ($0.isActive || $0.isPinned) }.map(\.id))
    let notice = projector.captureNotice
    return MixerSnapshot(
      apps: apps, outputDevices: devices.outputDevices, inputDevices: devices.inputDevices,
      settings: graph.settings.appSettings, userPresets: graph.settings.getUserPresets(),
      error: projector.error(
        excluding: notice?.message, excludingAppIDs: visibleAppIDs, includePermissionFailure: false,
        routes: routes, routeQuery: routeQuery),
      backend: devices.backend, captureNotice: notice)
  }

  func settingsSnapshot() -> SettingsSnapshot {
    _ = revision
    let projector = diagnostics
    let routes = Self.routesByApp(graph.controller.routeObservations)
    return SettingsSnapshot(
      settings: graph.settings.appSettings, isAccessibilityTrusted: accessibility.isTrusted,
      isMediaKeyOffline: mediaKeyStatus.isOffline,
      error: projector.error(excluding: nil, routes: routes, routeQuery: routeQuery()),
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
    includePeakLevels: Bool, routes: [String: [AudioRouteObservation]],
    routeQuery: DiagnosticMessageProjector.RouteQuery,
    diagnostics: DiagnosticMessageProjector
  ) -> [MixerAppPresentation] {
    var rows = graph.engine.apps.map { app in
      application(
        identifier: app.persistenceIdentifier, name: app.name, icon: app.icon, isActive: true,
        includePeakLevels: includePeakLevels, routes: routes, routeQuery: routeQuery,
        diagnostics: diagnostics)
    }
    var included = Set(rows.map(\.id))
    for info in graph.settings.getPinnedAppInfo() + graph.settings.getIgnoredAppInfo()
    where included.insert(info.persistenceIdentifier).inserted {
      rows.append(
        application(
          identifier: info.persistenceIdentifier, name: info.displayName,
          icon: applicationIcon(info.bundleID), isActive: false,
          includePeakLevels: includePeakLevels, routes: routes, routeQuery: routeQuery,
          diagnostics: diagnostics
        ))
    }
    return rows.sorted { $0.name == $1.name ? $0.id < $1.id : $0.name < $1.name }
  }

  private func application(
    identifier: String, name: String, icon: NSImage?, isActive: Bool, includePeakLevels: Bool,
    routes: [String: [AudioRouteObservation]], routeQuery: DiagnosticMessageProjector.RouteQuery,
    diagnostics: DiagnosticMessageProjector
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
      routeStatus: diagnostics.routeStatus(
        for: identifier, routes: routes[identifier] ?? [], routeQuery: routeQuery),
      peakLevel: includePeakLevels ? peakLevel(for: identifier, isActive: isActive) : nil)
  }

  func peakLevel(for identifier: String, isActive: Bool) -> Float? {
    guard isActive else { return nil }
    let controller = graph.controller
    guard graph.processes.observation.health == .healthy,
      graph.devices.observation.health == .healthy,
      controller.applicationObservationFailure == nil, controller.outputObservationFailure == nil
    else { return nil }
    return controller.peakMeter(for: identifier).peakLevel
  }
}

extension MixerDeviceScope {
  fileprivate var commandScope: AudioDeviceScope { self == .input ? .input : .output }
}
