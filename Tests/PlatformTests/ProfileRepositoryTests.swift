import FineTuneDomain
import Foundation
import Observation
import Testing

@testable import FineTunePlatform

// Independently authored unit coverage for the new profile format/storage boundary (MIT).
@Suite("AutoEQ profile format contracts")
struct ProfileParsingTests {
  @Test(
    "Supported APO filter aliases preserve parameter units",
    arguments: [
      ("PK", AutoEQFilter.FilterType.peaking), ("PEQ", .peaking),
      ("LS", .lowShelf), ("LSC", .lowShelf), ("HS", .highShelf), ("HSC", .highShelf),
    ])
  func aliases(alias: String, expectedType: AutoEQFilter.FilterType) throws {
    let result = try ParametricEQTextParser.parse(
      text: "Preamp: -6.25 dB\nFilter 1: ON \(alias) Fc 1234 Hz Gain -2.5 dB Q 1.25",
      name: "Unit Headphone", source: .imported, id: "stable-id")
    #expect(result.profile.id == "stable-id")
    #expect(result.profile.preampDB == -6.25)
    #expect(
      result.profile.filters == [
        AutoEQFilter(type: expectedType, frequency: 1234, gainDB: -2.5, q: 1.25)
      ])
    #expect(result.diagnostics.isEmpty)
  }

  @Test("Disabled or wholly invalid text never produces a successful empty profile")
  func emptyProfileFails() {
    #expect(throws: ProfileRepositoryError.noValidFilters) {
      try ParametricEQTextParser.parse(
        text: "Filter 1: OFF PK Fc 100 Hz Gain 3 dB Q 1\nFilter 2: ON PK Fc -1 Hz Gain 3 dB Q 1",
        name: "Invalid", source: .imported, id: "invalid")
    }
  }

  @Test("Partial invalid input and truncation are observable, not silent fallback")
  func diagnosticsAndLimit() throws {
    let lines = (1...12).map { "Filter \($0): ON PK Fc \($0 * 100) Hz Gain 1 dB Q 1" }
    let result = try ParametricEQTextParser.parse(
      text: (["Preamp: malformed", "Filter 0: ON PK Fc 0 Hz Gain 1 dB Q 1"] + lines)
        .joined(separator: "\n"),
      name: "Partial", source: .fetched, id: "partial")
    #expect(result.profile.preampDB == 0)
    #expect(result.profile.filters.count == 10)
    #expect(result.profile.filters.last?.frequency == 1000)
    #expect(result.diagnostics.count == 3)
  }

  @Test("Catalog parentheses, decoding and source priority retain the fixed source meaning")
  func catalogContracts() {
    let entries = AutoEQCatalogParser.parseIndexMarkdown(
      """
      # Fixture index
      - [Unit Phone (Closed)](./Rtings/over-ear/Unit%20Phone%20(Closed)) by Rtings on Rig
      - [Unit Phone (Closed)](./oratory1990/over-ear/Unit%20Phone%20(Closed)) by oratory1990
      - [Another](./crinacle/in-ear/Another) by crinacle
      """)
    #expect(entries.count == 2)
    let preferred = entries.first { $0.name == "Unit Phone (Closed)" }
    #expect(preferred?.id == "unit-phone-%28closed%29")
    #expect(preferred?.measuredBy == "oratory1990")
    #expect(preferred?.relativePath == "oratory1990/over-ear/Unit Phone (Closed)")
  }
}

@Suite("AutoEQ isolated profile file store")
@MainActor
struct ProfileFileStoreTests {
  private func uniqueDirectory() -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("FineTuneProfiles-\(UUID().uuidString)", isDirectory: true)
  }

  @Test("Constructing and reading absent profile storage performs no creation")
  func constructionDoesNotCreateStorage() throws {
    let directory = uniqueDirectory()
    let store = try ProfileFileStore(directory: directory)
    #expect(try store.readCatalog() == nil)
    #expect(try store.importedProfileIDs().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
  }

  @Test("Imported text/name reload with the same persisted identity")
  func importReadback() throws {
    let directory = uniqueDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ProfileFileStore(directory: directory)
    let text = "Preamp: -2 dB\nFilter 1: ON PK Fc 500 Hz Gain 3 dB Q 0.7"
    try store.writeImportedProfile(text: text, name: "Unit Display Name", id: "fixed-import")
    let reopened = try ProfileFileStore(directory: directory)
    let reloaded = try reopened.importedProfileIDs().map {
      try reopened.readImportedProfile(id: $0)
    }
    #expect(reloaded.count == 1)
    #expect(reloaded.first?.id == "fixed-import")
    #expect(reloaded.first?.name == "Unit Display Name")
    #expect(reloaded.first?.text == text)
    #expect(
      try String(
        contentsOf: directory.appendingPathComponent("AutoEQ/fixed-import.txt"), encoding: .utf8)
        == text)
  }

  @Test("Cache identifiers cannot escape the explicit directory")
  func escapingIdentifierFails() throws {
    let directory = uniqueDirectory()
    let store = try ProfileFileStore(directory: directory)
    #expect(throws: ProfileRepositoryError.invalidIdentifier("../escape")) {
      try store.writeFetchedText("untrusted", id: "../escape")
    }
    #expect(!FileManager.default.fileExists(atPath: directory.path))
  }

  @Test("An existing non-directory root is an I/O error, never an absent cache")
  func blockedStorageIsNotAbsence() throws {
    let directory = URL(fileURLWithPath: uniqueDirectory().path, isDirectory: false)
    let intendedParent = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    #expect(directory.resolvingSymlinksInPath().deletingLastPathComponent() == intendedParent)
    defer { try? FileManager.default.removeItem(at: directory) }
    try Data("A regular file blocks the configured storage directory".utf8).write(to: directory)
    let store = try ProfileFileStore(directory: directory)
    #expect(throws: (any Error).self) { try store.readCatalog() }
    #expect(throws: (any Error).self) { try store.importedProfileIDs() }
    #expect(throws: (any Error).self) { try store.readFetchedText(id: "unit") }
    #expect(throws: (any Error).self) { try store.removeImportedProfile(id: "unit") }
  }
}

