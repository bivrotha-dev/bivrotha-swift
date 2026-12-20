import Foundation

public enum UnitsError: Error, Equatable { case unit(String), amount(String) }

/// A value in a unit that is not an ISO 4217 currency (EV-54): points, credits, tokens. The amount
/// is a decimal string the edge rounds half to even to the decimals the org registered for the unit
/// (`PUT /events/units`, warning `money_rounded`); an unregistered code is kept and warned
/// `units:unregistered`. A unit is never converted to a currency.
/// `await bv.track("purchase", ["gmv": try Units(12.1234567, unit: "usdc").json])`
public struct Units: Equatable {
  public let amount: String
  public let unit: String

  /// A number is written as its shortest decimal string, never in exponent form.
  public init(_ amount: Double, unit: String) throws {
    guard amount.isFinite else { throw UnitsError.amount(String(amount)) }
    self.amount = Units.plain(amount)
    self.unit = try Units.code(unit)
  }

  public init(_ amount: Int, unit: String) throws {
    self.amount = String(amount)
    self.unit = try Units.code(unit)
  }

  /// A string is kept as written; it must be a decimal ("12.1234567").
  public init(_ amount: String, unit: String) throws {
    let a = amount.trimmingCharacters(in: .whitespaces)
    guard a.range(of: #"^-?[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil else {
      throw UnitsError.amount(amount)
    }
    self.amount = a
    self.unit = try Units.code(unit)
  }

  /// 2 to 12 letters, digits or `_`, starting with a letter; upper-cased.
  static func code(_ s: String) throws -> String {
    let c = s.trimmingCharacters(in: .whitespaces).uppercased()
    guard c.range(of: "^[A-Z][A-Z0-9_]{1,11}$", options: .regularExpression) != nil else {
      throw UnitsError.unit(s)
    }
    return c
  }

  /// The shortest round-trip text of `x` with an exponent written out ("1e-07" is "0.0000001").
  static func plain(_ x: Double) -> String {
    var s = "\(x)"
    if let e = s.firstIndex(where: { $0 == "e" || $0 == "E" }) {
      let mantissa = String(s[..<e])
      let exp = Int(s[s.index(after: e)...].replacingOccurrences(of: "+", with: "")) ?? 0
      let neg = mantissa.hasPrefix("-")
      let parts = mantissa.replacingOccurrences(of: "-", with: "").split(
        separator: ".", omittingEmptySubsequences: false)
      let whole = String(parts[0])
      let frac = parts.count > 1 ? String(parts[1]) : ""
      let digits = whole + frac
      let point = whole.count + exp
      if point <= 0 {
        s = "0." + String(repeating: "0", count: -point) + digits
      } else if point >= digits.count {
        s = digits + String(repeating: "0", count: point - digits.count)
      } else {
        let i = digits.index(digits.startIndex, offsetBy: point)
        s = String(digits[..<i]) + "." + String(digits[i...])
      }
      if neg { s = "-" + s }
    }
    if s.contains(".") {
      while s.hasSuffix("0") { s.removeLast() }
      if s.hasSuffix(".") { s.removeLast() }
    }
    return s == "-0" ? "0" : s
  }

  /// The attribute value to send.
  public var json: JSONValue { .object(["amount": .string(amount), "unit": .string(unit)]) }
}
