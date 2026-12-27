import FineTuneControl
import FineTuneDomain
import FineTunePlatform

/// Pure diagnostic/error/capture-notice projection separated from `RootPresentation`.
@MainActor
struct DiagnosticMessageProjector {
  static let cleanupWarning = "FineTune couldn’t release an audio device."

  let controller: AudioController
  let settings: SettingsManager
  let devicesLastError: String?
  let lifecycleLastError: String?
  let applicationActivationFailure: String?
  let hasCaptureUsageDescription: Bool
  let hasUnresolvedNativeCleanup: Bool

  struct RouteQuery {
    let captureIsActive: Bool
    let runningAppIDs: Set<String>
  }

  func routeStatus(
    for identifier: String, routes: [AudioRouteObservation], routeQuery: RouteQuery
  ) -> String? {
    let messages = routeMessages(
      for: identifier, includePermissionFailure: false, routes: routes, routeQuery: routeQuery)
    return messages.isEmpty ? nil : messages.joined(separator: "\n")
  }

  func routeMessages(
    for identifier: String, includePermissionFailure: Bool = true,
    routes: [AudioRouteObservation], routeQuery: RouteQuery
  ) -> [String] {
    let permissionIsShared =
      controller.knownPermissionDenied
      && controller.routeFailures[identifier]?.kind == .permissionDenied
    var messages =
      includePermissionFailure || !permissionIsShared
      ? [currentFailureMessage(for: identifier, observations: routes, routeQuery: routeQuery)]
        .compactMap { $0 } : []
    if routes.contains(where: { $0.phase != .retired && $0.cleanupFailure != nil })
      || controller.unresolvedRetirementFailures.keys.contains(where: {
        $0.appIdentifier == identifier
      })
    {
      messages.append(Self.cleanupWarning)
    }
    var included: Set<String> = []
    return messages.filter { included.insert($0).inserted }
  }

  func error(
    excluding notice: String?, excludingAppIDs: Set<String> = [],
    includePermissionFailure: Bool = true, routes: [String: [AudioRouteObservation]],
    routeQuery: RouteQuery
  ) -> String? {
    _ = controller.routeDiagnosticRevision
    var messages: [String?] = [
      controller.commandFailure?.message, controller.applicationObservationFailure?.message,
      controller.outputObservationFailure?.message,
      settings.lastLoadError, settings.lastSaveError,
      settings.lastLaunchAtLoginError, devicesLastError, lifecycleLastError,
      applicationActivationFailure,
    ]
    let appIDs = Set(controller.routeFailures.keys)
      .union(controller.routeObservations.keys.map(\.appIdentifier))
      .union(controller.unresolvedRetirementFailures.keys.map(\.appIdentifier))
    messages += appIDs.subtracting(excludingAppIDs).sorted().flatMap {
      routeMessages(
        for: $0, includePermissionFailure: includePermissionFailure, routes: routes[$0] ?? [],
        routeQuery: routeQuery)
    }
    if hasUnresolvedNativeCleanup { messages.append(Self.cleanupWarning) }
    var included: Set<String> = []
    let visible = messages.compactMap { $0 }.filter {
      $0 != notice && included.insert($0).inserted
    }
    return visible.isEmpty ? nil : visible.joined(separator: "\n")
  }

  var captureNotice: MixerCaptureNotice? {
    if !hasCaptureUsageDescription {
      return MixerCaptureNotice(
        message:
          "Live audio is unavailable in this executable. Use the built FineTune-Rewrite app.",
        action: nil)
    }
    if controller.captureIntent != .none, controller.knownPermissionDenied {
      return MixerCaptureNotice(
        message:
          "Audio capture permission was denied. Review FineTune-Rewrite’s access in System Settings.",
        action: .openSettings)
    }
    let sharedFailure =
      controller.commandFailure ?? controller.applicationObservationFailure
      ?? controller.outputObservationFailure
    if let failure = sharedFailure,
      failure.kind == .unavailable || failure.kind == .unsupported
    {
      return MixerCaptureNotice(message: failure.message, action: nil)
    }
    if controller.captureIntent == .none {
      return MixerCaptureNotice(
        message: "Enable live audio processing to control app audio.", action: .requestPermission)
    }
    return nil
  }

  private func isRouteRequested(for identifier: String, routeQuery: RouteQuery) -> Bool {
    routeQuery.captureIsActive && routeQuery.runningAppIDs.contains(identifier)
      && !settings.isIgnored(identifier)
  }

  private func currentFailureMessage(
    for identifier: String, observations: [AudioRouteObservation], routeQuery: RouteQuery
  ) -> String? {
    guard isRouteRequested(for: identifier, routeQuery: routeQuery),
      let failure = controller.routeFailures[identifier]
    else { return nil }
    let cleanupOnly =
      controller.unresolvedRetirementFailures.contains {
        $0.key.appIdentifier == identifier && $0.value == failure
      }
      || (!observations.contains { $0.failure == failure }
        && observations.contains { $0.cleanupFailure == failure })
    if cleanupOnly { return nil }
    switch failure.kind {
    case .captureNotRequested: return nil
    case .permissionDenied:
      return "Allow audio recording for FineTune-Rewrite in System Settings."
    case .unsupported where failure.scope == .outputBinding:
      return "This output doesn’t support app audio processing. Choose another output."
    case .unsupported: return "FineTune can’t process audio from this app."
    default: return nil
    }
  }
}