private enum ProfileTestFailure: Error, Equatable { case io, unexpectedRequest }

/// Records the executor catalog I/O runs on so the off-main-actor contract stays observable.
private final class ThreadRecordingProfileFiles: ProfileFileStoring, @unchecked Sendable {
  private let lock = NSLock()
  private var catalogMainThreadAccesses = 0
  private var importMainThreadAccesses = 0
  private var writes = 0
  private var storedImported: [ImportedProfileText] = []

  var catalogAccessWasOnMainThread: Bool {
    lock.lock()
    defer { lock.unlock() }
    return catalogMainThreadAccesses > 0
  }
  var importAccessWasOnMainThread: Bool {
    lock.lock()
    defer { lock.unlock() }
    return importMainThreadAccesses > 0
  }
  var catalogWrites: Int {
    lock.lock()
    defer { lock.unlock() }
    return writes
  }
  var imported: [ImportedProfileText] {
    get {
      lock.lock()
      defer { lock.unlock() }
      return storedImported
    }
    set {
      lock.lock()
      defer { lock.unlock() }
      storedImported = newValue
    }
  }

  private func recordCatalogAccess() {
    guard Thread.isMainThread else { return }
    lock.lock()
    catalogMainThreadAccesses += 1
    lock.unlock()
  }

  func readCatalog() throws -> CachedAutoEQCatalog? {
    recordCatalogAccess()
    return nil
  }
  func writeCatalog(_ entries: [AutoEQCatalogEntry]) throws {
    recordCatalogAccess()
    lock.lock()
    writes += 1
    lock.unlock()
  }
  func readFetchedText(id: String) throws -> String? { nil }
  func writeFetchedText(_ text: String, id: String) throws {}
  func importedProfileIDs() throws -> [String] {
    if Thread.isMainThread {
      lock.lock()
      importMainThreadAccesses += 1
      lock.unlock()
    }
    return imported.map { $0.id }
  }
  func readImportedProfile(id: String) throws -> ImportedProfileText {
    guard let record = imported.first(where: { $0.id == id }) else { throw ProfileTestFailure.io }
    return record
  }
  func readImportText(from url: URL) throws -> String { "" }
  func writeImportedProfile(text: String, name: String, id: String) throws {}
  func removeImportedProfile(id: String) throws {}
}

private actor ProfileHTTPStub: ProfileHTTPTransport {
  private var responses: [ProfileHTTPResponse]
  private(set) var requestedURLs: [URL] = []

  init(_ responses: [ProfileHTTPResponse] = []) { self.responses = responses }

  func get(_ url: URL) async throws -> ProfileHTTPResponse {
    requestedURLs.append(url)
    guard !responses.isEmpty else { throw ProfileTestFailure.unexpectedRequest }
    return responses.removeFirst()
  }
}

/// Catalog operations run this store off the main actor, so the test double keeps one locked
/// snapshot that stays safe to inspect from the test's main actor between awaited calls.
private final class ProfileFilesStub: ProfileFileStoring, @unchecked Sendable {
  enum FailurePoint { case readCatalog, writeFetched, writeImport, removeImport }
  private struct Storage {
    var failure: FailurePoint?
    var cachedCatalog: CachedAutoEQCatalog?
    var fetched: [String: String] = [:]
    var imported: [ImportedProfileText] = []
    var importText = "Preamp: -3 dB\nFilter 1: ON PK Fc 500 Hz Gain 2 dB Q 1"
    var reads = 0
    var catalogWrites = 0
  }
  private let lock = NSLock()
  private var storage = Storage()

  private func withLock<Value>(_ body: (inout Storage) throws -> Value) rethrows -> Value {
    lock.lock()
    defer { lock.unlock() }
    return try body(&storage)
  }

  var failure: FailurePoint? {
    get { withLock { $0.failure } }
    set { withLock { $0.failure = newValue } }
  }
  var cachedCatalog: CachedAutoEQCatalog? {
    get { withLock { $0.cachedCatalog } }
    set { withLock { $0.cachedCatalog = newValue } }
  }
  var fetched: [String: String] {
    get { withLock { $0.fetched } }
    set { withLock { $0.fetched = newValue } }
  }
  var imported: [ImportedProfileText] {
    get { withLock { $0.imported } }
    set { withLock { $0.imported = newValue } }
  }
  var importText: String {
    get { withLock { $0.importText } }
    set { withLock { $0.importText = newValue } }
  }
  var reads: Int { withLock { $0.reads } }
  var catalogWrites: Int { withLock { $0.catalogWrites } }

