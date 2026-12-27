import FineTuneDomain
import Observation

/// Owns per-route lifecycle observations, retired-history pruning, diagnostic revision tracking,
/// and isolated per-app peak meters without invalidating non-meter observers on 50 Hz ticks.
@Observable @MainActor
final class RouteObservationStore {
  @ObservationIgnored private var storage: [AudioRouteKey: AudioRouteObservation] = [:]
  public private(set) var diagnosticRevision: UInt64 = 0

  /// Per-app meters stay outside the observation graph so one app's 50 Hz peak change
  /// never invalidates any other app's reader.
  @ObservationIgnored private var peakMeters: [String: AppPeakMeter] = [:]
  /// Newest-generation active peaks per app, so retired history is never rescanned.
  @ObservationIgnored private var peakProjections: [String: AppPeakProjection] = [:]
  /// Test instrumentation: route observations visited by the peak projection.
  @ObservationIgnored var peakProjectionRouteVisits = 0

  /// Bound total retained retired diagnostics across long sessions with many ephemeral apps.
  private static let maxRetiredRouteObservations = 64

  final class AppPeakProjection {
    var generation: UInt64
    var peaks: [AudioRouteKey: Float] = [:]

    init(generation: UInt64) { self.generation = generation }

    var peak: Float? { peaks.values.max() }
  }

  /// Whole-dictionary storage exists for wholesale projections; production mutates one key so the
  /// dictionary keeps copy-on-write eligibility instead of snapshotting it on every meter tick.
  @ObservationIgnored var observations: [AudioRouteKey: AudioRouteObservation] {
    get { storage }
    set { replaceAll(with: newValue) }
  }

  subscript(key: AudioRouteKey) -> AudioRouteObservation? {
    storage[key]
  }

  /// One touched route: keep the dictionary copy-on-write buffer and re-project only this key.
  func set(_ observation: AudioRouteObservation, for key: AudioRouteKey) {
    let prior = storage[key]
    guard prior != observation else { return }
    storage[key] = observation
    if !Self.sameRouteDiagnostics(prior, observation) { diagnosticRevision &+= 1 }
    applyPeakProjection(observation)
  }

  /// Wholesale replacement supports projections and tests; production routes mutate one key.
  func replaceAll(with values: [AudioRouteKey: AudioRouteObservation]) {
    let previous = storage
    storage = values
    var diagnosticsChanged = previous.keys.contains { values[$0] == nil }
    for (key, observation) in values where previous[key] != observation {
      diagnosticsChanged =
        !Self.sameRouteDiagnostics(previous[key], observation) || diagnosticsChanged
    }
    if diagnosticsChanged { diagnosticRevision &+= 1 }
    rebuildPeakProjections()
  }

  /// The isolated newest-generation meter for one app. Reading `peakLevel` subscribes only to
  /// that app; nil means no healthy first-applied route and zero means measured silence.
  func peakMeter(for appIdentifier: String) -> AppPeakMeter {
    if let meter = peakMeters[appIdentifier] { return meter }
    let meter = AppPeakMeter()
    peakMeters[appIdentifier] = meter
    meter.publish(peakProjections[appIdentifier]?.peak)
    return meter
  }

