import Foundation
import Observation
import Testing

@testable import FineTunePlatform

@Suite("DDC volume backend controller", .timeLimit(.minutes(1)))
@MainActor
struct DDCDeviceBackendTests {
  @Test("The real controller is inert until start and owns discovery/notification lifetime")
  func controllerLifetime() async throws {
    let rig = DDCTestRig()
    #expect(await rig.transport.discoverCalls == 0)
    #expect(rig.candidates.readCount == 0 && rig.notifications.active == 0)
    await rig.ready()
    #expect(rig.backend.states["unit"]?.observedPercent == 75)
    #expect(rig.backend.states["unit"]?.isMuted == false && rig.notifications.active == 1)
    #expect(await rig.transport.writes.isEmpty)
    #expect(rig.preferences.volumes.isEmpty)
    #expect(
      throws: DeviceBackendError.operationFailed(
        "The selected device's DDC display is not currently available."
      )
    ) { try rig.backend.requestVolume(forUID: "removed", to: 0.5) }
    let callback = rig.notifications.callbacks.first
    await rig.backend.stop()
    let calls = await rig.transport.discoverCalls
    callback?()
    #expect(rig.notifications.active == 0 && rig.backend.states.isEmpty)
    #expect(await rig.transport.discoverCalls == calls)
  }

  @Test("Trailing volume coalescing publishes actual readback and only the latest persisted wish")
  func controllerDebounce() async throws {
    let rig = DDCTestRig()
    try await withFailureCleanup(
      operation: {
        await rig.ready()
        try rig.backend.requestVolume(forUID: "unit", to: 0.2)
        try await rig.clock.waitForSleepCount(1)
        try rig.backend.requestVolume(forUID: "unit", to: 0.8)
        try await rig.clock.waitForSleepCount(2)
        #expect(rig.backend.states["unit"]?.observedPercent == 75)
        await rig.clock.advance(by: .milliseconds(100))
        try await rig.waitForIdle()
        #expect(await rig.transport.writes == [80])
        #expect(rig.backend.states["unit"]?.observedPercent == 80)
        #expect(rig.backend.states["unit"]?.requestedPercent == nil)
        #expect(rig.preferences.getDDCVolume(for: "unit") == 80)
        await rig.backend.stop()
      },
      cleanup: { await rig.cleanUp() })
  }

  @Test("Returning to the observed value cancels a not-yet-issued write without leaving pending UI")
  func cancelledBackToObserved() async throws {
    let rig = DDCTestRig()
    try await withFailureCleanup(
      operation: {
        await rig.ready()
        try rig.backend.requestVolume(forUID: "unit", to: 0.2)
        try await rig.clock.waitForSleepCount(1)
        try rig.backend.requestVolume(forUID: "unit", to: 0.75)
        #expect(rig.backend.states["unit"]?.isApplying == false)
        #expect(rig.backend.states["unit"]?.requestedPercent == nil)
        #expect(await rig.transport.writes.isEmpty)
        try await rig.waitForIdle()
        await rig.backend.stop()
      },
      cleanup: { await rig.cleanUp() })
  }

  @Test(
    "Returning to the old observation still compensates an already-issued physical write",
    arguments: [false, true])
  func issuedWriteNeedsCompensation(withIntermediateEdit: Bool) async throws {
    let rig = DDCTestRig()
    try await withFailureCleanup(
      operation: {
        await rig.ready()
        await rig.transport.setHoldWrites(true)
        try rig.backend.requestVolume(forUID: "unit", to: 0.2)
        try await rig.clock.waitForSleepCount(1)
        await rig.clock.advance(by: .milliseconds(100))
        try await rig.transport.waitForWriteCount(1)
        if withIntermediateEdit {
          try rig.backend.requestVolume(forUID: "unit", to: 0.4)
          try await rig.clock.waitForSleepCount(2)
        }
        try rig.backend.requestVolume(forUID: "unit", to: 0.75)
        try #require(rig.backend.states["unit"]?.isApplying == true)
        await rig.transport.completeHeld(value: DDCVCPValue(current: 20, maximum: 100))
        try await rig.transport.waitForReturnCount(1)
        await rig.transport.setHoldWrites(false)
        try await rig.clock.waitForSleepCount(withIntermediateEdit ? 3 : 2)
        await rig.clock.advance(by: .milliseconds(100))
        try await rig.waitForIdle()
        #expect(await rig.transport.writes == [20, 75])
        #expect(rig.backend.states["unit"]?.observedPercent == 75)
        await rig.backend.stop()
      },
      cleanup: { await rig.cleanUp() })
  }

  @Test("A lost readback cannot make a changed display appear to be at the previous level")
  func failedWriteReadbackNeedsCompensation() async throws {
    let rig = DDCTestRig()
    await rig.ready()
    await rig.transport.failNextReadback()
    try rig.backend.requestVolume(forUID: "unit", to: 0.2)
    try await rig.clock.waitForSleepCount(1)
    await rig.clock.advance(by: .milliseconds(100))
    try await rig.waitForIdle()
    #expect(rig.backend.states["unit"]?.error != nil)
    try rig.backend.requestVolume(forUID: "unit", to: 0.75)
    try #require(rig.backend.states["unit"]?.isApplying == true)
    try await rig.clock.waitForSleepCount(2)
    await rig.clock.advance(by: .milliseconds(100))
    try await rig.waitForIdle()
    #expect(await rig.transport.writes == [20, 75])
    #expect(rig.backend.states["unit"]?.observedPercent == 75)
    #expect(rig.backend.states["unit"]?.error == nil)
    await rig.backend.stop()
  }

  @Test("An unknown readback scale terminates pending work and removes write capability")
  func unknownWriteReadbackScale() async throws {
    let rig = DDCTestRig()
    try await withFailureCleanup(
      operation: {
        await rig.ready()
        await rig.transport.setMaximum(255)
        try rig.backend.requestVolume(forUID: "unit", to: 0.8)
        try await rig.clock.waitForSleepCount(1)
        await rig.clock.advance(by: .milliseconds(100))
        try await rig.waitForIdle()
        #expect(rig.backend.states["unit"]?.observedPercent == nil)
        #expect(rig.backend.states["unit"]?.error != nil)
        #expect(
          throws: DeviceBackendError.operationFailed(
            "Non-percentage DDC speaker volume is not supported by this device."
          )
        ) { try rig.backend.requestVolume(forUID: "unit", to: 0.5) }
        await rig.backend.stop()
      },
      cleanup: { await rig.cleanUp() })
  }

  @Test("Mute saves logical volume, requires zero readback and restores an edited muted wish")
  func muteRestore() async throws {
    let rig = DDCTestRig()
    try await withFailureCleanup(
      operation: {
        await rig.ready()
        try rig.backend.requestMute(forUID: "unit", to: true)
        #expect(rig.backend.states["unit"]?.isMuted == false)
        #expect(
          rig.preferences.getDDCSavedVolume(for: "unit") == 75 && rig.preferences.flushCount == 1)
        try await rig.clock.waitForSleepCount(1)
        await rig.clock.advance(by: .milliseconds(100))
        try await rig.waitForIdle()
        #expect(rig.backend.states["unit"]?.observedPercent == 0)
        #expect(rig.backend.states["unit"]?.isMuted == true)
        #expect(rig.backend.states["unit"]?.requestedPercent == 75)
        try rig.backend.requestVolume(forUID: "unit", to: 0.4)
        #expect(await rig.transport.writes == [0])
        #expect(rig.backend.states["unit"]?.requestedPercent == 40)
        try rig.backend.requestMute(forUID: "unit", to: false)
        try await rig.clock.waitForSleepCount(2)
        await rig.clock.advance(by: .milliseconds(100))
        try await rig.waitForIdle()
        #expect(await rig.transport.writes == [0, 40])
        #expect(rig.backend.states["unit"]?.observedPercent == 40)
        #expect(rig.backend.states["unit"]?.isMuted == false)
        await rig.backend.stop()
      },
      cleanup: { await rig.cleanUp() })
  }

  @Test(
    "Mismatched readback stays observed, reports failure, and late mute completion cannot republish"
  )
  func mismatchAndLateMute() async throws {
    let rig = DDCTestRig()
    try await withFailureCleanup(
      operation: {
        await rig.ready()
        await rig.transport.setReadbackOverride(55)
        try rig.backend.requestVolume(forUID: "unit", to: 0.8)
        try await rig.clock.waitForSleepCount(1)
        await rig.clock.advance(by: .milliseconds(100))
        try await rig.waitForIdle()
        #expect(rig.backend.states["unit"]?.observedPercent == 55)
        #expect(rig.backend.states["unit"]?.error != nil && rig.backend.lastError != nil)
        await rig.transport.setHoldWrites(true)
        try rig.backend.requestMute(forUID: "unit", to: true)
        try await rig.clock.waitForSleepCount(2)
        await rig.clock.advance(by: .milliseconds(100))
        try await rig.transport.waitForWriteCount(2)
        #expect(rig.backend.states["unit"]?.isMuted == false)
        await rig.backend.stop()
        await rig.transport.completeHeld(value: DDCVCPValue(current: 0, maximum: 100))
        try await rig.transport.waitForReturnCount(2)
        await Task.yield()
        #expect(rig.backend.states.isEmpty)
      },
      cleanup: { await rig.cleanUp() })
  }

  @Test("Saved volume is restored only after explicit start, current UID and a supported probe")
  func savedRestore() async throws {
    let rig = DDCTestRig(storedVolume: 60)
    try await withFailureCleanup(
      operation: {
        #expect(await rig.transport.writes.isEmpty)
        await rig.ready()
        try await rig.clock.waitForSleepCount(1)
        await rig.clock.advance(by: .milliseconds(100))
        try await rig.waitForIdle()
        #expect(await rig.transport.writes == [60])
        rig.candidates.values = []
        #expect(
          throws: DeviceBackendError.operationFailed(
            "The selected device's DDC display is not currently available."
          )
        ) { try rig.backend.requestVolume(forUID: "unit", to: 0.5) }
        await rig.backend.stop()
      },
      cleanup: { await rig.cleanUp() })
  }

  @Test(
    "A failed pre-mute preference flush leaves subsequent volume edits usable",
    arguments: [nil, 42] as [Int?])
  func failedMutePersistence(saved: Int?) async throws {
    let rig = DDCTestRig()
    await rig.ready()
    if let saved { rig.preferences.setDDCSavedVolume(for: "unit", to: saved) }
    rig.preferences.nextFlushError = "Disk full"
    #expect(
      throws: DeviceBackendError.operationFailed(
        "The pre-mute display volume could not be saved: Disk full"
      )
    ) { try rig.backend.requestMute(forUID: "unit", to: true) }
    #expect(rig.backend.states["unit"]?.isMuted == false)
    #expect(await rig.transport.writes.isEmpty)
    #expect(rig.backend.states["unit"]?.error != nil)
    #expect(!rig.preferences.getDDCMuteState(for: "unit"))
    #expect(rig.preferences.getDDCSavedVolume(for: "unit") == saved)
    rig.preferences.nextFlushError = nil
    try rig.backend.requestVolume(forUID: "unit", to: 0.45)
    try #require(rig.backend.states["unit"]?.isApplying == true)
    try await rig.clock.waitForSleepCount(1)
    await rig.clock.advance(by: .milliseconds(100))
    try await rig.waitForIdle()
    #expect(await rig.transport.writes == [45])
    #expect(rig.backend.states["unit"]?.error == nil)
    await rig.backend.stop()
  }

  @Test("A new volume edit supersedes a mute rejected by the display")
  func editAfterUnconfirmedMute() async throws {
    let rig = DDCTestRig()
    await rig.ready()
    await rig.transport.setReadbackOverride(66)
    try rig.backend.requestMute(forUID: "unit", to: true)
    try await rig.clock.waitForSleepCount(1)
    await rig.clock.advance(by: .milliseconds(100))
    try await rig.waitForIdle()
    #expect(rig.backend.states["unit"]?.isMuted == false)
    #expect(rig.backend.states["unit"]?.error != nil)
    await rig.transport.setReadbackOverride(nil)
    try rig.backend.requestVolume(forUID: "unit", to: 0.45)
    #expect(!rig.preferences.getDDCMuteState(for: "unit"))
    try #require(rig.backend.states["unit"]?.isApplying == true)
    try await rig.clock.waitForSleepCount(2)
    await rig.clock.advance(by: .milliseconds(100))
    try await rig.waitForIdle()
    #expect(await rig.transport.writes == [0, 45])
    #expect(rig.backend.states["unit"]?.observedPercent == 45)
    #expect(rig.backend.states["unit"]?.error == nil)
    await rig.backend.stop()
  }

  @Test("Screen changes revalidate DDC bindings even when the audio inventory is unchanged")
  func displayChangeRebindsSameAudioUID() async throws {
    let rig = DDCTestRig()
    try await withFailureCleanup(
      operation: {
        await rig.ready()
        let initialCalls = await rig.transport.discoverCalls
        rig.backend.devicesDidChange()
        #expect(!rig.backend.isProbing && rig.backend.states["unit"]?.observedPercent == 75)
        await rig.transport.setMaximum(255)
        let changed = try #require(rig.notifications.callbacks.first)
        changed()
        try #require(rig.backend.isProbing)
        #expect(rig.backend.states["unit"]?.observedPercent == nil)
        #expect(throws: DeviceBackendError.self) {
          try rig.backend.requestVolume(forUID: "unit", to: 0.4)
        }
        try await rig.clock.waitForSleepCount(1)
        await rig.clock.advance(by: .seconds(3))
        await rig.backend.scheduledProbe?.value
        #expect(await rig.transport.discoverCalls == initialCalls + 1)
        #expect(rig.backend.unavailableReasons["unit"] != nil)
        #expect(await rig.transport.writes.isEmpty)
        await rig.backend.stop()
      },
      cleanup: { await rig.cleanUp() })
  }

  @Test("An unsupported reprobe loses write capability, not the saved desired volume")
  func unavailableReprobe() async throws {
    let rig = DDCTestRig(storedVolume: 75)
    await rig.ready()
    await rig.transport.setMaximum(255)
    await rig.backend.probe()
    #expect(rig.backend.states["unit"]?.observedPercent == nil)
    #expect(rig.backend.states["unit"]?.error != nil)
    #expect(rig.backend.unavailableReasons["unit"] != nil)
    #expect(rig.preferences.getDDCVolume(for: "unit") == 75)
    #expect(
      throws: DeviceBackendError.operationFailed(
        "Non-percentage DDC speaker volume is not supported by this device."
      )
    ) { try rig.backend.requestVolume(forUID: "unit", to: 0.5) }
    #expect(await rig.transport.writes.isEmpty)
    await rig.backend.stop()
  }

  @Test("A failed probe clears cached candidates so recovery with the same devices re-probes")
  func probeRecoveryAfterCandidateFailure() async throws {
    let rig = DDCTestRig()
    try await withFailureCleanup(
      operation: {
        await rig.ready()
        #expect(rig.backend.states["unit"]?.observedPercent == 75)
        #expect(rig.backend.lastError == nil)

        rig.candidates.failure = DeviceBackendError.operationFailed(
          "Audio device discovery is unavailable.")
        await rig.backend.probe()
        #expect(
          rig.backend.lastError?.localizedDescription == "Audio device discovery is unavailable.")

        rig.candidates.failure = nil
        rig.backend.devicesDidChange()
        try await rig.clock.waitForSleepCount(1)
        await rig.clock.advance(by: .seconds(3))
        await rig.backend.scheduledProbe?.value
        #expect(rig.backend.lastError == nil)
        #expect(rig.backend.states["unit"]?.observedPercent == 75)
        await rig.backend.stop()
      },
      cleanup: { await rig.cleanUp() })
  }
}

