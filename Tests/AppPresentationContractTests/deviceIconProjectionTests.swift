// No-render contracts for device icon resolution: override precedence and symbol cache reuse.
import AppKit
import FineTuneDomain
import FineTunePlatform
import Testing

@testable import FineTune

@Suite("Presentation contract: mixer device icons")
@MainActor
struct MixerDeviceIconContractTests {
  private func row(override: String?, icon: NSImage? = nil) -> MixerDevicePresentation {
    MixerDevicePresentation(
      device: AudioDevice(
        id: 101, uid: "headphones", name: "Headphones", icon: icon, supportsAutoEQ: false),
      transport: .usb, isDefault: true, volume: 0.5, isMuted: false, backend: .software,
      automaticBackend: .software, isHidden: false, iconOverride: override, volumeOverride: nil,
      canSetVolume: true, canSetMute: true, error: nil)
  }

  private var bindings: MixerBindings { MixerContractFixture().bindings }

  @Test("Repeated automatic icon resolution reuses one cached symbol image")
  func automaticIconIsCached() {
    let device = row(override: nil)
    let first = bindings.deviceIcon(device, scope: .output)
    let second = bindings.deviceIcon(device, scope: .output)
    #expect(first != nil)
    #expect(first === second, "each render pass must not allocate another system symbol image")
  }

  @Test("An override symbol wins over the automatic icon without changing its own identity")
  func overrideWinsOverAutomaticIcon() {
    let override = bindings.deviceIcon(row(override: "headphones"), scope: .output)
    let automatic = bindings.deviceIcon(row(override: nil), scope: .output)
    #expect(override != nil)
    #expect(override !== automatic)
    #expect(override === bindings.deviceIcon(row(override: "headphones"), scope: .output))
  }

  @Test("A supplied device image remains the automatic icon and an override still wins")
  func suppliedImageStaysAutomatic() {
    let supplied = NSImage(size: NSSize(width: 8, height: 8))
    #expect(bindings.deviceIcon(row(override: nil, icon: supplied), scope: .output) === supplied)
    #expect(
      bindings.deviceIcon(row(override: "headphones", icon: supplied), scope: .output) !== supplied)
  }
}