  /// Removes superseded retired observations in place without touching the active peak hot path.
  func pruneRetired(
    for identifier: String, preserving keptKey: AudioRouteKey?,
    ownedKeys: Set<AudioRouteKey>, activeAppIDs: Set<String>, routeFailureIDs: Set<String>
  ) {
    var latestRetiredGeneration: UInt64?
    var latestRetiredFailureGeneration: UInt64?
    var latestRetiredCleanupFailureGeneration: UInt64?
    var activeCommittedGeneration: UInt64?
    for (key, observation) in storage where key.appIdentifier == identifier {
      if observation.phase == .retired, !ownedKeys.contains(key) {
        latestRetiredGeneration = max(latestRetiredGeneration ?? 0, key.generation)
        if observation.cleanupFailure != nil {
          latestRetiredCleanupFailureGeneration = max(
            latestRetiredCleanupFailureGeneration ?? 0, key.generation)
        } else if observation.failure != nil {
          latestRetiredFailureGeneration = max(latestRetiredFailureGeneration ?? 0, key.generation)
        }
      } else if observation.phase == .committed || observation.phase == .firstApplied,
        observation.failure == nil, observation.cleanupFailure == nil
      {
        activeCommittedGeneration = max(activeCommittedGeneration ?? 0, key.generation)
      }
    }
    var toRemove: [AudioRouteKey] = []
    for (key, observation) in storage
    where key.appIdentifier == identifier && observation.phase == .retired
      && !ownedKeys.contains(key) && key != keptKey
    {
      if observation.cleanupFailure != nil {
        if let latest = latestRetiredCleanupFailureGeneration, key.generation < latest {
          toRemove.append(key)
        }
      } else if observation.failure != nil {
        if let latest = latestRetiredFailureGeneration, key.generation < latest {
          toRemove.append(key)
        }
      } else if let latest = latestRetiredGeneration, key.generation < latest {
        toRemove.append(key)
      } else if let committed = activeCommittedGeneration, key.generation < committed {
        toRemove.append(key)
      }
    }
    removeRetired(toRemove, activeAppIDs: activeAppIDs)

    var retiredCandidates: [(key: AudioRouteKey, observation: AudioRouteObservation)] = []
    var totalRetired = 0
    for (key, observation) in storage
    where observation.phase == .retired && !ownedKeys.contains(key) {
      totalRetired += 1
      if key != keptKey { retiredCandidates.append((key, observation)) }
    }
    guard totalRetired > Self.maxRetiredRouteObservations else { return }
    retiredCandidates.sort { lhs, rhs in
      let lhsVanished =
        !activeAppIDs.contains(lhs.key.appIdentifier)
        && !routeFailureIDs.contains(lhs.key.appIdentifier)
      let rhsVanished =
        !activeAppIDs.contains(rhs.key.appIdentifier)
        && !routeFailureIDs.contains(rhs.key.appIdentifier)
      if lhsVanished != rhsVanished { return lhsVanished }
      let lhsClean = lhs.observation.failure == nil && lhs.observation.cleanupFailure == nil
      let rhsClean = rhs.observation.failure == nil && rhs.observation.cleanupFailure == nil
      if lhsClean != rhsClean { return lhsClean }
      if lhs.key.generation != rhs.key.generation { return lhs.key.generation < rhs.key.generation }
      if lhs.key.appIdentifier != rhs.key.appIdentifier {
        return lhs.key.appIdentifier < rhs.key.appIdentifier
      }
      return lhs.key.deviceUID < rhs.key.deviceUID
    }
    let excess = totalRetired - Self.maxRetiredRouteObservations
    removeRetired(retiredCandidates.prefix(excess).map(\.key), activeAppIDs: activeAppIDs)
  }

  private func removeRetired(_ keys: [AudioRouteKey], activeAppIDs: Set<String>) {
    guard !keys.isEmpty else { return }
    var touchedApps: Set<String> = []
    for key in keys {
      storage.removeValue(forKey: key)
      if let projection = peakProjections[key.appIdentifier] {
        projection.peaks.removeValue(forKey: key)
        touchedApps.insert(key.appIdentifier)
      }
    }
    for appIdentifier in touchedApps
    where !activeAppIDs.contains(appIdentifier)
      && !storage.keys.contains(where: { $0.appIdentifier == appIdentifier })
    {
      peakProjections.removeValue(forKey: appIdentifier)
    }
  }

  private func applyPeakProjection(_ observation: AudioRouteObservation) {
    let appIdentifier = observation.key.appIdentifier
    let generation = observation.key.generation
    let projection: AppPeakProjection
    if let existing = peakProjections[appIdentifier] {
      guard generation >= existing.generation else { return }
      if generation > existing.generation {
        existing.generation = generation
        existing.peaks.removeAll(keepingCapacity: true)
      }
      projection = existing
    } else {
      projection = AppPeakProjection(generation: generation)
      peakProjections[appIdentifier] = projection
    }
    projection.peaks[observation.key] = Self.projectedPeak(observation)
    peakProjectionRouteVisits += projection.peaks.count
    if let meter = peakMeters[appIdentifier] { meter.publish(projection.peak) }
  }

  private func rebuildPeakProjections() {
    peakProjectionRouteVisits += storage.count
    var next: [String: AppPeakProjection] = [:]
    for (key, observation) in storage {
      let projection: AppPeakProjection
      if let existing = next[key.appIdentifier] {
        if key.generation > existing.generation {
          existing.generation = key.generation
          existing.peaks.removeAll(keepingCapacity: true)
        }
        projection = existing
      } else {
        projection = AppPeakProjection(generation: key.generation)
        next[key.appIdentifier] = projection
      }
      if key.generation == projection.generation {
        projection.peaks[key] = Self.projectedPeak(observation)
      }
    }
    peakProjections = next
    for (appIdentifier, meter) in peakMeters {
      meter.publish(next[appIdentifier]?.peak)
    }
  }

  private static func projectedPeak(_ observation: AudioRouteObservation) -> Float? {
    guard observation.phase == .firstApplied, observation.failure == nil,
      observation.cleanupFailure == nil, let peak = observation.peakLevel, peak.isFinite, peak >= 0
    else { return nil }
    return peak
  }

  private static func sameRouteDiagnostics(
    _ lhs: AudioRouteObservation?, _ rhs: AudioRouteObservation
  ) -> Bool {
    guard let lhs else { return false }
    return lhs.key == rhs.key && lhs.phase == rhs.phase
      && lhs.acceptedRevision == rhs.acceptedRevision
      && lhs.appliedRevision == rhs.appliedRevision
      && lhs.failure == rhs.failure && lhs.cleanupFailure == rhs.cleanupFailure
  }
}
