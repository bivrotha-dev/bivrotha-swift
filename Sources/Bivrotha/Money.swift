import Foundation

public enum MoneyError: Error, Equatable { case currency(String), amount(String) }

/// The money type (EV-12) for `revenue` and prices: a decimal string amount and an ISO 4217
/// currency. Negative amounts are refunds.
/// `await bv.track("purchase", ["revenue": try Money(12.3, currency: "eur").json])`
public struct Money: Equatable {
  public let amount: String
  public let currency: String

  static let zero: Set<String> = [
    "BIF", "CLP", "DJF", "GNF", "JPY", "KMF", "KRW", "MGA", "PYG", "RWF", "UGX", "VND", "VUV",
    "XAF", "XOF", "XPF",
  ]
  static let three: Set<String> = ["BHD", "JOD", "KWD", "OMR", "TND"]

  /// A number is rounded to the currency's minor unit.
  public init(_ amount: Double, currency: String) throws {
    let c = try Money.code(currency)
    guard amount.isFinite else { throw MoneyError.amount(String(amount)) }
    let digits = Money.zero.contains(c) ? 0 : Money.three.contains(c) ? 3 : 2
    self.amount = String(format: "%.\(digits)f", amount)
    self.currency = c
  }

  /// A string must already be a decimal ("12.30").
  public init(_ amount: String, currency: String) throws {
    let a = amount.trimmingCharacters(in: .whitespaces)
    guard a.range(of: #"^-?[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil else {
      throw MoneyError.amount(amount)
    }
    self.amount = a
    self.currency = try Money.code(currency)
  }

  static func code(_ s: String) throws -> String {
    let c = s.trimmingCharacters(in: .whitespaces).uppercased()
    guard c.range(of: "^[A-Z]{3}$", options: .regularExpression) != nil else {
      throw MoneyError.currency(s)
    }
    return c
  }

  /// The attribute value to send.
  public var json: JSONValue { .object(["amount": .string(amount), "currency": .string(currency)]) }
}
