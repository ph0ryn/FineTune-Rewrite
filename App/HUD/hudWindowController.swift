import AppKit
import FineTuneDomain
import FineTunePlatform
import Observation
import SwiftUI

/// The App owns presentation resources only; callers supply already interpreted slider fractions.
@MainActor
final class HUDWindowController {
  private let settingsManager: SettingsManager
  private let mediaKeyStatus: MediaKeyStatus
  private let popupVisibility: PopupVisibilityService
  /// Delay seam: production stays continuous; tests release the exact hide deadline.
  private let clock: DeviceBackendClock
  private var panel: NSPanel?
  private(set) var hideTask: Task<Void, Never>?
  private(set) var idleReleaseTask: Task<Void, Never>?
  private var lastStyle: HUDStyle = .tahoe
  private var soundSettingsObserver: NSObjectProtocol?
  private var activationObserver: NSObjectProtocol?
  private var swallowedAt: ContinuousClock.Instant?
  /// The hosting view renders this value, so a key tick only mutates state instead of a root view.
  private var displayState: HUDDisplayState?
  private var lastAppliedSize: NSSize?
  private var lastAppliedOrigin: NSPoint?
  private var lastAppliedAppearance: AppearancePreference?
  /// Refreshed only while the HUD is visible; recreation of the panel clears it.
  private var cachedFullscreen: Bool?

  var volumeWriter: ((Double) -> Void)?
  var hideDelayOverride: Duration?
  var idleReleaseDelayOverride: Duration?
  var frameProvider: () -> NSRect? = {
    NSScreen.main?.visibleFrame ?? NSScreen.screens.first?.visibleFrame
  }
  var fullscreenProvider: @MainActor () -> Bool = HUDWindowController.foregroundIsFullscreen
  private(set) var showCallCount = 0
  private(set) var showDidUpdatePanel = false
  var isVisible: Bool { panel?.isVisible ?? false }
  var hasPanel: Bool { panel != nil }
  /// Render seam: the hosted content must be installed once and only its state may change.
  private(set) var hostedContentView: NSView?
  var hasHostedContent: Bool { hostedContentView is NSHostingView<HUDHostView> }

