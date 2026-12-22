import XCTest

@testable import Bivrotha

/// The vectors of sdk/conformance.d/dx-sdk-helpers.json `identifierHelpers`.
final class IdentifiersTests: XCTestCase {
  func testConformance() throws {
    let cases = try Fixtures.section("identifierHelpers")["cases"] as! [[String: Any]]
    XCTAssertFalse(cases.isEmpty)
    for c in cases {
      let input = c["input"]!
      let code = c["defaultCallingCode"] as? String
      let got: Any
      switch c["fn"] as! String {
      case "normalizeEmail": got = Identifiers.normalizeEmail(input as! String) as Any? ?? NSNull()
      case "normalizePhone": got = Identifiers.normalizePhone(input as! String, defaultCallingCode: code) as Any? ?? NSNull()
      case "hashIdentifier":
        got = Identifiers.hashIdentifier(c["kind"] as! String, input as! String, defaultCallingCode: code) as Any? ?? NSNull()
      default: got = Identifiers.scrubPII(input, allow: c["allow"] as? [String] ?? [], deny: c["deny"] as? [String] ?? [])
      }
      XCTAssertTrue((got as AnyObject).isEqual(c["expect"]!), "\(c["name"]!): got \(got)")
    }
  }
}
