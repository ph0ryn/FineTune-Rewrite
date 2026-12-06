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
      $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
    }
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
    guard !source.isEmpty else { return nil }
    let id = name.lowercased().replacingOccurrences(of: " ", with: "-")
      .filter { $0.isLetter || $0.isNumber || $0 == "-" }
    return AutoEQCatalogEntry(id: id, name: name, measuredBy: source, relativePath: relativePath)
  }
}

/// Reusable dynamic-programming buffers for one search call; never shared across calls.
private struct EditDistanceScratch {
  var previous: [Int] = []
  var current: [Int] = []
}

/// A derived metadata index, not a second store of loaded profile/filter values.
public struct AutoEQSearchIndex {
  private let entries: [AutoEQCatalogEntry]
  /// Per-entry name forms and their lengths are computed once, never per keystroke.
  /// Words are packed into flat storage so thousands of entries do not allocate per-entry arrays.
  private let normalizedNames: [String]
  private let loweredNames: [String]
  private let loweredLengths: [UInt16]
  private let normalizedLengths: [UInt16]
  private let flatWords: [String]
  private let flatWordCounts: [UInt16]
  private let wordOffsets: [Int32]

  public init(entries: [AutoEQCatalogEntry]) {
    self.init(
      nameSortedEntries: entries.sorted {
        $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
      })
  }

  /// The persisted catalog is name-sorted, so only the small imported set is merged by name.
  /// An unsorted catalog (older or hand-edited cache) still falls back to a full sort.
  static func nameOrderedIndex(
    catalog: [AutoEQCatalogEntry], imported: [AutoEQCatalogEntry]
  ) -> AutoEQSearchIndex {
    let base =
      catalog.isNameOrdered
      ? catalog
      : catalog.sorted {
        $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
      }
    let extra = imported.sorted {
      $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
    }
    guard !extra.isEmpty else { return AutoEQSearchIndex(nameSortedEntries: base) }
    var merged: [AutoEQCatalogEntry] = []
    merged.reserveCapacity(base.count + extra.count)
    var baseIndex = 0
    var extraIndex = 0
    while baseIndex < base.count, extraIndex < extra.count {
      let order = base[baseIndex].name.localizedCaseInsensitiveCompare(extra[extraIndex].name)
      if order == .orderedDescending {
        merged.append(extra[extraIndex])
        extraIndex += 1
      } else {
        merged.append(base[baseIndex])
        baseIndex += 1
      }
    }
    merged.append(contentsOf: base[baseIndex...])
    merged.append(contentsOf: extra[extraIndex...])
    return AutoEQSearchIndex(nameSortedEntries: merged)
  }

  init(nameSortedEntries: [AutoEQCatalogEntry]) {
    var normalized: [String] = []
    var lowered: [String] = []
    var loweredLengths: [UInt16] = []
    var normalizedLengths: [UInt16] = []
    var flatWords: [String] = []
    var flatWordCounts: [UInt16] = []
    var wordOffsets: [Int32] = []
    normalized.reserveCapacity(nameSortedEntries.count)
    lowered.reserveCapacity(nameSortedEntries.count)
    loweredLengths.reserveCapacity(nameSortedEntries.count)
    normalizedLengths.reserveCapacity(nameSortedEntries.count)
    flatWords.reserveCapacity(nameSortedEntries.count * 3)
    flatWordCounts.reserveCapacity(nameSortedEntries.count * 3)
    wordOffsets.reserveCapacity(nameSortedEntries.count + 1)
    wordOffsets.append(0)
    for entry in nameSortedEntries {
      let loweredName = entry.name.lowercased()
      let normalizedName = AutoEQSearchIndex.normalize(entry.name)
      lowered.append(loweredName)
      loweredLengths.append(UInt16(clamping: loweredName.count))
      normalized.append(normalizedName)
      normalizedLengths.append(UInt16(clamping: normalizedName.count))
      for word in AutoEQSearchIndex.words(in: loweredName) {
        flatWords.append(word)
        flatWordCounts.append(UInt16(clamping: word.count))
      }
      wordOffsets.append(Int32(flatWords.count))
    }
    self.init(
      sortedEntries: nameSortedEntries, normalizedNames: normalized, loweredNames: lowered,
      loweredLengths: loweredLengths, normalizedLengths: normalizedLengths, flatWords: flatWords,
      flatWordCounts: flatWordCounts, wordOffsets: wordOffsets)
  }

