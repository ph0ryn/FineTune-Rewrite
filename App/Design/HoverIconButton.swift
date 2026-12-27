import SwiftUI

/// Shared hover-aware icon button with minimum touch target and plain button styling.
@MainActor
struct HoverIconButton<Label: View>: View {
  let helpText: String
  let accessibilityLabel: String
  let hoverAnimation: Animation
  let action: () -> Void
  @ViewBuilder let label: (_ isHovered: Bool) -> Label
  @State private var isHovered = false

  init(
    help: String,
    accessibilityLabel: String,
    hoverAnimation: Animation = DesignTokens.Animation.hover,
    action: @escaping () -> Void,
    @ViewBuilder label: @escaping (_ isHovered: Bool) -> Label
  ) {
    self.helpText = help
    self.accessibilityLabel = accessibilityLabel
    self.hoverAnimation = hoverAnimation
    self.action = action
    self.label = label
  }

  var body: some View {
    Button(action: action) {
      label(isHovered)
        .frame(
          minWidth: DesignTokens.Dimensions.minTouchTarget,
          minHeight: DesignTokens.Dimensions.minTouchTarget
        )
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(accessibilityLabel)
    .help(helpText)
    .onHover { isHovered = $0 }
    .animation(hoverAnimation, value: isHovered)
  }
}
