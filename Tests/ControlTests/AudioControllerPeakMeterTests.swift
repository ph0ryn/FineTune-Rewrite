import FineTuneDomain
import Observation
import Testing

@testable import FineTuneControl

/// The same route-derived projection RootPresentation computes, used as the semantic oracle.
@MainActor
private func referencePeak(_ controller: AudioController, identifier: String) -> Float? {
  let peakLevels = controller.routePeakLevels
  let routes = controller.routeObservations.values.filter { $0.key.appIdentifier == identifier }
  guard let generation = routes.map(\.key.generation).max() else { return nil }
  return routes.compactMap { route -> Float? in
    guard route.key.generation == generation, route.phase == .firstApplied,
      route.failure == nil, route.cleanupFailure == nil,
      let peak = peakLevels[route.key], peak.isFinite, peak >= 0
    else { return nil }
    return peak
  }.max()
}

private final class PeakInvalidationCounter: @unchecked Sendable {
  var count = 0
}

@Suite("Control: per-app peak meters", .timeLimit(.minutes(1)))
@MainActor
struct AudioControllerPeakMeterTests {
  private let player = AudioApplicationDescriptor(
    identifier: "unit.player", processID: 101, processRevision: 1,
    displayName: "Player", bundleID: "unit.player")
  private let browser = AudioApplicationDescriptor(
    identifier: "unit.browser", processID: 102, processRevision: 1,
    displayName: "Browser", bundleID: "unit.browser")
  private let output = AudioOutputDescriptor(
    uid: "A", bindingRevision: 1, supportsAutoEQ: false, processingGain: 1, volume: 0.5,
    isMuted: false)

  private func makeController(
    runtime: ControlledRoutingRuntime? = nil
  ) -> (AudioController, ControlledRoutingRuntime) {
    let runtime = runtime ?? ControlledRoutingRuntime()
    let controller = AudioController(
      settings: InMemoryControlSettingsStore(), runtime: runtime, profileLookup: { _ in nil },
      readDefaultRoutingDecision: { .followObserved })
    return (controller, runtime)
  }

  @Test("Meters match RootPresentation's route-derived projection for every health shape")
  func semanticsMatchRootPresentation() {
    let (controller, _) = makeController(runtime: nil)
    let meter = controller.peakMeter(for: player.identifier)
    #expect(meter.peakLevel == nil)

    func record(
      _ phase: AudioRoutePhase, peak: Float?, device: String = "A", generation: UInt64 = 1,
      failure: AudioRouteFailure? = nil, cleanupFailure: AudioRouteFailure? = nil
    ) {
      let key = AudioRouteKey(
        appIdentifier: player.identifier, deviceUID: device, generation: generation)
      controller.routeObservations[key] = AudioRouteObservation(
        key: key, phase: phase, failure: failure, cleanupFailure: cleanupFailure, peakLevel: peak)
      #expect(meter.peakLevel == referencePeak(controller, identifier: player.identifier))
    }

    let failure = AudioRouteFailure(stage: "unit", message: "Route failed")
    record(.firstApplied, peak: 0)
    #expect(meter.peakLevel == 0)
    record(.firstApplied, peak: 0.4, device: "B")
    #expect(meter.peakLevel == 0.4)
    record(.firstApplied, peak: nil)
    #expect(meter.peakLevel == 0.4)
    record(.committed, peak: 0.9)
    #expect(meter.peakLevel == 0.4)
    record(.firstApplied, peak: 0.9, failure: failure)
    #expect(meter.peakLevel == 0.4)
    record(.firstApplied, peak: 0.9, device: "B", cleanupFailure: failure)
    #expect(meter.peakLevel == nil)
    // A newer generation replaces the projection even while its first route is only prepared.
    record(.prepared, peak: nil, device: "C", generation: 2)
    #expect(meter.peakLevel == nil)
    record(.firstApplied, peak: 0.6, device: "C", generation: 2)
    #expect(meter.peakLevel == 0.6)
    // An older generation's healthy peak can never outrank the newest generation.
    record(.firstApplied, peak: 0.99, device: "A", generation: 1)
    #expect(meter.peakLevel == 0.6)
    record(.firstApplied, peak: .nan, device: "C", generation: 2)
    #expect(meter.peakLevel == nil)
    record(.firstApplied, peak: -0.5, device: "C", generation: 2)
    #expect(meter.peakLevel == nil)
    record(.firstApplied, peak: 0.3, device: "C", generation: 2)
    #expect(meter.peakLevel == 0.3)
    record(.retired, peak: 0.3, device: "C", generation: 2)
    #expect(meter.peakLevel == nil)
  }

