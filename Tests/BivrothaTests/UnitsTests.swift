import XCTest
@testable import Bivrotha

/// EV-54: the vectors of sdk/conformance.d/f-p21.json `unitsHelper`, which every SDK's units() reproduces.
final class UnitsTests: XCTestCase {
  func testNumbersAreWrittenAsShortestDecimals() throws {
    XCTAssertEqual(try Units(12.5, unit: "usdc"), try Units("12.5", unit: "USDC"))
    XCTAssertEqual(try Units(1e-7, unit: "PTS").amount, "0.0000001")
    XCTAssertEqual(try Units(12.0, unit: "pts").amount, "12")
    XCTAssertEqual(try Units(-3, unit: "pts").amount, "-3")
    XCTAssertEqual(try Units(1.5e20, unit: "pts").amount, "150000000000000000000")
  }

  func testStringsAreKeptAsWritten() throws {
    XCTAssertEqual(try Units("12.1234567", unit: "usdc").amount, "12.1234567")
    XCTAssertEqual(try Units("-3", unit: "pts").amount, "-3")
    XCTAssertEqual(try Units("1", unit: "gold_2").unit, "GOLD_2")
    XCTAssertEqual(
      try Units("1", unit: "pts").json,
      .object(["amount": .string("1"), "unit": .string("PTS")]))
  }

  func testRejects() {
    XCTAssertThrowsError(try Units("1", unit: "1abc"))
    XCTAssertThrowsError(try Units("1", unit: "x"))
    XCTAssertThrowsError(try Units("1", unit: "ABCDEFGHIJKLM"))
    XCTAssertThrowsError(try Units("ten", unit: "PTS"))
    XCTAssertThrowsError(try Units(Double.nan, unit: "PTS"))
  }
}
