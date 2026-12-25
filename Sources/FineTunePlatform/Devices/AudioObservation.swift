import AppKit
import AudioToolbox
import Darwin
import FineTuneDomain
import Observation

/// Read-only device discovery. The observation is the single source of its legacy array getters.
@Observable @MainActor
public final class AudioDeviceMonitor: AudioDeviceObservationProviding {
  public private(set) var observation = AudioDeviceObservationSnapshot()
  public var outputDevices: [AudioDevice] { observation.outputDevices }
  public var inputDevices: [AudioDevice] { observation.inputDevices }
  public var lastError: (any Error)? { observation.health.error }
  public var onObservationChanged: (() -> Void)?
  public var onDeviceDisconnected: ((String, String) -> Void)?
  public var onDeviceConnected: ((String, String) -> Void)?
  public var onInputDeviceDisconnected: ((String, String) -> Void)?
  public var onInputDeviceConnected: ((String, String) -> Void)?
  public var onSampleRateChanged: ((String, Double) -> Void)?
  private let inventory: any AudioDeviceInventoryReading
  private let subscriptions: AudioObservationSubscriptions
  private var projection = DeviceObservationProjection()
  private var rates: [String: Double] = [:]
  private var refreshPending = false
  private var running = false
  private var generation: UInt64 = 0

  public convenience init() {
    self.init(
      inventory: CoreAudioObservationInventory(), observer: CoreAudioDevicePropertyObserver())
  }
  init(inventory: any AudioDeviceInventoryReading, observer: any AudioDevicePropertyObserving) {
    self.inventory = inventory
    subscriptions = AudioObservationSubscriptions(observer: observer)
  }

  public func device(for uid: String) -> AudioDevice? { outputDevices.first { $0.uid == uid } }
  public func inputDevice(for uid: String) -> AudioDevice? { inputDevices.first { $0.uid == uid } }
  nonisolated public static func isMeaningfulRateChange(oldRate: Double, newRate: Double) -> Bool {
    newRate > 0 && oldRate != newRate
  }

  public func start() {
    guard !running else { return }
    running = true
    generation += 1
    refresh()
  }

  public func stop() {
    running = false
    refreshPending = false
    generation += 1
    subscriptions.cancel()
    guard observation.health != .notStarted else { return }
    observation = AudioDeviceObservationSnapshot(
      outputDevices: outputDevices, inputDevices: inputDevices, health: .notStarted,
      revision: observation.revision + 1)
    onObservationChanged?()
  }

  private func scheduleRefresh() {
    guard !refreshPending else { return }
    refreshPending = true
    DispatchQueue.main.async { [weak self, generation] in
      guard let self, self.generation == generation else { return }
      self.refreshPending = false
      self.refresh()
    }
  }

  public func refresh() {
    let currentGeneration = generation
    do {
      var raw = try inventory.readDevices()
      while running {
        let addedTargets = !raw.observationTargets.isSubset(of: subscriptions.registeredTargets)
        try subscriptions.sync(raw.observationTargets) { [weak self] _ in
          guard let self, self.running, self.generation == currentGeneration else { return }
          self.scheduleRefresh()
        }
        guard addedTargets else { break }
        // A device can change between discovery and listener registration.
        raw = try inventory.readDevices()
      }
      var nextProjection = projection
      let devices = try nextProjection.project(raw.devices)
      let oldOutputs = outputDevices
      let oldInputs = inputDevices
      let oldRates = rates
      var nextRates: [String: Double] = [:]
      for row in raw.devices where devices.outputs.contains(where: { $0.uid == row.device.uid }) {
        nextRates[row.device.uid] = row.sampleRate
      }
      projection = nextProjection
      rates = nextRates
      guard
        observation.health != .healthy || !sameDeviceObservation(oldOutputs, devices.outputs)
          || !sameDeviceObservation(oldInputs, devices.inputs)
      else { return }
      observation = AudioDeviceObservationSnapshot(
        outputDevices: devices.outputs, inputDevices: devices.inputs, health: .healthy,
        revision: observation.revision + 1)
      let publishedRevision = observation.revision
      onObservationChanged?()
      guard generation == currentGeneration, observation.revision == publishedRevision else {
        return
      }
      notify(
        oldOutputs, new: devices.outputs, removed: onDeviceDisconnected, added: onDeviceConnected,
        generation: currentGeneration, revision: publishedRevision)
      notify(
        oldInputs, new: devices.inputs, removed: onInputDeviceDisconnected,
        added: onInputDeviceConnected, generation: currentGeneration, revision: publishedRevision)
      for (uid, rate) in nextRates {
        guard generation == currentGeneration, observation.revision == publishedRevision else {
          return
        }
        if let old = oldRates[uid], Self.isMeaningfulRateChange(oldRate: old, newRate: rate) {
          onSampleRateChanged?(uid, rate)
        }
      }
    } catch { fail(error) }
  }