  init(
    settingsManager: SettingsManager, mediaKeyStatus: MediaKeyStatus,
    popupVisibility: PopupVisibilityService, clock: DeviceBackendClock = .continuous
  ) {
    self.settingsManager = settingsManager
    self.mediaKeyStatus = mediaKeyStatus
    self.popupVisibility = popupVisibility
    self.clock = clock
    // A different active app can enter or leave fullscreen while the HUD stays visible.
    activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in self?.cachedFullscreen = nil }
    }
    soundSettingsObserver = DistributedNotificationCenter.default().addObserver(
      forName: Notification.Name("com.apple.sound.settingsChangedNotification"), object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in self?.soundSettingsChanged() }
    }
  }

  isolated deinit {
    hideTask?.cancel()
    idleReleaseTask?.cancel()
    if let soundSettingsObserver {
      DistributedNotificationCenter.default().removeObserver(soundSettingsObserver)
    }
    if let activationObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
    }
    panel?.orderOut(nil)
    panel?.contentView = nil
    panel?.close()
  }

  func hideDelay(for style: HUDStyle) -> Duration { hideDelayOverride ?? .milliseconds(1100) }
  var idleReleaseDelay: Duration { idleReleaseDelayOverride ?? .seconds(10) }

  func show(sliderFraction: Double, mute: Bool, deviceName: String) {
    showCallCount += 1
    showDidUpdatePanel = false
    // The popup check precedes fullscreen detection so an open popup never scans windows.
    guard !popupVisibility.isVisible else { return }
    let fullscreen = isForegroundFullscreen()
    guard !fullscreen else { return }

    let style = settingsManager.appSettings.hudStyle
    let fraction = Float(max(0, min(1, sliderFraction)))
    let state = resolvedDisplayState()
    state.content = .device(style: style)
    state.sliderFraction = fraction
    state.isMuted = mute
    state.deviceName = deviceName
    present(style: style, interactive: style == .tahoe)
    // Only a visible HUD reuses this result; hide and app activation invalidate it.
    cachedFullscreen = fullscreen
    let label = deviceName.isEmpty ? "Unknown device" : deviceName
    announce(
      mute ? "\(label), muted" : "\(label), volume \(Int((fraction * 100).rounded())) percent")
  }

  /// Per-app hotkeys are explicit user actions and bypass the fullscreen guard.
  func showPerAppVolumeHUD(app: AudioApp, sliderFraction: Double) {
    presentApp(title: app.name, icon: app.icon, fraction: sliderFraction, message: nil)
  }

  func showPerAppMuteHUD(app: AudioApp, isMuted: Bool) {
    presentApp(
      title: app.name, icon: app.icon, fraction: isMuted ? 0 : 1,
      message: isMuted ? "Muted" : "Unmuted")
  }

  func showPerAppNotControlledHUD(displayName: String?, bundleID: String?, icon: NSImage?) {
    let title =
      [displayName, bundleID].compactMap { $0 }.first { !$0.isEmpty }
      ?? "FineTune-Rewrite isn't controlling this app yet"
    presentApp(title: title, icon: icon, fraction: 0, message: "Not controlled by FineTune-Rewrite")
  }

  private func presentApp(title: String, icon: NSImage?, fraction: Double, message: String?) {
    showCallCount += 1
    showDidUpdatePanel = false
    guard !popupVisibility.isVisible else { return }
    let state = resolvedDisplayState()
    state.content = .app(
      HUDDisplayState.AppContent(
        title: title, icon: icon, fraction: max(0, min(1, fraction)), message: message))
    present(style: .tahoe, interactive: false)
    announce(
      "\(title), \(message ?? "volume \(Int((max(0, min(1, fraction)) * 100).rounded())) percent")")
  }

  /// The hosting view is created once; later ticks only update its observable state.
  private func resolvedDisplayState() -> HUDDisplayState {
    if let displayState { return displayState }
    let state = HUDDisplayState()
    displayState = state
    return state
  }

  private func present(style: HUDStyle, interactive: Bool) {
    idleReleaseTask?.cancel()
    idleReleaseTask = nil
    let panel = ensurePanel()
    let appearance = settingsManager.appSettings.appearance
    if lastAppliedAppearance != appearance {
      panel.appearance = appearance.nsAppearance
      lastAppliedAppearance = appearance
    }
    panel.ignoresMouseEvents = !interactive
    let size = style == .tahoe ? NSSize(width: 300, height: 72) : NSSize(width: 200, height: 200)
    if !(panel.contentView is NSHostingView<HUDHostView>) { installHostingView() }
    if lastAppliedSize != size {
      panel.setContentSize(size)
      lastAppliedSize = size
      // A new content size invalidates the previous origin even inside the same style.
      lastAppliedOrigin = nil
    }
    if let frame = frameProvider() {
      let origin = Self.computePosition(
        style: style, size: size, visibleFrame: frame,
        suppressionDegraded: mediaKeyStatus.suppressionDegraded)
      if lastAppliedOrigin != origin {
        panel.setFrameOrigin(origin)
        lastAppliedOrigin = origin
      }
    }
    if !panel.isVisible { panel.orderFrontRegardless() }
    showDidUpdatePanel = true
    lastStyle = style
    scheduleHide()
  }

  private func installHostingView() {
    let state = resolvedDisplayState()
    let host = NSHostingView(
      rootView: HUDHostView(
        state: state,
        onSliderChange: { [weak self] in self?.volumeWriter?(Double($0)) },
        onHoverChange: { [weak self] in self?.hoverChanged($0) }
      ))
    hostedContentView = host
    panel?.contentView = host
  }

  func hide() {
    hideTask?.cancel()
    hideTask = nil
    panel?.orderOut(nil)
    cachedFullscreen = nil
    if panel != nil {
      scheduleIdleRelease()
    }
  }

  func shutdown() {
    hideTask?.cancel()
    hideTask = nil
    releasePanel()
  }
  func swallowObserved() { swallowedAt = ContinuousClock.now }

  private func soundSettingsChanged() {
    if let swallowedAt, swallowedAt.duration(to: .now) <= .milliseconds(500) {
      mediaKeyStatus.suppressionDegraded = true
    }
  }

  private func scheduleHide() {
    hideTask?.cancel()
    let delay = hideDelay(for: lastStyle)
    let clock = clock
    hideTask = Task { @MainActor [weak self] in
      guard !Task.isCancelled else { return }
      do { try await clock.sleep(delay) } catch { return }
      guard !Task.isCancelled else { return }
      self?.hide()
    }
  }

  private func scheduleIdleRelease() {
    idleReleaseTask?.cancel()
    let delay = idleReleaseDelay
    let clock = clock
    idleReleaseTask = Task { @MainActor [weak self] in
      guard !Task.isCancelled else { return }
      do { try await clock.sleep(delay) } catch { return }
      guard !Task.isCancelled else { return }
      self?.releasePanel()
    }
  }

  private func releasePanel() {
    idleReleaseTask?.cancel()
    idleReleaseTask = nil
    guard let panel else { return }
    panel.orderOut(nil)
    panel.contentView = nil
    panel.close()
    self.panel = nil
    hostedContentView = nil
    displayState = nil
    lastAppliedSize = nil
    lastAppliedOrigin = nil
    lastAppliedAppearance = nil
    cachedFullscreen = nil
  }

  private func hoverChanged(_ hovering: Bool) {
    if hovering {
      hideTask?.cancel()
      hideTask = nil
    } else {
      scheduleHide()
    }
  }

  /// Fullscreen detection walks every on-screen window, so a visible HUD reuses one result.
  private func isForegroundFullscreen() -> Bool {
    cachedFullscreen ?? fullscreenProvider()
  }

  private func ensurePanel() -> NSPanel {
    if let panel { return panel }
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 300, height: 72),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
    )
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.hasShadow = false
    panel.hidesOnDeactivate = false
    panel.acceptsMouseMovedEvents = true
    panel.isReleasedWhenClosed = false
    self.panel = panel
    return panel
  }

  private func announce(_ message: String) {
    guard let panel else { return }
    NSAccessibility.post(
      element: panel, notification: .announcementRequested,
      userInfo: [
        .announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue,
      ])
  }

  static func computePosition(
    style: HUDStyle, size: NSSize, visibleFrame: NSRect, suppressionDegraded: Bool
  ) -> NSPoint {
    if style == .classic {
      return NSPoint(x: visibleFrame.midX - size.width / 2, y: visibleFrame.minY + 140)
    }
    let x =
      suppressionDegraded
      ? visibleFrame.minX + visibleFrame.width / 4 - size.width / 2
      : visibleFrame.maxX - size.width - 8
    return NSPoint(x: x, y: visibleFrame.maxY - size.height - 8)
  }

  private static func foregroundIsFullscreen() -> Bool {
    guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
      let frame = NSScreen.main?.frame,
      let windows = CGWindowListCopyWindowInfo(
        [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    else { return false }
    return windows.contains { info in
      guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
        let bounds = info[kCGWindowBounds as String] as? [String: Any],
        let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary)
      else { return false }
      return rect.width >= frame.width && rect.height >= frame.height
    }
  }
}

