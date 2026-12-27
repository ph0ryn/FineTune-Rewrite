import AppKit

/// Installed-app artwork only. Construction and rendering never query workspace metadata.
@MainActor
final class RootApplicationIconCache {
  /// Artwork is only ever drawn in a mixer row, so a 24 pt (48 px at 2×) raster is the ceiling.
  static let iconSize = NSSize(width: 24, height: 24)
  private static let iconScale = 2

  private let resolve: (String) -> NSImage?
  private var loaded: Set<String> = []
  private var images: [String: NSImage] = [:]

  init(resolve: @escaping (String) -> NSImage?) { self.resolve = resolve }

  /// Resolves synchronously (no fallback flash) and reports whether a new icon was added, so the
  /// caller invalidates presentation only when something actually changed.
  @discardableResult
  func prime(bundleIDs: Set<String>) -> Bool {
    var added = false
    for bundleID in bundleIDs where loaded.insert(bundleID).inserted {
      images[bundleID] = resolve(bundleID).map(Self.rasterizedIcon)
      added = true
    }
    // Unpinned and un-ignored bundles must not keep artwork alive across settings changes.
    let stale = loaded.subtracting(bundleIDs)
    if !stale.isEmpty {
      loaded.subtract(stale)
      images = images.filter { bundleIDs.contains($0.key) }
    }
    return added
  }

  func icon(for bundleID: String?) -> NSImage? {
    bundleID.flatMap { images[$0] }
  }

  /// Draws once into a fixed bitmap so every later row render reuses one backing representation.
  private static func rasterizedIcon(_ image: NSImage) -> NSImage {
    let points = iconSize
    // Artwork already at or below the drawn size keeps its original identity and backing.
    guard image.size.width > points.width || image.size.height > points.height else {
      return image
    }
    let pixelsWide = Int(points.width) * iconScale
    let pixelsHigh = Int(points.height) * iconScale
    guard
      let representation = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixelsWide, pixelsHigh: pixelsHigh,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
    else { return image }
    representation.size = points
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: representation)
    image.draw(
      in: NSRect(origin: .zero, size: points),
      from: NSRect(origin: .zero, size: image.size), operation: .sourceOver, fraction: 1)
    NSGraphicsContext.restoreGraphicsState()
    let scaled = NSImage(size: points)
    scaled.addRepresentation(representation)
    return scaled
  }
}
