import AppTestSupport
import AudioToolbox
import FineTuneControl
import FineTuneDomain
import Foundation
import Observation
import Testing

@testable import FineTune
@testable import FineTunePlatform

@Suite("App composition: System alert silencing")
@MainActor
struct SystemAlertSilencingTests {
  @Test("Only a software mute of the system-sounds device needs the OS alert mirror")
  func policy() {
    #expect(!SystemAlertSilencing.shouldSilence(nil))
    #expect(
      !SystemAlertSilencing.shouldSilence(
        SystemAlertSilencingTarget(deviceUID: "speaker", tier: .hardware, isMuted: true)))
    #expect(
      !SystemAlertSilencing.shouldSilence(
        SystemAlertSilencingTarget(deviceUID: "speaker", tier: .ddc, isMuted: true)))
    #expect(
      !SystemAlertSilencing.shouldSilence(
        SystemAlertSilencingTarget(deviceUID: "speaker", tier: .software, isMuted: false)))
    #expect(
      SystemAlertSilencing.shouldSilence(
        SystemAlertSilencingTarget(deviceUID: "speaker", tier: .software, isMuted: true)))
  }

  @Test("A software mute saves and zeroes the alert volume; unmuting restores it")
  func muteRoundTrip() async {
    let fixture = SilencingFixture()
    defer { fixture.cleanUp() }
    fixture.silencing.start()
    await fixture.silencing.awaitTransitions()
    #expect(fixture.alertVolume.observedVolume == 0.8)
    #expect(!fixture.silencing.isSilenced)

    fixture.silencing.update(target: .init(deviceUID: "speaker", tier: .software, isMuted: true))
    await fixture.silencing.awaitTransitions()
    #expect(fixture.silencing.isSilenced && fixture.silencing.lastError == nil)
    #expect(fixture.alertVolume.observedVolume == 0)
    #expect(fixture.settings.alertVolumeBeforeMuteSilencing == 0.8)
    #expect(fixture.scripts.currentPercent == 0)

    fixture.silencing.update(target: .init(deviceUID: "speaker", tier: .software, isMuted: false))
    await fixture.silencing.awaitTransitions()
    #expect(!fixture.silencing.isSilenced)
    #expect(fixture.alertVolume.observedVolume == 0.8)
    #expect(fixture.settings.alertVolumeBeforeMuteSilencing == nil)
    #expect(fixture.scripts.currentPercent == 80)
  }

  @Test(
    "Muting snapshots the current OS alert level and refuses a stale one", arguments: [true, false])
  func muteAfterExternalAlertChange(readSucceeds: Bool) async {
    let fixture = SilencingFixture()
    defer { fixture.cleanUp() }
    fixture.silencing.start()
    await fixture.silencing.awaitTransitions()
    _ = fixture.scripts.runBlocking(script: "set volume alert volume 45")
    if !readSucceeds { fixture.scripts.rejectNextRead() }
    fixture.silencing.update(target: .init(deviceUID: "speaker", tier: .software, isMuted: true))
    await fixture.silencing.awaitTransitions()
    #expect(fixture.silencing.isSilenced == readSucceeds)
    #expect((fixture.silencing.lastError == nil) == readSucceeds)
    #expect(fixture.settings.alertVolumeBeforeMuteSilencing == (readSucceeds ? 0.45 : nil))
    #expect(fixture.scripts.currentPercent == (readSucceeds ? 0 : 45))
    fixture.silencing.update(target: nil)
    await fixture.silencing.awaitTransitions()
    #expect(fixture.scripts.currentPercent == 45)
  }

  @Test("A failed save prevents the OS mute before it can strand the user at zero")
  func muteRequiresDurableRestoreValue() async throws {
    let fixture = SilencingFixture()
    defer { fixture.cleanUp() }
    try Data().write(to: fixture.directory)
    fixture.silencing.start()
    fixture.silencing.update(target: .init(deviceUID: "speaker", tier: .software, isMuted: true))
    await fixture.silencing.awaitTransitions()
    #expect(fixture.settings.lastSaveError != nil && fixture.silencing.lastError != nil)
    #expect(!fixture.silencing.isSilenced && fixture.settings.alertVolumeBeforeMuteSilencing == nil)
    #expect(fixture.scripts.calls.allSatisfy { $0.hasPrefix("get ") })
    #expect(fixture.scripts.currentPercent == 80)
  }

  @Test("An applied mute with missing readback remains recoverable across settings reset")
  func unconfirmedMuteKeepsRestoreValue() async {
    let fixture = SilencingFixture()
    defer { fixture.cleanUp() }
    fixture.scripts.corruptNextWriteReadback()
    fixture.silencing.start()
    fixture.silencing.update(target: .init(deviceUID: "speaker", tier: .software, isMuted: true))
    await fixture.silencing.awaitTransitions()
    #expect(fixture.scripts.currentPercent == 0)
    #expect(fixture.settings.alertVolumeBeforeMuteSilencing == 0.8)
    fixture.settings.resetAllSettings()
    fixture.settings.flushSync()
    let reloaded = SettingsManager(
      directory: fixture.directory, launchAtLoginService: SilencingLoginService())
    #expect(reloaded.alertVolumeBeforeMuteSilencing == 0.8)
    fixture.silencing.update(target: nil)
    await fixture.silencing.awaitTransitions()
    #expect(fixture.scripts.currentPercent == 80)
    #expect(fixture.settings.alertVolumeBeforeMuteSilencing == nil)
  }

  @Test("An unchanged destination retries a failed restore when the next observation arrives")
  func retryRestoreForSameTarget() async {
    let fixture = SilencingFixture()
    defer { fixture.cleanUp() }
    fixture.silencing.start()
    fixture.silencing.update(target: .init(deviceUID: "speaker", tier: .software, isMuted: true))
    await fixture.silencing.awaitTransitions()

    fixture.scripts.setWriteStatus(1)
    let unmuted = SystemAlertSilencingTarget(deviceUID: "speaker", tier: .software, isMuted: false)
    fixture.silencing.update(target: unmuted)
    await fixture.silencing.awaitTransitions()
    #expect(fixture.silencing.lastError != nil)
    #expect(fixture.settings.alertVolumeBeforeMuteSilencing == 0.8)
    #expect(fixture.scripts.currentPercent == 0)

    fixture.scripts.setWriteStatus(0)
    fixture.silencing.update(target: unmuted)
    await fixture.silencing.awaitTransitions()
    #expect(!fixture.silencing.isSilenced && fixture.silencing.lastError == nil)
    #expect(fixture.settings.alertVolumeBeforeMuteSilencing == nil)
    #expect(fixture.scripts.currentPercent == 80)
    let calls = fixture.scripts.calls
    fixture.silencing.update(target: unmuted)
    await fixture.silencing.awaitTransitions()
    #expect(fixture.scripts.calls == calls)
  }

  @Test(
    "An applied restore with lost confirmation cannot leave the next software mute audible",
    arguments: [true, false])
  func unconfirmedRestoreCanMuteAgain(verificationSucceeds: Bool) async {
    let fixture = SilencingFixture()
    defer { fixture.cleanUp() }
    let muted = SystemAlertSilencingTarget(deviceUID: "speaker", tier: .software, isMuted: true)
    fixture.silencing.start()
    fixture.silencing.update(target: muted)
    await fixture.silencing.awaitTransitions()
    fixture.scripts.corruptNextWriteReadback()
    if !verificationSucceeds { fixture.scripts.rejectNextRead() }
    fixture.silencing.update(target: nil)
    await fixture.silencing.awaitTransitions()
    #expect(fixture.scripts.currentPercent == 80)
    #expect((fixture.settings.alertVolumeBeforeMuteSilencing == nil) == verificationSucceeds)
    #expect((fixture.silencing.lastError == nil) == verificationSucceeds)

    fixture.silencing.update(target: muted)
    await fixture.silencing.awaitTransitions()
    #expect(fixture.silencing.isSilenced && fixture.silencing.lastError == nil)
    #expect(fixture.scripts.currentPercent == 0)
    #expect(fixture.settings.alertVolumeBeforeMuteSilencing == 0.8)
    await fixture.silencing.stop()
    #expect(fixture.scripts.currentPercent == 80)
  }

  @Test("Queued target changes cannot mute the OS after termination")
  func terminationDisarmsEarlierTransitions() async {
    let fixture = SilencingFixture()
    defer { fixture.cleanUp() }
    fixture.silencing.start()
    await fixture.silencing.awaitTransitions()
    for device in ["first", "second"] {
      fixture.silencing.update(target: .init(deviceUID: device, tier: .software, isMuted: true))
    }
    fixture.silencing.prepareForTermination()
    await fixture.silencing.awaitTransitions()
    #expect(fixture.scripts.currentPercent == 80 && !fixture.silencing.isSilenced)
    #expect(fixture.settings.alertVolumeBeforeMuteSilencing == nil)
  }

  @Test("Hardware and DDC mutes stay passive and repeated projections do no work")
  func passiveTiers() async {
    let fixture = SilencingFixture()
    defer { fixture.cleanUp() }
    fixture.silencing.start()
    await fixture.silencing.awaitTransitions()

    for tier in [VolumeControlTier.hardware, .ddc] {
      let target = SystemAlertSilencingTarget(deviceUID: "speaker", tier: tier, isMuted: true)
      fixture.silencing.update(target: target)
      fixture.silencing.update(target: target)
      await fixture.silencing.awaitTransitions()
      #expect(!fixture.silencing.isSilenced && fixture.silencing.lastError == nil)
    }
    #expect(fixture.settings.alertVolumeBeforeMuteSilencing == nil)
    #expect(fixture.scripts.calls.allSatisfy { $0.hasPrefix("get ") })
  }

  @Test("An interrupted silencing is restored before the current mute is captured again")
  func interruptedRestoreRunsFirst() async {
    let fixture = SilencingFixture(percent: 0)
    defer { fixture.cleanUp() }
    fixture.settings.setAlertVolumeBeforeMuteSilencing(0.5)

    fixture.silencing.start()
    await fixture.silencing.awaitTransitions()
    #expect(fixture.alertVolume.observedVolume == 0.5)
    #expect(fixture.scripts.currentPercent == 50)
    #expect(fixture.settings.alertVolumeBeforeMuteSilencing == nil)
    #expect(!fixture.silencing.isSilenced)

    fixture.silencing.update(target: .init(deviceUID: "speaker", tier: .software, isMuted: true))
    await fixture.silencing.awaitTransitions()
    #expect(fixture.silencing.isSilenced)
    #expect(fixture.settings.alertVolumeBeforeMuteSilencing == 0.5)
    #expect(fixture.scripts.currentPercent == 0)
  }

  @Test("A rejected silence write keeps the alert volume and reports the failure")
  func rejectedSilence() async {
    let fixture = SilencingFixture()
    defer { fixture.cleanUp() }
    fixture.silencing.start()
    await fixture.silencing.awaitTransitions()
    fixture.scripts.setWriteStatus(1)

    fixture.silencing.update(target: .init(deviceUID: "speaker", tier: .software, isMuted: true))
    await fixture.silencing.awaitTransitions()
    #expect(!fixture.silencing.isSilenced)
    #expect(fixture.silencing.lastError != nil)
    #expect(fixture.settings.alertVolumeBeforeMuteSilencing == nil)
    #expect(fixture.alertVolume.observedVolume == 0.8)
    #expect(fixture.scripts.currentPercent == 80)
  }

  @Test("Will-terminate restores the saved alert volume without awaiting")
  func terminationRestore() async {
    let fixture = SilencingFixture()
    defer { fixture.cleanUp() }
    fixture.silencing.start()
    await fixture.silencing.awaitTransitions()
    fixture.silencing.update(target: .init(deviceUID: "speaker", tier: .software, isMuted: true))
    await fixture.silencing.awaitTransitions()
    #expect(fixture.scripts.currentPercent == 0)

    fixture.silencing.prepareForTermination()
    #expect(fixture.scripts.currentPercent == 80)
    #expect(fixture.settings.alertVolumeBeforeMuteSilencing == 0.8)
    #expect(!fixture.silencing.isSilenced)
  }

  @Test("Stopping the silencing owner restores an active mute")
  func stopRestores() async {
    let fixture = SilencingFixture()
    defer { fixture.cleanUp() }
    fixture.silencing.start()
    await fixture.silencing.awaitTransitions()
    fixture.silencing.update(target: .init(deviceUID: "speaker", tier: .software, isMuted: true))
    await fixture.silencing.awaitTransitions()
    #expect(fixture.scripts.currentPercent == 0)

    await fixture.silencing.stop()
    #expect(fixture.scripts.currentPercent == 80)
    #expect(fixture.settings.alertVolumeBeforeMuteSilencing == nil)
  }
}

