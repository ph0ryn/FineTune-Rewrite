import AppKit
import AudioToolbox
import FineTuneDomain
import FineTunePlatform
import Foundation
import SwiftUI
import Testing

@testable import FineTune

private final class RenderedCompatLaunchAtLoginService: LaunchAtLoginService {
  var isEnabled = false
  func setEnabled(_ enabled: Bool) throws { isEnabled = enabled }
}

@MainActor
private func makeRenderedSettingsManager() -> SettingsManager {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  return SettingsManager(directory: dir, launchAtLoginService: RenderedCompatLaunchAtLoginService())
}

// MARK: - MenuBarIconImage Rendering

@Suite("Upstream MenuBarIconImage AppKit Compatibility")
@MainActor
struct UpstreamMenuBarIconImageCompatibilityTests {

  @Test("Canvas size is fixed at 22x18")
  func canvasSize() {
    #expect(MenuBarIconImage.canvasSize == NSSize(width: 22, height: 18))
  }

  @Test("System symbol icon renders to template NSImage sized 22x18")
  func systemSymbolRendersAtCanvasSize() throws {
    let image = try #require(MenuBarIconImage.systemSymbol("speaker.wave.2.fill").nsImage())
    #expect(image.size == MenuBarIconImage.canvasSize)
    #expect(image.isTemplate)
  }

  @Test("Default MenuBarIcon asset renders to template NSImage sized 22x18")
  func defaultAssetRendersAtCanvasSize() throws {
    let image = try #require(MenuBarIconImage.asset("MenuBarIcon").nsImage())
    #expect(image.size == MenuBarIconImage.canvasSize)
    #expect(image.isTemplate)
  }
}

// MARK: - MenuBarPopupController & OwnedPopover

@Suite("Upstream MenuBarPopupController AppKit Compatibility")
@MainActor
struct UpstreamMenuBarPopupControllerCompatibilityTests {

  @Test(
    "Attached status item overrides discovery and toggles synchronously without posting mouse events"
  )
  func attachOverridesDiscoveryAndToggles() {
    var postedEvents = 0
    let controller = MenuBarPopupController(
      accessibilityTitle: "NonExistentTitle",
      eventPoster: { _ in postedEvents += 1 }
    )
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    defer { NSStatusBar.system.removeStatusItem(statusItem) }

    var toggleInvocations = 0
    controller.attach(statusItem: statusItem) {
      toggleInvocations += 1
    }

    #expect(controller.findStatusItem() === statusItem)
    controller.toggle()
    #expect(toggleInvocations == 1)
    #expect(postedEvents == 0)
  }

  @Test("Without owned status item, nonexistent title returns nil and toggle is a safe no-op")
  func nonexistentTitleIsNoOp() {
    var postedEvents = 0
    let controller = MenuBarPopupController(
      accessibilityTitle: "FineTuneTestDoesNotExist-\(UUID().uuidString)",
      eventPoster: { _ in postedEvents += 1 }
    )
    #expect(controller.findStatusItem() == nil)
    controller.toggle()
    #expect(postedEvents == 0)
  }

  @Test("MenuBarPopupContentController measures hosted SwiftUI view inside NSPopover")
  func makePopoverMeasuresContent() {
    let popover = MenuBarPresentation.makePopover(
      content: Text("FineTune Contract").frame(width: 240, height: 120)
    )
    #expect(popover.contentViewController != nil)
    #expect(popover.contentSize.width >= 200)
    #expect(popover.contentSize.height >= 100)
  }
}

@Suite("Scroll-wheel slider input")
@MainActor
struct SliderWheelInputTests {
  @Test("Wheel events respect disabled controls and never commit unchanged values")
  func disabledAndClampedWheelEdits() throws {
    let cgEvent = try #require(
      CGEvent(
        scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0))
    let event = try #require(NSEvent(cgEvent: cgEvent))
    var value = 0.5
    var writes = 0
    let binding = Binding<Double>(
      get: { value },
      set: {
        value = $0
        writes += 1
      })
    for enabled in [false, true] {
      let fixture = try OffscreenHostFixture(
        Slider(value: binding, in: 0...1).scrollWheelStep(binding, in: 0...1).disabled(!enabled),
        width: 140, height: 32)
      let bridge = try #require(
        leafDescendants(of: fixture.host).compactMap {
          $0 as? ScrollWheelAdjustment<Double>.ScrollInputView
        }.first)
      bridge.adjust?(event)
      if enabled {
        #expect(writes == 1 && value != 0.5)
        value = value > 0.5 ? 1 : 0
        bridge.adjust?(event)
        #expect(writes == 1)
      } else {
        #expect(value == 0.5 && writes == 0)
      }
    }
  }
}

// MARK: - HUDWindowController & HUD Smoke Tests

@Suite("Upstream HUDWindowController AppKit Compatibility")
@MainActor
struct UpstreamHUDWindowControllerCompatibilityTests {

