import FineTuneDomain
import Foundation
import SwiftUI

/// Text the row renders. `MixerAppRow` reads this same value for its name and optional route line.
struct MixerAppRowPresentation: Equatable {
  var name: String
  var subtitle: String?
  var routeStatus: String?

  @MainActor
  init(app: MixerAppPresentation, bindings: MixerBindings, isEditing: Bool = false) {
    name = app.name
    subtitle = isEditing ? nil : MixerAppRoutePicker.subtitle(app, bindings: bindings)
    routeStatus = isEditing ? nil : app.routeStatus
  }
}

@MainActor
struct MixerAppRow: View {
  let app: MixerAppPresentation
  let bindings: MixerBindings
  let isEditing: Bool
  let percentageDraft: String?
  @Binding var isEQExpanded: Bool
  var isFocused = false
  var readPeakLevel: ((String, Bool) -> Float?)? = nil
  @State private var isHovered = false

  private var decorationOpacity: Double { app.isActive || isEditing ? 1 : 0.6 }
  private var sliderValue: Double { VolumeMapping.gainToSlider(app.gain) }

  var body: some View {
    let presentation = MixerAppRowPresentation(app: app, bindings: bindings, isEditing: isEditing)
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: DesignTokens.Spacing.sm) {
        if !isEditing {
          MixerLevelMeter(
            level: app.peakLevel,
            readLevel: readPeakLevel.map { reader in { reader(app.id, app.isActive) } },
            isMuted: app.isMuted, appName: app.name
          )
          .opacity(decorationOpacity)
        }
        if app.isActive && !isEditing {
          MixerAppActivateButton(
            name: app.name, icon: app.icon, opacity: app.isIgnored ? 0.4 : decorationOpacity
          ) {
            bindings.actions.app.activate(app.id)
          }
        } else {
          MixerAppIcon(icon: app.icon, isEditing: isEditing)
            .opacity(app.isIgnored ? 0.4 : decorationOpacity)
        }
        VStack(alignment: .leading, spacing: 1) {
          Text(presentation.name).font(DesignTokens.Typography.rowName).lineLimit(1)
            .help(presentation.name)
            .foregroundStyle(app.isIgnored ? DesignTokens.Colors.textSecondary : .primary)
          if let subtitle = presentation.subtitle {
            Text(subtitle).font(.system(size: 9))
              .foregroundStyle(DesignTokens.Colors.textTertiary)
              .lineLimit(1).help(bindings.routeLabel(app))
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(decorationOpacity)
        if isEditing {
          MixerAppEditControls(app: app, bindings: bindings)
        } else {
          audioControls
        }
      }
      .frame(height: DesignTokens.Dimensions.rowContentHeight)
      if !isEditing {
        if let status = presentation.routeStatus {
          Label(status, systemImage: "exclamationmark.triangle")
            .font(DesignTokens.Typography.caption).foregroundStyle(.orange)
            .padding(.top, DesignTokens.Spacing.xs)
        }
        if isEQExpanded {
          MixerEqualizerPanel(app: app, bindings: bindings)
            .padding(.top, DesignTokens.Spacing.sm)
            .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
        }
      }
    }
    .padding(.horizontal, DesignTokens.Spacing.sm)
    .padding(.vertical, 6)
    .background {
      RoundedRectangle(
        cornerRadius: isEditing
          ? DesignTokens.Dimensions.buttonRadius : DesignTokens.Dimensions.rowRadius
      )
      .fill(
        isHovered || isFocused || (!isEditing && isEQExpanded)
          ? DesignTokens.Colors.hoverSurface : .clear
      )
      .padding(.vertical, 1)
      .allowsHitTesting(false)
    }
    .onHover { isHovered = $0 }
    .animation(DesignTokens.Animation.hover, value: isHovered)
    .animation(DesignTokens.Animation.hover, value: isFocused)
    .contextMenu {
      Button(app.isPinned ? "Unpin" : "Pin") {
        bindings.actions.app.setPinned(app.id, !app.isPinned)
      }
      Button(app.isIgnored ? "Show App" : "Ignore App") {
        bindings.actions.app.setIgnored(app.id, !app.isIgnored)
      }
    }
  }

