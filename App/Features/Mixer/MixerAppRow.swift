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
        MixerEQExpansion(isExpanded: isEQExpanded) {
          MixerEqualizerPanel(app: app, bindings: bindings)
            .padding(.top, DesignTokens.Spacing.sm)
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
        isEQExpanded.toggle()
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

  var body: some View {
    HoverIconButton(
      help: isPinned ? "Unpin app" : "Pin app",
      accessibilityLabel: isPinned ? "Unpin \(name)" : "Pin \(name)",
      hoverAnimation: DesignTokens.Animation.quick,
      action: action
    ) { isHovered in
      Image(systemName: isPinned ? "pin.fill" : "pin")
        .font(.system(size: 12)).symbolRenderingMode(.hierarchical)
        .foregroundStyle(
          isPinned
            ? DesignTokens.Colors.accentPrimary
            : (isHovered
              ? DesignTokens.Colors.interactiveHover : DesignTokens.Colors.interactiveDefault)
        )
        .scaleEffect(isHovered ? 1.1 : 1)
    }
  }
}

@MainActor
private struct MixerIgnoreButton: View {
  let isIgnored: Bool
  let name: String
  let action: () -> Void

  var body: some View {
    HoverIconButton(
      help: isIgnored ? "Stop ignoring" : "Ignore app",
      accessibilityLabel: isIgnored ? "Show \(name)" : "Ignore \(name)",
      hoverAnimation: DesignTokens.Animation.quick,
      action: action
    ) { isHovered in
      Image(systemName: isIgnored ? "eye.slash" : "eye")
        .font(.system(size: 13)).symbolRenderingMode(.hierarchical)
        .foregroundStyle(
          isHovered
            ? DesignTokens.Colors.interactiveHover : DesignTokens.Colors.interactiveDefault
        )
        .scaleEffect(isHovered ? 1.1 : 1)
    }
  }
}

@MainActor
private struct MixerMuteButton: View {
  let isMuted: Bool
  let sliderValue: Double
  let name: String
  let opacity: Double
  let action: () -> Void

  var body: some View {
    HoverIconButton(
      help: isMuted ? "Unmute" : "Mute",
      accessibilityLabel: "\(isMuted ? "Unmute" : "Mute") \(name)",
      action: action
    ) { isHovered in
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
    }
    .opacity(opacity)
  }
}

@MainActor
private struct MixerBoostButton: View {
  let boost: BoostLevel
  let name: String
  let action: () -> Void

  var body: some View {
    HoverIconButton(
      help: "Volume boost: \(boost.label)",
      accessibilityLabel: "Volume boost for \(name): \(boost.label)",
      action: action
    ) { isHovered in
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
    }
    .animation(.snappy(duration: 0.2), value: boost)
  }
}

@MainActor
private struct MixerEQToggleButton: View {
  let isExpanded: Bool
  let name: String
  let action: () -> Void

  var body: some View {
    HoverIconButton(
      help: isExpanded ? "Close Equalizer" : "Equalizer",
      accessibilityLabel: "\(isExpanded ? "Hide" : "Show") equalizer for \(name)",
      action: action
    ) { isHovered in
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
    }
    .animation(.spring(response: 0.3, dampingFraction: 0.75), value: isExpanded)
  }
}