  private func fail(_ error: any Error) {
    let health = AudioObservationHealth.failed(error.localizedDescription)
    guard observation.health != health else { return }
    observation = AudioDeviceObservationSnapshot(
      outputDevices: outputDevices, inputDevices: inputDevices, health: health,
      revision: observation.revision + 1)
    onObservationChanged?()
  }

  private func notify(
    _ old: [AudioDevice], new: [AudioDevice], removed: ((String, String) -> Void)?,
    added: ((String, String) -> Void)?, generation: UInt64, revision: UInt64
  ) {
    let oldUIDs = Set(old.map(\.uid))
    let newUIDs = Set(new.map(\.uid))
    // A callback may synchronously cause another refresh. Each notification must still belong to
    // the snapshot it describes, not to a newer one published while the loop was running.
    for row in old where !newUIDs.contains(row.uid) {
      guard self.generation == generation, observation.revision == revision else { return }
      removed?(row.uid, row.name)
    }
    for row in new where !oldUIDs.contains(row.uid) {
      guard self.generation == generation, observation.revision == revision else { return }
      added?(row.uid, row.name)
    }
  }
}

/// Grouped process observation never constructs taps, asks for TCC or registers in its initializer.
@Observable @MainActor
public final class AudioProcessMonitor: AudioProcessObservationProviding {
  public private(set) var observation = AudioProcessObservationSnapshot()
  public var activeApps: [AudioApp] { observation.activeApps }
  public var lastError: (any Error)? { observation.health.error }
  public var onAppsChanged: (([AudioApp]) -> Void)?
  public var onObservationChanged: (() -> Void)?
  private let inventory: any AudioProcessInventoryReading
  private let metadata: any AudioProcessMetadataReading
  private let subscriptions: AudioObservationSubscriptions
  private let clock: any AudioObservationScheduling
  private let currentPID: () -> pid_t
  private var projection = ProcessObservationProjection()
  private var periodic: DevicePropertyObservation?
  private var records: [AudioProcessRecord] = []
  private var pending = Set<AudioObservationTarget>()
  private var running = false
  private var generation: UInt64 = 0

  public convenience init() {
    self.init(
      inventory: CoreAudioObservationInventory(), metadata: SystemAudioProcessMetadata(),
      observer: CoreAudioDevicePropertyObserver(), clock: ContinuousAudioObservationClock(),
      currentPID: { getpid() })
  }

  init(
    inventory: any AudioProcessInventoryReading, metadata: any AudioProcessMetadataReading,
    observer: any AudioDevicePropertyObserving, clock: any AudioObservationScheduling,
    currentPID: @escaping () -> pid_t
  ) {
    self.inventory = inventory
    self.metadata = metadata
    self.clock = clock
    self.currentPID = currentPID
    subscriptions = AudioObservationSubscriptions(observer: observer)
  }

  public func start() {
    guard !running else { return }
    running = true
    generation += 1
    let currentGeneration = generation
    refresh()
    guard running, generation == currentGeneration else { return }
    periodic = clock.schedule(every: .seconds(10)) { [weak self] result in
      guard let self, self.running, self.generation == currentGeneration else { return }
      switch result {
      case .success: self.refresh()
      case .failure(let error): self.fail(error)
      }
    }
  }

