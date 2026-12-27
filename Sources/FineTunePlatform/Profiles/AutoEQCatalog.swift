import Foundation

public enum ProfileRepositoryError: Error, Equatable, Sendable {
  case noValidFilters
  case invalidIdentifier(String)
  case invalidRelativePath(String)
  case invalidRoot(String)
  case invalidImportURL(String)
  case invalidUTF8
  case invalidCatalog
  case missingModificationDate
  case unknownProfile(String)
  case notImported(String)
  case httpStatus(Int)
}

public struct AutoEQCatalogEntry: Codable, Equatable, Identifiable, Sendable {
  public let id: String
  public let name: String
  public let measuredBy: String
  public let relativePath: String

  public init(id: String, name: String, measuredBy: String, relativePath: String) {
    self.id = id
    self.name = name
    self.measuredBy = measuredBy
    self.relativePath = relativePath
  }
}

public struct AutoEQSearchResult: Sendable {
  public let entries: [AutoEQCatalogEntry]
  public let totalCount: Int
}

public enum AutoEQCatalogParser {
  private static let sourcePriority = [
    "oratory1990", "crinacle", "Rtings", "Innerfidelity", "Super Review", "Headphone.com Legacy",
  ]

  public static func parseIndexMarkdown(_ text: String) -> [AutoEQCatalogEntry] {
    var best: [String: (entry: AutoEQCatalogEntry, priority: Int)] = [:]
    for line in text.split(whereSeparator: \.isNewline) {
      guard let entry = parseLine(String(line)) else { continue }
      let key = entry.name.lowercased()
      let priority = sourcePriority.firstIndex(of: entry.measuredBy) ?? sourcePriority.count
      if let existing = best[key], existing.priority <= priority { continue }
      best[key] = (entry, priority)
    }
    return best.values.map(\.entry).sorted {
      let order = $0.name.localizedCaseInsensitiveCompare($1.name)
      return order == .orderedSame ? $0.name < $1.name : order == .orderedAscending
    }
  }

  private static let unescaped = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789 ")

  /// Keep punctuation distinct from word separators, independent of catalog order or source.
  static func modelID(for name: String) -> String? {
    name.lowercased().precomposedStringWithCanonicalMapping
      .addingPercentEncoding(withAllowedCharacters: unescaped)?
      .replacingOccurrences(of: " ", with: "-")
  }

  private static func parseLine(_ line: String) -> AutoEQCatalogEntry? {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    guard trimmed.hasPrefix("- ["), let link = trimmed.range(of: "]("),
      let end = trimmed.range(of: ") by ", options: .backwards),
      link.upperBound <= end.lowerBound
    else { return nil }
    let nameStart = trimmed.index(trimmed.startIndex, offsetBy: 3)
    let name = String(trimmed[nameStart..<link.lowerBound])
    guard !name.isEmpty else { return nil }
    var path = String(trimmed[link.upperBound..<end.lowerBound])
    if path.hasPrefix("./") { path = String(path.dropFirst(2)) }
    let relativePath = path.removingPercentEncoding ?? path
    let sourceAndRig = String(trimmed[end.upperBound...])
    let source: String
    if let rig = sourceAndRig.range(of: " on ") {
      source = String(sourceAndRig[..<rig.lowerBound])
    } else {
      source = sourceAndRig.trimmingCharacters(in: .whitespaces)
    }
    guard !source.isEmpty, let id = modelID(for: name) else { return nil }
    return AutoEQCatalogEntry(id: id, name: name, measuredBy: source, relativePath: relativePath)
  }
}
