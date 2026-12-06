import AppKit
import FineTunePlatform

/// UI-only image ownership. The Root supplies cached device state; this never discovers hardware.
@MainActor
final class RootMenuBarIconCoordinator: MediaKeyIconFlashing {
  private let readBaseline: () -> MenuBarIconState
  private let readDeviceSymbol: () -> String
  private let apply: (MenuBarIconImage) -> Void
  private let clock: DeviceBackendClock
  private var isRunning = false
  private var flashingSymbol: String?
  private var restoreTask: Task<Void, Never>?
  /// Unchanged render requests are skipped entirely instead of repainting the status item.
  private var lastAppliedImage: MenuBarIconImage?
  /// One AppKit image per render request; a flash round trip never re-rasterizes its symbol.
  private let imageCache: MenuBarIconImageCache

  init(
    readBaseline: @escaping () -> MenuBarIconState,
    readDeviceSymbol: @escaping () -> String,
    apply: @escaping (MenuBarIconImage) -> Void,
    clock: DeviceBackendClock, imageCache: MenuBarIconImageCache = MenuBarIconImageCache()
  ) {
    self.readBaseline = readBaseline
    self.readDeviceSymbol = readDeviceSymbol
    self.apply = apply
    self.clock = clock
    self.imageCache = imageCache
  }

  func start() {
    guard !isRunning else { return }
    isRunning = true
    refresh()
  }

  func refresh() {
    guard isRunning else { return }
    let state = flashingSymbol.map { MenuBarIconState.deviceFlash(symbol: $0) } ?? readBaseline()
    let image = state.image
    guard image != lastAppliedImage else { return }
    lastAppliedImage = image
    apply(image)
  }

  /// Cached AppKit artwork for an already-compared render request.
  func nsImage(for image: MenuBarIconImage) -> NSImage? { imageCache.image(for: image) }

  func flashDevice() {
    guard isRunning else { return }
    flashingSymbol = readDeviceSymbol()
    refresh()
    restoreTask?.cancel()
    let clock = clock
    restoreTask = Task { @MainActor [weak self] in
      do { try await clock.sleep(.seconds(1.1)) } catch { return }
      guard !Task.isCancelled, let self, self.isRunning else { return }
      self.flashingSymbol = nil
      self.restoreTask = nil
      self.refresh()
    }
  }

  func stop() {
    isRunning = false
    restoreTask?.cancel()
    restoreTask = nil
    flashingSymbol = nil
    lastAppliedImage = nil
    imageCache.removeAll()
  }

  deinit { restoreTask?.cancel() }
}

/// Keeps status-item symbols rasterized once per render request.
@MainActor
final class MenuBarIconImageCache {
  private var images: [MenuBarIconImage: NSImage] = [:]

  func image(for image: MenuBarIconImage) -> NSImage? {
    if let cached = images[image] { return cached }
    guard let created = image.nsImage() else { return nil }
    images[image] = created
    return created
  }

  func removeAll() { images.removeAll() }
}
