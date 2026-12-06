import AppKit
import FineTuneDomain
import SwiftUI
import Testing

@testable import FineTune
@testable import FineTuneControl

/// Guards the EQ-open regression: one render pass must not rebuild the whole mixer snapshot
/// once per slider. Counts the production `read` entry point, not private view internals.
@Suite("EQ expansion read-through cost")
@MainActor
struct EQRenderReadCountTests {
  @Test("Expanding the EQ panel does not multiply full snapshot reads")
  func expandingEQDoesNotMultiplyReads() throws {
    _ = NSApplication.shared
    let collapsed = readCount(expanded: false)
    let expanded = readCount(expanded: true)
    #expect(
      collapsed <= 10 && expanded <= 10,
      "one read per body pass, independent of EQ: collapsed=\(collapsed) expanded=\(expanded)")
  }

  private func readCount(expanded: Bool) -> Int {
    let source = MixerTestSource()
    var reads = 0
    let view = MixerView(
      read: {
        reads += 1
        return source.snapshot
      },
      actions: source.actions,
      profiles: source.profileSource.interface,
      quit: {},
      initialExpandedAppID: expanded ? source.snapshot.apps[0].id : nil)
    let popover = MenuBarPresentation.makePopover(content: view)
    popover.contentViewController?.view.layoutSubtreeIfNeeded()
    return reads
  }

  @Test("Closed menu-bar popover does not mount or re-evaluate SwiftUI content on model updates")
  func closedPopoverDoesNotRenderInBackground() {
    _ = NSApplication.shared
    let counter = ObservableCounter()
    var renders = 0
    let visibility = PopupVisibilityService()
    let presentation = MenuBarPresentation(
      visibility: visibility,
      willShow: {},
      content: {
        ObservedProbeView(counter: counter) { renders += 1 }
      })
    defer { presentation.shutdown() }

    counter.value += 1
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    #expect(renders == 0, "closed popover should not render in the background; rendered \(renders)")

    presentation.popupController.toggle()
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    let rendersWhileOpen = renders
    #expect(rendersWhileOpen > 0)

    // A transient popover in a non-active test process may auto-dismiss during the run loop spin;
    // only toggle to close when it is still visible so the second toggle never reopens it.
    if visibility.isVisible {
      presentation.popupController.toggle()
      RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
    #expect(!visibility.isVisible)
    let rendersAfterClose = renders
    counter.value += 1
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    #expect(
      renders == rendersAfterClose,
      "closed popover must not re-render after close: before=\(rendersAfterClose) after=\(renders)")
  }

  @Test("Inactive pinned rows never subscribe to the 50 Hz route peak owner")
  func inactivePinnedRowSkipsPeakSubscription() async throws {
    _ = NSApplication.shared
    let fixture = try RootPresentationRenderFixture()
    defer { fixture.cleanUp() }
    let presentation = fixture.presentation()
    let controller = fixture.graph.controller
    var peak: Float = 0.1
    func publishPeak() {
      let key = AudioRouteKey(
        appIdentifier: "pinned.app", deviceUID: "output-0", generation: 1)
      controller.routeObservations[key] = AudioRouteObservation(
        key: key, phase: .firstApplied, peakLevel: peak)
    }
    publishPeak()

    func invalidationCount(isActive: Bool) async -> Int {
      let invalidations = AsyncStream<Void>.makeStream()
      withObservationTracking {
        _ = presentation.peakLevel(for: "pinned.app", isActive: isActive)
      } onChange: {
        invalidations.continuation.yield(())
      }
      peak += 0.1
      publishPeak()
      invalidations.continuation.finish()
      var count = 0
      for await _ in invalidations.stream { count += 1 }
      return count
    }

    #expect(await invalidationCount(isActive: false) == 0)
    #expect(await invalidationCount(isActive: true) == 1)
    #expect(presentation.peakLevel(for: "pinned.app", isActive: false) == nil)
  }
}

@Observable
@MainActor
private final class ObservableCounter {
  var value = 0
}

@MainActor
private struct ObservedProbeView: View {
  let counter: ObservableCounter
  let onRender: () -> Void

  var body: some View {
    let value = counter.value
    onRender()
    return Text("\(value)").frame(width: 120, height: 40)
  }
}
