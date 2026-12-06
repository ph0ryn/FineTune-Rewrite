import AppKit

enum DeviceIconResolver {
  /// Resolves an override symbol first, so a valid override never builds the automatic image.
  /// `automatic` is an autoclosure because the caller's automatic icon is discarded on that path.
  @MainActor
  static func displayIcon(
    overrideSymbol: String?, automatic: @autoclosure () -> NSImage?, deviceName: String
  ) -> NSImage? {
    guard let overrideSymbol,
      let image = symbolImage(overrideSymbol, accessibilityDescription: deviceName)
    else { return automatic() }
    return image
  }

  /// Rows and route pickers re-render the same symbols every pass; a fresh `NSImage` per call is
  /// pure allocation. The cache is bounded because symbol names are a UI vocabulary, not input.
  @MainActor
  static func symbolImage(_ symbol: String, accessibilityDescription: String? = nil) -> NSImage? {
    let key = SymbolKey(symbol: symbol, accessibilityDescription: accessibilityDescription)
    if let cached = cachedSymbolImages[key] { return cached }
    guard
      let image = NSImage(
        systemSymbolName: symbol, accessibilityDescription: accessibilityDescription)
    else { return nil }
    if cachedSymbolImages.count >= symbolImageCacheLimit {
      cachedSymbolImages.removeAll(keepingCapacity: true)
    }
    cachedSymbolImages[key] = image
    return image
  }

  private struct SymbolKey: Hashable {
    let symbol: String
    /// The description is part of the resolved image, so it is part of the identity.
    let accessibilityDescription: String?
  }

  private static let symbolImageCacheLimit = 128
  @MainActor private static var cachedSymbolImages: [SymbolKey: NSImage] = [:]
}