@Suite("App composition: DeviceControlModel and DeviceInspectorModel wiring", .serialized)
@MainActor
struct DeviceControlWiringTests {
  @Test("Seeded device projection before start performs zero HAL queries")
  func projectionBeforeStart() {
    let rig = DeviceWiringFixture(useLiveDetection: true)
    defer { rig.cleanUp() }
    let rows = rig.model.outputDevices
    #expect(rows.map(\.id) == ["speaker", "other"])
    #expect(rows.allSatisfy { $0.volume == nil && !$0.canSetVolume && !$0.canSetMute })
    #expect(rows.allSatisfy { $0.automaticBackend == nil })
    #expect(rig.hal.queries == 0)
  }

  @Test("AudioController device commands route through DeviceControlModel to HAL and preferences")
  func controllerToDeviceControlModelWiring() async {
    let rig = DeviceWiringFixture()
    defer { rig.cleanUp() }
    #expect(rig.hal.reads == 0 && rig.hal.writes.isEmpty)
    rig.start()
    rig.hal.writes.removeAll()

    rig.controller.perform(.setDeviceGain(scope: .output, uid: "speaker", gain: 0.6))
    #expect(rig.output.volumes[10] == 0.6 && rig.model.outputDevices.first?.volume == 0.6)

    rig.controller.perform(.setDeviceGain(scope: .input, uid: "mic", gain: 0.4))
    #expect(rig.model.inputDevices.first?.volume == 0.4)
    #expect(
      rig.hal.writes.suffix(2).map(\.selector) == [
        kAudioDevicePropertyMute, kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
      ])

