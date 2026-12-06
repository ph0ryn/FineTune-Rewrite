import AppKit
import Darwin
import Foundation

/// Optional private read-only API, with the signature found in the fixed comparison source.
/// Finding a symbol does NOT prove its ABI or behavior on this OS. Live ABI is unverified.
/// Automated grouping tests inject metadata and never load or invoke this function.
@MainActor
final class ProcessResponsibilityLookup {
  private typealias Function = @convention(c) (pid_t) -> pid_t
  private var attempted = false
  private var handle: UnsafeMutableRawPointer?
  private var function: Function?

  init() {}

  func responsiblePID(for pid: pid_t) -> pid_t? {
    guard pid > 0 else { return nil }
    if !attempted {
      attempted = true
      // A normal SDK loader handle, retained for the entire lifetime of the function pointer.
      handle = dlopen(nil, RTLD_LAZY | RTLD_LOCAL)
      if let handle, let symbol = dlsym(handle, "responsibility_get_pid_responsible_for_pid") {
        function = unsafeBitCast(symbol, to: Function.self)
      }
    }
    guard let function else { return nil }
    let answer = function(pid)
    return answer > 0 && answer != pid ? answer : nil
  }

  isolated deinit { if let handle { dlclose(handle) } }
}

@MainActor
final class SystemAudioProcessMetadata: AudioProcessMetadataReading {
  /// Maximum drawn size for active app icons (24 pt in Mixer rows, 28 pt in HUDAppView) at @2x.
  static let maxIconPointSize: CGFloat = 28
  static let iconScale: CGFloat = 2

  private struct IconCacheKey: Hashable {
    let pid: pid_t
    let bundleID: String?
  }

  private let responsibility: ProcessResponsibilityLookup
  private let runningApplications: @MainActor () -> [ProcessApplicationMetadata]
  private let loadApplicationIcon: @MainActor (pid_t) -> NSImage?
  private var liveBundleIDs: [pid_t: String?] = [:]
  private var iconCache: [IconCacheKey: NSImage?] = [:]

  init(
    responsibility: ProcessResponsibilityLookup = ProcessResponsibilityLookup(),
    runningApplications: @escaping @MainActor () -> [ProcessApplicationMetadata] =
      SystemAudioProcessMetadata.workspaceRunningApplications,
    loadApplicationIcon: @escaping @MainActor (pid_t) -> NSImage? = {
      NSRunningApplication(processIdentifier: $0)?.icon
    }
  ) {
    self.responsibility = responsibility
    self.runningApplications = runningApplications
    self.loadApplicationIcon = loadApplicationIcon
  }

  var cachedIconCount: Int { iconCache.count }

  func applications() throws -> [ProcessApplicationMetadata] {
    let running = runningApplications()
    var nextLive: [pid_t: String?] = [:]
    nextLive.reserveCapacity(running.count)
    var liveKeys = Set<IconCacheKey>()
    liveKeys.reserveCapacity(running.count)
    for app in running where app.pid > 0 {
      nextLive[app.pid] = app.bundleID
      liveKeys.insert(IconCacheKey(pid: app.pid, bundleID: app.bundleID))
    }
    liveBundleIDs = nextLive
    for key in Array(iconCache.keys) where !liveKeys.contains(key) {
      iconCache.removeValue(forKey: key)
    }
    return running
  }

  func applicationIcon(for pid: pid_t) -> NSImage? {
    guard pid > 0 else { return nil }
    guard let bundleID = liveBundleIDs[pid] else {
      return loadApplicationIcon(pid).map { Self.rasterizedIcon($0) }
    }
    let key = IconCacheKey(pid: pid, bundleID: bundleID)
    if let cached = iconCache[key] {
      return cached
    }
    let rasterized = loadApplicationIcon(pid).map { Self.rasterizedIcon($0) }
    iconCache[key] = rasterized
    return rasterized
  }

  static func rasterizedIcon(
    _ image: NSImage, maxPointSize: CGFloat = maxIconPointSize, scale: CGFloat = iconScale
  ) -> NSImage {
    let size = image.size
    guard size.width > 0, size.height > 0, maxPointSize > 0, scale > 0 else { return image }
    let maxPixelSize = Int(ceil(maxPointSize * scale))
    let hasOversizedRep = image.representations.contains {
      $0.pixelsWide > maxPixelSize || $0.pixelsHigh > maxPixelSize
    }
    if size.width <= maxPointSize && size.height <= maxPointSize && !hasOversizedRep {
      return image
    }
    let ratio = min(1, maxPointSize / max(size.width, size.height))
    let pixelWidth = min(maxPixelSize, max(1, Int((size.width * ratio * scale).rounded())))
    let pixelHeight = min(maxPixelSize, max(1, Int((size.height * ratio * scale).rounded())))
    let targetSize = NSSize(
      width: CGFloat(pixelWidth) / scale, height: CGFloat(pixelHeight) / scale)
    guard
      let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixelWidth, pixelsHigh: pixelHeight,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
    else { return image }
    rep.size = targetSize
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return image }
    NSGraphicsContext.current = context
    context.imageInterpolation = .high
    image.draw(
      in: NSRect(origin: .zero, size: targetSize), from: .zero, operation: .copy, fraction: 1)
    let rasterized = NSImage(size: targetSize)
    rasterized.addRepresentation(rep)
    rasterized.isTemplate = image.isTemplate
    return rasterized
  }

  private static func workspaceRunningApplications() -> [ProcessApplicationMetadata] {
    NSWorkspace.shared.runningApplications.map {
      // Background helper .app bundles must not mask their real owner merely due to the suffix.
      let app = $0.bundleURL?.pathExtension == "app" && $0.activationPolicy != .prohibited
      // Icons are presentation data for audio owners only; loading one for every running app
      // materializes 50-150 bitmaps per discovery pass on the MainActor. The grouper asks only
      // for owners through `applicationIcon(for:)`.
      return ProcessApplicationMetadata(
        pid: $0.processIdentifier, name: $0.localizedName, bundleID: $0.bundleIdentifier,
        icon: nil, isApplication: app)
    }
  }

  func processName(for pid: pid_t) throws -> String? { ProcessNameLookup.name(for: pid) }

  func responsiblePID(for pid: pid_t) -> pid_t? { responsibility.responsiblePID(for: pid) }

  func parentPID(of pid: pid_t) throws -> pid_t? {
    guard pid > 1 else { return nil }
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.size
    var selector: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    let status = sysctl(&selector, 4, &info, &size, nil, 0)
    guard status == 0 else {
      if errno == ESRCH { return nil }
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    guard size > 0 else { return nil }
    guard size == MemoryLayout<kinfo_proc>.size else {
      throw AudioObservationFailure(message: "The parent-process record has an unsupported layout.")
    }
    return info.kp_eproc.e_ppid > 0 ? info.kp_eproc.e_ppid : nil
  }
}