  private var audioControls: some View {
    HStack(spacing: DesignTokens.Spacing.sm) {
      MixerMuteButton(
        isMuted: app.isMuted, sliderValue: sliderValue, name: app.name,
        opacity: decorationOpacity
      ) {
        bindings.appMute(app).wrappedValue.toggle()
      }
      // Do not dim the ancestor: native idle opacity must stay above the hit-test threshold.
      MixerVolumeSlider(
        value: bindings.appVolume(app), label: "\(app.name) volume",
        isDimmed: !app.isActive || app.isMuted || Int((sliderValue * 100).rounded()) == 0
      )
      .frame(width: DesignTokens.Dimensions.sliderWidth)
      .scrollWheelStep(bindings.appVolume(app), in: 0...1)
      Group {
        if let percentageDraft {
          Text("\(percentageDraft)%").font(DesignTokens.Typography.percentage)
            .foregroundStyle(Color.accentColor)
            .frame(width: DesignTokens.Dimensions.percentageWidth, alignment: .trailing)
        } else {
          VolumePercentageField(
            value: bindings.appVolume(app), range: 0...100, label: "\(app.name) volume percentage")
        }
      }
      .opacity(decorationOpacity)
      MixerBoostButton(boost: app.boost, name: app.name) {
        bindings.appBoost(app).wrappedValue = app.boost.next
      }
      .opacity(decorationOpacity)
      MixerAppRoutePicker(app: app, bindings: bindings).opacity(decorationOpacity)
      MixerEQToggleButton(isExpanded: isEQExpanded, name: app.name) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { isEQExpanded.toggle() }
      }
      .opacity(decorationOpacity)
    }
    .fixedSize()
  }
}

/// Static app artwork. Hover behavior belongs to the leaf controls that own it.
@MainActor
private struct MixerAppIcon: View {
  let icon: NSImage?
  var isEditing = false

  var body: some View {
    let size =
      isEditing
      ? DesignTokens.Dimensions.iconSize : DesignTokens.Dimensions.rowContentHeight - 4
    return Group {
      if let icon {
        Image(nsImage: icon).resizable().scaledToFit()
      } else {
        Image(systemName: "app.fill").resizable().scaledToFit()
      }
    }
    .frame(width: size, height: size)
    .accessibilityHidden(true)
  }
}

/// Leaf hover state lives here so opening an app does not re-evaluate the whole row.
@MainActor
private struct MixerAppActivateButton: View {
  let name: String
  let icon: NSImage?
  let opacity: Double
  let action: () -> Void
  @State private var isHovered = false

  var body: some View {
    Button(action: action) {
      MixerAppIcon(icon: icon).opacity(opacity * (isHovered ? 0.7 : 1))
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Open \(name)")
    .onHover { isHovered = $0 }
  }
}

/// Edit-grid actions. Their hover state must not re-evaluate the browse row layout.
@MainActor
private struct MixerAppEditControls: View {
  let app: MixerAppPresentation
  let bindings: MixerBindings

  var body: some View {
    HStack(spacing: DesignTokens.Spacing.sm) {
      if !app.isIgnored {
        MixerPinButton(isPinned: app.isPinned, name: app.name) {
          bindings.actions.app.setPinned(app.id, !app.isPinned)
        }
      }
      MixerIgnoreButton(isIgnored: app.isIgnored, name: app.name) {
        bindings.actions.app.setIgnored(app.id, !app.isIgnored)
      }
    }
    .buttonStyle(.plain)
  }
}

@MainActor
private struct MixerPinButton: View {
  let isPinned: Bool
  let name: String
  let action: () -> Void
  @State private var isHovered = false

  var body: some View {
    Button(action: action) {
      Image(systemName: isPinned ? "pin.fill" : "pin")
        .font(.system(size: 12)).symbolRenderingMode(.hierarchical)
        .foregroundStyle(
          isPinned
            ? DesignTokens.Colors.accentPrimary
            : (isHovered
              ? DesignTokens.Colors.interactiveHover : DesignTokens.Colors.interactiveDefault)
        )
        .frame(
          minWidth: DesignTokens.Dimensions.minTouchTarget,
          minHeight: DesignTokens.Dimensions.minTouchTarget
        ).contentShape(Rectangle())
        .scaleEffect(isHovered ? 1.1 : 1)
    }
    .accessibilityLabel(isPinned ? "Unpin \(name)" : "Pin \(name)")
    .help(isPinned ? "Unpin app" : "Pin app")
    .onHover { isHovered = $0 }
    .animation(DesignTokens.Animation.quick, value: isHovered)
  }
}

@MainActor
private struct MixerIgnoreButton: View {
  let isIgnored: Bool
  let name: String
  let action: () -> Void
  @State private var isHovered = false

  var body: some View {
    Button(action: action) {
      Image(systemName: isIgnored ? "eye.slash" : "eye")
        .font(.system(size: 13)).symbolRenderingMode(.hierarchical)
        .foregroundStyle(
          isHovered
            ? DesignTokens.Colors.interactiveHover : DesignTokens.Colors.interactiveDefault
        )
        .frame(
          minWidth: DesignTokens.Dimensions.minTouchTarget,
          minHeight: DesignTokens.Dimensions.minTouchTarget
        ).contentShape(Rectangle())
        .scaleEffect(isHovered ? 1.1 : 1)
    }
    .accessibilityLabel(isIgnored ? "Show \(name)" : "Ignore \(name)")
    .help(isIgnored ? "Stop ignoring" : "Ignore app")
    .onHover { isHovered = $0 }
    .animation(DesignTokens.Animation.quick, value: isHovered)
  }
}

@MainActor
private struct MixerMuteButton: View {
  let isMuted: Bool
  let sliderValue: Double
  let name: String
  let opacity: Double
  let action: () -> Void
  @State private var isHovered = false