    rig.controller.perform(.setDefaultDevice(scope: .input, uid: "mic"))
    rig.controller.perform(.setDefaultDevice(scope: .output, uid: "other"))
    #expect(rig.preferences.selected == ["mic"] && rig.settings.preferredInputDeviceUID == "mic")
    #expect(rig.preferences.selectedOutputs == ["other"] && rig.output.defaultDeviceUID == "other")

    rig.controller.perform(.setDevicePriority(scope: .output, connectedUIDs: ["other", "speaker"]))
    rig.controller.perform(.setDeviceHidden(scope: .output, uid: "speaker", hidden: true))
    #expect(rig.model.outputDevices.map(\.id) == ["other", "speaker"])
    #expect(rig.model.outputDevices.last?.isHidden == true)

    rig.controller.perform(.setDefaultDevice(scope: .output, uid: "missing"))
    #expect(
      rig.model.lastError == DeviceBackendError.unavailableDevice("missing").localizedDescription)
    #expect(rig.controller.commandFailure?.message == rig.model.lastError)

    rig.hal.failWrites = true
    rig.controller.perform(.setDeviceGain(scope: .output, uid: "speaker", gain: 0.8))
    #expect(rig.controller.commandFailure != nil && rig.model.lastError != nil)
    await rig.stop()
    #expect(await rig.asyncPorts.closes == 1)
    #expect(rig.provider.starts == 0 && rig.provider.stops == 0)
  }

  @Test(
    "Manual system sounds stay separate from default output, and follow-default uses shared flag")
  func systemSoundActions() async {
    let rig = DeviceWiringFixture()
    defer { rig.cleanUp() }
    rig.start()
    rig.model.backendActions.setSystemOutput("other")
    #expect(
      rig.model.backend.systemOutputUID == "other" && !rig.settings.isSystemSoundsFollowingDefault)
    #expect(rig.output.defaultDeviceUID == "speaker")

    let defaultKey = WiringHAL.Key(
      object: .system, selector: kAudioHardwarePropertyDefaultOutputDevice,
      scope: kAudioObjectPropertyScopeGlobal)
    rig.hal.failedReads.insert(defaultKey)
    rig.output.refreshOutputDeviceStates()
    rig.model.backendActions.setSystemFollowDefault()
    #expect(rig.model.backend.systemOutputUID == "other" && rig.model.lastError != nil)

    rig.hal.failedReads.remove(defaultKey)
    rig.output.refreshOutputDeviceStates()
    rig.model.devicesDidChange()
    #expect(
      rig.model.backend.systemOutputUID == "speaker" && rig.settings.isSystemSoundsFollowingDefault)
    await rig.stop()
  }

  @Test("A rejected system-sound selection preserves the active follow-default preference")
  func rejectedSystemSoundSelection() async {
    let rig = DeviceWiringFixture()
    defer { rig.cleanUp() }
    rig.settings.setSystemSoundsFollowDefault(true)
    rig.start()
    rig.hal.failWrites = true
    rig.model.backendActions.setSystemOutput("other")
    #expect(rig.model.lastError != nil)
    #expect(rig.settings.isSystemSoundsFollowingDefault)
    #expect(rig.model.backend.systemOutputUID == "speaker")
    await rig.stop()
  }

  @Test(
    "An accepted system-sound selection stays manual through observation failures",
    arguments: [true, false])
  func systemSelectionSurvivesObservationError(listenerFailure: Bool) async {
    let rig = DeviceWiringFixture()
    defer { rig.cleanUp() }
    let key = WiringHAL.Key(
      object: .system, selector: kAudioHardwarePropertyDefaultSystemOutputDevice,
      scope: kAudioObjectPropertyScopeGlobal)
    rig.settings.setSystemSoundsFollowDefault(true)
    if listenerFailure { rig.hal.failedListeners.insert(key) }
    rig.start()
    if !listenerFailure { rig.hal.failedReads.insert(key) }
    rig.model.backendActions.setSystemOutput("other")
    #expect(rig.model.lastError != nil)
    #expect(!rig.settings.isSystemSoundsFollowingDefault)
    #expect(rig.model.backend.systemOutputUID == (listenerFailure ? "other" : nil))
    rig.hal.failedListeners.remove(key)
    rig.hal.failedReads.remove(key)
    rig.model.devicesDidChange()
    #expect(rig.model.backend.systemOutputUID == "other")
    #expect(rig.model.lastError == nil)
    #expect(rig.hal.writes.filter { $0 == key }.count == 1)
    await rig.stop()
  }

  @Test(
    "An external system-sound selection waits for a known regular output before ending follow mode",
    arguments: [false, true], [false, true])
  func externalSystemSoundSelection(defaultAlsoMoves: Bool, readFails: Bool) async {
    let rig = DeviceWiringFixture()
    defer { rig.cleanUp() }
    rig.settings.setSystemSoundsFollowDefault(true)
    rig.start()
    rig.hal.writes.removeAll()
    let regular = WiringHAL.Key(
      object: .system, selector: kAudioHardwarePropertyDefaultOutputDevice,
      scope: kAudioObjectPropertyScopeGlobal)
    let system = WiringHAL.Key(
      object: .system, selector: kAudioHardwarePropertyDefaultSystemOutputDevice,
      scope: kAudioObjectPropertyScopeGlobal)
    if readFails { rig.hal.failedReads.insert(regular) }
    rig.hal.values[system] = AudioDeviceID(11)
    if defaultAlsoMoves { rig.hal.values[regular] = AudioDeviceID(11) }
    // HAL can deliver the system callback before its regular-output counterpart.
    rig.hal.emit(system.selector)
    if readFails {
      rig.model.settingsDidChange()
      #expect(rig.model.backend.followsDefault)
      #expect(rig.model.backend.systemOutputUID == "other")
      #expect(!rig.output.hasCurrentDefaultOutput)
      rig.hal.failedReads.remove(regular)
    }
    if readFails || defaultAlsoMoves { rig.hal.emit(regular.selector) }
    rig.model.settingsDidChange()
    #expect(rig.model.backend.followsDefault == defaultAlsoMoves)
    #expect(rig.model.backend.systemOutputUID == "other")
    #expect(rig.hal.writes.isEmpty)
    await rig.stop()
  }

  @Test(
    "Follow mode resynchronizes to the live default when the first system-output sample recovers",
    arguments: [false, true])
  func followAfterUnavailableStartup(defaultAlsoMoves: Bool) async {
    let rig = DeviceWiringFixture()
    defer { rig.cleanUp() }
    let key = WiringHAL.Key(
      object: .system, selector: kAudioHardwarePropertyDefaultSystemOutputDevice,
      scope: kAudioObjectPropertyScopeGlobal)
    rig.settings.setSystemSoundsFollowDefault(true)
    rig.hal.values[key] = AudioDeviceID(11)
    rig.hal.failedReads.insert(key)
    rig.start()
    #expect(rig.model.backend.systemOutputUID == nil && rig.hal.writes.isEmpty)
    rig.hal.failedReads.remove(key)
    if defaultAlsoMoves {
      rig.hal.values[
        .init(
          object: .system, selector: kAudioHardwarePropertyDefaultOutputDevice,
          scope: kAudioObjectPropertyScopeGlobal)] = AudioDeviceID(11)
    }
    rig.hal.emit(key.selector)
    #expect(rig.model.backend.followsDefault)
    #expect(rig.model.backend.systemOutputUID == (defaultAlsoMoves ? "other" : "speaker"))
    #expect(rig.hal.writes == (defaultAlsoMoves ? [] : [key]))
    await rig.stop()
  }

  @Test("A stale system destination cannot mute alerts or trigger a follow-default write")
  func unreadableAlertDestination() async {
    let rig = DeviceWiringFixture()
    defer { rig.cleanUp() }
    rig.settings.setSystemSoundsFollowDefault(true)
    rig.settings.setDeviceVolumeTierOverride(for: "speaker", to: .software)
    rig.start()
    await rig.model.awaitAlertSilencing()
    let key = WiringHAL.Key(
      object: .system, selector: kAudioHardwarePropertyDefaultSystemOutputDevice,
      scope: kAudioObjectPropertyScopeGlobal)
    rig.hal.failedReads.insert(key)
    rig.hal.writes.removeAll()
    rig.model.devicesDidChange()
    rig.controller.perform(.setDeviceMuted(scope: .output, uid: "speaker", muted: true))
    await rig.model.awaitAlertSilencing()
    #expect(
      !rig.model.backend.alertVolumeSilenced && rig.settings.alertVolumeBeforeMuteSilencing == nil)
    #expect(!rig.hal.writes.contains(key))
    rig.hal.failedReads.remove(key)
    rig.model.devicesDidChange()
    await rig.model.awaitAlertSilencing()
    #expect(rig.model.backend.alertVolumeSilenced)
    await rig.stop()
  }

  @Test("Rapid display edits build on pending steps without claiming hardware confirmation")
  func pendingDDCSteps() async {
    let rig = DeviceWiringFixture(useLiveDetection: true, withDisplay: true)
    defer { rig.cleanUp() }
    rig.start()
    await rig.ddc.probe()
    rig.output.refreshOutputDeviceStates()
    #expect(rig.model.outputDevices.first?.backend == .ddc)
    let step = AudioCommand.stepDeviceVolume(
      scope: .output, uid: "speaker", isUp: true, shift: false)
    rig.controller.perform(step)
    #expect(rig.ddc.states["speaker"]?.requestedPercent == 56)
    rig.controller.perform(step)
    #expect(rig.ddc.states["speaker"]?.requestedPercent == 62)
    #expect(rig.model.mediaKeyDevice?.gain == 0.62)
    #expect(rig.output.volumes[10] == 0.5 && rig.output.muteStates[10] == false)

    rig.controller.perform(.setDeviceMuted(scope: .output, uid: "speaker", muted: true))
    #expect(rig.settings.getDDCSavedVolume(for: "speaker") == 62)
    #expect(rig.output.muteStates[10] == false)
    #expect(rig.model.mediaKeyDevice?.muted == true)
    rig.controller.perform(.setDeviceGain(scope: .output, uid: "speaker", gain: 0.45))
    #expect(!rig.settings.getDDCMuteState(for: "speaker"))
    await rig.ddc.waitForCurrentWrites()
    #expect(rig.ddc.states["speaker"]?.observedPercent == 45)
    #expect(rig.ddc.states["speaker"]?.isMuted == false)
    await rig.stop()
  }

  @Test("Wake picks up replacement devices and their saved corrections without another HAL event")
  func wakeReconcilesReplacementDevices() async throws {
    let rig = DeviceWiringFixture()
    defer { rig.cleanUp() }
    let files = try ProfileFileStore(directory: rig.directory.appendingPathComponent("Profiles"))
    try files.writeCatalog([
      AutoEQCatalogEntry(
        id: "headset", name: "Headset", measuredBy: "source", relativePath: "source/Headset")
    ])
    try files.writeFetchedText("Filter 1: ON PK Fc 500 Hz Gain 2 dB Q 1", id: "headset")
    let profiles = AutoEQProfileRepository(
      cache: AutoEQProfileCache(), files: files, transport: WiringOfflineTransport())
    rig.settings.setAutoEQSelection(
      for: "headset", to: AutoEQSelection(profileID: "headset", isEnabled: true))
    let graph = ApplicationGraph(
      settings: rig.settings, profiles: profiles, devices: rig.provider,
      processes: AudioProcessMonitor(), volumes: rig.output, runtime: RoutingProbeRuntime(),
      readOutputFailure: { nil }, readDefaultRoutingDecision: { .followObserved },
      deviceCommand: rig.model.perform)
    let input = InputDevicePolicyController(
      settings: rig.settings, setDefaultInput: { _ in Issue.record("Unexpected input switch") })
    let output = OutputDevicePolicyController(
      settings: rig.settings, setDefaultOutput: { _ in Issue.record("Unexpected output switch") })
    rig.start()
    graph.autoEQAutomation.start()
    defer { graph.autoEQAutomation.stop() }
    await graph.autoEQAutomation.ensureCatalogLoaded()?.value
    #expect(profiles.profile(for: "headset") == nil)
    #expect(rig.model.inputDevices.first?.volume == 0.3)
    input.suspend()
    output.suspend()
    await graph.controller.shutdown()
    rig.provider.inputDevices = [WiringDevices.device(20, "new-mic")]
    rig.provider.outputDevices[1] = AudioDevice(
      id: 11, uid: "headset", name: "Headset", icon: nil, supportsAutoEQ: true)
    let (changes, sink) = AsyncStream<Void>.makeStream()
    withObservationTracking {
      _ = profiles.profile(for: "headset")
    } onChange: {
      sink.yield(())
    }
    ProductionRoot.resumeAudio(
      graph: graph, inputPolicy: input, outputPolicy: output,
      refreshDeviceControls: rig.model.devicesDidChange, observeCurrentPolicies: {})
    #expect(rig.model.inputDevices.first?.id == "new-mic")
    #expect(rig.model.inputDevices.first?.volume == 0.3)
    #expect(rig.output.defaultInputDeviceUID == "new-mic")
    if graph.autoEQAutomation.presentation(for: "headset").isResolving {
      try await waitForTestStreamElement(
        of: changes, finishing: sink, waitedFor: "restoration of the new output's cached profile")
    }
    #expect(profiles.profile(for: "headset")?.name == "Headset")
    #expect(rig.hal.writes.isEmpty)
    await graph.controller.shutdown()
    await rig.stop()
  }

  @Test("Resetting settings immediately replaces the software levels with live hardware readback")
  func resetReleasesCachedDeviceState() async throws {
    let rig = DeviceWiringFixture()
    defer { rig.cleanUp() }
    let graph = ApplicationGraph(
      settings: rig.settings,
      profiles: try AutoEQProfileRepository(
        directory: rig.directory.appendingPathComponent("Profiles"), cache: AutoEQProfileCache()),
      devices: AudioDeviceMonitor(), processes: AudioProcessMonitor(), volumes: rig.output,
      runtime: RoutingProbeRuntime(), readOutputFailure: { nil },
      readDefaultRoutingDecision: { .followObserved }, deviceCommand: rig.model.perform)
    rig.settings.setDeviceVolumeTierOverride(for: "speaker", to: .software)
    rig.settings.setSoftwareDeviceVolume(for: "speaker", to: 0.75)
    rig.settings.setSoftwareDeviceMuteState(for: "speaker", to: true)
    rig.start()
    await rig.model.awaitAlertSilencing()
    #expect(rig.output.volumes[10] == 0.75 && rig.output.muteStates[10] == true)
    #expect(rig.model.backend.alertVolumeSilenced)
    rig.hal.writes.removeAll()
    graph.bindings.resetAllSettings()
    rig.model.settingsDidChange()
    await rig.model.awaitAlertSilencing()
    #expect(rig.output.outputVolumeBackend(for: 10) == .hardware)
    #expect(rig.output.volumes[10] == 0.25 && rig.output.muteStates[10] == false)
    #expect(!rig.model.backend.alertVolumeSilenced)
    #expect(rig.hal.writes.isEmpty)
    await rig.stop()
  }

  @Test("Device recovery re-probes DDC even when the output device list is unchanged")
  func ddcRecoversAfterDiscoveryFailureWithUnchangedDevices() async throws {
    let rig = DeviceWiringFixture()
    defer { rig.cleanUp() }
    rig.ddcCandidatesFailure = DeviceBackendError.operationFailed(
      "Audio device discovery is unavailable.")
    rig.start()
    await rig.ddc.probe()
    #expect(rig.model.lastError == "Audio device discovery is unavailable.")

    rig.ddcCandidatesFailure = nil
    rig.model.devicesDidChange()
    for _ in 0..<20 where rig.model.lastError != nil {
      await Task.yield()
    }
    #expect(rig.model.lastError == nil)
    await rig.stop()
  }

  @Test("DeviceInspectorModel observes sample-rate and hog changes and stops cleanly")
  func inspectorLiveObservations() {
    let hal = WiringHAL()
    hal.prepareInspector(device: 999, rate: 48_000, hogOwner: -1, input: true)
    var lookups = 0
    let device = AudioDevice(
      id: 999, uid: "unit-device", name: "Unit microphone", icon: nil, supportsAutoEQ: false)
    let model = DeviceInspectorModel(
      device: device, transport: .usb, isInput: true, reader: hal, writer: hal, observer: hal,
      resolveUID: { uid in
        #expect(uid == "unit-device")
        lookups += 1
        return 999
      })
    #expect(hal.reads == 0 && lookups == 0 && hal.activeObservations == 0)
    model.start()
    model.start()
    #expect(model.info?.sampleRate == 48_000)
    #expect(hal.activeObservations == 2)
    hal.prepareInspector(device: 999, rate: 44_100, hogOwner: 123, input: true)
    hal.emit(kAudioDevicePropertyNominalSampleRate)
    #expect(model.info?.sampleRate == 44_100 && model.info?.hogModeOwner == 123)
    #expect(model.error == nil)
    let callbacks = hal.callbacks.map(\.callback)
    model.stop()
    model.stop()
    let reads = hal.reads
    for callback in callbacks { callback() }
    #expect(hal.reads == reads && hal.activeObservations == 0)
  }

  @Test("DeviceInspectorModel writes resolve the current UID and surface unavailability errors")
  func inspectorUIDAndWriteFailure() {
    let hal = WiringHAL()
    hal.prepareInspector(device: 1001, rate: 48_000, hogOwner: -1, input: false)
    var available = true
    let device = AudioDevice(
      id: 999, uid: "unit-device", name: "Unit speaker", icon: nil, supportsAutoEQ: false)
    let model = DeviceInspectorModel(
      device: device, transport: .usb, reader: hal, writer: hal, observer: hal,
      resolveUID: { _ in
        guard available else { throw DeviceBackendError.unavailableDevice("unit-device") }
        return 1001
      })
    model.start()
    model.selectSampleRate(44_100)
    #expect(hal.writtenObjects == [1001])
    #expect(model.info?.sampleRate == 44_100)
    available = false
    model.selectSampleRate(96_000)
    #expect(hal.writtenObjects == [1001] && model.error != nil)
    #expect(model.info?.sampleRate == 44_100)
    model.stop()
  }
}

