import Foundation
import SwiftUI

/// Displays only cached observed native levels. Missing telemetry is distinct from measured silence.
@MainActor
struct MixerLevelMeter: View {
  let level: Float?
  var readLevel: (() -> Float?)? = nil
  let isMuted: Bool
  let appName: String

  /// Fixed by the design bar count; hoisted so a meter tick allocates no threshold array.
  private static let thresholds: [Float] = [-40, -30, -20, -14, -10, -6, -3, 0]
  /// Reuses the formatted accessibility/help text while the quantized level is unchanged.
  @State private var formatCache = MixerLevelFormatCache()

  private func decibels(for level: Float?) -> Float? {
    level.map { $0 == 0 ? -.infinity : 20 * log10($0) }
  }

  var body: some View {
    let currentLevel = readLevel?() ?? level
    let currentDecibels = decibels(for: currentLevel)
    let description = formatCache.description(decibels: currentDecibels, isMuted: isMuted)
    Group {
      if currentLevel == nil {
        Text("—").font(DesignTokens.Typography.caption).foregroundStyle(.secondary)
      } else {
        MixerLevelBars(litBars: litBars(for: currentDecibels), isMuted: isMuted).equatable()
      }
    }
    .frame(width: 10, height: DesignTokens.Dimensions.rowContentHeight - 4)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Audio level for \(appName)")
    .accessibilityValue(description)
    .help(description)
  }

  /// Only the newest values of the fixed ascending thresholds are lit, so a count is enough.
  private func litBars(for decibels: Float?) -> Int? {
    guard let decibels else { return nil }
    var count = 0
    for threshold in Self.thresholds where decibels >= threshold { count += 1 }
    return count
  }
}

/// Bar rendering compares only the lit count and mute state, so SwiftUI skips unchanged frames.
@MainActor
private struct MixerLevelBars: View, Equatable {
  let litBars: Int?
  let isMuted: Bool

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.litBars == rhs.litBars && lhs.isMuted == rhs.isMuted
  }

  var body: some View {
    VStack(spacing: 1) {
      ForEach((0..<DesignTokens.Dimensions.vuMeterBarCount).reversed(), id: \.self) { index in
        RoundedRectangle(cornerRadius: 0.5)
          .fill(isLit(index) ? barColor(index) : DesignTokens.Colors.vuUnlit)
      }
    }
  }

  private func isLit(_ index: Int) -> Bool {
    guard let litBars else { return false }
    return index < litBars
  }

  private func barColor(_ index: Int) -> Color {
    if isMuted { return DesignTokens.Colors.vuMuted }
    switch index {
    case 0..<4: return DesignTokens.Colors.vuGreen
    case 4..<6: return DesignTokens.Colors.vuYellow
    case 6: return DesignTokens.Colors.vuOrange
    default: return DesignTokens.Colors.vuRed
    }
  }
}

/// Keeps the exact existing strings while formatting only when the visible precision changes.
@MainActor
private final class MixerLevelFormatCache {
  private enum Key: Equatable {
    case unavailable
    case muted
    case decibels(Int)
    case exact(Float)
  }

  private var key: Key?
  private var text = ""

  func description(decibels: Float?, isMuted: Bool) -> String {
    let key: Key
    if let decibels {
      if isMuted {
        key = .muted
      } else if decibels.isFinite {
        key = .decibels(Int((decibels * 10).rounded()))
      } else {
        key = .exact(decibels)
      }
    } else {
      key = .unavailable
    }
    if key == self.key { return text }
    self.key = key
    text = format(decibels: decibels, isMuted: isMuted)
    return text
  }

  private func format(decibels: Float?, isMuted: Bool) -> String {
    guard let decibels else { return "Audio level unavailable" }
    if isMuted { return "Muted" }
    return decibels == -.infinity ? "−∞ dB" : String(format: "%.1f dB", decibels)
  }
}
