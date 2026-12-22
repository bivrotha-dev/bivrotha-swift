import CryptoKit
import Foundation

/// Identifier helpers (shared vectors: sdk/conformance.d/dx-sdk-helpers.json, run by every SDK).
public enum Identifiers {
  private static let sensitive = ["password", "passwd", "secret", "token", "ssn", "cvv", "cvc", "cardnumber", "authorization", "apikey"]
  private static let emailInText = try! NSRegularExpression(pattern: "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}")
  private static func matches(_ pattern: String, _ s: String) -> Bool {
    s.range(of: pattern, options: .regularExpression) != nil
  }

  /// Trimmed, lower-cased address; for gmail.com and googlemail.com also without dots and +tag. nil when it is not an address.
  public static func normalizeEmail(_ raw: String) -> String? {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard let at = s.firstIndex(of: "@"), at != s.startIndex, s.lastIndex(of: "@") == at,
      !s.contains(where: { $0.isWhitespace })
    else { return nil }
    var local = String(s[..<at])
    var domain = String(s[s.index(after: at)...])
    guard domain.contains("."), !domain.hasPrefix("."), !domain.hasSuffix(".") else { return nil }
    if domain == "gmail.com" || domain == "googlemail.com" {
      local = (local.split(separator: "+", omittingEmptySubsequences: false).first.map(String.init) ?? "").replacingOccurrences(of: ".", with: "")
      domain = "gmail.com"
      if local.isEmpty { return nil }
    }
    return "\(local)@\(domain)"
  }

  /// E.164 (+14155552671) or nil. A number without + or 00 needs `defaultCallingCode` (digits, e.g. "44"); its one leading 0 is dropped, except for code 1.
  public static func normalizePhone(_ raw: String, defaultCallingCode: String? = nil) -> String? {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard matches("^\\+?[0-9\\s().-]*$", s) else { return nil }
    var digits = s.filter { $0 >= "0" && $0 <= "9" }
    if s.hasPrefix("+") {
    } else if digits.hasPrefix("00") {
      digits = String(digits.dropFirst(2))
    } else if let cc = defaultCallingCode, matches("^[0-9]{1,3}$", cc) {
      digits = cc + (cc == "1" || !digits.hasPrefix("0") ? digits : String(digits.dropFirst()))
    } else {
      return nil
    }
    return matches("^[1-9][0-9]{7,14}$", digits) ? "+" + digits : nil
  }

  /// SHA-256 (lower-case hex) of the normalized email or phone ("email" or "phone"), the form ad platforms match on; nil when it does not normalize.
  public static func hashIdentifier(_ kind: String, _ raw: String, defaultCallingCode: String? = nil) -> String? {
    precondition(kind == "email" || kind == "phone", "kind is email or phone")
    guard let v = kind == "email" ? normalizeEmail(raw) : normalizePhone(raw, defaultCallingCode: defaultCallingCode) else { return nil }
    return SHA256.hash(data: Data(v.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  /// A copy (dictionaries, arrays and strings) with sensitive keys set to "[redacted]" and email addresses in text to "[email]".
  public static func scrubPII(_ value: Any) -> Any {
    switch value {
    case let s as String:
      return emailInText.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "[email]")
    case let a as [Any]:
      return a.map(scrubPII)
    case let d as [String: Any]:
      return d.reduce(into: [String: Any]()) { out, kv in
        let key = kv.key.lowercased().replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "")
        out[kv.key] = sensitive.contains(where: key.contains) ? "[redacted]" : scrubPII(kv.value)
      }
    default:
      return value
    }
  }
}