@MainActor
private final class SilencingFixture {
  let directory: URL
  let scripts: AlertVolumeScripts
  let settings: SettingsManager
  let alertVolume: AlertVolumeBackend
  let silencing: SystemAlertSilencing

  init(percent: Int = 80) {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "system-alert-silencing-\(UUID())")
    scripts = AlertVolumeScripts(percent: percent)
    settings = SettingsManager(
      directory: directory, launchAtLoginService: SilencingLoginService())
    alertVolume = AlertVolumeBackend(
      scriptRunner: scripts, clock: DeviceBackendClock { _ in })
    silencing = SystemAlertSilencing(alertVolume: alertVolume, settings: settings)
  }

  func cleanUp() {
    precondition(directory.lastPathComponent.hasPrefix("system-alert-silencing-"))
    try? FileManager.default.removeItem(at: directory)
  }
}

private final class SilencingLoginService: LaunchAtLoginService {
  var isEnabled = false
  func setEnabled(_ enabled: Bool) throws { isEnabled = enabled }
}

private final class AlertVolumeScripts: DeviceScriptRunning, @unchecked Sendable {
  private let lock = NSLock()
  private var percent: Int
  private var writeStatus: Int32 = 0
  private var rejectRead = false
  private var corruptWriteReadback = false
  private var recorded: [String] = []