@MainActor
private final class DDCTestRig {
  let clock: ManualTestClock
  let candidates: DDCCandidateFixture
  let preferences: DDCPreferenceFixture
  let notifications: DDCNotificationFixture
  let transport: DDCFixtureTransport
  let backend: DDCVolumeBackend

  init(storedVolume: Int? = nil) {
    let clock = ManualTestClock()
    let candidates = DDCCandidateFixture()
    let preferences = DDCPreferenceFixture()
    let notifications = DDCNotificationFixture()
    let transport = DDCFixtureTransport()
    if let storedVolume { preferences.volumes["unit"] = storedVolume }
    self.clock = clock
    self.candidates = candidates
    self.preferences = preferences
    self.notifications = notifications
    self.transport = transport
    backend = DDCVolumeBackend(
      transport: transport, preferences: preferences, candidates: { try candidates.read() },
      displayChanges: notifications, clock: DeviceBackendClock { try await clock.sleep(for: $0) })
  }

  func ready() async {
    backend.start()
    let scheduledProbe = backend.scheduledProbe
    await backend.probe()
    await scheduledProbe?.value
  }

  func waitForIdle() async throws {
    try await withMainActorTimeout(
      waitedFor: "DDC writes to become idle",
      onTimeout: { [weak self] in await self?.cleanUp() },
      operation: { [backend] in await backend.waitForCurrentWrites() })
  }

