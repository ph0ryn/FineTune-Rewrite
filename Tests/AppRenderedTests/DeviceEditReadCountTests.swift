import AppKit
import CoreAudio
import FineTuneControl
import FineTuneDomain
import FineTunePlatform
import SwiftUI
import Testing

@testable import FineTune

/// Guards the mixer's edit grid: one render pass reads the projection once, not once per device.
/// `DeviceEditRow.isHidden` comes from the row's render snapshot; the fresh read belongs to the
/// toggle event handler only.
@Suite("Device edit read-through cost")
@MainActor
struct DeviceEditReadCountTests {
  @Test("Editing mode renders every device row from one snapshot read, not one read per device")
  func editingModeReadsOnce() throws {
    _ = NSApplication.shared
    let single = readCount(deviceCount: 1)
    let many = readCount(deviceCount: 5)
    #expect(
      many == single, "reads must not scale with device count: single=\(single) many=\(many)")
    // The render pass still reads on mount; the point is that no read is added per device row.
    #expect(single <= 6, "one edit render should read the projection a small constant: \(single)")
  }

  private func readCount(deviceCount: Int) -> Int {
    let source = MixerTestSource()
    source.snapshot.outputDevices = (0..<deviceCount).map { index in
      var row = source.snapshot.outputDevices[0]
      row.device = AudioDevice(
        id: AudioDeviceID(200 + index), uid: "output-\(index)", name: "Output \(index)",
        icon: nil, supportsAutoEQ: index == 0)
      row.isDefault = index == 0
      return row
    }
    var reads = 0
    let view = MixerView(
      read: {
        reads += 1
        return source.snapshot
      },
      actions: source.actions, profiles: source.profileSource.interface, quit: {},
      initialEditing: true)
    let popover = MenuBarPresentation.makePopover(content: view)
    popover.contentViewController?.view.layoutSubtreeIfNeeded()
    return reads
  }
}