  init(percent: Int) { self.percent = percent }

  var calls: [String] {
    lock.lock()
    defer { lock.unlock() }
    return recorded
  }

  var currentPercent: Int {
    lock.lock()
    defer { lock.unlock() }
    return percent
  }

  func setWriteStatus(_ status: Int32) {
    lock.lock()
    writeStatus = status
    lock.unlock()
  }

  func rejectNextRead() { lock.withLock { rejectRead = true } }
  func corruptNextWriteReadback() { lock.withLock { corruptWriteReadback = true } }

  func run(script: String) async throws -> DeviceScriptResult { perform(script) }
  func runBlocking(script: String) -> DeviceScriptResult { perform(script) }

  private func perform(_ script: String) -> DeviceScriptResult {
    lock.lock()
    defer { lock.unlock() }
    recorded.append(script)
    if script == "get alert volume of (get volume settings)" {
      if rejectRead {
        rejectRead = false
        return DeviceScriptResult(status: 1, output: "Read denied.")
      }
      return DeviceScriptResult(status: 0, output: "\(percent)\n")
    }
    let prefix = "set volume alert volume "
    guard script.hasPrefix(prefix) else {
      return DeviceScriptResult(status: 1, output: "Unexpected unit-test script.")
    }
    // The production writer appends its readback request to the same interpreter launch.
    let lines = script.dropFirst(prefix.count).split(
      separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
    guard let requested = Int(lines[0]) else {
      return DeviceScriptResult(status: 1, output: "Unexpected unit-test script.")
    }
    if writeStatus != 0 {
      return DeviceScriptResult(status: writeStatus, output: "Script denied.")
    }
    percent = requested
    if lines.count > 1, lines[1] == "get alert volume of (get volume settings)" {
      if corruptWriteReadback {
        corruptWriteReadback = false
        return DeviceScriptResult(status: 0, output: "")
      }
      return DeviceScriptResult(status: 0, output: "\(percent)\n")
    }
    return DeviceScriptResult(status: 0, output: "")
  }
}

@MainActor
private final class DeviceWiringFixture {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
    "device-wiring-\(UUID())")
  let provider = WiringDevices()
  let hal = WiringHAL()
  let asyncPorts = WiringAsyncPorts()
  let preferences = WiringPreferences()
  let settings: SettingsManager
  let output: CoreAudioDeviceVolumeAdapter
  let ddc: DDCVolumeBackend
  let model: DeviceControlModel
  let controller: AudioController
  private let ddcFailureBox = DDCFailureBox()
  var ddcCandidatesFailure: (any Error)? {
    get { ddcFailureBox.error }
    set { ddcFailureBox.error = newValue }
  }

