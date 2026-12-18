import XCTest
@testable import Bivrotha

final class MoneyTests: XCTestCase {
  func testRoundsToTheMinorUnit() throws {
    XCTAssertEqual(try Money(12.3, currency: "eur"), try Money("12.30", currency: "EUR"))
    XCTAssertEqual(try Money(1500, currency: "JPY").amount, "1500")
    XCTAssertEqual(
      try Money(-1.5, currency: "KWD").json,
      .object(["amount": .string("-1.500"), "currency": .string("KWD")]))
  }

  func testRejects() {
    XCTAssertThrowsError(try Money("ten", currency: "USD"))
    XCTAssertThrowsError(try Money(1, currency: "dollars"))
    XCTAssertThrowsError(try Money(Double.nan, currency: "USD"))
  }
}