  @Test("Suppressed when popup is visible or foreground app is fullscreen")
  func suppressedWhenPopupOrFullscreen() {
    let settings = makeRenderedSettingsManager()
    let popup = PopupVisibilityService()
    popup.isVisible = true
    let hud = HUDWindowController(
      settingsManager: settings,
      mediaKeyStatus: MediaKeyStatus(),
      popupVisibility: popup, currentOutputUID: { "unit-output" }
    )
    defer { hud.shutdown() }

    hud.show(sliderFraction: 0.5, mute: false, deviceName: "Built-in")
    #expect(hud.showCallCount == 1)
    #expect(!hud.showDidUpdatePanel)
    #expect(!hud.isVisible)

    popup.isVisible = false
    hud.fullscreenProvider = { true }
    hud.show(sliderFraction: 0.5, mute: false, deviceName: "Built-in")
    #expect(hud.showCallCount == 2)
    #expect(!hud.showDidUpdatePanel)
    #expect(!hud.isVisible)
  }

  @Test("Shows HUD panel for tahoe, classic, and per-app states and hides cleanly on shutdown")
  func showsAndHidesHUDVariants() {
    let settings = makeRenderedSettingsManager()
    let hud = HUDWindowController(
      settingsManager: settings,
      mediaKeyStatus: MediaKeyStatus(),
      popupVisibility: PopupVisibilityService(), currentOutputUID: { "unit-output" }
    )
    hud.fullscreenProvider = { false }
    defer { hud.shutdown() }

    hud.show(sliderFraction: 0.4, mute: false, deviceName: "Studio Display Speakers")
    #expect(hud.showDidUpdatePanel)
    #expect(hud.isVisible)

    var appSettings = settings.appSettings
    appSettings.hudStyle = .classic
    settings.updateAppSettings(appSettings)
    hud.show(sliderFraction: 0.8, mute: true, deviceName: "AirPods Pro")
    #expect(hud.showDidUpdatePanel)
    #expect(hud.isVisible)

    let app = AudioApp(
      id: 901,
      processBindings: [.init(objectID: 1, pid: 901)],
      name: "Spotify",
      icon: NSImage(size: NSSize(width: 16, height: 16)),
      bundleID: "com.spotify.client"
    )
    hud.showPerAppVolumeHUD(app: app, sliderFraction: 0.65)
    #expect(hud.isVisible)
    hud.showPerAppMuteHUD(app: app, isMuted: true)
    #expect(hud.isVisible)
    hud.showPerAppNotControlledHUD(displayName: "Finder", bundleID: "com.apple.finder", icon: nil)
    #expect(hud.isVisible)

    hud.hide()
    #expect(!hud.isVisible)
  }

  @Test("A held HUD cannot move the new output's volume when the default changes")
  func heldHUDCannotChangeAnotherOutput() throws {
    var current = "first"
    var writes: [String] = []
    let hud = HUDWindowController(
      settingsManager: makeRenderedSettingsManager(), mediaKeyStatus: MediaKeyStatus(),
      popupVisibility: PopupVisibilityService(), currentOutputUID: { current })
    hud.fullscreenProvider = { false }
    hud.volumeWriter = { uid, _ in writes.append(uid) }
    defer { hud.shutdown() }
    hud.show(sliderFraction: 0.4, mute: false, deviceName: "Speakers")
    let root = try #require((hud.hostedContentView as? NSHostingView<HUDHostView>)?.rootView)
    root.onHoverChange(true)
    root.onSliderChange(0.5)
    #expect(writes == ["first"])
    current = "second"
    root.onSliderChange(0.6)
    #expect(writes == ["first"])
    #expect(!hud.isVisible)
    hud.show(sliderFraction: 0.7, mute: false, deviceName: "Speakers")
    root.onSliderChange(0.8)
    #expect(writes == ["first", "second"])
    hud.hide()
    root.onSliderChange(0.9)
    #expect(writes == ["first", "second"])
    hud.show(sliderFraction: 0.7, mute: false, deviceName: "Speakers")
    current = "first"
    hud.outputDidChange()
    #expect(!hud.isVisible)
    hud.showPerAppNotControlledHUD(displayName: "Demo", bundleID: nil, icon: nil)
    current = "second"
    hud.outputDidChange()
    #expect(hud.isVisible)
  }

  @Test("Key ticks update the hosted HUD state instead of replacing its root view")
  func repeatedShowsReuseTheHostedContent() throws {
    let settings = makeRenderedSettingsManager()
    let hud = HUDWindowController(
      settingsManager: settings,
      mediaKeyStatus: MediaKeyStatus(),
      popupVisibility: PopupVisibilityService(), currentOutputUID: { "unit-output" }
    )
    hud.fullscreenProvider = { false }
    defer { hud.shutdown() }

    hud.show(sliderFraction: 0.2, mute: false, deviceName: "Studio Display Speakers")
    let host = try #require(hud.hostedContentView)
    #expect(hud.hasHostedContent)
    let frame = host.superview?.frame

    hud.show(sliderFraction: 0.7, mute: false, deviceName: "Studio Display Speakers")
    #expect(hud.hostedContentView === host)
    #expect(hud.hasHostedContent)
    #expect(host.superview?.frame == frame)
    #expect(hud.isVisible)

    // A style change still resizes the panel and keeps the same hosted content object.
    var appSettings = settings.appSettings
    appSettings.hudStyle = .classic
    settings.updateAppSettings(appSettings)
    hud.show(sliderFraction: 0.4, mute: false, deviceName: "Studio Display Speakers")
    #expect(hud.hostedContentView === host)
    #expect(host.superview?.frame.size == NSSize(width: 200, height: 200))
  }
}