  init(useLiveDetection: Bool = false, withDisplay: Bool = false) {
    settings = SettingsManager(directory: directory, launchAtLoginService: hal)
    let detector: (@MainActor (AudioDeviceID) -> VolumeControlTier)?
    if useLiveDetection { detector = nil } else { detector = { _ in .hardware } }
    let clock = DeviceBackendClock { _ in try Task.checkCancellation() }
    let ddcFailureBox = self.ddcFailureBox
    let ddc = DDCVolumeBackend(
      transport: asyncPorts, preferences: settings,
      candidates: {
        if let error = ddcFailureBox.error { throw error }
        return withDisplay
          ? [DDCAudioCandidate(uid: "speaker", name: "Display", transport: .displayPort)] : []
      },
      displayChanges: WiringDisplayChanges(), clock: clock)
    self.ddc = ddc
    output = CoreAudioDeviceVolumeAdapter(
      deviceProvider: provider, settingsManager: settings, autoDetectedBackend: detector,
      reader: hal, writer: hal, observer: hal, ddcController: ddc,
      resolveUID: { [provider] uid in
        guard let device = provider.device(for: uid) ?? provider.inputDevice(for: uid) else {
          throw DeviceBackendError.unavailableDevice(uid)
        }
        return device.id
      })
    model = DeviceControlModel(
      settings: settings, devices: provider, output: output,
      input: InputDeviceBackend(deviceProvider: provider, reader: hal, writer: hal, observer: hal),
      systemSounds: SystemSoundBackend(
        deviceProvider: provider, reader: hal, writer: hal, observer: hal),
      alertVolume: AlertVolumeBackend(scriptRunner: asyncPorts, clock: clock),
      bluetooth: BluetoothDeviceBackend(transport: asyncPorts, clock: clock),
      ddc: ddc,
      reader: hal,
      selectPreferredInput: { [preferences, settings] uid in
        preferences.selected.append(uid)
        settings.setPreferredInputDeviceUID(uid)
      }, inputPreferencesDidChange: { [preferences] in preferences.changes += 1 },
      selectDefaultOutput: { [preferences, provider, output] uid in
        preferences.selectedOutputs.append(uid)
        guard let device = provider.device(for: uid) else {
          throw DeviceBackendError.unavailableDevice(uid)
        }
        try output.requestDefaultOutput(device.id)
      }, outputPreferencesDidChange: { [preferences] in preferences.outputChanges += 1 })
    controller = AudioController(
      settings: settings, runtime: nil, profileLookup: { _ in nil },
      readDefaultRoutingDecision: { .followObserved }, deviceCommand: model.perform)
  }

