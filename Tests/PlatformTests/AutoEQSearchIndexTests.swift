import Foundation
import Testing

@testable import FineTunePlatform

@Suite("AutoEQ search index contracts")
struct AutoEQSearchIndexTests {
  private func entry(_ name: String, id: String? = nil) -> AutoEQCatalogEntry {
    AutoEQCatalogEntry(
      id: id ?? name.lowercased(), name: name, measuredBy: "oratory1990",
      relativePath: "oratory1990/over-ear/\(name)")
  }

  @Test("Normalization keeps the Unicode path for non-ASCII while ASCII names normalize fully")
  func normalizationPaths() {
    let index = AutoEQSearchIndex(entries: [
      entry("Ünïcode Headset", id: "unicode"),
      entry("Plain Headset", id: "plain"),
      entry("Ｆｕｌｌｗｉｄｔｈ Monitor", id: "wide"),
    ])
    #expect(index.search(query: "ünïcode").entries.map(\.id) == ["unicode"])
    #expect(index.search(query: "PLAIN-headset").entries.map(\.id) == ["plain"])
    #expect(index.search(query: "ｆｕｌｌｗｉｄｔｈ").entries.map(\.id) == ["wide"])
    // Punctuation and case cannot distinguish two names that normalize identically.
    let parity = AutoEQSearchIndex(entries: [
      entry("Unit Phone 100", id: "spaced"), entry("unit-phone-100", id: "hyphenated"),
    ])
    #expect(parity.search(query: "unitphone100").entries.map(\.id) == ["spaced", "hyphenated"])
  }

  @Test("Ordering over thousands of entries is deterministic and name-stable on ties")
  func orderingOverLargeIndex() {
    var entries = (0..<2_000).map { index in
      entry("Filler \(index) Headphone", id: "filler-\(index)")
    }
    entries += [
      entry("Unit Phone", id: "unit-phone"),
      entry("Unit Phone Closed", id: "unit-phone-closed"),
      entry("Unit Phone Open", id: "unit-phone-open"),
    ]
    let index = AutoEQSearchIndex(entries: entries)
    let exact = index.search(query: "unit phone", limit: 10)
    #expect(
      exact.entries.map(\.id) == ["unit-phone", "unit-phone-open", "unit-phone-closed"])
    #expect(exact.totalCount == 3)

    // The same typo distance scores every "Unit Phone" variant equally; names order the ties.
    let typo = index.search(query: "unit phnoe", limit: 10)
    #expect(typo.entries.map(\.id) == ["unit-phone", "unit-phone-closed", "unit-phone-open"])
    #expect(typo.totalCount == 3)

    // An eligible-ID filter still runs before the unchanged result cap.
    let filtered = index.search(
      query: "unit phone", limit: 10, eligibleIDs: ["unit-phone", "unit-phone-open"])
    #expect(filtered.entries.map(\.id) == ["unit-phone", "unit-phone-open"])
    #expect(filtered.totalCount == 2)
  }
}
