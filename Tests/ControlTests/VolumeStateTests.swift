import FineTuneControl
import FineTuneDomain
import Foundation
import Observation
import Testing

@Suite("Control: VolumeState batched restore and passive cleanup")
@MainActor
struct VolumeStateTests {
  @Test("Restoring saved state reapplies every persisted field over the live state")
  func restoreSavedStateOverridesLiveFields() {
    let store = InMemoryControlSettingsStore()
    let state = VolumeState(settingsManager: store)
    state.setVolume(for: 101, to: 0.9, identifier: "unit.player")
    state.setMute(for: 101, to: false, identifier: "unit.player")
    state.setBoost(for: 101, to: .x4, identifier: "unit.player")
    state.setSelectedDeviceUIDs(for: 101, to: ["saved"], identifier: "unit.player")
    // A settings writer outside VolumeState changed the persisted values.
    store.setVolume(for: "unit.player", to: 0.4)
    store.setMute(for: "unit.player", to: true)
    store.setDeviceSelectionMode(for: "unit.player", to: .multi)
    store.setSelectedDeviceUIDs(for: "unit.player", to: ["A", "B"])

    state.restoreSavedState(for: 101, identifier: "unit.player")

    #expect(state.getVolume(for: 101) == 0.4)
    #expect(state.getMute(for: 101))
    #expect(state.getBoost(for: 101) == .x4)
    #expect(state.getDeviceSelectionMode(for: 101) == .multi)
    #expect(state.getSelectedDeviceUIDs(for: 101) == ["A", "B"])
  }

  @Test("Restoring saved state into a new process applies every persisted field")
  func restoreSavedStateCreatesStateFromSavedValues() {
    let store = InMemoryControlSettingsStore()
    store.setVolume(for: "unit.new", to: 0.25)
    store.setBoost(for: "unit.new", to: .x2)
    store.setDeviceSelectionMode(for: "unit.new", to: .multi)
    store.setSelectedDeviceUIDs(for: "unit.new", to: ["A", "B"])
    let state = VolumeState(settingsManager: store)

    state.restoreSavedState(for: 202, identifier: "unit.new")

    #expect(state.getVolume(for: 202) == 0.25)
    #expect(!state.getMute(for: 202))
    #expect(state.getBoost(for: 202) == .x2)
    #expect(state.getDeviceSelectionMode(for: 202) == .multi)
    #expect(state.getSelectedDeviceUIDs(for: 202) == ["A", "B"])
  }

  @Test("Cleanup that keeps every process avoids an observation write")
  func cleanupKeepingAllProcessesIsPassive() {
    let state = VolumeState()
    state.setVolume(for: 1, to: 0.5, identifier: "unit.player")
    let invalidations = InvalidationCounter()
    withObservationTracking {
      _ = state.getVolume(for: 1)
    } onChange: {
      invalidations.increment()
    }

    state.cleanup(keeping: [1])
    #expect(invalidations.count == 0)

    state.cleanup(keeping: [])
    #expect(invalidations.count == 1)
    #expect(state.getVolume(for: 1) == 1)
  }
}

private final class InvalidationCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var storage = 0
  var count: Int { lock.withLock { storage } }
  func increment() { lock.withLock { storage += 1 } }
}
