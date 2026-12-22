import CryptoKit
import Foundation

/// Identifier helpers (shared vectors: sdk/conformance.d/dx-sdk-helpers.json, run by every SDK).
public enum Identifiers {
  // A key is secret by its whole segments (camelCase, _, -, .), never by a substring: max_tokens, token_count,
  // tokenizer and passwordless_enabled are not.
  private static let words: Set<String> = ["password", "passwd", "pwd", "passphrase", "secret", "ssn", "cvv", "cvc", "authorization"]
  private static let joined: Set<String> = [
    "apikey", "accesskey", "privatekey", "secretkey", "cardnumber", "cardnum", "accesstoken", "refreshtoken", "idtoken",
    "authtoken", "apitoken", "bearertoken", "sessiontoken", "csrftoken",
  ]

  private static func secretKey(_ key: String) -> Bool {
    let spaced = key.replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1 $2", options: .regularExpression)
    let seg = spaced.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.map { $0.lowercased() }
    if seg == ["token"] { return true }
    return seg.enumerated().contains { i, w in words.contains(w) || joined.contains(w) || (i > 0 && joined.contains(seg[i - 1] + w)) }
  }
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

  /// A copy (dictionaries, arrays and strings) with secret keys set to "[redacted]" and email addresses in text to "[email]".
  /// `allow` and `deny` are key names (any case, exact) that are never or always redacted; deny wins.
  public static func scrubPII(_ value: Any, allow: [String] = [], deny: [String] = []) -> Any {
    let a = Set(allow.map { $0.lowercased() })
    let d = Set(deny.map { $0.lowercased() })
    switch value {
    case let s as String:
      return emailInText.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "[email]")
    case let arr as [Any]:
      return arr.map { scrubPII($0, allow: allow, deny: deny) }
    case let dict as [String: Any]:
      return dict.reduce(into: [String: Any]()) { out, kv in
        let l = kv.key.lowercased()
        out[kv.key] = d.contains(l) || (!a.contains(l) && secretKey(kv.key)) ? "[redacted]" : scrubPII(kv.value, allow: allow, deny: deny)
      }
    default:
      return value
    }
  }
}
