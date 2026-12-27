import Observation

/// One app's current peak, isolated so a 50 Hz update for one app cannot invalidate another's row.
///
/// A view observes `peakLevel` directly; `AudioController.peakMeter(for:)` is the stable accessor.
@Observable @MainActor
public final class AppPeakMeter {
  /// Nil when the newest route generation has no healthy first-applied route.
  /// Zero is measured silence and is never conflated with missing telemetry.
  public private(set) var peakLevel: Float?

  init() {}

  func publish(_ value: Float?) {
    guard peakLevel != value else { return }
    peakLevel = value
  }
}
