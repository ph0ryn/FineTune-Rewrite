// Passive RootPresentation fixture for render-cost tests. It builds the real production types
// (RootPresentation, DeviceControlModel, ApplicationGraph) over inert I/O doubles so a test can
// observe which owners a render pass actually reads.
import AppKit
import AudioToolbox
import FineTuneControl
import FineTuneDomain
import FineTunePlatform
import Foundation
import Testing

@testable import FineTune
@testable import FineTuneControl

@MainActor
final class RootPresentationRenderFixture {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
    "FineTuneRootRender-\(UUID().uuidString)", isDirectory: true)
  let devices: RootRenderDevices
  let processes = RootRenderProcesses()
  let hal = RootRenderHAL()
  let transport = RootRenderTransport()
  let trust = RootRenderTrust()
  let mediaKeys = MediaKeyStatus()
  let settings: SettingsManager
  let output: CoreAudioDeviceVolumeAdapter
  let model: DeviceControlModel
  let native: NativeAudioRoutingRuntime
  let graph: ApplicationGraph
  let lifecycle: LifecycleCoordinator

  init(outputDeviceCount: Int = 1, inputDeviceCount: Int = 1) throws {
    devices = RootRenderDevices(
      outputDeviceCount: outputDeviceCount, inputDeviceCount: inputDeviceCount)
    settings = SettingsManager(directory: directory, launchAtLoginService: hal)
    let clock = DeviceBackendClock { _ in throw CancellationError() }
    let ddc = DDCVolumeBackend(
      transport: transport, preferences: settings, candidates: { [] },
      displayChanges: RootRenderDisplayChanges(), clock: clock)
    output = CoreAudioDeviceVolumeAdapter(
      deviceProvider: devices, settingsManager: settings, reader: hal, writer: hal,
      observer: hal, ddcController: ddc)
    model = DeviceControlModel(
      settings: settings, devices: devices, output: output,
      input: InputDeviceBackend(deviceProvider: devices, reader: hal, writer: hal, observer: hal),
      systemSounds: SystemSoundBackend(
        deviceProvider: devices, reader: hal, writer: hal, observer: hal),
      alertVolume: AlertVolumeBackend(scriptRunner: transport, clock: clock),
      bluetooth: BluetoothDeviceBackend(transport: transport, clock: clock), ddc: ddc, reader: hal,
      selectPreferredInput: { _ in Issue.record("Render fixture must not select an input") },
      inputPreferencesDidChange: { Issue.record("Render fixture must not run input policy") },
      selectDefaultOutput: { _ in Issue.record("Render fixture must not select an output") },
      outputPreferencesDidChange: { Issue.record("Render fixture must not run output policy") })
    native = NativeAudioRoutingRuntime { _, _ in throw RootRenderFailure.unexpectedIO }
    graph = ApplicationGraph(
      settings: settings,
      profiles: try AutoEQProfileRepository(
        directory: directory.appendingPathComponent("Profiles"), cache: AutoEQProfileCache(),
        transport: transport),
      devices: devices, processes: processes, volumes: output, runtime: native,
      readOutputFailure: { nil }, readDefaultRoutingDecision: { .followObserved },
      deviceCommand: { _ in Issue.record("Render fixture must not issue a device command") })
    lifecycle = LifecycleCoordinator(
      settings: settings,
      ports: LifecyclePorts(
        start: { Issue.record("Render fixture must not start services") },
        shutdown: { Issue.record("Render fixture must not stop services") },
        suspendAudio: { Issue.record("Render fixture must not suspend audio") },
        resumeAudio: { Issue.record("Render fixture must not resume audio") },
        suspendInput: { Issue.record("Render fixture must not suspend input") },
        resumeInput: { Issue.record("Render fixture must not resume input") }))
  }

  func presentation(hasUsageDescription: Bool = true) -> RootPresentation {
    RootPresentation(
      graph: graph, devices: model, native: native, accessibility: trust,
      mediaKeyStatus: mediaKeys, lifecycle: lifecycle,
      hasCaptureUsageDescription: hasUsageDescription, applicationIcon: { _ in nil })
  }

  func app(id: pid_t, uid: String, name: String) -> AudioApp {
    AudioApp(
      id: id, processBindings: [.init(objectID: UInt32(id) + 700, pid: id)], name: name,
      icon: NSImage(size: NSSize(width: 1, height: 1)), bundleID: uid,
      processRevision: processes.revision)
  }

  func cleanUp() {
    settings.flushSync()
    precondition(directory.lastPathComponent.hasPrefix("FineTuneRootRender-"))
    try? FileManager.default.removeItem(at: directory)
  }
}

@MainActor
final class RootRenderDevices: AudioDeviceObservationProviding {
  let outputDevices: [AudioDevice]
  let inputDevices: [AudioDevice]