  public func stop() {
    running = false
    generation += 1
    pending.removeAll()
    records.removeAll()
    periodic?.cancel()
    periodic = nil
    subscriptions.cancel()
    guard observation.health != .notStarted else { return }
    observation = AudioProcessObservationSnapshot(
      activeApps: activeApps, presentApps: observation.presentApps, health: .notStarted,
      revision: observation.revision + 1)
    onObservationChanged?()
  }

  private func enqueue(_ target: AudioObservationTarget) {
    let scheduled = !pending.isEmpty
    pending.insert(target)
    guard !scheduled else { return }
    DispatchQueue.main.async { [weak self, generation] in
      guard let self, self.running, self.generation == generation, !self.pending.isEmpty else {
        return
      }
      self.refresh(changes: self.pending)
    }
  }

  public func refresh() {
    refresh(changes: [])
  }

  private func refresh(changes: Set<AudioObservationTarget>) {
    pending.removeAll()
    let currentGeneration = generation
    do {
      let list = AudioObservationTarget(
        object: .system, selector: kAudioHardwarePropertyProcessObjectList)
      let full = changes.isEmpty || observation.health != .healthy
      let known = Set(records.map(\.objectID))
      let ids = full || changes.contains(list) ? try inventory.readProcessIDs() : known
      let changed = changes.subtracting([list]).map(\.object)
      let requested = full ? ids : ids.subtracting(known).union(ids.intersection(changed))
      var raw = records.filter { ids.contains($0.objectID) && !requested.contains($0.objectID) }
      if !requested.isEmpty {
        raw += try inventory.readProcesses(ids: requested)
      }
      while running {
        var targets: Set<AudioObservationTarget> = [list]
        for row in raw {
          targets.insert(
            .init(object: row.objectID, selector: kAudioProcessPropertyIsRunningOutput))
        }
        let added = targets.subtracting(subscriptions.registeredTargets)
        try subscriptions.sync(targets) { [weak self] target in
          guard let self, self.running, self.generation == currentGeneration else { return }
          self.enqueue(target)
        }
        guard !added.isEmpty else { break }
        // Close the registration gap only for properties that were previously unobserved.
        let reread =
          added.contains(list) ? try inventory.readProcessIDs() : Set(added.map(\.object))
        raw.removeAll { added.contains(list) || reread.contains($0.objectID) }
        if !reread.isEmpty {
          raw += try inventory.readProcesses(ids: reread)
        }
      }
      raw.sort { $0.objectID < $1.objectID }
      let grouped = try AudioProcessGrouper().group(
        raw, metadata: metadata, currentPID: currentPID())
      var nextProjection = projection
      let present = nextProjection.project(grouped, previous: observation.presentApps)
      let active = present.filter(\.isRunning)
      records = raw
      projection = nextProjection
      let activeChanged = !sameProcessObservation(activeApps, active)
      let presentChanged = !sameProcessObservation(observation.presentApps, present)
      let becameHealthy = observation.health != .healthy
      guard becameHealthy || activeChanged || presentChanged else {
        return
      }
      observation = AudioProcessObservationSnapshot(
        activeApps: active, presentApps: present, health: .healthy,
        revision: observation.revision + 1)
      let publishedRevision = observation.revision
      onObservationChanged?()
      guard generation == currentGeneration, observation.revision == publishedRevision else {
        return
      }
      if becameHealthy || activeChanged {
        onAppsChanged?(active)
      }
    } catch { fail(error) }
  }

  private func fail(_ error: any Error) {
    let health = AudioObservationHealth.failed(error.localizedDescription)
    guard observation.health != health else { return }
    observation = AudioProcessObservationSnapshot(
      activeApps: activeApps, presentApps: observation.presentApps, health: health,
      revision: observation.revision + 1)
    onObservationChanged?()
  }
}