  func start() {
    output.start()
    model.start()
  }

  func stop() async {
    await model.stop()
    output.stop()
  }

  func cleanUp() {
    precondition(directory.lastPathComponent.hasPrefix("device-wiring-"))
    try? FileManager.default.removeItem(at: directory)
  }
}

@MainActor
private final class DDCFailureBox {
  var error: (any Error)?
}

@MainActor
private final class WiringPreferences {
  var selected: [String] = []
  var changes = 0
  var selectedOutputs: [String] = []
  var outputChanges = 0
}

private struct WiringOfflineTransport: ProfileHTTPTransport {
  func get(_ url: URL) async throws -> ProfileHTTPResponse {
    Issue.record("Local correction unexpectedly requested HTTP")
    throw URLError(.notConnectedToInternet)
  }
}

@MainActor
private final class WiringDevices: AudioDeviceObservationProviding {
  var observation: AudioDeviceObservationSnapshot {
    AudioDeviceObservationSnapshot(
      outputDevices: outputDevices, inputDevices: inputDevices, health: .healthy)
  }
  var onObservationChanged: (() -> Void)?
  var outputDevices = [device(10, "speaker"), device(11, "other")]
  var inputDevices = [device(20, "mic")]
  var starts = 0
  var stops = 0
  var onDeviceDisconnected: ((String, String) -> Void)?
  var onDeviceConnected: ((String, String) -> Void)?
  var onInputDeviceDisconnected: ((String, String) -> Void)?
  var onInputDeviceConnected: ((String, String) -> Void)?
  func device(for uid: String) -> AudioDevice? { outputDevices.first { $0.uid == uid } }
  func inputDevice(for uid: String) -> AudioDevice? { inputDevices.first { $0.uid == uid } }
  func start() { starts += 1 }
  func stop() { stops += 1 }
  static func device(_ id: AudioDeviceID, _ uid: String) -> AudioDevice {
    AudioDevice(id: id, uid: uid, name: uid, icon: nil, supportsAutoEQ: false)
  }
}