  public func filteredEntries(eligibleIDs: Set<String>? = nil) -> [AutoEQCatalogEntry] {
    guard let eligibleIDs else { return entries }
    return entries.filter { eligibleIDs.contains($0.id) }
  }

  /// One imported profile inserts in place instead of re-sorting the whole catalog.
  func inserting(_ entry: AutoEQCatalogEntry) -> AutoEQSearchIndex {
    if entries.contains(where: { $0.id == entry.id }) {
      return removing(id: entry.id).inserting(entry)
    }
    let name = entry.name
    let position =
      entries.firstIndex {
        $0.name.localizedCaseInsensitiveCompare(name) == .orderedDescending
      } ?? entries.count
    var nextEntries = entries
    var nextNormalized = normalizedNames
    var nextLowered = loweredNames
    var nextLoweredLengths = loweredLengths
    var nextNormalizedLengths = normalizedLengths
    var nextFlatWords = flatWords
    var nextFlatWordCounts = flatWordCounts
    var nextWordOffsets = wordOffsets
    nextEntries.insert(entry, at: position)
    let normalized = AutoEQSearchIndex.normalize(name)
    nextNormalized.insert(normalized, at: position)
    nextNormalizedLengths.insert(UInt16(clamping: normalized.count), at: position)
    let lowered = name.lowercased()
    nextLowered.insert(lowered, at: position)
    nextLoweredLengths.insert(UInt16(clamping: lowered.count), at: position)
    let words = AutoEQSearchIndex.words(in: lowered)
    let insertWordOffset = Int(nextWordOffsets[position])
    nextFlatWords.insert(contentsOf: words, at: insertWordOffset)
    nextFlatWordCounts.insert(
      contentsOf: words.map { UInt16(clamping: $0.count) }, at: insertWordOffset)
    nextWordOffsets.insert(Int32(insertWordOffset), at: position)
    let delta = Int32(words.count)
    for index in (position + 1)..<nextWordOffsets.count {
      nextWordOffsets[index] += delta
    }
    return AutoEQSearchIndex(
      sortedEntries: nextEntries, normalizedNames: nextNormalized, loweredNames: nextLowered,
      loweredLengths: nextLoweredLengths, normalizedLengths: nextNormalizedLengths,
      flatWords: nextFlatWords, flatWordCounts: nextFlatWordCounts, wordOffsets: nextWordOffsets)
  }

  func removing(id: String) -> AutoEQSearchIndex {
    guard let position = entries.firstIndex(where: { $0.id == id }) else { return self }
    var nextEntries = entries
    var nextNormalized = normalizedNames
    var nextLowered = loweredNames
    var nextLoweredLengths = loweredLengths
    var nextNormalizedLengths = normalizedLengths
    var nextFlatWords = flatWords
    var nextFlatWordCounts = flatWordCounts
    var nextWordOffsets = wordOffsets
    nextEntries.remove(at: position)
    nextNormalized.remove(at: position)
    nextLowered.remove(at: position)
    nextNormalizedLengths.remove(at: position)
    nextLoweredLengths.remove(at: position)
    let start = Int(nextWordOffsets[position])
    let end = Int(nextWordOffsets[position + 1])
    nextFlatWords.removeSubrange(start..<end)
    nextFlatWordCounts.removeSubrange(start..<end)
    nextWordOffsets.remove(at: position)
    let delta = Int32(end - start)
    for index in position..<nextWordOffsets.count {
      nextWordOffsets[index] -= delta
    }
    return AutoEQSearchIndex(
      sortedEntries: nextEntries, normalizedNames: nextNormalized, loweredNames: nextLowered,
      loweredLengths: nextLoweredLengths, normalizedLengths: nextNormalizedLengths,
      flatWords: nextFlatWords, flatWordCounts: nextFlatWordCounts, wordOffsets: nextWordOffsets)
  }