/// Small render payload for the HUD panel: ticks mutate fields, never the hosting root view.
@MainActor @Observable
final class HUDDisplayState {
  struct AppContent {
    var title: String
    var icon: NSImage?
    var fraction: Double
    var message: String?
  }

  enum Content {
    case device(style: HUDStyle)
    case app(AppContent)
  }

  var content: Content = .device(style: .tahoe)
  var sliderFraction: Float = 0
  var isMuted = false
  var deviceName = ""
}

@MainActor
private struct HUDHostView: View {
  let state: HUDDisplayState
  let onSliderChange: @MainActor @Sendable (Float) -> Void
  let onHoverChange: @MainActor @Sendable (Bool) -> Void

  var body: some View {
    switch state.content {
    case .device(let style):
      switch style {
      case .tahoe:
        TahoeStyleHUD(
          sliderFraction: state.sliderFraction, mute: state.isMuted, deviceName: state.deviceName,
          onSliderChange: onSliderChange, onHoverChange: onHoverChange)
      case .classic:
        ClassicStyleHUD(sliderFraction: state.sliderFraction, mute: state.isMuted)
      }
    case .app(let content):
      HUDAppView(content: content)
    }
  }
}

@MainActor
private struct HUDAppView: View {
  let content: HUDDisplayState.AppContent

  var body: some View {
    HStack(spacing: 10) {
      if let icon = content.icon {
        Image(nsImage: icon).resizable().frame(width: 28, height: 28)
      } else {
        Image(systemName: "app.dashed").font(.system(size: 20))
      }
      VStack(alignment: .leading, spacing: 6) {
        Text(content.title).font(TahoeStyleHUD.nameFont).lineLimit(1)
        if let message = content.message {
          Text(message).font(.system(size: 11)).foregroundStyle(.secondary)
        } else {
          ProgressView(value: content.fraction)
          Text("\(Int((content.fraction * 100).rounded()))%").font(
            .system(size: 11).monospacedDigit())
        }
      }
      Spacer(minLength: 0)
    }
    .padding(14)
    .frame(width: 300, height: 72)
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
  }
}
