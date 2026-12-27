import FineTuneDomain
import SwiftUI

/// Text and section state the popup renders. `MixerView` reads this same value, so tests assert the
/// production projection instead of re-deriving fixture state.
struct MixerPopupSemantics {
  struct CaptureNotice: Equatable {
    var message: String
    var actionLabel: String?
  }

  var outputName: String
  var inputName: String
  /// Raw applications for the requested mode, in render order. `MixerAppRow` derives its own text.
  var apps: [MixerAppPresentation]
  /// Ignored applications the edit grid lists separately; browse-mode badge and hint count them.
  var ignoredApps: [MixerAppPresentation]
  var sectionHeader: String
  var emptyState: String?
  var ignoredBadge: String?
  var ignoredEmptyHint: String?
  var captureNotice: CaptureNotice?
  var globalError: String?

  @MainActor
  init(snapshot: MixerSnapshot, bindings: MixerBindings, editing: Bool = false) {
    let ordered = bindings.visibleApps(editing: true)
    let visible = ordered.filter {
      !$0.isIgnored && (editing || $0.isActive || $0.isPinned)
    }
    let ignored = ordered.filter(\.isIgnored)
    outputName = snapshot.outputDevices.first(where: \.isDefault)?.device.name ?? "No Output"
    inputName = snapshot.inputDevices.first(where: \.isDefault)?.device.name ?? "No Input"
    apps = visible
    ignoredApps = ignored
    sectionHeader = "APPS"
    emptyState = !editing && visible.isEmpty ? "No apps playing audio" : nil
    ignoredBadge = !editing && !ignored.isEmpty ? "\(ignored.count) ignored" : nil
    ignoredEmptyHint =
      !editing && visible.isEmpty && !ignored.isEmpty
      ? "\(ignored.count) ignored · edit to manage" : nil
    captureNotice = snapshot.captureNotice.map { notice in
      let actionLabel: String?
      switch notice.action {
      case .requestPermission: actionLabel = "Allow System Audio"
      case .openSettings: actionLabel = "Open System Settings"
      case .retryCapture, nil: actionLabel = nil
      }
      return CaptureNotice(message: notice.message, actionLabel: actionLabel)
    }
    globalError = snapshot.error
  }
}

/// The production two-column edit grid. Rendering this value uses the same columns, spacing and
/// row composition as the popup instead of recomputing a column width in the test.
@MainActor
struct MixerAppEditGrid: View {
  static let columns = [
    GridItem(.flexible(), spacing: DesignTokens.Spacing.xs),
    GridItem(.flexible(), spacing: DesignTokens.Spacing.xs),
  ]

  let apps: [MixerAppPresentation]
  let bindings: MixerBindings

  var body: some View {
    LazyVGrid(columns: Self.columns, spacing: DesignTokens.Spacing.xs) {
      ForEach(apps) { app in
        MixerAppRow(
          app: app, bindings: bindings, isEditing: true,
          percentageDraft: nil,
          isEQExpanded: .constant(false)
        )
        .id(PopupKeyboardNavModel.RowID.app(persistenceID: app.id))
      }
    }
  }
}
