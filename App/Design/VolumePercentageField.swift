import SwiftUI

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
