import FineTuneControl
import FineTuneDomain
import Testing

@Suite("Control: Live instance identity and persistent identity")
@MainActor
struct AudioControllerInstanceIdentityTests {
  private let shared = "name:game"

  @MainActor
  private struct Fixture {
    let controller: AudioController
    let store: InMemoryControlSettingsStore
    let runtime: ControlledRoutingRuntime
  }

  private func makeFixture() -> Fixture {
    let store = InMemoryControlSettingsStore()
    let runtime = ControlledRoutingRuntime()
    let controller = AudioController(
      settings: store, runtime: runtime, profileLookup: { _ in nil },
      readDefaultRoutingDecision: { .followObserved })
    return Fixture(controller: controller, store: store, runtime: runtime)
  }

  private func app(_ processID: Int32, revision: UInt64 = 1) -> AudioApplicationDescriptor {
    AudioApplicationDescriptor(
      identifier: shared, processID: processID, processRevision: revision,
      displayName: "Game \(processID)", bundleID: "com.test.game")
  }

  private func makeOutput(_ uid: String) -> AudioOutputDescriptor {
    AudioOutputDescriptor(
      uid: uid, bindingRevision: 1, supportsAutoEQ: false, processingGain: 1, volume: 1,
      isMuted: false)
  }

  @Test("Two live instances sharing one persistent identifier plan independent routes")
  func simultaneousInstancesKeepIndependentRoutes() async throws {
    let fixture = makeFixture()
    let controller = fixture.controller
    let first = app(100)
    let second = app(200)
    #expect(first.id == "name:game#100" && first.identifier == shared)

    controller.observeOutputs([makeOutput("A")], defaultUID: "A")
    controller.observeApplications([first, second])
    controller.perform(.requestCaptureStart)
    await controller.waitForCurrentWork()

    #expect(controller.applicationObservationFailure == nil)
    #expect(controller.applications.map(\.id) == [first.id, second.id])
    #expect(fixture.runtime.requests.count == 2)
    #expect(
      Set(fixture.runtime.requests.map(\.key.appIdentifier)) == Set([first.id, second.id]))
    #expect(controller.activeDeviceUIDs(for: first.id) == ["A"])
    #expect(controller.activeDeviceUIDs(for: second.id) == ["A"])
    await controller.shutdown()
  }

  @Test("Per-instance volume state is independent while saved state is last write wins")
  func perInstanceStateIsIndependentAndSavedStateIsLastWriteWins() {
    let fixture = makeFixture()
    let controller = fixture.controller
    let first = app(100)
    let second = app(200)
    controller.observeApplications([first, second])

    controller.perform(.setGain(identifier: shared, gain: 0.5, instanceID: first.id))
    controller.perform(.setMuted(identifier: shared, muted: true, instanceID: first.id))
    controller.perform(.setBoost(identifier: shared, boost: .x3, instanceID: first.id))

    #expect(controller.gain(forInstance: first.id) == 0.5)
    #expect(controller.isMuted(forInstance: first.id))
    #expect(controller.boost(forInstance: first.id) == .x3)
    #expect(controller.gain(forInstance: second.id) == 1)
    #expect(!controller.isMuted(forInstance: second.id))
    #expect(controller.boost(forInstance: second.id) == .x1)
    #expect(fixture.store.getVolume(for: shared) == 0.5)
    #expect(fixture.store.getMute(for: shared) == true)
    #expect(fixture.store.getBoost(for: shared) == .x3)

    controller.perform(.setGain(identifier: shared, gain: 0.9, instanceID: second.id))
    #expect(controller.gain(forInstance: first.id) == 0.5)
    #expect(controller.gain(forInstance: second.id) == 0.9)
    #expect(fixture.store.getVolume(for: shared) == 0.9)

    let third = app(300)
    controller.observeApplications([first, second, third])
    #expect(controller.gain(forInstance: third.id) == 0.9)
    #expect(controller.isMuted(forInstance: third.id))
    #expect(controller.boost(forInstance: third.id) == .x3)
  }

  @Test("A process revision change preserves an instance's independent live state")
  func processRevisionChangeKeepsLiveState() {
    let fixture = makeFixture()
    let controller = fixture.controller
    let first = app(100)
    let second = app(200)
    controller.observeApplications([first, second])

    controller.perform(.setMuted(identifier: shared, muted: true, instanceID: second.id))
    controller.perform(.setGain(identifier: shared, gain: 0.9, instanceID: second.id))
    // This later write from instance 1 is what a newly launched instance would inherit.
    controller.perform(.setGain(identifier: shared, gain: 0.4, instanceID: first.id))
    #expect(fixture.store.getVolume(for: shared) == 0.4)
    #expect(fixture.store.getMute(for: shared) == true)

    controller.observeApplications([first, app(200, revision: 2)])
    #expect(controller.gain(forInstance: first.id) == 0.4)
    #expect(controller.gain(forInstance: second.id) == 0.9)
    #expect(controller.isMuted(forInstance: second.id))
  }

  @Test("A device-route change keeps each instance's independent live gain, mute, and boost")
  func routeChangeKeepsPerInstanceLiveState() async throws {
    let fixture = makeFixture()
    let controller = fixture.controller
    let first = app(100)
    let second = app(200)
    controller.observeOutputs([makeOutput("A"), makeOutput("B")], defaultUID: "A")
    controller.observeApplications([first, second])
    controller.perform(.requestCaptureStart)
    await controller.waitForCurrentWork()

    controller.perform(.setGain(identifier: shared, gain: 0.3, instanceID: first.id))
    controller.perform(.setMuted(identifier: shared, muted: true, instanceID: first.id))
    controller.perform(.setBoost(identifier: shared, boost: .x2, instanceID: first.id))
    controller.perform(.setGain(identifier: shared, gain: 0.8, instanceID: second.id))

    controller.perform(.setRoute(identifier: shared, mode: .multi, uids: ["A", "B"]))
    await controller.waitForCurrentWork()

    // Routing is shared, so both live instances move to the new device set.
    for app in [first, second] {
      #expect(controller.volumeState.getDeviceSelectionMode(for: app.processID) == .multi)
      #expect(
        controller.volumeState.getSelectedDeviceUIDs(for: app.processID) == ["A", "B"])
      #expect(controller.activeDeviceUIDs(for: app.id) == ["A", "B"])
    }
    // Gain, mute, and boost stay per instance instead of reverting to the shared saved value.
    #expect(controller.gain(forInstance: first.id) == 0.3)
    #expect(controller.isMuted(forInstance: first.id))
    #expect(controller.boost(forInstance: first.id) == .x2)
    #expect(controller.gain(forInstance: second.id) == 0.8)
    #expect(!controller.isMuted(forInstance: second.id))
    #expect(controller.boost(forInstance: second.id) == .x1)
    await controller.shutdown()
  }

  @Test("Resetting gain and mute fans out once per saved identifier, not once per instance")
  func resetGainAndMuteFansOutOncePerIdentifier() async throws {
    let fixture = makeFixture()
    let controller = fixture.controller
    let runtime = fixture.runtime
    let first = app(100)
    let second = app(200)
    controller.observeOutputs([makeOutput("A")], defaultUID: "A")
    controller.observeApplications([first, second])
    controller.perform(.setGain(identifier: shared, gain: 0.3, instanceID: first.id))
    controller.perform(.setMuted(identifier: shared, muted: true, instanceID: first.id))
    controller.perform(.setGain(identifier: shared, gain: 0.4, instanceID: second.id))
    controller.perform(.setMuted(identifier: shared, muted: true, instanceID: second.id))
    controller.perform(.requestCaptureStart)
    await controller.waitForCurrentWork()
    let firstHandle = try #require(runtime.handles.first { $0.key.appIdentifier == first.id })
    let secondHandle = try #require(runtime.handles.first { $0.key.appIdentifier == second.id })
    let firstLevels = firstHandle.levels.count
    let secondLevels = secondHandle.levels.count

    controller.perform(.resetGainAndMute(identifier: nil))
    await controller.waitForCurrentWork()

    for instance in [first.id, second.id] {
      #expect(controller.gain(forInstance: instance) == 1)
      #expect(!controller.isMuted(forInstance: instance))
    }
    #expect(fixture.store.getVolume(for: shared) == 1)
    #expect(fixture.store.getMute(for: shared) == false)
    // One fan-out per identifier means one level delivery per live route.
    #expect(firstHandle.levels.count - firstLevels == 1)
    #expect(secondHandle.levels.count - secondLevels == 1)
    await controller.shutdown()
  }

  @Test("A command without an instance id fans out to every live instance")
  func identifierCommandFansOutAcrossLiveInstances() {
    let fixture = makeFixture()
    let controller = fixture.controller
    let first = app(100)
    let second = app(200)
    controller.observeApplications([first, second])

    controller.perform(.setMuted(identifier: shared, muted: true))
    #expect(controller.isMuted(forInstance: first.id))
    #expect(controller.isMuted(forInstance: second.id))

    controller.perform(.editGain(identifier: shared, gain: 0.25))
    #expect(controller.gain(forInstance: first.id) == 0.25)
    #expect(controller.gain(forInstance: second.id) == 0.25)
    #expect(!controller.isMuted(forInstance: first.id))
    #expect(!controller.isMuted(forInstance: second.id))
    #expect(fixture.store.getVolume(for: shared) == 0.25)

    controller.perform(.setBoost(identifier: shared, boost: .x2))
    #expect(controller.boost(forInstance: first.id) == .x2)
    #expect(controller.boost(forInstance: second.id) == .x2)

    // An inactive target still records the wish for a later launch.
    controller.perform(.setGain(identifier: "name:idle", gain: 0.75))
    #expect(fixture.store.getVolume(for: "name:idle") == 0.75)
  }

  @Test("A command for an exited instance is ignored without writing settings")
  func staleInstanceCommandIsANoOp() {
    let fixture = makeFixture()
    let controller = fixture.controller
    let first = app(100)
    controller.observeApplications([first])
    controller.observeApplications([])

    var eq = EQSettings.flat
    eq.bandGains[0] = 4
    eq.isEnabled = true
    controller.perform(.setGain(identifier: shared, gain: 0.2, instanceID: first.id))
    controller.perform(.editGain(identifier: shared, gain: 0.3, instanceID: first.id))
    controller.perform(.setMuted(identifier: shared, muted: true, instanceID: first.id))
    controller.perform(.toggleMuted(identifier: shared, instanceID: first.id))
    controller.perform(.setBoost(identifier: shared, boost: .x3, instanceID: first.id))
    controller.perform(
      .stepVolume(identifier: shared, isUp: true, shift: true, instanceID: first.id))
    controller.perform(.stepSlider(identifier: shared, delta: 0.1, instanceID: first.id))
    controller.perform(.setEQ(identifier: shared, settings: eq, instanceID: first.id))
    controller.perform(.followDefault(identifier: shared, instanceID: first.id))
    controller.perform(
      .setRoute(identifier: shared, mode: .multi, uids: ["A"], instanceID: first.id))
    controller.perform(.setOutputDevice(identifier: shared, uid: "A", instanceID: first.id))
    controller.perform(.setPinned(identifier: shared, pinned: true, instanceID: first.id))
    controller.perform(.setIgnored(identifier: shared, ignored: true, instanceID: first.id))

    #expect(controller.commandFailure == nil)
    #expect(fixture.store.getVolume(for: shared) == nil)
    #expect(fixture.store.getMute(for: shared) == nil)
    #expect(fixture.store.getBoost(for: shared) == nil)
    #expect(fixture.store.getEQSettings(for: shared) == .flat)
    #expect(fixture.store.getSelectedDeviceUIDs(for: shared) == nil)
    #expect(fixture.store.getDeviceRouting(for: shared) == nil)
    #expect(!fixture.store.isPinned(shared))
    #expect(!fixture.store.isIgnored(shared))
  }

  @Test("Shared settings apply to every live instance sharing the persistent identifier")
  func sharedSettingsApplyToAllInstances() async throws {
    let fixture = makeFixture()
    let controller = fixture.controller
    let runtime = fixture.runtime
    let first = app(100)
    let second = app(200)
    controller.observeOutputs([makeOutput("A"), makeOutput("B")], defaultUID: "A")
    controller.observeApplications([first, second])
    controller.perform(.requestCaptureStart)
    await controller.waitForCurrentWork()
    #expect(controller.activeDeviceUIDs(for: first.id) == ["A"])
    #expect(controller.activeDeviceUIDs(for: second.id) == ["A"])

    controller.perform(
      .setRoute(identifier: shared, mode: .multi, uids: ["A", "B"], instanceID: second.id))
    await controller.waitForCurrentWork()
    #expect(controller.activeDeviceUIDs(for: first.id) == ["A", "B"])
    #expect(controller.activeDeviceUIDs(for: second.id) == ["A", "B"])

    var eq = EQSettings.flat
    eq.bandGains[0] = 6
    eq.isEnabled = true
    controller.perform(.setEQ(identifier: shared, settings: eq, instanceID: first.id))
    await controller.waitForCurrentWork()
    for liveID in [first.id, second.id] {
      let handle = try #require(
        runtime.handles.last { $0.key.appIdentifier == liveID && $0.key.deviceUID == "B" })
      #expect(handle.updates.last?.processing.eqSettings == eq)
    }

    controller.perform(.followDefault(identifier: shared, instanceID: second.id))
    await controller.waitForCurrentWork()
    #expect(controller.activeDeviceUIDs(for: first.id) == ["A"])
    #expect(controller.activeDeviceUIDs(for: second.id) == ["A"])

    controller.perform(.setIgnored(identifier: shared, ignored: true, instanceID: first.id))
    await controller.waitForCurrentWork()
    #expect(fixture.store.isIgnored(shared))
    #expect(controller.activeDeviceUIDs(for: first.id).isEmpty)
    #expect(controller.activeDeviceUIDs(for: second.id).isEmpty)
    #expect(runtime.handles.allSatisfy { $0.retired })
    await controller.shutdown()
  }

  @Test("Exiting one instance retires only its own route")
  func exitingOneInstanceStopsOnlyItsRoute() async throws {
    let fixture = makeFixture()
    let controller = fixture.controller
    let runtime = fixture.runtime
    let first = app(100)
    let second = app(200)
    controller.observeOutputs([makeOutput("A")], defaultUID: "A")
    controller.observeApplications([first, second])
    controller.perform(.requestCaptureStart)
    await controller.waitForCurrentWork()
    let firstHandle = try #require(
      runtime.handles.first { $0.key.appIdentifier == first.id })
    let secondHandle = try #require(
      runtime.handles.first { $0.key.appIdentifier == second.id })
    #expect(firstHandle.rendering && secondHandle.rendering)

    controller.observeApplications([second])
    await controller.waitForCurrentWork()
    try await runtime.wait("retired:A")

    #expect(firstHandle.retired && !firstHandle.rendering)
    #expect(!secondHandle.retired && secondHandle.rendering)
    #expect(controller.activeDeviceUIDs(for: first.id).isEmpty)
    #expect(controller.activeDeviceUIDs(for: second.id) == ["A"])
    #expect(controller.routeFailures[first.id] == nil)
    await controller.shutdown()
    #expect(secondHandle.retired)
  }
}
