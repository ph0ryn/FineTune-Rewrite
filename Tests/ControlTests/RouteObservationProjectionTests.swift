import FineTuneDomain
import Testing

@testable import FineTuneControl

@Suite("Control: wholesale route observation projection", .timeLimit(.minutes(1)))
@MainActor
struct RouteObservationProjectionTests {
  private let first = AudioRouteKey(
    appIdentifier: "fixture.app", deviceUID: "A", generation: 1)
  private let second = AudioRouteKey(
    appIdentifier: "fixture.app", deviceUID: "B", generation: 1)
  private let failure = AudioRouteFailure(stage: "unit", message: "Fixture failure")

  private func makeController() -> AudioController {
    AudioController(
      settings: InMemoryControlSettingsStore(), runtime: nil, profileLookup: { _ in nil },
      readDefaultRoutingDecision: { .followObserved })
  }

  @Test("One wholesale assignment invalidates route diagnostics at most once")
  func wholesaleAssignmentBumpsRevisionOnce() {
    let controller = makeController()
    controller.routeObservations = [
      first: AudioRouteObservation(key: first, phase: .firstApplied, peakLevel: 0.25),
      second: AudioRouteObservation(key: second, phase: .firstApplied, peakLevel: 0.5),
    ]
    let revision = controller.routeDiagnosticRevision
    #expect(controller.peakMeter(for: "fixture.app").peakLevel == 0.5)

    // Meter-only updates never change lifecycle diagnostics, so the revision stays put.
    controller.routeObservations = [
      first: AudioRouteObservation(key: first, phase: .firstApplied, peakLevel: 0.75),
      second: AudioRouteObservation(key: second, phase: .firstApplied, peakLevel: 0.9),
    ]
    #expect(controller.peakMeter(for: "fixture.app").peakLevel == 0.9)
    #expect(controller.routeDiagnosticRevision == revision)

    // Two keys changing lifecycle state in one assignment is still a single invalidation.
    controller.routeObservations = [
      first: AudioRouteObservation(key: first, phase: .failed, failure: failure),
      second: AudioRouteObservation(key: second, phase: .failed, failure: failure),
    ]
    #expect(controller.routeDiagnosticRevision == revision &+ 1)
  }

  @Test("Removing every key in one wholesale assignment invalidates diagnostics once")
  func wholesaleClearBumpsRevisionOnce() {
    let controller = makeController()
    controller.routeObservations = [
      first: AudioRouteObservation(key: first, phase: .accepted, peakLevel: 0.25),
      second: AudioRouteObservation(key: second, phase: .accepted, peakLevel: 0.5),
    ]
    let revision = controller.routeDiagnosticRevision

    controller.routeObservations = [:]
    #expect(controller.peakMeter(for: "fixture.app").peakLevel == nil)
    #expect(controller.routeDiagnosticRevision == revision &+ 1)
  }
}
