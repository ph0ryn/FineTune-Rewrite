import FineTuneDomain
import Testing

@Suite("Domain: AppVersion parsing and ordering")
struct AppVersionTests {
  @Test("Release tags with an optional leading v parse into clean display strings")
  func parsing() {
    #expect(AppVersion("v0.1.0")?.displayString == "0.1.0")
    #expect(AppVersion("V0.1.0")?.displayString == "0.1.0")
    #expect(AppVersion("0.1.0")?.displayString == "0.1.0")
    #expect(AppVersion("0.1")?.displayString == "0.1")
    #expect(AppVersion("1")?.displayString == "1")
    #expect(AppVersion("v0.1.10")?.displayString == "0.1.10")
  }

  @Test("Versions compare numerically per segment, not lexically")
  func comparison() {
    #expect(AppVersion("0.1.9")! < AppVersion("0.1.10")!)
    #expect(AppVersion("0.1.0")! == AppVersion("0.1")!)
    #expect(AppVersion("1.2.3")! < AppVersion("1.3.0")!)
    #expect(AppVersion("2.0.0")! > AppVersion("1.99.99")!)
    #expect(AppVersion("v1.0.0")! == AppVersion("1.0.0")!)
    #expect(AppVersion("0.0.1")! < AppVersion("0.1.0")!)
  }

  @Test("Equal versions hash identically and stay stable in sets")
  func equalityAndHashing() {
    let versions: Set = [AppVersion("0.1.0")!, AppVersion("v0.1.0")!, AppVersion("0.1")!]
    #expect(versions.count == 1)
    #expect(AppVersion("0.1.0")! != AppVersion("0.1.1")!)
  }

  @Test("Empty, non-numeric, and malformed strings are rejected without a fallback")
  func invalidInputs() {
    for raw in [
      "", "v", "V", ".", "v.", "0.1.x", "0..1", "0.1.", "0.1.0-beta", "-1.0", "0.-1",
      "abc", "0.1.0 ", " 0.1.0", "latest", "999999999999999999999999.0",
    ] {
      #expect(AppVersion(raw) == nil, "Expected \(raw) to be rejected")
    }
  }
}
