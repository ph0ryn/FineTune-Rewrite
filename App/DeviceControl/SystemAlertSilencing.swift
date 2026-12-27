import FineTuneDomain
import FineTunePlatform
import Foundation
import Observation

/// What the App composition resolved for the device that currently receives system sounds.
/// The policy needs the tier and the observed mute; neither is inferred here.
struct SystemAlertSilencingTarget: Equatable, Sendable {
  let deviceUID: String
  let tier: VolumeControlTier
  let isMuted: Bool
}

/// Mirrors a software mute of the system-sounds output on the OS alert volume.
///
/// A hardware or DDC mute already silences the device, and the tap never reaches system alerts,
/// so only a software-tier mute leaves alert sounds audible through a muted device. While such a
/// mute is active the previous alert volume is saved and the OS alert volume is set to zero; the
/// previous value returns when the mute ends, including after an interrupted process.
@MainActor @Observable
final class SystemAlertSilencing {
  private let alertVolume: AlertVolumeBackend
  private let settings: SettingsManager

  private(set) var isSilenced = false
  private(set) var lastError: String?

  @ObservationIgnored private var target: SystemAlertSilencingTarget?
  @ObservationIgnored private var isRunning = false
  @ObservationIgnored private var tail: Task<Void, Never>?
  @ObservationIgnored private var isStarting = false

  init(alertVolume: AlertVolumeBackend, settings: SettingsManager) {
    self.alertVolume = alertVolume
    self.settings = settings
  }

  isolated deinit { tail?.cancel() }

  static func shouldSilence(_ target: SystemAlertSilencingTarget?) -> Bool {
    guard let target else { return false }
    return target.tier == .software && target.isMuted
  }

  /// Queues the startup refresh/restore behind any earlier work, then applies the saved intent.
  func start() {
    guard !isRunning else { return }
    isRunning = true
    isStarting = true
    append { [weak self] in
      guard let self, self.isRunning else { return }
      if self.settings.alertVolumeBeforeMuteSilencing == nil, !Self.shouldSilence(self.target) {
        await self.alertVolume.refresh()
      }
      self.isStarting = false
      await self.applyCurrentTarget()
    }
  }

  /// Only a changed readback enters the queue; repeated projections stay passive.
  func update(target newTarget: SystemAlertSilencingTarget?) {
    guard newTarget != target else { return }
    target = newTarget
    guard isRunning, !isStarting else { return }
    append { [weak self] in await self?.applyCurrentTarget() }
  }

  /// Joins the serial queue. Lifecycle boundaries and component tests wait on this.
  func awaitTransitions() async {
    await tail?.value
  }

  func stop() async {
    isRunning = false
    target = nil
    tail?.cancel()
    await awaitTransitions()
    isStarting = false
    if let pending = settings.alertVolumeBeforeMuteSilencing {
      _ = await restore(pending)
    }
  }

  /// The AppKit will-terminate turn cannot await; one blocking write keeps the OS volume intact.
  /// The persisted restore value stays: a write racing the exit is finished on the next launch.
  func prepareForTermination() {
    isRunning = false
    target = nil
    tail?.cancel()
    guard let restore = settings.alertVolumeBeforeMuteSilencing else { return }
    if alertVolume.restoreForTermination(restore) {
      isSilenced = false
    }
  }

  private func append(_ operation: @escaping @MainActor () async -> Void) {
    let previous = tail
    tail = Task {
      await previous?.value
      guard !Task.isCancelled else { return }
      await operation()
    }
  }

  private func applyCurrentTarget() async {
    guard isRunning, !Task.isCancelled else { return }
    if !isSilenced, let pending = settings.alertVolumeBeforeMuteSilencing {
      guard await restore(pending) else { return }
    }
    while isRunning, !Task.isCancelled, Self.shouldSilence(target) != isSilenced {
      if Self.shouldSilence(target) {
        guard await silence() else { return }
      } else {
        guard let pending = settings.alertVolumeBeforeMuteSilencing, await restore(pending)
        else { return }
      }
    }
  }

  private func silence() async -> Bool {
    // Another app or System Settings can change the global volume after our startup read.
    let latest = await alertVolume.refresh()
    guard isRunning, !Task.isCancelled, Self.shouldSilence(target) else { return false }
    guard let current = latest else {
      lastError = "The system alert volume is unavailable; alerts were not silenced."
      return false
    }
    settings.setAlertVolumeBeforeMuteSilencing(current)
    // Persist the restore value before the OS leaves its previous state.
    settings.flushSync()
    if let error = settings.lastSaveError {
      settings.setAlertVolumeBeforeMuteSilencing(nil)
      lastError = "Couldn’t save the system alert volume before muting: \(error)"
      return false
    }
    isSilenced = true
    do {
      try await alertVolume.setVolume(0)
      lastError = nil
      return true
    } catch is CancellationError {
      // A stopping or terminating turn keeps the restore value; its owner restores eventually.
      return false
    } catch {
      // A script can set zero and then fail its confirming read. Only discard the
      // restore value when a separate read confirms alerts are still audible.
      let observed = await alertVolume.refresh()
      guard isRunning, !Task.isCancelled else { return false }
      if let observed, observed > 0 {
        isSilenced = false
        settings.setAlertVolumeBeforeMuteSilencing(nil)
        settings.flushSync()
      }
      lastError = "Couldn’t silence system alerts: \(error.localizedDescription)"
      return false
    }
  }

  private func restore(_ volume: Float) async -> Bool {
    do {
      try await alertVolume.setVolume(volume)
      isSilenced = false
      settings.setAlertVolumeBeforeMuteSilencing(nil)
      settings.flushSync()
      lastError = settings.lastSaveError
      return lastError == nil
    } catch is CancellationError {
      return false
    } catch {
      // The OS may still be at zero; keep the intent for the next attempt and the next launch.
      lastError = "Couldn’t restore the system alert volume: \(error.localizedDescription)"
      return false
    }
  }
}