  var body: some View {
    Button(action: action) {
      ZStack {
        Image(systemName: "speaker.wave.3.fill").opacity(0)
        Image(
          systemName: isMuted
            ? "speaker.slash.fill"
            : VolumeBucket.bucket(for: Float(sliderValue)).symbolName)
      }
      .font(.system(size: 14)).symbolRenderingMode(.hierarchical)
      .foregroundStyle(
        isMuted
          ? DesignTokens.Colors.mutedIndicator
          : (isHovered
            ? DesignTokens.Colors.interactiveHover : DesignTokens.Colors.interactiveDefault)
      )
      .frame(
        minWidth: DesignTokens.Dimensions.minTouchTarget,
        minHeight: DesignTokens.Dimensions.minTouchTarget
      ).contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("\(isMuted ? "Unmute" : "Mute") \(name)")
    .help(isMuted ? "Unmute" : "Mute")
    .onHover { isHovered = $0 }
    .animation(DesignTokens.Animation.hover, value: isHovered)
    .opacity(opacity)
  }
}

@MainActor
private struct MixerBoostButton: View {
  let boost: BoostLevel
  let name: String
  let action: () -> Void
  @State private var isHovered = false

  var body: some View {
    Button(action: action) {
      VStack(spacing: -2) {
        ForEach((0..<3).reversed(), id: \.self) { index in
          Image(systemName: "chevron.compact.up")
            .font(.system(size: 12, weight: .heavy))
            .foregroundStyle(
              index < Int(boost.rawValue) - 1
                ? DesignTokens.Colors.accentPrimary
                : Color.primary.opacity(isHovered ? 0.25 : 0.15))
        }
      }
      .frame(
        minWidth: DesignTokens.Dimensions.minTouchTarget,
        minHeight: DesignTokens.Dimensions.minTouchTarget
      ).contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help("Volume boost: \(boost.label)")
    .accessibilityLabel("Volume boost for \(name): \(boost.label)")
    .onHover { isHovered = $0 }
    .animation(.snappy(duration: 0.2), value: boost)
    .animation(DesignTokens.Animation.hover, value: isHovered)
  }
}

@MainActor
private struct MixerEQToggleButton: View {
  let isExpanded: Bool
  let name: String
  let action: () -> Void
  @State private var isHovered = false

  var body: some View {
    Button(action: action) {
      ZStack {
        Image(systemName: "slider.vertical.3")
          .opacity(isExpanded ? 0 : 1).rotationEffect(.degrees(isExpanded ? 90 : 0))
        Image(systemName: "xmark")
          .opacity(isExpanded ? 1 : 0).rotationEffect(.degrees(isExpanded ? 0 : -90))
      }
      .font(.system(size: 12)).symbolRenderingMode(.hierarchical)
      .foregroundStyle(
        isExpanded
          ? DesignTokens.Colors.interactiveActive
          : (isHovered
            ? DesignTokens.Colors.interactiveHover : DesignTokens.Colors.interactiveDefault)
      )
      .frame(
        minWidth: DesignTokens.Dimensions.minTouchTarget,
        minHeight: DesignTokens.Dimensions.minTouchTarget
      ).contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("\(isExpanded ? "Hide" : "Show") equalizer for \(name)")
    .help(isExpanded ? "Close Equalizer" : "Equalizer")
    .onHover { isHovered = $0 }
    .animation(.spring(response: 0.3, dampingFraction: 0.75), value: isExpanded)
    .animation(DesignTokens.Animation.hover, value: isHovered)
  }
}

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

/// Native text editing owns its temporary draft; writes use the same live binding as the slider.
@MainActor
struct VolumePercentageField: View {
  @Binding var value: Double
  let range: ClosedRange<Int>
  let label: String

  var boundedValue: Binding<Double> {
    Binding(
      get: { value },
      set: { value = max(Double(range.lowerBound) / 100, min(Double(range.upperBound) / 100, $0)) }
    )
  }

  var body: some View {
    TextField("", value: boundedValue, format: .percent.precision(.fractionLength(0)))
      .textFieldStyle(.plain).multilineTextAlignment(.trailing)
      .font(DesignTokens.Typography.percentage)
      .frame(width: DesignTokens.Dimensions.percentageWidth)
      .accessibilityLabel(label)
  }
}
