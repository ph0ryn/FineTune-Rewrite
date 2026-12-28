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

  /// One pass builds each distinct app once; object IDs accumulate in a set and sort once.
  private struct OwnerAccumulator {
    let name: String
    let bundleID: String?
    let icon: NSImage?
    var bindings: Set<AudioProcessBinding>
    var isHelperBacked: Bool
    var isRunning: Bool
  }

  /// Per-pass memo tables: AppKit/sysctl metadata is read once per PID, not once per member.
  private struct PassMemo {
    var owners: [pid_t: Owner] = [:]
    var parents: [pid_t: pid_t] = [:]
    var missingParents: Set<pid_t> = []
    var names: [pid_t: String] = [:]
    var missingNames: Set<pid_t> = []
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
    var apps: [pid_t: OwnerAccumulator] = [:]
    var objectOwners: [AudioObjectID: pid_t] = [:]
    var memo = PassMemo()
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
        process.pid, applications: applications, metadata: metadata, currentPID: currentPID,
        memo: &memo)
      let info: ProcessApplicationMetadata?
      let bundleID: String?
      switch owner {
      case .excluded: continue
      case .app(let app):
        info = app
        // The owner is the identity. If AppKit has no bundle ID for it, helpers must not supply
        // their own: that would change persistenceIdentifier between two helpers of one app.
        bundleID = app.bundleID
      case .standalone:
        // Idle background daemons/helpers without an owning .app are never prewarmed.
        guard process.isRunning else { continue }
        info = applications[process.pid]
        bundleID = info?.bundleID ?? process.bundleID
      }
      let pid = if let info, info.isApplication { info.pid } else { process.pid }
      if bundleID?.isEmpty == true {
        if process.isRunning {
          throw AudioObservationFailure(
            message: "An audio process returned an empty bundle identifier.")
        }
        continue
      }
      if !process.isRunning && bundleID == nil { continue }
      // The owner, not the first enumerated helper, supplies the display name. Without this,
      // helper ordering could change the saved identifier and process revision of one app.
      let ownerName: String?
      switch owner {
      case .app(let app):
        if let name = app.name {
          ownerName = name
        } else if let name = try? processName(app.pid, metadata: metadata, memo: &memo) {
          ownerName = name
        } else {
          ownerName = "Process \(app.pid)"
        }
      case .standalone:
        ownerName = applications[process.pid]?.name
      case .excluded:
        ownerName = nil
      }
      let resolvedName: String?
      if let ownerName {
        resolvedName = ownerName
      } else {
        resolvedName =
          try processName(process.pid, metadata: metadata, memo: &memo)
          ?? bundleID?.components(separatedBy: ".").last
      }
      guard let name = resolvedName, !name.isEmpty else {
        if process.isRunning {
          throw AudioObservationFailure(
            message: "Cannot resolve audio process metadata for PID \(process.pid).")
        }
        continue
      }
      guard !SystemAudioDaemonCatalog.contains(bundleID: bundleID, name: name) else { continue }
      let helper = pid != process.pid
      let binding = AudioProcessBinding(objectID: process.objectID, pid: process.pid)
      if var existing = apps[pid] {
        guard existing.bundleID == bundleID else {
          if process.isRunning {
            throw AudioObservationFailure(
              message: "Conflicting saved identities were observed for PID \(pid).")
          }
          continue
        }
        existing.bindings.insert(binding)
        existing.isHelperBacked = existing.isHelperBacked || helper
        existing.isRunning = existing.isRunning || process.isRunning
        apps[pid] = existing
      } else {
        // Icons are deferred to the owning app: helpers and non-audio processes never load one.
        let icon = info.flatMap { $0.icon ?? metadata.applicationIcon(for: $0.pid) }
        apps[pid] = OwnerAccumulator(
          name: name, bundleID: bundleID, icon: icon ?? Self.fallbackIcon,
          bindings: [binding], isHelperBacked: helper, isRunning: process.isRunning)
      }
    }
    let owners = apps.map { pid, app in
      AudioApp(
        id: pid, processBindings: app.bindings.sorted { $0.objectID < $1.objectID }, name: app.name,
        icon: app.icon ?? Self.fallbackIcon, bundleID: app.bundleID,
        isHelperBacked: app.isHelperBacked, isRunning: app.isRunning)
    }
    // Control and saved settings address one route per identity. Keep all of its HAL
    // members, including idle clients, and use a stable running owner for activation.
    return Dictionary(grouping: owners, by: \.persistenceIdentifier).values.map { instances in
      guard instances.count > 1 else { return instances[0] }
      let ordered = instances.sorted {
        $0.isRunning == $1.isRunning ? $0.id < $1.id : $0.isRunning
      }
      let owner = ordered[0]
      return AudioApp(
        id: owner.id,
        processBindings: ordered.flatMap(\.processBindings).sorted { $0.objectID < $1.objectID },
        name: owner.name, icon: owner.icon, bundleID: owner.bundleID,
        isHelperBacked: ordered.contains(where: \.isHelperBacked), isRunning: owner.isRunning)
    }.sorted {
      let comparison = $0.name.localizedCaseInsensitiveCompare($1.name)
      return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
    }
  }

  private func resolve(
    _ pid: pid_t, applications: [pid_t: ProcessApplicationMetadata],
    metadata: any AudioProcessMetadataReading, currentPID: pid_t, memo: inout PassMemo
  ) throws -> Owner {
    if let cached = memo.owners[pid] { return cached }
    if let direct = applications[pid], direct.isApplication {
      memo.owners[pid] = .app(direct)
      return .app(direct)
    }
    if let responsible = metadata.responsiblePID(for: pid), responsible > 0, responsible != pid {
      if responsible == currentPID {
        memo.owners[pid] = .excluded
        return .excluded
      }
      if let app = applications[responsible], app.isApplication {
        memo.owners[pid] = .app(app)
        return .app(app)
      }
    }
    var visited = Set<pid_t>()
    var candidate = pid
    var result: Owner = .standalone
    while candidate > 1, visited.insert(candidate).inserted {
      if candidate == currentPID {
        result = .excluded
        break
      }
      if let app = applications[candidate], app.isApplication {
        result = .app(app)
        break
      }
      guard let parent = try parentPID(candidate, metadata: metadata, memo: &memo), parent > 0
      else {
        break
      }
      candidate = parent
    }
    memo.owners[pid] = result
    return result
  }

  private func parentPID(
    _ pid: pid_t, metadata: any AudioProcessMetadataReading, memo: inout PassMemo
  ) throws -> pid_t? {
    if let cached = memo.parents[pid] { return cached }
    if memo.missingParents.contains(pid) { return nil }
    guard let parent = try metadata.parentPID(of: pid) else {
      memo.missingParents.insert(pid)
      return nil
    }
    memo.parents[pid] = parent
    return parent
  }

  private func processName(
    _ pid: pid_t, metadata: any AudioProcessMetadataReading, memo: inout PassMemo
  ) throws -> String? {
    if let cached = memo.names[pid] { return cached }
    if memo.missingNames.contains(pid) { return nil }
    guard let name = try metadata.processName(for: pid) else {
      memo.missingNames.insert(pid)
      return nil
    }
    memo.names[pid] = name
    return name
  }
}