  func cleanUp() async {
    await backend.stop()
    await transport.completeHeld(value: DDCVCPValue(current: 75, maximum: 100))
    await clock.cancelAllSleeps()
    await Task.yield()
  }
}

@MainActor
private final class DDCCandidateFixture {
  var values = [DDCAudioCandidate(uid: "unit", name: "LG 27", transport: .displayPort)]
  var failure: (any Error)?
  var readCount = 0
  func read() throws -> [DDCAudioCandidate] {
    readCount += 1
    if let failure { throw failure }
    return values
  }
}

@MainActor
private final class DDCNotificationFixture: DisplayParameterObserving {
  var active = 0
  var callbacks: [@MainActor @Sendable () -> Void] = []
  func observe(_ onChange: @escaping @MainActor @Sendable () -> Void) -> DevicePropertyObservation {
    active += 1
    callbacks.append(onChange)
    return DevicePropertyObservation { [weak self] in self?.active -= 1 }
  }
}

@MainActor
private final class DDCPreferenceFixture: DDCPreferenceStoring {
  var volumes: [String: Int] = [:]
  private var muted: [String: Bool] = [:]
  private var saved: [String: Int] = [:]
  var lastSaveError: String?
  var nextFlushError: String?
  var flushCount = 0
  func getDDCVolume(for deviceUID: String) -> Int? { volumes[deviceUID] }
  func setDDCVolume(for deviceUID: String, to volume: Int) { volumes[deviceUID] = volume }
  func getDDCMuteState(for deviceUID: String) -> Bool { muted[deviceUID] ?? false }
  func setDDCMuteState(for deviceUID: String, to value: Bool) { muted[deviceUID] = value }
  func getDDCSavedVolume(for deviceUID: String) -> Int? { saved[deviceUID] }
  func setDDCSavedVolume(for deviceUID: String, to volume: Int?) { saved[deviceUID] = volume }
  func flushSync() {
    flushCount += 1
    lastSaveError = nextFlushError
  }
}

