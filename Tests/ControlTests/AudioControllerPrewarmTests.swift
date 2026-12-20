import FineTuneControl
import FineTuneDomain
import Testing

@Suite("Control: Selective idle route prewarming", .timeLimit(.minutes(1)))
@MainActor
struct AudioControllerPrewarmTests {
  private let idleApp = AudioApplicationDescriptor(
    identifier: "com.google.Chrome", processID: 101, processRevision: 1,
    displayName: "Google Chrome", bundleID: "com.google.Chrome", isRunning: false)
  private let runningApp = AudioApplicationDescriptor(
    identifier: "com.google.Chrome", processID: 101, processRevision: 1,
    displayName: "Google Chrome", bundleID: "com.google.Chrome", isRunning: true)
  private let unityOutput = AudioOutputDescriptor(
    uid: "speakers", bindingRevision: 1, supportsAutoEQ: true, processingGain: 1, volume: 1,
    isMuted: false)
  private let softwareVolumeOutput = AudioOutputDescriptor(
    uid: "hdmi", bindingRevision: 1, supportsAutoEQ: false, processingGain: 0.25, volume: 0.5,
    isMuted: false)

  private func makeController(
    settings: InMemoryControlSettingsStore,
    runtime: ControlledRoutingRuntime,
    profileLookup: @escaping @MainActor (String) -> AutoEQProfile? = { _ in nil }
  ) -> AudioController {
    AudioController(
      settings: settings, runtime: runtime, profileLookup: profileLookup,
      readDefaultRoutingDecision: { .followObserved })
  }

  @Test("Only software mute requires idle prewarming", arguments: [true, false])
  func mutedOutput(hardware: Bool) async {
    let runtime = ControlledRoutingRuntime()
    let controller = makeController(
      settings: InMemoryControlSettingsStore(explicitUserCaptureEnabled: true), runtime: runtime)
    let output = AudioOutputDescriptor(
      uid: "speakers", bindingRevision: 1, supportsAutoEQ: true, processingGain: 1,
      volume: 1, isMuted: true, muteHandledByHardware: hardware)
    controller.observeOutputs([output], defaultUID: output.uid)
    controller.observeApplications([idleApp])
    await controller.waitForCurrentWork()
    #expect(runtime.requests.count == (hardware ? 0 : 1))
    controller.observeApplications([runningApp])
    await controller.waitForCurrentWork()
    #expect(runtime.requests.count == 1)
    await controller.shutdown()
  }

  @Test("Idle unity-passthrough app is not prewarmed")
  func idleUnityPassthroughAppIsNotPrewarmed() async {
    let settings = InMemoryControlSettingsStore(explicitUserCaptureEnabled: true)
    let runtime = ControlledRoutingRuntime()
    let controller = makeController(settings: settings, runtime: runtime)

    controller.observeOutputs([unityOutput], defaultUID: "speakers")
    controller.observeApplications([idleApp])
    await controller.waitForCurrentWork()

    #expect(runtime.requests.isEmpty)
    #expect(controller.activeDeviceUIDs(for: idleApp.identifier).isEmpty)
    await controller.shutdown()
  }

  @Test("Idle app is prewarmed automatically when software output volume is below unity")
  func idleAppPrewarmedForSoftwareVolumeOutputAndReusedOnStart() async throws {
    let settings = InMemoryControlSettingsStore(explicitUserCaptureEnabled: true)
    let runtime = ControlledRoutingRuntime()
    let controller = makeController(settings: settings, runtime: runtime)

    controller.observeOutputs([softwareVolumeOutput], defaultUID: "hdmi")
    controller.observeApplications([idleApp])
    await controller.waitForCurrentWork()

    #expect(runtime.requests.count == 1)
    #expect(controller.activeDeviceUIDs(for: idleApp.identifier) == ["hdmi"])
    let route = try #require(runtime.handle("hdmi"))
    #expect(route.commits.count == 1)
    #expect(!route.retired)

    // Starting playback with the same processRevision reuses the prewarmed route immediately.
    controller.observeApplications([runningApp])
    await controller.waitForCurrentWork()

    #expect(runtime.requests.count == 1)
    #expect(route.commits.count == 1)
    #expect(!route.retired)
    await controller.shutdown()
  }