nonisolated private final class WiringHAL: AudioDevicePropertyReading,
  AudioDevicePropertyWriting, AudioDevicePropertyObserving, LaunchAtLoginService
{
  struct Key: Hashable {
    let object: UInt32
    let selector: UInt32
    let scope: UInt32
  }
  var reads = 0
  var queries = 0
  var writes: [Key] = []
  var writtenObjects: [AudioDeviceID] = []
  var failWrites = false
  var failedReads: Set<Key> = []
  var failedListeners: Set<Key> = []
  var isEnabled = false
  var values: [Key: Any] = [:]
  @MainActor var activeObservations = 0
  @MainActor var callbacks:
    [(selector: AudioObjectPropertySelector, callback: @MainActor @Sendable () -> Void)] = []

  init() {
    for selector in [
      kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice,
    ] {
      values[Key(object: .system, selector: selector, scope: kAudioObjectPropertyScopeGlobal)] =
        AudioDeviceID(10)
    }
    values[
      Key(
        object: .system, selector: kAudioHardwarePropertyDefaultInputDevice,
        scope: kAudioObjectPropertyScopeGlobal)] = AudioDeviceID(20)
    for (id, scope, volume, muted) in [
      (UInt32(10), kAudioObjectPropertyScopeOutput, Float(0.25), UInt32(0)),
      (11, kAudioObjectPropertyScopeOutput, 0.5, 0), (20, kAudioObjectPropertyScopeInput, 0.3, 1),
    ] {
      values[
        Key(
          object: id, selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: scope)
      ] = volume
      values[Key(object: id, selector: kAudioDevicePropertyMute, scope: scope)] = muted
    }
  }

  func prepareInspector(device: AudioDeviceID, rate: Double, hogOwner: Int32, input: Bool) {
    let global = kAudioObjectPropertyScopeGlobal
    values[Key(object: device, selector: kAudioDevicePropertyNominalSampleRate, scope: global)] =
      rate
    values[Key(object: device, selector: kAudioDevicePropertyHogMode, scope: global)] = hogOwner
    values[
      Key(object: device, selector: kAudioDevicePropertyAvailableNominalSampleRates, scope: global)] =
      [AudioValueRange(mMinimum: rate, mMaximum: rate)]
    values[
      Key(
        object: device, selector: kAudioDevicePropertyStreams,
        scope: input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput)] = [
        AudioStreamID
      ]()
  }

  func readScalar<Value: BitwiseCopyable>(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope,
    initial: Value
  ) throws -> Value {
    reads += 1
    queries += 1
    guard !failedReads.contains(Key(object: object, selector: selector, scope: scope)),
      let value = values[Key(object: object, selector: selector, scope: scope)] as? Value
    else { throw WiringFailure.read }
    return value
  }

  func readArray<Value: BitwiseCopyable>(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope,
    initial: Value
  ) throws -> [Value] {
    reads += 1
    queries += 1
    guard let value = values[Key(object: object, selector: selector, scope: scope)] as? [Value]
    else { throw WiringFailure.read }
    return value
  }

  func hasProperty(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope
  ) -> Bool {
    queries += 1
    return values[Key(object: object, selector: selector, scope: scope)] != nil
  }

  func isPropertySettable(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope
  ) throws -> Bool {
    queries += 1
    if selector == kAudioDevicePropertyNominalSampleRate { return true }
    return values[Key(object: object, selector: selector, scope: scope)] != nil
  }

  @MainActor
  func writeScalar<Value: BitwiseCopyable>(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope,
    value: Value
  ) throws {
    let key = Key(object: object, selector: selector, scope: scope)
    writes.append(key)
    writtenObjects.append(object)
    if failWrites { throw WiringFailure.write }
    values[key] = value
  }

  @MainActor
  func observe(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope,
    onChange: @escaping @MainActor @Sendable () -> Void
  ) throws -> DevicePropertyObservation {
    if failedListeners.contains(Key(object: object, selector: selector, scope: scope)) {
      throw WiringFailure.read
    }
    activeObservations += 1
    callbacks.append((selector, onChange))
    return DevicePropertyObservation { [weak self] in self?.activeObservations -= 1 }
  }

  @MainActor
  func emit(_ selector: AudioObjectPropertySelector) {
    for registration in callbacks where registration.selector == selector {
      registration.callback()
    }
  }

  func setEnabled(_ enabled: Bool) throws { isEnabled = enabled }
}

private actor WiringAsyncPorts: DeviceScriptRunning, BluetoothDeviceTransport, DDCDisplayTransport {
  var closes = 0
  nonisolated func runBlocking(script: String) -> DeviceScriptResult {
    DeviceScriptResult(status: 0, output: "")
  }

  func run(script: String) async throws -> DeviceScriptResult {
    DeviceScriptResult(status: 0, output: "0\n")
  }
  func snapshot() async throws -> BluetoothTransportSnapshot {
    BluetoothTransportSnapshot(isPoweredOn: true, peers: [])
  }
  func connect(id: String) async throws { throw WiringFailure.write }
  @MainActor func observePowerChanges(_ onChange: @escaping @MainActor @Sendable () -> Void)
    -> DevicePropertyObservation
  { DevicePropertyObservation {} }
  private let display = UUID()
  func discover() async throws -> [DDCDisplaySnapshot] {
    [
      DDCDisplaySnapshot(
        id: display, name: "Display", edid: nil, volume: DDCVCPValue(current: 50, maximum: 100))
    ]
  }
  func writeVolume(displayID: UUID, percent: Int) async throws -> DDCVCPValue {
    guard displayID == display else { throw WiringFailure.write }
    return DDCVCPValue(current: UInt16(percent), maximum: 100)
  }
  func readVolume(displayID: UUID) async throws -> DDCVCPValue { throw WiringFailure.read }
  func close() async throws { closes += 1 }
}

@MainActor
private struct WiringDisplayChanges: DisplayParameterObserving {
  func observe(_ onChange: @escaping @MainActor @Sendable () -> Void) -> DevicePropertyObservation {
    DevicePropertyObservation {}
  }
}

private enum WiringFailure: Error { case read, write }