  init(outputDeviceCount: Int, inputDeviceCount: Int) {
    outputDevices = (0..<outputDeviceCount).map { index in
      AudioDevice(
        id: AudioDeviceID(10 + index), uid: "output-\(index)", name: "Output \(index)",
        icon: nil, supportsAutoEQ: false, bindingRevision: 1)
    }
    inputDevices = (0..<inputDeviceCount).map { index in
      AudioDevice(
        id: AudioDeviceID(30 + index), uid: "input-\(index)", name: "Input \(index)",
        icon: nil, supportsAutoEQ: false, bindingRevision: 1)
    }
  }

  var onObservationChanged: (() -> Void)?
  var onDeviceDisconnected: ((String, String) -> Void)?
  var onDeviceConnected: ((String, String) -> Void)?
  var onInputDeviceDisconnected: ((String, String) -> Void)?
  var onInputDeviceConnected: ((String, String) -> Void)?
  var observation: AudioDeviceObservationSnapshot {
    AudioDeviceObservationSnapshot(
      outputDevices: outputDevices, inputDevices: inputDevices, health: .healthy, revision: 1)
  }
  func device(for uid: String) -> AudioDevice? { outputDevices.first { $0.uid == uid } }
  func inputDevice(for uid: String) -> AudioDevice? { inputDevices.first { $0.uid == uid } }
  func start() {}
  func stop() {}
}

@MainActor
final class RootRenderProcesses: AudioProcessObservationProviding {
  var apps: [AudioApp] = []
  var revision: UInt64 = 1
  var activeApps: [AudioApp] { apps }
  var onObservationChanged: (() -> Void)?
  var onAppsChanged: (([AudioApp]) -> Void)?
  var observation: AudioProcessObservationSnapshot {
    AudioProcessObservationSnapshot(
      activeApps: apps, presentApps: apps, health: .healthy, revision: revision)
  }
  func start() {}
  func stop() {}
}

nonisolated final class RootRenderHAL: AudioDevicePropertyReading,
  AudioDevicePropertyWriting, AudioDevicePropertyObserving, LaunchAtLoginService
{
  var isEnabled: Bool { false }
  func setEnabled(_ enabled: Bool) throws { throw RootRenderFailure.unexpectedIO }
  func readScalar<Value: BitwiseCopyable>(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope,
    initial: Value
  ) throws -> Value {
    throw RootRenderFailure.unexpectedIO
  }
  func readArray<Value: BitwiseCopyable>(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope,
    initial: Value
  ) throws -> [Value] {
    throw RootRenderFailure.unexpectedIO
  }
  func hasProperty(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope
  ) -> Bool {
    false
  }
  func isPropertySettable(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope
  ) throws -> Bool {
    false
  }
  func writeScalar<Value: BitwiseCopyable>(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope,
    value: Value
  ) throws {
    throw RootRenderFailure.unexpectedIO
  }
  @MainActor func observe(
    _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope,
    onChange: @escaping @MainActor @Sendable () -> Void
  ) throws -> DevicePropertyObservation {
    throw RootRenderFailure.unexpectedIO
  }
}

actor RootRenderTransport: DeviceScriptRunning, BluetoothDeviceTransport, DDCDisplayTransport,
  ProfileHTTPTransport
{
  nonisolated func runBlocking(script: String) -> DeviceScriptResult {
    DeviceScriptResult(status: 0, output: "")
  }

  func run(script: String) async throws -> DeviceScriptResult {
    throw RootRenderFailure.unexpectedIO
  }
  func snapshot() async throws -> BluetoothTransportSnapshot {
    throw RootRenderFailure.unexpectedIO
  }
  func connect(id: String) async throws { throw RootRenderFailure.unexpectedIO }
  @MainActor func observePowerChanges(_ onChange: @escaping @MainActor @Sendable () -> Void)
    -> DevicePropertyObservation
  {
    DevicePropertyObservation {}
  }
  func discover() async throws -> [DDCDisplaySnapshot] { [] }
  func writeVolume(displayID: UUID, percent: Int) async throws -> DDCVCPValue {
    throw RootRenderFailure.unexpectedIO
  }
  func readVolume(displayID: UUID) async throws -> DDCVCPValue {
    throw RootRenderFailure.unexpectedIO
  }
  func close() async throws {}
  func get(_ url: URL) async throws -> ProfileHTTPResponse {
    throw RootRenderFailure.unexpectedIO
  }
}

@MainActor
struct RootRenderDisplayChanges: DisplayParameterObserving {
  func observe(_ onChange: @escaping @MainActor @Sendable () -> Void) -> DevicePropertyObservation {
    DevicePropertyObservation {}
  }
}

@MainActor
final class RootRenderTrust: AccessibilityTrustProviding {
  var isTrusted = false
  func refresh() {}
}

enum RootRenderFailure: Error { case unexpectedIO }