  @Test("One app's peak update never invalidates another app's meter")
  func metersAreIsolated() async throws {
    let (controller, runtime) = makeController()
    controller.observeOutputs([output], defaultUID: output.uid)
    controller.observeApplications([player, browser])
    controller.perform(.requestCaptureStart)
    await controller.waitForCurrentWork()
    let playerRoute = try #require(
      runtime.handles.last { $0.key.appIdentifier == player.identifier })
    let browserRoute = try #require(
      runtime.handles.last { $0.key.appIdentifier == browser.identifier })

    playerRoute.onObservation?(
      AudioRouteObservation(key: playerRoute.key, phase: .firstApplied, peakLevel: 0.4))
    browserRoute.onObservation?(
      AudioRouteObservation(key: browserRoute.key, phase: .firstApplied, peakLevel: 0.2))
    let playerMeter = controller.peakMeter(for: player.identifier)
    let browserMeter = controller.peakMeter(for: browser.identifier)
    #expect(playerMeter.peakLevel == 0.4)
    #expect(browserMeter.peakLevel == 0.2)

    let browserInvalidations = PeakInvalidationCounter()
    withObservationTracking {
      _ = browserMeter.peakLevel
    } onChange: {
      browserInvalidations.count += 1
    }
    playerRoute.onObservation?(
      AudioRouteObservation(key: playerRoute.key, phase: .firstApplied, peakLevel: 0.9))
    #expect(browserInvalidations.count == 0)
    #expect(browserMeter.peakLevel == 0.2)
    #expect(playerMeter.peakLevel == 0.9)
    #expect(controller.routePeakLevels[playerRoute.key] == 0.9)

    let playerInvalidations = PeakInvalidationCounter()
    withObservationTracking {
      _ = playerMeter.peakLevel
    } onChange: {
      playerInvalidations.count += 1
    }
    playerRoute.onObservation?(
      AudioRouteObservation(key: playerRoute.key, phase: .firstApplied, peakLevel: 0.1))
    #expect(playerInvalidations.count == 1)
    #expect(playerMeter.peakLevel == 0.1)

    // Compatibility: the shared dictionary still reports every app's peak change.
    let sharedInvalidations = PeakInvalidationCounter()
    withObservationTracking {
      _ = controller.routePeakLevels[browserRoute.key]
    } onChange: {
      sharedInvalidations.count += 1
    }
    playerRoute.onObservation?(
      AudioRouteObservation(key: playerRoute.key, phase: .firstApplied, peakLevel: 0.3))
    #expect(sharedInvalidations.count == 1)
    await controller.shutdown()
  }

  @Test("200+ retired routes never re-enter the peak update or lookup path")
  func retiredHistoryStaysOutOfTheHotPath() async throws {
    let (controller, runtime) = makeController()
    controller.observeOutputs([output], defaultUID: output.uid)
    controller.observeApplications([player])
    controller.perform(.requestCaptureStart)
    await controller.waitForCurrentWork()
    let route = try #require(runtime.handle(output.uid))
    route.onObservation?(
      AudioRouteObservation(key: route.key, phase: .firstApplied, peakLevel: 0.25))
    let meter = controller.peakMeter(for: player.identifier)
    #expect(meter.peakLevel == 0.25)

    // 200 older generations plus same-generation retired devices stay diagnostic history only.
    for index in 0..<200 {
      let key = AudioRouteKey(
        appIdentifier: player.identifier, deviceUID: "retired-\(index)", generation: 0)
      controller.routeObservations[key] = AudioRouteObservation(key: key, phase: .retired)
    }
    for index in 200..<240 {
      let key = AudioRouteKey(
        appIdentifier: player.identifier, deviceUID: "retired-\(index)",
        generation: route.key.generation)
      controller.routeObservations[key] = AudioRouteObservation(key: key, phase: .retired)
    }
    #expect(controller.routeObservations.count == 241)

    controller.peakProjectionRouteVisits = 0
    route.onObservation?(
      AudioRouteObservation(key: route.key, phase: .firstApplied, peakLevel: 0.75))
    #expect(controller.peakProjectionRouteVisits == 1)
    #expect(meter.peakLevel == 0.75)
    #expect(controller.routePeakLevels[route.key] == 0.75)
    #expect(meter.peakLevel == referencePeak(controller, identifier: player.identifier))

    controller.peakProjectionRouteVisits = 0
    for _ in 0..<1_000 { _ = controller.peakMeter(for: player.identifier).peakLevel }
    #expect(controller.peakProjectionRouteVisits == 0)
    await controller.shutdown()
  }
}