private actor DDCFixtureTransport: DDCDisplayTransport {
  private let id = UUID()
  private var current: UInt16 = 75
  private var maximum: UInt16 = 100
  private var readbackOverride: UInt16?
  private var readbackFails = false
  private var holdWrites = false
  private var pending: [CheckedContinuation<DDCVCPValue, any Error>] = []
  private let writeEntries = CountSignal()
  private let writeReturns = CountSignal()
  var discoverCalls = 0
  var writes: [Int] = []

  func discover() async throws -> [DDCDisplaySnapshot] {
    discoverCalls += 1
    return [
      DDCDisplaySnapshot(
        id: id, name: "LG 27", edid: nil, volume: DDCVCPValue(current: current, maximum: maximum))
    ]
  }

  func writeVolume(displayID: UUID, percent: Int) async throws -> DDCVCPValue {
    guard displayID == id else { throw DeviceBackendError.unavailableDevice(displayID.uuidString) }
    writes.append(percent)
    writeEntries.emit()
    let value: DDCVCPValue
    if holdWrites {
      value = try await withCheckedThrowingContinuation { continuation in
        pending.append(continuation)
      }
    } else {
      value = DDCVCPValue(current: readbackOverride ?? UInt16(percent), maximum: maximum)
    }
    current = value.current
    writeReturns.emit()
    if readbackFails {
      readbackFails = false
      throw DeviceBackendError.operationFailed("The display did not return its current volume.")
    }
    return value
  }

  func readVolume(displayID: UUID) async throws -> DDCVCPValue {
    guard displayID == id else { throw DeviceBackendError.unavailableDevice(displayID.uuidString) }
    return DDCVCPValue(current: current, maximum: maximum)
  }

  func close() async throws {}
  func setMaximum(_ value: UInt16) { maximum = value }
  func setReadbackOverride(_ value: UInt16?) { readbackOverride = value }
  func failNextReadback() { readbackFails = true }
  func setHoldWrites(_ value: Bool) { holdWrites = value }

  func completeHeld(value: DDCVCPValue) {
    let all = pending
    pending.removeAll()
    for continuation in all { continuation.resume(returning: value) }
  }

  func waitForWriteCount(_ count: Int) async throws {
    try await writeEntries.wait(forCount: count, waitedFor: "DDC write entry \(count)")
  }

  func waitForReturnCount(_ count: Int) async throws {
    try await writeReturns.wait(forCount: count, waitedFor: "DDC write return \(count)")
  }
}