  private init(
    sortedEntries: [AutoEQCatalogEntry], normalizedNames: [String], loweredNames: [String],
    loweredLengths: [UInt16], normalizedLengths: [UInt16], flatWords: [String],
    flatWordCounts: [UInt16], wordOffsets: [Int32]
  ) {
    entries = sortedEntries
    self.normalizedNames = normalizedNames
    self.loweredNames = loweredNames
    self.loweredLengths = loweredLengths
    self.normalizedLengths = normalizedLengths
    self.flatWords = flatWords
    self.flatWordCounts = flatWordCounts
    self.wordOffsets = wordOffsets
  }

  public func search(
    query: String, limit: Int = 50, eligibleIDs: Set<String>? = nil
  ) -> AutoEQSearchResult {
    precondition(limit >= 0)
    guard !query.isEmpty else { return AutoEQSearchResult(entries: [], totalCount: 0) }
    let lowered = query.lowercased()
    let normalized = Self.normalize(lowered)
    // Query tokens and their lengths are query-scoped, not per entry.
    let tokens = lowered.split(whereSeparator: \.isWhitespace).map { token in
      let text = String(token)
      return (text: text, count: text.count)
    }
    var scores: [(index: Int, score: Int)] = []
    scores.reserveCapacity(min(entries.count, 512))
    var scratch = EditDistanceScratch()
    for index in entries.indices {
      if let eligibleIDs, !eligibleIDs.contains(entries[index].id) { continue }
      let wordRange = Int(wordOffsets[index])..<Int(wordOffsets[index + 1])
      let score = Self.score(
        query: lowered, normalizedQuery: normalized, tokens: tokens,
        name: loweredNames[index], nameCount: Int(loweredLengths[index]),
        normalizedName: normalizedNames[index],
        normalizedNameCount: Int(normalizedLengths[index]),
        words: flatWords[wordRange], wordCounts: flatWordCounts[wordRange], scratch: &scratch)
      if score > 0 { scores.append((index, score)) }
    }
    scores.sort {
      if $0.score != $1.score { return $0.score > $1.score }
      return entries[$0.index].name < entries[$1.index].name
    }
    return AutoEQSearchResult(
      entries: scores.prefix(limit).map { entries[$0.index] }, totalCount: scores.count)
  }

  private static func score(
    query: String, normalizedQuery: String, tokens: [(text: String, count: Int)], name: String,
    nameCount: Int, normalizedName: String, normalizedNameCount: Int, words: ArraySlice<String>,
    wordCounts: ArraySlice<UInt16>, scratch: inout EditDistanceScratch
  ) -> Int {
    if name.contains(query) {
      return 100 + (name.hasPrefix(query) ? 50 : 0) + (name == query ? 100 : 0)
        + max(0, 50 - nameCount)
    }
    if !normalizedQuery.isEmpty && normalizedName.contains(normalizedQuery) {
      return 50 + (normalizedName.hasPrefix(normalizedQuery) ? 25 : 0)
        + max(0, 25 - normalizedNameCount)
    }
    guard !tokens.isEmpty else { return 0 }
    var total = 0
    for token in tokens {
      let value = bestTokenMatch(
        token.text, count: token.count, name: name, words: words, wordCounts: wordCounts,
        scratch: &scratch)
      if value == 0 { return 0 }
      total += value
    }
    return min(49, total / tokens.count)
  }

