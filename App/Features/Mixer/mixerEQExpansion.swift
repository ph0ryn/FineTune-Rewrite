import SwiftUI

/// Animate just the space occupied by the EQ. The popover can follow each measured height
/// synchronously without starting a second animation for the surrounding layout.
struct MixerEQExpansion<Content: View>: View {
  private enum Phase: Equatable {
    case collapsed
    case expanded
    case collapsing(UUID)
  }

  let isExpanded: Bool
  @ViewBuilder let content: () -> Content
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.displayScale) private var displayScale
  @State private var phase: Phase

  init(isExpanded: Bool, @ViewBuilder content: @escaping () -> Content) {
    self.isExpanded = isExpanded
    self.content = content
    _phase = State(initialValue: isExpanded ? .expanded : .collapsed)
  }

  var body: some View {
    MixerEQRevealLayout(progress: phase == .expanded ? 1 : 0, displayScale: displayScale) {
      if phase != .collapsed { content().transition(.identity) }
    }
    .clipped()
    .contentShape(Rectangle())
    .allowsHitTesting(isExpanded)
    .accessibilityHidden(!isExpanded)
    .onChange(of: isExpanded) { _, expanded in
      let animation = reduceMotion ? nil : Animation.easeInOut(duration: 0.22)
      if expanded {
        withAnimation(animation) { phase = .expanded }
      } else {
        // Keep the panel alive during collapse; an older completion must not remove a reopened EQ.
        let closing = Phase.collapsing(UUID())
        withAnimation(animation) {
          phase = closing
        } completion: {
          if phase == closing { phase = .collapsed }
        }
      }
    }
  }
}

struct MixerEQRevealLayout: Layout {
  var progress: CGFloat
  let displayScale: CGFloat

  var animatableData: CGFloat {
    get { progress }
    set { progress = newValue }
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let ideal =
      subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) ?? .zero
    // Keep the clip full-width even before the panel is mounted; only its height should grow.
    let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? ideal.width
    // Match AppKit's display-pixel sizing before layout, so it cannot recenter the hosting
    // content around a fractional height and move native controls above the reveal.
    let height = (ideal.height * progress * displayScale).rounded() / displayScale
    return CGSize(width: width, height: height)
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    subviews.first?.place(
      at: bounds.origin, anchor: .topLeading,
      proposal: ProposedViewSize(width: bounds.width, height: nil))
  }
}
