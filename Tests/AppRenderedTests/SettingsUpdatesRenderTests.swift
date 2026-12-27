// Offscreen AppKit rendering tests for the Settings Updates tab.
// Uses only public AppKit controls; no OCR, no synthetic pointer coordinates.
// Plain SwiftUI buttons do not materialize AppKit views in this suite, so button
// interactions are covered by the presentation contract tests; the rendered tests
// verify that every update state lays out and bridges its native switch correctly.
import AppKit
import FineTuneDomain
import FineTunePlatform
import SwiftUI
import Testing

@testable import FineTune

@Suite("Settings Updates tab rendered states")
@MainActor
struct SettingsUpdatesRenderTests {
  private func releaseInfo(downloadURL: URL?) -> ReleaseUpdateInfo {
    ReleaseUpdateInfo(
      version: AppVersion("0.2.0")!, tagName: "v0.2.0",
      releaseURL: URL(string: "https://github.com/ph0ryn/FineTune-Rewrite/releases/tag/v0.2.0")!,
      downloadURL: downloadURL)
  }

  private func makeCapability(
    status: UpdateCheckStatus, record: @escaping @MainActor (String) -> Void
  ) -> SettingsUpdateCapability {
    let snapshot = SettingsUpdatePresentation(
      automaticallyChecks: true, lastChecked: nil, isChecking: false, status: status)
    return .available(
      read: { snapshot },
      actions: SettingsUpdateActions(
        checkNow: { record("check") },
        setAutomaticChecks: { record("automatic:\($0)") },
        openURL: { record("open:\($0.absoluteString)") }))
  }

  /// The switch renders once per state, is bridged natively, and stays inside the host bounds.
  private func assertSingleLiveSwitch(
    in fixture: OffscreenHostFixture<some View>, enabled: Bool, _ comment: Comment
  ) throws {
    let switchState = try singleSwitch(in: fixture.host, comment)
    #expect(switchState.isEnabled == enabled)
    let frame = fixture.host.convert(switchState.bounds, from: switchState)
    #expect(frame.width > 0 && frame.height > 0)
    #expect(fixture.host.bounds.contains(frame))
  }

  @Test("An unavailable version renders one disabled switch inside bounds")
  func unavailableBranch() throws {
    let view = SettingsUpdatesView(
      capability: .unavailable(reason: "Current app version is unavailable in this build."),
      version: "8.1")
    let fixture = try OffscreenHostFixture(view, width: 640, height: 380)
    try assertSingleLiveSwitch(
      in: fixture, enabled: false,
      "The unavailable branch renders one disabled switch")
  }

  @Test("An up-to-date status renders a live automatic switch whose clicks reach the actions")
  func upToDateBranch() throws {
    var requests: [String] = []
    let view = SettingsUpdatesView(
      capability: makeCapability(status: .upToDate) { requests.append($0) }, version: "8.1")
    let fixture = try OffscreenHostFixture(view, width: 640, height: 380)
    try assertSingleLiveSwitch(
      in: fixture, enabled: true, "The up-to-date branch renders one enabled switch")
    let switchState = try singleSwitch(in: fixture.host, "One switch renders")
    switchState.performClick(nil)
    fixture.render()
    #expect(requests == ["automatic:false"])
  }

  @Test("An available update with and without a DMG asset renders a live switch")
  func availableBranches() throws {
    for downloadURL in [URL(string: "https://github.com/example/FineTuneRewrite.dmg"), nil] {
      var requests: [String] = []
      let view = SettingsUpdatesView(
        capability: makeCapability(status: .available(releaseInfo(downloadURL: downloadURL))) {
          requests.append($0)
        },
        version: "8.1")
      let fixture = try OffscreenHostFixture(view, width: 640, height: 380)
      try assertSingleLiveSwitch(
        in: fixture, enabled: true, "The available branch renders one enabled switch")
      #expect(requests.isEmpty)
    }
  }

  @Test("A failed status renders a live switch without changing the layout")
  func failedBranch() throws {
    var requests: [String] = []
    let view = SettingsUpdatesView(
      capability: makeCapability(
        status: .failed("The update check failed with HTTP status 500."),
        record: { requests.append($0) }),
      version: "8.1")
    let fixture = try OffscreenHostFixture(view, width: 640, height: 380)
    try assertSingleLiveSwitch(
      in: fixture, enabled: true, "The failed branch renders one enabled switch")
    #expect(requests.isEmpty)
  }

  @Test("A checking state keeps the automatic switch live")
  func checkingState() throws {
    var requests: [String] = []
    var snapshot = SettingsUpdatePresentation(
      automaticallyChecks: true, lastChecked: nil, isChecking: true, status: .idle)
    let view = SettingsUpdatesView(
      capability: .available(
        read: { snapshot },
        actions: SettingsUpdateActions(
          checkNow: { requests.append("check") },
          setAutomaticChecks: { snapshot.automaticallyChecks = $0 }, openURL: { _ in })),
      version: "8.1")
    let fixture = try OffscreenHostFixture(view, width: 640, height: 380)
    try assertSingleLiveSwitch(
      in: fixture, enabled: true, "A checking state renders one enabled switch")
    #expect(requests.isEmpty)
  }
}