  @Test("Idle app is prewarmed when app gain, EQ, AutoEQ, loudness, or explicit route is active")
  func idleAppPrewarmedWhenProcessingIsConfigured() async {
    let profile = AutoEQProfile(
      id: "profile-1", name: "Test", source: .bundled, preampDB: -6,
      filters: [AutoEQFilter(type: .peaking, frequency: 1000, gainDB: -6, q: 1)])

    // 1. Per-app reduced volume
    do {
      let settings = InMemoryControlSettingsStore(explicitUserCaptureEnabled: true)
      settings.setVolume(for: idleApp.identifier, to: 0.4)
      let runtime = ControlledRoutingRuntime()
      let controller = makeController(settings: settings, runtime: runtime)
      controller.observeOutputs([unityOutput], defaultUID: "speakers")
      controller.observeApplications([idleApp])
      await controller.waitForCurrentWork()
      #expect(runtime.requests.count == 1)
      await controller.shutdown()
    }

    // 2. Non-flat enabled EQ
    do {
      let settings = InMemoryControlSettingsStore(explicitUserCaptureEnabled: true)
      settings.setEQSettings(EQPreset.bassBoost.settings, for: idleApp.identifier)
      let runtime = ControlledRoutingRuntime()
      let controller = makeController(settings: settings, runtime: runtime)
      controller.observeOutputs([unityOutput], defaultUID: "speakers")
      controller.observeApplications([idleApp])
      await controller.waitForCurrentWork()
      #expect(runtime.requests.count == 1)
      await controller.shutdown()
    }

    // 3. Enabled AutoEQ on target output
    do {
      let settings = InMemoryControlSettingsStore(explicitUserCaptureEnabled: true)
      settings.setAutoEQSelection(
        for: "speakers", to: AutoEQSelection(profileID: profile.id, isEnabled: true))
      let runtime = ControlledRoutingRuntime()
      let controller = makeController(
        settings: settings, runtime: runtime,
        profileLookup: { $0 == profile.id ? profile : nil })
      controller.observeOutputs([unityOutput], defaultUID: "speakers")
      controller.observeApplications([idleApp])
      await controller.waitForCurrentWork()
      #expect(runtime.requests.count == 1)
      await controller.shutdown()
    }

    // 4. Explicit non-default route
    do {
      let settings = InMemoryControlSettingsStore(explicitUserCaptureEnabled: true)
      settings.setDeviceRouting(for: idleApp.identifier, deviceUID: "hdmi")
      let runtime = ControlledRoutingRuntime()
      let controller = makeController(settings: settings, runtime: runtime)
      controller.observeOutputs(
        [
          unityOutput,
          AudioOutputDescriptor(
            uid: "hdmi", bindingRevision: 1, supportsAutoEQ: false, processingGain: 1, volume: 1,
            isMuted: false),
        ], defaultUID: "speakers")
      controller.observeApplications([idleApp])
      await controller.waitForCurrentWork()
      #expect(runtime.requests.count == 1)
      await controller.shutdown()
    }
  }

  @Test("Pausing retains the route when processing is active and releases it for unity passthrough")
  func pauseRetainsProcessedRouteAndReleasesUnityRoute() async throws {
    let settings = InMemoryControlSettingsStore(explicitUserCaptureEnabled: true)
    let runtime = ControlledRoutingRuntime()
    let controller = makeController(settings: settings, runtime: runtime)

    controller.observeOutputs([unityOutput], defaultUID: "speakers")
    controller.observeApplications([runningApp])
    await controller.waitForCurrentWork()
    let firstRoute = try #require(runtime.handle("speakers"))
    #expect(firstRoute.commits.count == 1)

    // Pause while at unity passthrough -> route is retired to avoid holding idle audio hardware.
    controller.observeApplications([idleApp])
    try await runtime.wait("retired:speakers")
    #expect(firstRoute.retired)
    #expect(controller.activeDeviceUIDs(for: idleApp.identifier).isEmpty)

    // Lower volume while idle -> immediately prewarms before playback resumes.
    controller.perform(.setGain(identifier: idleApp.identifier, gain: 0.3))
    await controller.waitForCurrentWork()
    #expect(runtime.requests.count == 2)
    #expect(controller.activeDeviceUIDs(for: idleApp.identifier) == ["speakers"])
    let secondRoute = try #require(runtime.handles.last)
    #expect(!secondRoute.retired)

    // Resume and pause again -> stays alive because gain != 1.0.
    controller.observeApplications([runningApp])
    await controller.waitForCurrentWork()
    controller.observeApplications([idleApp])
    await controller.waitForCurrentWork()
    #expect(!secondRoute.retired)
    #expect(runtime.requests.count == 2)
    await controller.shutdown()
  }

  @Test("Returning an idle app to unity passthrough releases its prewarmed route")
  func resettingIdleAppToUnityReleasesPrewarmedRoute() async throws {
    let settings = InMemoryControlSettingsStore(explicitUserCaptureEnabled: true)
    settings.setVolume(for: idleApp.identifier, to: 0.4)
    let runtime = ControlledRoutingRuntime()
    let controller = makeController(settings: settings, runtime: runtime)

    controller.observeOutputs([unityOutput], defaultUID: "speakers")
    controller.observeApplications([idleApp])
    await controller.waitForCurrentWork()
    let route = try #require(runtime.handle("speakers"))
    #expect(!route.retired)

    controller.perform(.setGain(identifier: idleApp.identifier, gain: 1.0))
    try await runtime.wait("retired:speakers")
    #expect(route.retired)
    #expect(controller.activeDeviceUIDs(for: idleApp.identifier).isEmpty)
    await controller.shutdown()
  }
}
