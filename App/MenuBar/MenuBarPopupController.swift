import AppKit
import SwiftUI

@MainActor
protocol MenuBarPopupControlling: AnyObject {
  func toggle()
}

/// App-owned status items can be injected directly; discovery also supports externally created items.
@MainActor
final class MenuBarPopupController: MenuBarPopupControlling {
  private let accessibilityTitle: String
  private let eventPoster: (NSEvent) -> Void
  private weak var ownedStatusItem: NSStatusItem?
  private var toggleOwnedPopup: (() -> Void)?

  init(
    accessibilityTitle: String = "FineTune-Rewrite",
    eventPoster: @escaping (NSEvent) -> Void = { event in
      let application = NSApplication.shared
      if !application.isActive { application.activate(ignoringOtherApps: true) }
      application.postEvent(event, atStart: false)
    }
  ) {
    self.accessibilityTitle = accessibilityTitle
    self.eventPoster = eventPoster
  }

  func attach(statusItem: NSStatusItem, toggle: @escaping () -> Void) {
    ownedStatusItem = statusItem
    toggleOwnedPopup = toggle
  }

  func findStatusItem() -> NSStatusItem? {
    if let ownedStatusItem { return ownedStatusItem }
    return NSApplication.shared.windows.lazy
      .filter { $0.className.contains("NSStatusBarWindow") }
      .compactMap { window -> NSStatusItem? in
        guard window.responds(to: NSSelectorFromString("statusItem")) else { return nil }
        return window.value(forKey: "statusItem") as? NSStatusItem
      }
      .first { item in
        let expectedClass =
          if #available(macOS 26, *) { "NSSceneStatusItem" } else { "NSStatusItem" }
        return item.className == expectedClass
          && item.button?.accessibilityTitle() == accessibilityTitle
      }
  }

  func toggle() {
    if ownedStatusItem != nil, let toggleOwnedPopup {
      toggleOwnedPopup()
      return
    }
    guard let button = findStatusItem()?.button, let window = button.window else { return }
    // Externally created status items own their event handling; do not invoke private actions synchronously.
    guard
      let event = NSEvent.mouseEvent(
        with: .leftMouseDown, location: NSPoint(x: button.bounds.midX, y: button.bounds.midY),
        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
      )
    else { return }
    eventPoster(event)
  }
}

/// Hosts the SwiftUI content directly in the popover's native glass surface and publishes its
/// ideal size to NSPopover. No screen-sized viewport or scrolling participates in popup sizing.
@MainActor
final class MenuBarPopupContentController: NSViewController {
  private let content: AnyView
  private let sizeDidChange: (NSSize) -> Void
  private lazy var hosting: NSHostingController<AnyView> = NSHostingController(
    rootView: AnyView(
      content.onGeometryChange(for: CGSize.self) {
        $0.size
      } action: { [weak self] size in
        guard let self, self.isViewLoaded else { return }
        self.publishContentSize(size)
      }))

  init<Content: View>(content: Content, sizeDidChange: @escaping (NSSize) -> Void) {
    self.content = AnyView(content)
    self.sizeDidChange = sizeDidChange
    super.init(nibName: nil, bundle: nil)
    addChild(hosting)
    // The fixed-size SwiftUI content reports its own live layout, not a controller notification.
    hosting.sizingOptions = []
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { return nil }

  override func loadView() {
    let content = hosting.view
    // NSPopover draws its own glass surface and arrow; a second glass view here would desync.
    view = content
    let size = hosting.sizeThatFits(
      in: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
    view.setFrameSize(size)
    publishContentSize(size)
  }

  func detach() {
    hosting.rootView = AnyView(EmptyView())
    if isViewLoaded { view.removeFromSuperview() }
    hosting.removeFromParent()
  }

  private func publishContentSize(_ size: NSSize) {
    guard preferredContentSize != size else { return }
    preferredContentSize = size
    sizeDidChange(size)
  }
}

/// Concrete menu-bar presentation: visibility changes are shared with HUD guards.
@MainActor
final class MenuBarPresentation: NSObject, NSPopoverDelegate {
  let statusItem: NSStatusItem
  let popupController: MenuBarPopupController
  private var popover: NSPopover?
  private let visibility: PopupVisibilityService
  private let willShow: () -> Void
  private let makeContent: () -> AnyView

  var hasActivePopover: Bool { popover != nil }

  init<Content: View>(
    visibility: PopupVisibilityService, willShow: @escaping () -> Void,
    @ViewBuilder content: @escaping () -> Content
  ) {
    self.visibility = visibility
    self.willShow = willShow
    self.makeContent = { AnyView(content()) }
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    popupController = MenuBarPopupController()
    super.init()
    statusItem.button?.setAccessibilityTitle("FineTune-Rewrite")
    statusItem.button?.image = NSImage(
      systemSymbolName: "slider.horizontal.3", accessibilityDescription: "FineTune-Rewrite")
    statusItem.button?.target = self
    statusItem.button?.action = #selector(toggle)
    popupController.attach(statusItem: statusItem) { [weak self] in self?.toggle() }
  }

  static func makePopover<Content: View>(content: Content) -> NSPopover {
    let popover = NSPopover()
    // Animated resize applies a queued size against the previous target while shown, leaving the
    // window shorter than its content after Edit/Done and clipping the header.
    popover.animates = false
    let controller = MenuBarPopupContentController(content: content) { [weak popover] size in
      popover?.contentSize = size
    }
    popover.contentViewController = controller
    // NSPopover does not load an arbitrary child controller or infer its later preferred size.
    controller.loadViewIfNeeded()
    popover.contentSize = controller.preferredContentSize
    return popover
  }

  private func makeMountedPopover() -> NSPopover {
    let popover = Self.makePopover(content: makeContent())
    popover.behavior = .transient
    popover.delegate = self
    return popover
  }

  private func releasePopover(_ target: NSPopover) {
    target.delegate = nil
    (target.contentViewController as? MenuBarPopupContentController)?.detach()
    target.contentViewController = nil
    if popover === target { popover = nil }
  }

  @objc func toggle() {
    if let popover, popover.isShown {
      // `animates` is false, so close synchronously to detach SwiftUI hosting immediately.
      popover.close()
      releasePopover(popover)
    } else if let button = statusItem.button {
      // Create a fresh NSPopover on open and release it on close so its internal popover window
      // does not retain RenderBox/IOSurface backing while hidden.
      let popover = makeMountedPopover()
      self.popover = popover
      willShow()
      popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
      if !popover.isShown { releasePopover(popover) }
    }
    visibility.isVisible = popover?.isShown ?? false
  }

  func popoverDidClose(_ notification: Notification) {
    if let closed = notification.object as? NSPopover {
      guard popover === closed else {
        closed.delegate = nil
        closed.contentViewController = nil
        return
      }
      releasePopover(closed)
    } else if let popover {
      releasePopover(popover)
    }
    visibility.isVisible = false
  }

  func shutdown() {
    if let popover {
      popover.delegate = nil
      popover.close()
      (popover.contentViewController as? MenuBarPopupContentController)?.detach()
      popover.contentViewController = nil
      self.popover = nil
    }
    visibility.isVisible = false
    NSStatusBar.system.removeStatusItem(statusItem)
  }
}
