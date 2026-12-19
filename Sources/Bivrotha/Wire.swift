import Foundation

// ---- batch-level defaults (EV-20) ----

private let mergedKeys = ["context", "subject", "provenance"]
private let wholeKeys = ["purposes", "consentRef"]

private func canon(_ v: Any?) -> Data? {
  guard let v else { return nil }
  return try? JSONSerialization.data(withJSONObject: [v], options: [.sortedKeys])
}

private func same(_ a: Any?, _ b: Any?) -> Bool {
  guard let x = canon(a), let y = canon(b) else { return false }
  return x == y
}

/// The body of one POST /v1/batch: `defaults` holds the fields identical across the whole batch
/// (a single event hoists nothing) plus one `sentAt`, the client clock at send time; `events` drop
/// the hoisted fields. `sentAt` lets the edge remove the clock skew from every `occurredAt`. The
/// long form (every field on every event) stays valid, so a queue written by an older SDK still sends.
public func toWireBatch(_ batch: [[String: Any]], sentAt: String) -> [String: Any] {
  var events = batch
  var defaults: [String: Any] = ["sentAt": sentAt]
  guard events.count >= 2 else { return ["events": events, "defaults": defaults] }

  for key in wholeKeys {
    guard let first = events[0][key], events.allSatisfy({ same($0[key], first) }) else { continue }
    defaults[key] = first
    for i in events.indices { events[i][key] = nil }
  }
  for key in mergedKeys {
    guard let first = events[0][key] as? [String: Any], events.allSatisfy({ $0[key] is [String: Any] }) else {
      continue
    }
    var shared: [String: Any] = [:]
    for (sub, value) in first {
      let everywhere = events.allSatisfy { e in
        guard let part = e[key] as? [String: Any], let x = part[sub] else { return false }
        return same(x, value)
      }
      if everywhere { shared[sub] = value }
    }
    if shared.isEmpty { continue }
    defaults[key] = shared
    for i in events.indices {
      var rest = events[i][key] as? [String: Any] ?? [:]
      for sub in shared.keys { rest[sub] = nil }
      if rest.isEmpty { events[i][key] = nil } else { events[i][key] = rest }
    }
  }
  return ["events": events, "defaults": defaults]
}

// ---- W3C trace context (DX-107) ----

/// The traceparent when it is valid W3C trace context (`00-<32 hex>-<16 hex>-<2 hex>`, lower case,
/// version not ff, trace and parent ids not all zero), else nil. The edge drops an invalid one, so
/// the SDK sends only values that pass the same check.
public func validTraceparent(_ value: String?) -> String? {
  guard let value else { return nil }
  let parts = value.split(separator: "-", omittingEmptySubsequences: false)
  guard parts.count == 4, parts[0].count == 2, parts[1].count == 32, parts[2].count == 16, parts[3].count == 2,
    parts[0] != "ff"
  else { return nil }
  for p in parts where !p.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) { return nil }
  if parts[1].allSatisfy({ $0 == "0" }) || parts[2].allSatisfy({ $0 == "0" }) { return nil }
  return value
}

// ---- deterministic event ids (EV-18) ----

// A plain SHA-1 keeps this free of platform crypto (CryptoKit is not on Linux).
private func sha1(_ data: [UInt8]) -> [UInt8] {
  var h: [UInt32] = [0x6745_2301, 0xEFCD_AB89, 0x98BA_DCFE, 0x1032_5476, 0xC3D2_E1F0]
  var msg = data
  msg.append(0x80)
  while msg.count % 64 != 56 { msg.append(0) }
  let bits = UInt64(data.count) * 8
  for shift in stride(from: 56, through: 0, by: -8) { msg.append(UInt8((bits >> UInt64(shift)) & 0xff)) }
  var w = [UInt32](repeating: 0, count: 80)
  for off in stride(from: 0, to: msg.count, by: 64) {
    for t in 0..<16 {
      let j = off + t * 4
      var x = UInt32(msg[j]) << 24
      x |= UInt32(msg[j + 1]) << 16
      x |= UInt32(msg[j + 2]) << 8
      x |= UInt32(msg[j + 3])
      w[t] = x
    }
    for t in 16..<80 {
      let x: UInt32 = w[t - 3] ^ w[t - 8] ^ w[t - 14] ^ w[t - 16]
      w[t] = (x << 1) | (x >> 31)
    }
    var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4]
    for t in 0..<80 {
      var f: UInt32 = 0
      var k: UInt32 = 0
      if t < 20 { f = (b & c) | (~b & d); k = 0x5A82_7999 }
      else if t < 40 { f = b ^ c ^ d; k = 0x6ED9_EBA1 }
      else if t < 60 { f = (b & c) | (b & d) | (c & d); k = 0x8F1B_BCDC }
      else { f = b ^ c ^ d; k = 0xCA62_C1D6 }
      let rot: UInt32 = (a << 5) | (a >> 27)
      let next: UInt32 = rot &+ f &+ e &+ k &+ w[t]
      e = d
      d = c
      c = (b << 30) | (b >> 2)
      b = a
      a = next
    }
    h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d; h[4] = h[4] &+ e
  }
  var out: [UInt8] = []
  for x in h { for shift in [24, 16, 8, 0] { out.append(UInt8((x >> UInt32(shift)) & 0xff)) } }
  return out
}

// RFC 4122 name-based UUID, version 5: SHA-1 of the namespace bytes followed by the name.
private func uuid5(_ namespace: [UInt8], _ name: String) -> [UInt8] {
  var id = Array(sha1(namespace + Array(name.utf8)).prefix(16))
  id[6] = (id[6] & 0x0f) | 0x50
  id[8] = (id[8] & 0x3f) | 0x80
  return id
}

private let dnsNamespace: [UInt8] = [
  0x6b, 0xa7, 0xb8, 0x10, 0x9d, 0xad, 0x11, 0xd1, 0x80, 0xb4, 0x00, 0xc0, 0x4f, 0xd4, 0x30, 0xc8,
]

/// A deterministic event id: a UUIDv5 whose namespace is UUIDv5(DNS namespace, `namespace`) and whose
/// name is `parts` joined with U+001F, as UTF-8. Use the ids of the fact itself as the parts
/// (`try eventIdFrom("orders", parts: ["shop-1", "o-1"])`), so every system that reports the fact
/// derives the same id (same value in every SDK). Parts must not contain U+001F.
public func eventIdFrom(_ namespace: String, parts: [String]) throws -> String {
  guard !namespace.isEmpty else { throw BivrothaError.invalid("eventIdFrom: namespace must be a non-empty string") }
  let b = uuid5(uuid5(dnsNamespace, namespace), parts.joined(separator: "\u{1f}"))
  let h = b.map { String(format: "%02x", $0) }.joined()
  let c = Array(h)
  return "\(String(c[0..<8]))-\(String(c[8..<12]))-\(String(c[12..<16]))-\(String(c[16..<20]))-\(String(c[20..<32]))"
}

/// `eventIdFrom("orders", "shop-1", "o-1")`: the variadic form of `eventIdFrom(_:parts:)`.
public func eventIdFrom(_ namespace: String, _ parts: String...) throws -> String {
  try eventIdFrom(namespace, parts: parts)
}
