import AppKit
import AudioToolbox

/// One immutable owner projection supplies UI metadata and all raw capture members together.
@MainActor
struct AudioProcessGrouper {
  // A presentation resource, not fresh OS metadata on every periodic acquisition.
  private static let fallbackIcon =
    NSImage(systemSymbolName: "app.fill", accessibilityDescription: nil) ?? NSImage()

  private enum Owner {
    case app(ProcessApplicationMetadata)
    case standalone, excluded
  }

  func group(
    _ processes: [AudioProcessRecord], metadata: any AudioProcessMetadataReading, currentPID: pid_t
  ) throws -> [AudioApp] {
    guard currentPID > 0 else {
      throw AudioObservationFailure(message: "The observer has no valid process identity.")
    }
    var applications: [pid_t: ProcessApplicationMetadata] = [:]
    for app in try metadata.applications() {
      // AppKit explicitly returns -1 for applications without an OS process. They cannot own
      // HAL objects; this documented sentinel is not an invalid process-bearing record.
      if app.pid == -1 { continue }
      guard app.pid > 0, applications[app.pid] == nil else {
        throw AudioObservationFailure(
          message: "Application metadata has an invalid or duplicate process identity.")
      }
      applications[app.pid] = app
    }
    var apps: [pid_t: AudioApp] = [:]
    var objectOwners: [AudioObjectID: pid_t] = [:]
    for process in processes {
      guard process.pid != currentPID else { continue }
      if process.isRunning {
        guard process.pid > 0, process.objectID.isValid else {
          throw AudioObservationFailure(
            message: "The audio process inventory contains an invalid binding.")
        }
        if let previous = objectOwners[process.objectID], previous != process.pid {
          throw AudioObservationFailure(
            message: "An audio object changed process identity during discovery.")
        }
        objectOwners[process.objectID] = process.pid
      } else {
        guard process.pid > 0, process.objectID.isValid else { continue }
        if let previous = objectOwners[process.objectID], previous != process.pid { continue }
        objectOwners[process.objectID] = process.pid
      }
      let owner = try resolve(
        process.pid, applications: applications, metadata: metadata, currentPID: currentPID)
      let info: ProcessApplicationMetadata?
      let bundleID: String?
      switch owner {
      case .excluded: continue
      case .app(let app):
        info = app
        // The owner is the identity. If AppKit has no bundle ID for it, helpers must not supply
        // their own: that would change persistenceIdentifier between two helpers of one app.
        bundleID = Self.nonEmpty(app.bundleID)
      case .standalone:
        // Idle background daemons/helpers without an owning .app are never prewarmed.
        guard process.isRunning else { continue }
        info = applications[process.pid]
        // An empty bundle ID from either source means "no bundle ID", not a distinct identity.
        bundleID = Self.nonEmpty(info?.bundleID) ?? Self.nonEmpty(process.bundleID)
      }
      let pid = if let info, info.isApplication { info.pid } else { process.pid }
      if !process.isRunning && bundleID == nil { continue }
      // The owner, not the first enumerated helper, supplies the display name. Without this,
      // helper ordering could change the saved identifier and process revision of one app.
      let name: String?
      switch owner {
      case .app(let app):
        name =
          Self.nonEmpty(app.name) ?? Self.nonEmpty(try? metadata.processName(for: app.pid))
          ?? "Process \(app.pid)"
      case .standalone:
        name =
          try Self.nonEmpty(applications[process.pid]?.name)
          ?? Self.nonEmpty(metadata.processName(for: process.pid))
          ?? Self.nonEmpty(bundleID?.components(separatedBy: ".").last)
      case .excluded:
        name = nil
      }
      guard let name, !name.isEmpty else {
        if process.isRunning {
          throw AudioObservationFailure(
            message: "Cannot resolve audio process metadata for PID \(process.pid).")
        }
        continue
      }
      guard !SystemAudioDaemonCatalog.contains(bundleID: bundleID, name: name) else { continue }
      let helper = pid != process.pid
      if let existing = apps[pid] {
        guard existing.bundleID == bundleID else {
          if process.isRunning {
            throw AudioObservationFailure(
              message: "Conflicting saved identities were observed for PID \(pid).")
          }
          continue
        }
        let ids = Set(existing.processObjectIDs + [process.objectID]).sorted()
        apps[pid] = AudioApp(
          id: pid, processObjectIDs: ids, name: existing.name, icon: existing.icon,
          bundleID: existing.bundleID, isHelperBacked: existing.isHelperBacked || helper,
          isRunning: existing.isRunning || process.isRunning)
      } else {
        let icon = info?.icon ?? Self.fallbackIcon
        apps[pid] = AudioApp(
          id: pid, processObjectIDs: [process.objectID], name: name, icon: icon, bundleID: bundleID,
          isHelperBacked: helper, isRunning: process.isRunning)
      }
    }
    let sorted = apps.values.sorted {
      let comparison = $0.name.localizedCaseInsensitiveCompare($1.name)
      return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
    }
    // Never let a duplicate idle instance collide with another app's persistenceIdentifier.
    let runningIDs = Set(sorted.filter(\.isRunning).map(\.persistenceIdentifier))
    var seenIdleIDs: Set<String> = []
    return sorted.filter { app in
      if app.isRunning { return true }
      let identifier = app.persistenceIdentifier
      guard !runningIDs.contains(identifier) else { return false }
      return seenIdleIDs.insert(identifier).inserted
    }
  }

  private static func nonEmpty(_ value: String?) -> String? {
    guard let value, !value.isEmpty else { return nil }
    return value
  }

  private func resolve(
    _ pid: pid_t, applications: [pid_t: ProcessApplicationMetadata],
    metadata: any AudioProcessMetadataReading, currentPID: pid_t
  ) throws -> Owner {
    if let direct = applications[pid], direct.isApplication { return .app(direct) }
    if let responsible = metadata.responsiblePID(for: pid), responsible > 0, responsible != pid {
      if responsible == currentPID { return .excluded }
      if let app = applications[responsible], app.isApplication { return .app(app) }
    }
    var visited = Set<pid_t>()
    var candidate = pid
    while candidate > 1, visited.insert(candidate).inserted {
      if candidate == currentPID { return .excluded }
      if let app = applications[candidate], app.isApplication { return .app(app) }
      guard let parent = try metadata.parentPID(of: candidate), parent > 0 else { break }
      candidate = parent
    }
    return .standalone
  }
}