  func readCatalog() throws -> CachedAutoEQCatalog? {
    try withLock { storage in
      storage.reads += 1
      if storage.failure == .readCatalog { throw ProfileTestFailure.io }
      return storage.cachedCatalog
    }
  }
  func writeCatalog(_ entries: [AutoEQCatalogEntry]) throws {
    withLock { storage in
      storage.catalogWrites += 1
      storage.cachedCatalog = CachedAutoEQCatalog(entries: entries, modifiedAt: Date())
    }
  }
  func readFetchedText(id: String) throws -> String? {
    withLock { storage in
      storage.reads += 1
      return storage.fetched[id]
    }
  }
  func writeFetchedText(_ text: String, id: String) throws {
    try withLock { storage in
      if storage.failure == .writeFetched { throw ProfileTestFailure.io }
      storage.fetched[id] = text
    }
  }
  func importedProfileIDs() throws -> [String] {
    withLock { storage in
      storage.reads += 1
      return storage.imported.map { $0.id }
    }
  }
  func readImportedProfile(id: String) throws -> ImportedProfileText {
    guard let record = imported.first(where: { $0.id == id }) else { throw ProfileTestFailure.io }
    return record
  }
  func readImportText(from url: URL) throws -> String {
    withLock { storage in
      storage.reads += 1
      return storage.importText
    }
  }
  func writeImportedProfile(text: String, name: String, id: String) throws {
    try withLock { storage in
      if storage.failure == .writeImport { throw ProfileTestFailure.io }
      storage.imported.append(ImportedProfileText(id: id, name: name, text: text))
    }
  }
  func removeImportedProfile(id: String) throws {
    try withLock { storage in
      if storage.failure == .removeImport { throw ProfileTestFailure.io }
      storage.imported.removeAll { $0.id == id }
    }
  }
}

@Suite("AutoEQ repository cache and transport contracts")
@MainActor
struct ProfileRepositoryTests {
  private let now = Date(timeIntervalSince1970: 1_000_000)
  private let text = "Preamp: -3 dB\nFilter 1: ON PK Fc 500 Hz Gain 2 dB Q 1"
  private var entry: AutoEQCatalogEntry {
    AutoEQCatalogEntry(
      id: "unit-phone-%28closed%29", name: "Unit Phone (Closed)", measuredBy: "oratory1990",
      relativePath: "oratory1990/over-ear/Unit Phone (Closed)")
  }

  private func files(age: TimeInterval = 0, entries: [AutoEQCatalogEntry]? = nil)
    -> ProfileFilesStub
  {
    let result = ProfileFilesStub()
    result.cachedCatalog = CachedAutoEQCatalog(
      entries: entries ?? [entry], modifiedAt: now.addingTimeInterval(-age))
    return result
  }

  private func repository(
    cache: AutoEQProfileCache = AutoEQProfileCache(), files: ProfileFilesStub,
    http: ProfileHTTPStub = ProfileHTTPStub()
  ) -> AutoEQProfileRepository {
    AutoEQProfileRepository(
      cache: cache, files: files, transport: http, now: { now }, makeImportedID: { "import-uuid" })
  }

  @Test("Model identifiers preserve punctuation and do not depend on other entries")
  func collidingNamesResolveIndependently() async throws {
    let parsed = AutoEQCatalogParser.parseIndexMarkdown(
      """
      - [CCA CRA+](./source/CCA%20CRA%2B) by source
      - [CCA CRA](./source/CCA%20CRA) by source
      """)
    #expect(Set(parsed.map(\.id)).count == 2)
    let plusOnly = AutoEQCatalogParser.parseIndexMarkdown(
      "- [CCA CRA+](./source/CCA%20CRA%2B) by source")
    #expect(plusOnly.first?.id == "cca-cra%2B")
    #expect(plusOnly.first == parsed.first { $0.name == "CCA CRA+" })
    let files = files(entries: parsed)
    files.fetched["cca-cra"] = text
    let http = ProfileHTTPStub([ProfileHTTPResponse(data: Data(text.utf8), statusCode: 200)])
    let repo = repository(files: files, http: http)
    try await repo.loadCatalog()
    #expect(repo.catalog == parsed)
    #expect(repo.catalogEntry(for: "cca-cra")?.name == "CCA CRA")
    let plus = try #require(repo.catalog.first { $0.name == "CCA CRA+" })
    let original = try await repo.resolveProfile(for: "cca-cra")
    let alternate = try await repo.resolveProfile(for: plus.id)
    #expect(original.name == "CCA CRA" && alternate.name == "CCA CRA+")
    #expect(files.fetched.count == 2)
    #expect(await http.requestedURLs.map(\.lastPathComponent) == ["CCA CRA+ ParametricEQ.txt"])
    repo.releaseCatalog()
    try await repo.loadCatalog()
    #expect(repo.catalogEntry(for: plus.id) == plus)
  }

