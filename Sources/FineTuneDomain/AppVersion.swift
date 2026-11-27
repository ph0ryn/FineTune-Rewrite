/// A dotted numeric application version parsed from a semantic-like release tag.
/// Parsing fails fast: empty, non-numeric, or malformed input is rejected instead of
/// being replaced with a default version.
public struct AppVersion: Comparable, Equatable, Hashable, Sendable {
  /// Numeric segments in declared order; `0.1.0` compares equal to `0.1`.
  public let segments: [Int]

  public init?(_ raw: String) {
    let body =
      raw.hasPrefix("v") || raw.hasPrefix("V") ? String(raw.dropFirst()) : raw
    guard !body.isEmpty else { return nil }
    var parsed: [Int] = []
    for segment in body.split(separator: ".", omittingEmptySubsequences: false) {
      guard !segment.isEmpty, segment.allSatisfy(\.isNumber), let value = Int(segment) else {
        return nil
      }
      parsed.append(value)
    }
    segments = parsed
  }

  /// A clean display string without the optional release-tag `v` prefix.
  public var displayString: String {
    segments.map(String.init).joined(separator: ".")
  }

  public static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
    for index in 0..<max(lhs.segments.count, rhs.segments.count) {
      let left = index < lhs.segments.count ? lhs.segments[index] : 0
      let right = index < rhs.segments.count ? rhs.segments[index] : 0
      if left != right { return left < right }
    }
    return false
  }

  public static func == (lhs: AppVersion, rhs: AppVersion) -> Bool {
    !(lhs < rhs) && !(rhs < lhs)
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(normalized)
  }

  /// Trailing zero segments are padding, so equality and hashing ignore them.
  private var normalized: [Int] {
    var segments = segments
    while segments.count > 1, segments.last == 0 { segments.removeLast() }
    return segments
  }
}