  private static func bestTokenMatch(
    _ token: String, count: Int, name: String, words: ArraySlice<String>,
    wordCounts: ArraySlice<UInt16>, scratch: inout EditDistanceScratch
  ) -> Int {
    if name.contains(token) { return 40 }
    let allowed = count <= 4 ? 1 : 2
    var best = 0
    // A length difference beyond the allowance cannot match; skip the DP for most words.
    for (word, wordCount) in zip(words, wordCounts) where abs(count - Int(wordCount)) <= allowed {
      let distance = editDistance(token, word, scratch: &scratch)
      if distance <= allowed { best = max(best, max(1, 30 - distance * 10)) }
    }
    return best
  }

  private static func editDistance(
    _ a: String, _ b: String, scratch: inout EditDistanceScratch
  ) -> Int {
    if a.utf8.allSatisfy({ $0 < 0x80 }), b.utf8.allSatisfy({ $0 < 0x80 }) {
      let fastPath =
        a.utf8.withContiguousStorageIfAvailable { leftBytes in
          b.utf8.withContiguousStorageIfAvailable { rightBytes in
            distance(leftBytes, rightBytes, scratch: &scratch)
          }
        } ?? nil
      if let fastPath { return fastPath }
      return distance(Array(a.utf8), Array(b.utf8), scratch: &scratch)
    }
    return distance(Array(a), Array(b), scratch: &scratch)
  }

  /// Reuses the caller's scratch buffers; lengths are bounded by the two words.
  private static func distance<Left: Collection, Right: Collection>(
    _ a: Left, _ b: Right, scratch: inout EditDistanceScratch
  ) -> Int where Left.Element == Right.Element, Left.Element: Equatable {
    let leftCount = a.count
    let rightCount = b.count
    if leftCount == 0 { return rightCount }
    if rightCount == 0 { return leftCount }
    if abs(leftCount - rightCount) > 2 { return max(leftCount, rightCount) }
    let width = rightCount + 1
    if scratch.previous.count < width {
      scratch.previous = Array(repeating: 0, count: width)
      scratch.current = Array(repeating: 0, count: width)
    }
    for column in 0...rightCount { scratch.previous[column] = column }
    let leftStart = a.startIndex
    let rightStart = b.startIndex
    for row in 1...leftCount {
      scratch.current[0] = row
      let leftByte = a[a.index(leftStart, offsetBy: row - 1)]
      for column in 1...rightCount {
        let rightByte = b[b.index(rightStart, offsetBy: column - 1)]
        scratch.current[column] =
          leftByte == rightByte
          ? scratch.previous[column - 1]
          : 1
            + min(
              scratch.previous[column - 1], scratch.previous[column], scratch.current[column - 1])
      }
      swap(&scratch.previous, &scratch.current)
    }
    return scratch.previous[rightCount]
  }

  private static func words(in value: String) -> [String] {
    value.split(whereSeparator: { $0.isWhitespace || $0 == "-" }).map(String.init)
  }

  private static func normalize(_ value: String) -> String {
    // ASCII names are the overwhelming majority: filter/lowercase bytes without per-scalar
    // CharacterSet lookups, keeping the Unicode path for everything else.
    let utf8 = value.utf8
    if utf8.allSatisfy({ $0 < 0x80 }) {
      var bytes: [UInt8] = []
      bytes.reserveCapacity(utf8.count)
      for byte in utf8 {
        switch byte {
        case 0x30...0x39, 0x61...0x7A: bytes.append(byte)
        case 0x41...0x5A: bytes.append(byte &+ 0x20)
        default: break
        }
      }
      return String(decoding: bytes, as: UTF8.self)
    }
    return String(
      String.UnicodeScalarView(
        value.unicodeScalars.filter {
          alphanumerics.contains($0)
        })
    ).lowercased()
  }

  private static let alphanumerics = CharacterSet.alphanumerics
}

extension Array where Element == AutoEQCatalogEntry {
  /// The persisted catalog is written in this order; verifying it is cheaper than re-sorting.
  var isNameOrdered: Bool {
    guard count > 1 else { return true }
    for index in 1..<count
    where self[index - 1].name.localizedCaseInsensitiveCompare(self[index].name)
      == .orderedDescending
    {
      return false
    }
    return true
  }
}