  @Test("Repository construction starts neither file nor HTTP work")
  func constructionIsInert() async {
    let files = files()
    let http = ProfileHTTPStub()
    _ = repository(files: files, http: http)
    #expect(files.reads == 0)
    #expect(await http.requestedURLs.isEmpty)
  }

  @Test("Catalog loading, parsing, and persistence run off the main actor")
  func catalogWorkLeavesMainActor() async throws {
    let files = ThreadRecordingProfileFiles()
    let http = ProfileHTTPStub([
      ProfileHTTPResponse(
        data: Data(
          """
          - [Unit Phone](./oratory1990/over-ear/Unit%20Phone) by oratory1990
          - [Unit Phone (Closed)](./crinacle/over-ear/Unit%20Phone%20(Closed)) by crinacle
          """.utf8),
        statusCode: 200)
    ])
    let repository = AutoEQProfileRepository(
      cache: AutoEQProfileCache(), files: files, transport: http, now: { now },
      makeImportedID: { "import-uuid" })
    try await repository.loadCatalog()
    #expect(repository.catalogState == .ready)
    #expect(repository.catalog.count == 2)
    #expect(
      repository.search(query: "Unit Phone").entries.map(\.id) == [
        "unit-phone", "unit-phone-%28closed%29",
      ])
    #expect(files.catalogWrites == 1)
    #expect(!files.catalogAccessWasOnMainThread)
    #expect(await http.requestedURLs.count == 1)
  }

  @Test("Selected local profile restoration stays synchronous on the main actor")
  func localRestorationStaysOnMainActor() throws {
    let files = ThreadRecordingProfileFiles()
    files.imported = [ImportedProfileText(id: "local", name: "Local", text: text)]
    let repository = AutoEQProfileRepository(
      cache: AutoEQProfileCache(), files: files, transport: ProfileHTTPStub(), now: { now })
    // No await: startup restoration is a synchronous, main-actor operation by contract.
    let loaded = try repository.loadLocalProfiles()
    #expect(loaded == ["local"])
    #expect(repository.profile(for: "local") != nil)
    #expect(files.importAccessWasOnMainThread)
  }

  @Test("A shared memory profile is resolved without file or HTTP fallback")
  func memoryIsTheSingleLoadedProfileStore() async throws {
    let profile = AutoEQProfile(
      id: "memory", name: "Loaded", source: .imported, preampDB: 0,
      filters: [AutoEQFilter(type: .peaking, frequency: 100, gainDB: 1, q: 1)])
    let cache = AutoEQProfileCache(profiles: [profile])
    let files = files()
    let http = ProfileHTTPStub()
    let repo = repository(cache: cache, files: files, http: http)
    #expect(try await repo.resolveProfile(for: "memory") == profile)
    #expect(files.reads == 0)
    #expect(await http.requestedURLs.isEmpty)
  }

  @Test("The exact seven-day cache boundary is fresh")
  func ttlBoundaryIsFresh() async throws {
    let files = files(age: 7 * 24 * 3600)
    let http = ProfileHTTPStub()
    let repo = repository(files: files, http: http)
    try await repo.loadCatalog()
    #expect(repo.catalog == [entry])
    #expect(repo.catalogState == .ready)
    #expect(await http.requestedURLs.isEmpty)
  }

  @Test("Stale refresh failure retains good entries and explicitly reports failure")
  func staleFailureRetainsCatalog() async {
    let files = files(age: 7 * 24 * 3600 + 1)
    let http = ProfileHTTPStub([ProfileHTTPResponse(data: Data(), statusCode: 503)])
    let repo = repository(files: files, http: http)
    await #expect(throws: ProfileRepositoryError.httpStatus(503)) { try await repo.loadCatalog() }
    #expect(repo.catalog == [entry])
    #expect(repo.catalogState == .failed)
    #expect(repo.catalogError != nil)
    #expect(files.catalogWrites == 0)
  }

  @Test("Disk profile cache loads offline into the same injected memory cache")
  func fetchedDiskCacheIsOffline() async throws {
    let files = files()
    files.fetched[entry.id] = text
    let cache = AutoEQProfileCache()
    let http = ProfileHTTPStub()
    let repo = repository(cache: cache, files: files, http: http)
    try await repo.loadCatalog()
    let profile = try await repo.resolveProfile(for: entry.id)
    #expect(profile.measuredBy == entry.measuredBy)
    #expect(profile.optimizedSampleRate == 48000)
    #expect(cache.profile(for: entry.id) == profile)
    #expect(await http.requestedURLs.isEmpty)
  }

  @Test("A fetched profile uses the fixed source and persists before becoming available")
  func fixedSourceAndPersistedFetch() async throws {
    let files = files()
    let cache = AutoEQProfileCache()
    let http = ProfileHTTPStub([ProfileHTTPResponse(data: Data(text.utf8), statusCode: 200)])
    let repo = repository(cache: cache, files: files, http: http)
    try await repo.loadCatalog()
    let profile = try await repo.resolveProfile(for: entry.id)
    let urls = await http.requestedURLs
    #expect(urls.count == 1)
    #expect(urls.first?.host == "raw.githubusercontent.com")
    #expect(
      urls.first?.path
        == "/jaakkopasanen/AutoEq/master/results/oratory1990/over-ear/Unit Phone (Closed)/Unit Phone (Closed) ParametricEQ.txt"
    )
    #expect(urls.first?.query == nil)
    #expect(urls.first?.fragment == nil)
    #expect(files.fetched[entry.id] == text)
    #expect(cache.profile(for: entry.id) == profile)
  }

  @Test(
    "HTTP, encoding and parse failures never populate a success cache",
    arguments: [
      (404, Data(), ProfileRepositoryError.httpStatus(404)),
      (200, Data([0xFF]), .invalidUTF8),
      (200, Data("Filter 1: OFF PK Fc 100 Hz Gain 2 dB Q 1".utf8), .noValidFilters),
    ])
  func invalidFetchIsNotSuccess(status: Int, body: Data, expected: ProfileRepositoryError)
    async throws
  {
    let files = files()
    let cache = AutoEQProfileCache()
    let http = ProfileHTTPStub([ProfileHTTPResponse(data: body, statusCode: status)])
    let repo = repository(cache: cache, files: files, http: http)
    try await repo.loadCatalog()
    await #expect(throws: expected) { try await repo.resolveProfile(for: entry.id) }
    #expect(cache.profile(for: entry.id) == nil)
    #expect(files.fetched.isEmpty)
  }

  @Test("Failed profile persistence cannot publish a memory-only success")
  func fetchedWriteFailureKeepsCacheAbsent() async throws {
    let files = files()
    files.failure = .writeFetched
    let cache = AutoEQProfileCache()
    let http = ProfileHTTPStub([ProfileHTTPResponse(data: Data(text.utf8), statusCode: 200)])
    let repo = repository(cache: cache, files: files, http: http)
    try await repo.loadCatalog()
    await #expect(throws: ProfileTestFailure.io) { try await repo.resolveProfile(for: entry.id) }
    #expect(cache.profile(for: entry.id) == nil)
    #expect(files.fetched.isEmpty)
  }

  @Test(
    "Unsafe catalog paths are rejected before making a request",
    arguments: [
      "/outside", "../outside", "oratory1990/../outside", "https://other.example/path", "a//b",
    ])
  func unsafePathNeverRequests(path: String) async throws {
    let bad = AutoEQCatalogEntry(
      id: "safe-id", name: "Bad", measuredBy: "source", relativePath: path)
    let files = files(entries: [bad])
    let http = ProfileHTTPStub()
    let repo = repository(files: files, http: http)
    try await repo.loadCatalog()
    await #expect(throws: ProfileRepositoryError.invalidRelativePath(path)) {
      try await repo.resolveProfile(for: bad.id)
    }
    #expect(await http.requestedURLs.isEmpty)
  }

  @Test("Import/delete failures keep the last committed cache and disk view")
  func importAndDeleteCommitOrder() throws {
    let files = files()
    let cache = AutoEQProfileCache()
    let repo = repository(cache: cache, files: files)
    let url = URL(fileURLWithPath: "/explicitly-selected-unit-input.txt")
    let imported = try repo.importProfile(from: url, name: "Imported Unit")
    #expect(imported.id == "import-uuid")
    #expect(cache.profile(for: imported.id) == imported)
    #expect(files.imported.first?.text == text)
    files.failure = .removeImport
    #expect(throws: ProfileTestFailure.io) { try repo.deleteImportedProfile(id: imported.id) }
    #expect(cache.profile(for: imported.id) == imported)
    #expect(files.imported.count == 1)
    files.failure = nil
    try repo.deleteImportedProfile(id: imported.id)
    #expect(cache.profile(for: imported.id) == nil)
    #expect(files.imported.isEmpty)
  }

  @Test("Failed import never appears as a usable cached or searchable profile")
  func importWriteFailureIsNotSuccess() {
    let files = files()
    files.failure = .writeImport
    let cache = AutoEQProfileCache()
    let repo = repository(cache: cache, files: files)
    #expect(throws: ProfileTestFailure.io) {
      try repo.importProfile(
        from: URL(fileURLWithPath: "/explicit-unit.txt"), name: "Failed Import")
    }
    #expect(cache.profile(for: "import-uuid") == nil)
    #expect(repo.search(query: "Failed").entries.isEmpty)
    #expect(files.imported.isEmpty)
  }

  @Test(
    "A damaged catalog is reported at offline startup and replaced on a successful refresh",
    arguments: ["{truncated", "[]"])
  func recoverDamagedCatalog(content: String) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = try ProfileFileStore(directory: directory)
    try files.writeCatalog([entry])
    let file = directory.appendingPathComponent("autoeq-models.json")
    try Data(content.utf8).write(to: file)
    let index =
      "- [Unit Phone (Closed)](./oratory1990/over-ear/Unit%20Phone%20(Closed)) by oratory1990"
    let http = ProfileHTTPStub([
      ProfileHTTPResponse(data: Data(), statusCode: 503),
      ProfileHTTPResponse(data: Data(index.utf8), statusCode: 200),
    ])
    let repo = AutoEQProfileRepository(cache: AutoEQProfileCache(), files: files, transport: http)
    #expect(throws: (any Error).self) { try repo.loadLocalProfiles(selectedProfileIDs: [entry.id]) }
    #expect(repo.catalogState == .failed)
    #expect(await http.requestedURLs.isEmpty)
    await #expect(throws: ProfileRepositoryError.httpStatus(503)) { try await repo.loadCatalog() }
    #expect(try Data(contentsOf: file) == Data(content.utf8))
    try await repo.loadCatalog()
    #expect(repo.catalogState == .ready && repo.catalogError == nil)
    #expect(repo.catalog == [entry])
    #expect(try files.readCatalog()?.entries == [entry])
  }

  @Test(
    "A corrupt fetched file is replaced only after a valid profile is available",
    arguments: [Data([0xff]), Data("no filters".utf8)])
  func recoverDamagedProfile(content: Data) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = try ProfileFileStore(directory: directory)
    try files.writeCatalog([entry])
    try files.writeFetchedText(text, id: entry.id)
    let file = directory.appendingPathComponent("AutoEQ/fetched").appendingPathComponent(entry.id)
      .appendingPathExtension("txt")
    try content.write(to: file)
    let http = ProfileHTTPStub([
      ProfileHTTPResponse(data: Data(), statusCode: 503),
      ProfileHTTPResponse(data: Data(text.utf8), statusCode: 200),
    ])
    let repo = AutoEQProfileRepository(cache: AutoEQProfileCache(), files: files, transport: http)
    #expect(throws: (any Error).self) { try repo.loadLocalProfiles(selectedProfileIDs: [entry.id]) }
    #expect(await http.requestedURLs.isEmpty)
    await #expect(throws: ProfileRepositoryError.httpStatus(503)) {
      try await repo.resolveProfile(for: entry.id)
    }
    #expect(repo.profile(for: entry.id) == nil)
    #expect(try Data(contentsOf: file) == content)
    let restored = try await repo.resolveProfile(for: entry.id)
    #expect(try files.readFetchedText(id: entry.id) == text)
    let restarted = AutoEQProfileRepository(
      cache: AutoEQProfileCache(), files: files, transport: http)
    try restarted.loadLocalProfiles(selectedProfileIDs: [entry.id])
    #expect(restarted.profile(for: entry.id) == restored)
    #expect(await http.requestedURLs.count == 2)
  }

  @Test("A downloaded profile I/O error is reported without contacting the server")
  func fetchedStorageErrorIsObservable() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = try ProfileFileStore(directory: directory)
    try files.writeCatalog([entry])
    try Data().write(to: directory.appendingPathComponent("AutoEQ"))
    let http = ProfileHTTPStub()
    let repo = AutoEQProfileRepository(cache: AutoEQProfileCache(), files: files, transport: http)
    try await repo.loadCatalog()
    await #expect(throws: CocoaError.self) { try await repo.resolveProfile(for: entry.id) }
    #expect(await http.requestedURLs.isEmpty)
  }

  @Test("Unreadable catalog is not silently replaced by a network fallback")
  func unreadableCacheIsObservable() async {
    let files = files()
    files.failure = .readCatalog
    let http = ProfileHTTPStub()
    let repo = repository(files: files, http: http)
    await #expect(throws: ProfileTestFailure.io) { try await repo.loadCatalog() }
    #expect(repo.catalogState == .failed)
    #expect(repo.catalogError != nil)
    #expect(await http.requestedURLs.isEmpty)
    #expect(files.catalogWrites == 0)
  }

  @Test("Favorites filter the candidate set before the unchanged search limit")
  func favoritesBeforeSearchLimit() async throws {
    let entries = (0...60).map {
      AutoEQCatalogEntry(
        id: "u\($0)", name: "Unit \($0)", measuredBy: "source", relativePath: "source/Unit \($0)")
    }
    let repo = repository(files: files(entries: entries))
    try await repo.loadCatalog()
    #expect(!repo.search(query: "Unit").entries.contains { $0.id == "u60" })
    #expect(repo.search(query: "Unit", eligibleIDs: ["u60"]).entries.map(\.id) == ["u60"])
    #expect(repo.entries(eligibleIDs: ["u60"]).map(\.id) == ["u60"])
    #expect(repo.search(query: "").entries.isEmpty)
  }

  @Test("Selected fetched disk cache is restored synchronously without awaiting HTTP")
  func selectedFetchedCacheIsLocalPreparation() async throws {
    let files = files()
    files.fetched[entry.id] = text
    let cache = AutoEQProfileCache()
    let http = ProfileHTTPStub()
    let repo = repository(cache: cache, files: files, http: http)
    let loadedIDs = try repo.loadLocalProfiles(selectedProfileIDs: [entry.id])
    #expect(loadedIDs.contains(entry.id))
    #expect(cache.profile(for: entry.id)?.name == entry.name)
    #expect(cache.profile(for: entry.id)?.measuredBy == entry.measuredBy)
    #expect(await http.requestedURLs.isEmpty)
  }

  @Test(
    "One bad import cannot hide another import or an offline device profile",
    arguments: [Data([0xff]), Data("no filters".utf8)])
  func independentImportRestoration(bad: Data) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = try ProfileFileStore(directory: directory)
    try files.writeCatalog([entry])
    try files.writeFetchedText(text, id: entry.id)
    try files.writeImportedProfile(text: text, name: "Healthy", id: "good")
    let badFile = directory.appendingPathComponent("AutoEQ/bad.txt")
    try bad.write(to: badFile)
    let http = ProfileHTTPStub()
    let repo = AutoEQProfileRepository(cache: AutoEQProfileCache(), files: files, transport: http)

    #expect(throws: (any Error).self) {
      try repo.loadLocalProfiles(selectedProfileIDs: [entry.id, "good"])
    }
    #expect(repo.profile(for: "bad") == nil)
    #expect(try Data(contentsOf: badFile) == bad)
    #expect(repo.profile(for: "good")?.source == .imported)
    #expect(repo.catalogEntry(for: "good")?.name == "Healthy")
    #expect(repo.profile(for: entry.id)?.source == .fetched)
    #expect(repo.catalogState == .ready && repo.catalogError == nil)
    #expect(await http.requestedURLs.isEmpty)
  }

  @Test("A corrupt downloaded profile cannot stop the next selected profile from loading")
  func independentFetchedRestoration() async throws {
    let bad = AutoEQCatalogEntry(
      id: "bad", name: "Bad", measuredBy: "unit", relativePath: "unit/Bad")
    let files = files(entries: [bad, entry])
    files.fetched = [bad.id: "No filters", entry.id: text]
    let http = ProfileHTTPStub()
    let repo = repository(files: files, http: http)
    #expect(throws: ProfileRepositoryError.noValidFilters) {
      try repo.loadLocalProfiles(selectedProfileIDs: [bad.id, entry.id])
    }
    #expect(repo.catalogState == .ready && repo.catalogError == nil)
    #expect(repo.profile(for: bad.id) == nil)
    #expect(repo.profile(for: entry.id)?.name == entry.name)
    #expect(await http.requestedURLs.isEmpty)
  }

  @Test("A bad selected profile does not reclassify a valid catalog as failed")
  func localProfileFailureIsNotCatalogFailure() async throws {
    let files = files()
    files.fetched[entry.id] = "No supported filters"
    let http = ProfileHTTPStub()
    let repo = repository(files: files, http: http)
    #expect(throws: ProfileRepositoryError.noValidFilters) {
      try repo.loadLocalProfiles(selectedProfileIDs: [entry.id])
    }
    #expect(repo.catalogState == .ready)
    #expect(repo.catalogError == nil)
    #expect(repo.catalog == [entry])
    #expect(await http.requestedURLs.isEmpty)
  }

  @Test("Removing the final local import invalidates observable profile reads")
  func finalLocalRemovalIsObservable() async throws {
    let files = files()
    files.imported = [ImportedProfileText(id: "local", name: "Local", text: text)]
    let repo = repository(files: files)
    try repo.loadLocalProfiles()
    #expect(repo.profile(for: "local") != nil)
    files.imported = []
    try await confirmation("The cached-profile read is invalidated", expectedCount: 1) { changed in
      withObservationTracking {
        _ = repo.profile(for: "local")
      } onChange: {
        changed()
      }
      try repo.loadLocalProfiles()
    }
    #expect(repo.profile(for: "local") == nil)
  }

  @Test(
    "catalogEntry(for:) resolves catalog and imported entries without building the search index")
  func catalogEntryLookupAvoidsBuildingSearchIndex() async throws {
    let other = AutoEQCatalogEntry(
      id: "other-phone", name: "Other Phone", measuredBy: "crinacle",
      relativePath: "crinacle/in-ear/Other Phone")
    let files = files(entries: [entry, other])
    let repo = repository(files: files)
    try await repo.loadCatalog()
    let url = URL(fileURLWithPath: "/explicitly-selected-unit-input.txt")
    let imported = try repo.importProfile(from: url, name: "Imported Unit")

    #expect(!repo.hasCachedSearchIndex)
    #expect(repo.catalogEntry(for: entry.id) == entry)
    #expect(repo.catalogEntry(for: other.id) == other)
    #expect(
      repo.catalogEntry(for: imported.id)
        == AutoEQCatalogEntry(
          id: imported.id, name: "Imported Unit", measuredBy: "Imported", relativePath: ""))
    #expect(repo.catalogEntry(for: "unknown-id") == nil)
    #expect(!repo.hasCachedSearchIndex)
  }

  @Test(
    "releaseSearchIndex() clears the cached index and subsequent search rebuilds it identically")
  func releaseSearchIndexClearsAndRebuildsIdentically() async throws {
    let entries = [
      entry,
      AutoEQCatalogEntry(
        id: "second-phone", name: "Second Phone", measuredBy: "crinacle",
        relativePath: "crinacle/in-ear/Second Phone"),
    ]
    let repo = repository(files: files(entries: entries))
    try await repo.loadCatalog()
    #expect(!repo.hasCachedSearchIndex)

    let before = repo.search(query: "Phone")
    #expect(repo.hasCachedSearchIndex)
    #expect(before.totalCount == 2)

    repo.releaseSearchIndex()
    #expect(!repo.hasCachedSearchIndex)

    let after = repo.search(query: "Phone")
    #expect(repo.hasCachedSearchIndex)
    #expect(after.totalCount == before.totalCount)
    #expect(after.entries == before.entries)
  }

  @Test("releaseCatalog() drops catalog metadata but keeps loaded values, imports, and diagnostics")
  func releaseCatalogPreservesLiveState() async throws {
    let files = files()
    files.fetched[entry.id] = text
    let cache = AutoEQProfileCache()
    let repo = repository(cache: cache, files: files)
    try await repo.loadCatalog()
    let fetched = try await repo.resolveProfile(for: entry.id)
    let imported = try repo.importProfile(
      from: URL(fileURLWithPath: "/explicitly-selected-unit-input.txt"), name: "Imported Unit")
    _ = repo.search(query: "Unit")
    #expect(repo.hasCachedSearchIndex)

    repo.releaseCatalog()
    #expect(repo.catalog.isEmpty)
    #expect(!repo.hasCachedSearchIndex)
    #expect(repo.catalogState == .idle)
    #expect(cache.profile(for: entry.id) == fetched)
    #expect(repo.profile(for: entry.id) == fetched)
    #expect(repo.profile(for: imported.id) == imported)
    #expect(repo.catalogEntry(for: imported.id) != nil)
    #expect(repo.parseDiagnostics[entry.id] != nil)

    // The released catalog reloads from the same disk cache, without a request.
    try await repo.loadCatalog()
    #expect(repo.catalogState == .ready)
    #expect(repo.catalog == [entry])
    #expect(repo.profile(for: entry.id) == fetched)
    #expect(repo.catalogEntry(for: imported.id) != nil)
  }

  @Test("measuredBy interning preserves exact AutoEQCatalogEntry equality")
  func measuredByInterningPreservesEquality() async throws {
    let longSourceA = String("Reference Audio Analyzer")
    let longSourceB = String("Reference Audio Analyzer".map { $0 })
    let first = AutoEQCatalogEntry(
      id: "first-phone", name: "First Phone", measuredBy: longSourceA,
      relativePath: "Reference Audio Analyzer/over-ear/First Phone")
    let second = AutoEQCatalogEntry(
      id: "second-phone", name: "Second Phone", measuredBy: longSourceB,
      relativePath: "Reference Audio Analyzer/over-ear/Second Phone")
    let repo = repository(files: files(entries: [first, second]))
    try await repo.loadCatalog()
    #expect(repo.catalog == [first, second])
    #expect(repo.catalogEntry(for: first.id) == first)
    #expect(repo.catalogEntry(for: second.id) == second)
  }

  @Test("Flat search index preserves fuzzy matching across incremental insert and remove")
  func flatSearchIndexInsertRemoveAndFuzzySearch() {
    let alpha = AutoEQCatalogEntry(
      id: "alpha", name: "Sennheiser HD 650", measuredBy: "oratory1990",
      relativePath: "oratory1990/over-ear/Sennheiser HD 650")
    let beta = AutoEQCatalogEntry(
      id: "beta", name: "Sony WH-1000XM5", measuredBy: "crinacle",
      relativePath: "crinacle/over-ear/Sony WH-1000XM5")
    let gamma = AutoEQCatalogEntry(
      id: "gamma", name: "Apple AirPods Max", measuredBy: "Rtings",
      relativePath: "Rtings/over-ear/Apple AirPods Max")
    let base = AutoEQSearchIndex(entries: [alpha, beta])
    let inserted = base.inserting(gamma)
    // Typo query exercises flat word slices and edit distance matching.
    #expect(inserted.search(query: "AirPodz").entries.map(\.id) == ["gamma"])
    #expect(inserted.search(query: "Sennhiser").entries.map(\.id) == ["alpha"])
    #expect(inserted.search(query: "1000XM4").entries.map(\.id) == ["beta"])
    let removed = inserted.removing(id: "gamma")
    #expect(removed.search(query: "AirPodz").entries.isEmpty)
    #expect(removed.search(query: "Sennhiser").entries.map(\.id) == ["alpha"])
    #expect(removed.search(query: "1000XM4").entries.map(\.id) == ["beta"])
  }
}

@Suite("AutoEQ profile memory cache")
@MainActor
struct AutoEQProfileCacheTests {
  @Test("Removing a profile invalidates only that cached ID and permits a later replacement")
  func removesOnlyTheSelectedProfile() {
    let first = AutoEQProfile(
      id: "first", name: "First", source: .imported, preampDB: -3, filters: [])
    let other = AutoEQProfile(
      id: "other", name: "Other", source: .bundled, preampDB: -5, filters: [])
    let cache = AutoEQProfileCache(profiles: [first, other])
    cache.remove(id: first.id)
    #expect(cache.profile(for: first.id) == nil)
    #expect(cache.profile(for: other.id) == other)
    cache.remove(id: "absent")
    #expect(cache.profile(for: other.id) == other)
    cache.store(first)
    #expect(cache.profile(for: first.id) == first)
  }
}
