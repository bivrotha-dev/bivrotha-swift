import Foundation

public enum ConsentStatus: String { case granted, denied, unknown }

/// Zero-dependency mobile client. Consent starts `.unknown`: events wait in memory only,
/// nothing touches disk or network. `.denied` drops events; `.granted` persists the queue
/// to a file and sends batches. Feed the ATT / Play consent result into `setConsent`.
public final class Bivrotha {
  public static let sdkVersion = "0.2.0"
  public typealias Transport = (URLRequest) async throws -> HTTPURLResponse
  /// Reads a response body (flags, features, recommendations). Defaults to URLSession.
  public typealias Fetcher = (URLRequest) async throws -> (Data, HTTPURLResponse)

  struct Wire: Codable {
    var eventId: String
    var eventName: String
    var schemaVersion = 1
    var occurredAt: String
    var subject: [String: String]
    // the edge rejects events without a purpose; events only leave after analytics consent
    var purposes = ["PURPOSE_ANALYTICS"]
    // context is a closed proto message on the edge (locale, timezone, ...): unknown keys reject the event
    var context: [String: String]
    var attributes: [String: JSONValue]
    var provenance = ["sdk": "bivrotha-swift", "sdkVersion": Bivrotha.sdkVersion]
  }

  private let propertyKey: String
  private let endpoint: String
  private let dir: URL
  private let batchSize: Int
  private let maxQueue: Int
  private let transport: Transport
  private let fetcher: Fetcher
  private let lock = NSLock()
  private var status = ConsentStatus.unknown
  private var personalizationOn = false
  private var mem: [Wire] = []
  private var anon = uuidv7()
  private var accountId: String?
  private var screenName: String?
  private var flagDoc: [String: Flag]?
  private var exposed = Set<String>()

  public init(
    propertyKey: String, directory: URL, endpoint: String = "https://edge.bivrotha.com",
    batchSize: Int = 20, maxQueue: Int = 500, transport: Transport? = nil, fetcher: Fetcher? = nil
  ) {
    self.propertyKey = propertyKey
    self.endpoint = endpoint.hasSuffix("/") ? String(endpoint.dropLast()) : endpoint
    self.dir = directory
    self.batchSize = batchSize
    self.maxQueue = maxQueue
    self.transport = transport ?? { req in
      let (_, r) = try await URLSession.shared.data(for: req)
      return r as! HTTPURLResponse
    }
    self.fetcher = fetcher ?? { req in
      let (d, r) = try await URLSession.shared.data(for: req)
      return (d, r as! HTTPURLResponse)
    }
  }

  private var queueFile: URL { dir.appendingPathComponent("bvr_q.json") }
  private var idFile: URL { dir.appendingPathComponent("bvr_aid") }
  private var pzFile: URL { dir.appendingPathComponent("bvr_pz") }

  public var consent: ConsentStatus { lock.withLock { status } }
  public var personalization: Bool { lock.withLock { personalizationOn } }
  /// The id the edge knows this user by: the account id once identified, else the anonymous id.
  public var subjectId: String { lock.withLock { accountId ?? anon } }

  public func setConsent(_ s: ConsentStatus) async {
    let was: ConsentStatus = lock.withLock { let w = status; status = s; return w }
    if s == .granted && was != .granted {
      try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      if let saved = try? String(contentsOf: idFile) { lock.withLock { anon = saved } }
      else { try? lock.withLock { anon }.write(to: idFile, atomically: true, encoding: .utf8) }
      if FileManager.default.fileExists(atPath: pzFile.path) { lock.withLock { personalizationOn = true } }
      let pending: [Wire] = lock.withLock { let m = mem; mem = []; return m }
      save(load() + pending)
      await flush()
    } else if s != .granted && was == .granted {
      lock.withLock { mem = []; personalizationOn = false; flagDoc = nil }
      try? FileManager.default.removeItem(at: queueFile)
      try? FileManager.default.removeItem(at: idFile)
      try? FileManager.default.removeItem(at: pzFile)
      // revoke notice carries no profile data and is never stored
      _ = try? await post([make("consent.revoke", [:])])
    }
    if s == .denied { lock.withLock { mem = [] } }
  }

  /// Grants or withdraws the personalization purpose (flags, features, recommendations).
  public func setPersonalization(_ on: Bool) {
    let granted: Bool = lock.withLock { personalizationOn = on; if !on { flagDoc = nil }; return status == .granted }
    guard granted else { return }
    if on {
      try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      try? Data("1".utf8).write(to: pzFile, options: .atomic)
    } else { try? FileManager.default.removeItem(at: pzFile) }
  }

  /// Records a screen view (attributes.screen, plus the previous screen as attributes.from).
  public func screen(_ name: String, _ attrs: [String: JSONValue] = [:]) async {
    let from: String? = lock.withLock { let f = screenName; screenName = name; return f }
    var a = attrs
    a["screen"] = .string(name)
    if let from { a["from"] = .string(from) }
    await track("screen_view", a)
  }

  /// Records the APNs device token (hex) so journeys can reach this install; sent only after consent.
  public func setPushToken(_ token: String, provider: String = "apns") async {
    await track("$push_token", ["provider": .string(provider), "token": .string(token)])
  }

  /// Tracks `deep_link_opened` with utm_* attribution; the rest of the query is never sent.
  public func openURL(_ url: URL) async {
    await track("deep_link_opened", Bivrotha.attribution(from: url))
  }

  static let campaignKeys: Set<String> = ["utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content"]

  public static func attribution(from url: URL) -> [String: JSONValue] {
    guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false), c.scheme != nil else { return [:] }
    let items = c.queryItems ?? []
    c.query = nil
    c.fragment = nil
    var out: [String: JSONValue] = ["link": .string(c.string ?? "")]
    for i in items {
      let k = i.name.lowercased()
      if campaignKeys.contains(k), let v = i.value, !v.isEmpty { out[k] = .string(v) }
    }
    return out
  }

  public func track(_ name: String, _ attrs: [String: JSONValue] = [:]) async {
    let (st, e) = lock.withLock { (status, make(name, attrs)) }
    switch st {
    case .denied: return
    case .unknown: lock.withLock { mem = Array((mem + [e]).suffix(maxQueue)) }
    case .granted:
      let q = Array((load() + [e]).suffix(maxQueue))
      save(q)
      if q.count >= batchSize { await flush() }
    }
  }

  public func identify(_ id: String) async {
    lock.withLock { accountId = id }
    await track("identify")
  }

  public func reset() {
    lock.withLock { accountId = nil; anon = uuidv7(); mem = []; flagDoc = nil; exposed = [] }
    try? FileManager.default.removeItem(at: queueFile)
    if consent == .granted { try? lock.withLock { anon }.write(to: idFile, atomically: true, encoding: .utf8) }
  }

  /// At-least-once: a batch leaves the disk queue only after a 2xx or a permanent 4xx.
  public func flush() async {
    guard consent == .granted else { return }
    while true {
      let q = load()
      if q.isEmpty { return }
      let batch = Array(q.prefix(batchSize))
      guard let res = try? await post(batch) else { return }
      let permanent = (400..<500).contains(res.statusCode) && res.statusCode != 408 && res.statusCode != 429
      if !(200..<300).contains(res.statusCode) && !permanent { return }
      save(Array(load().dropFirst(batch.count)))
    }
  }

  private var canPersonalize: Bool { lock.withLock { status == .granted && personalizationOn } }

  /// Variant for `key`, evaluated locally; fails closed to `fallback` without personalization consent.
  public func variant(_ key: String, segments: [String] = [], fallback: String = "control") async -> String {
    guard canPersonalize else { return fallback }
    var doc = lock.withLock { flagDoc }
    if doc == nil {
      guard let res = try? await get("/v1/flags", [URLQueryItem(name: "k", value: propertyKey)]),
        (200..<300).contains(res.1.statusCode),
        let parsed = try? JSONDecoder().decode(FlagDoc.self, from: res.0)
      else { return fallback } // a flag read must never crash the app
      doc = Dictionary(parsed.flags.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
      lock.withLock { flagDoc = doc }
    }
    guard let flag = doc?[key] else { return fallback }
    let d = Flags.evaluate(flag, subject: subjectId, segments: segments)
    guard d.exposure else { return flag.defaultVariant }
    let first: Bool = lock.withLock { exposed.insert(key).inserted }
    if first { await track("$exposure", ["flag": .string(key), "variant": .string(d.variant)]) }
    return d.variant
  }

  /// Re-reads the flag document on the next `variant` call.
  public func refreshFlags() { lock.withLock { flagDoc = nil } }

  /// Profile features matching any glob (e.g. "interest.*"); empty without personalization consent.
  public func features(_ patterns: [String]) async throws -> [String: Double] {
    guard canPersonalize else { return [:] }
    let sid = subjectId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? ""
    let (d, r) = try await get("/v1/profiles/\(sid)/features",
      [URLQueryItem(name: "k", value: propertyKey), URLQueryItem(name: "purpose", value: "personalization")])
    guard (200..<300).contains(r.statusCode) else { throw BivrothaError.status(r.statusCode) }
    struct F: Decodable { var key: String; var value: Double? }
    struct Body: Decodable { var features: [F]? }
    var out: [String: Double] = [:]
    // protojson omits zero-valued doubles
    for f in try JSONDecoder().decode(Body.self, from: d).features ?? []
    where patterns.contains(where: { Flags.globMatch($0, f.key) }) { out[f.key] = f.value ?? 0 }
    return out
  }

  /// The one recommend body (docs/recommendations.md). Without consent nothing is sent and the
  /// result is empty; with consent but no personalization the subject is left out, so the edge
  /// answers non-personally (trending, then popular).
  public func recommend(_ q: RecommendRequest) async throws -> Recommendations {
    let (ok, personal) = lock.withLock {
      (status == .granted, status == .granted && personalizationOn)
    }
    guard ok else { return Recommendations(recId: nil, strategy: nil, fallback: "no_consent", items: []) }
    var c = URLComponents(string: endpoint + "/v1/recommend")!
    c.queryItems = [URLQueryItem(name: "k", value: propertyKey)]
    var req = URLRequest(url: c.url!)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "content-type")
    req.httpBody = try JSONSerialization.data(withJSONObject: q.body(subject: personal ? subjectId : nil))
    let (d, r) = try await fetcher(req)
    guard (200..<300).contains(r.statusCode) else { throw BivrothaError.status(r.statusCode) }
    return try JSONDecoder().decode(Recommendations.self, from: d)
  }

  /// Re-ranks candidate item ids for this user (`candidateIds` mode of `recommend`).
  public func recommend(candidateIds: [String], limit: Int = 6) async throws -> [(id: String, score: Double)] {
    guard canPersonalize else { return [] }
    var q = RecommendRequest()
    q.candidateIds = candidateIds
    q.limit = limit
    return try await recommend(q).items.map { ($0.id, $0.score) }
  }

  private func get(_ path: String, _ q: [URLQueryItem]) async throws -> (Data, HTTPURLResponse) {
    var c = URLComponents(string: endpoint)!
    c.percentEncodedPath += path
    c.queryItems = q
    return try await fetcher(URLRequest(url: c.url!))
  }

  private func post(_ events: [Wire]) async throws -> HTTPURLResponse {
    var c = URLComponents(string: endpoint + "/v1/batch")!
    c.queryItems = [URLQueryItem(name: "k", value: propertyKey)]
    var req = URLRequest(url: c.url!)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "content-type")
    req.httpBody = try JSONEncoder().encode(["events": events])
    return try await transport(req)
  }

  private func load() -> [Wire] {
    guard let d = try? Data(contentsOf: queueFile) else { return [] }
    return (try? JSONDecoder().decode([Wire].self, from: d)) ?? []
  }

  private func save(_ q: [Wire]) {
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    if let d = try? JSONEncoder().encode(q) { try? d.write(to: queueFile, options: .atomic) }
  }

  // Caller holds no lock requirement: reads are of values only touched under `lock` by callers above.
  private func make(_ name: String, _ attrs: [String: JSONValue]) -> Wire {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var subject = ["propertyIdScoped": anon]
    if let a = accountId { subject["accountId"] = a }
    let now = Date()
    return Wire(
      eventId: uuidv7(now), eventName: name,
      occurredAt: f.string(from: now), subject: subject,
      context: ["locale": Locale.current.identifier, "timezone": TimeZone.current.identifier], attributes: attrs)
  }
}

public enum JSONValue: Codable, Equatable {
  case string(String), number(Double), bool(Bool), null

  public init(from decoder: Decoder) throws {
    let c = try decoder.singleValueContainer()
    if c.decodeNil() { self = .null }
    else if let b = try? c.decode(Bool.self) { self = .bool(b) }
    else if let n = try? c.decode(Double.self) { self = .number(n) }
    else { self = .string(try c.decode(String.self)) }
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.singleValueContainer()
    switch self {
    case .string(let s): try c.encode(s)
    case .number(let n): try c.encode(n)
    case .bool(let b): try c.encode(b)
    case .null: try c.encodeNil()
    }
  }
}

public enum BivrothaError: Error, Equatable { case status(Int) }

/// The one recommend body (docs/recommendations.md). Every field is optional.
public struct RecommendRequest {
  public var slot, catalog, strategy, itemId, segmentId, purpose: String?
  public var candidateIds, seenIds, fields: [String]?
  /// Sent as-is: see docs/recommendations.md section 6.
  public var filters, rules: [String: Any]?
  public var limit: Int?
  public init(slot: String? = nil, catalog: String? = nil, strategy: String? = nil, itemId: String? = nil,
              limit: Int? = nil) {
    self.slot = slot; self.catalog = catalog; self.strategy = strategy; self.itemId = itemId; self.limit = limit
  }

  func body(subject: String?) -> [String: Any] {
    var b: [String: Any] = [:]
    let pairs: [(String, Any?)] = [
      ("subject", subject), ("slot", slot), ("catalog", catalog), ("strategy", strategy), ("itemId", itemId),
      ("segmentId", segmentId), ("candidateIds", candidateIds), ("seenIds", seenIds), ("filters", filters),
      ("rules", rules), ("limit", limit), ("purpose", purpose), ("fields", fields),
    ]
    for (k, v) in pairs { if let v { b[k] = v } }
    return b
  }
}

/// The recommend response. Send `recId` with recommendation_shown / clicked / converted.
public struct Recommendations: Decodable {
  public var recId, strategy, fallback: String?
  public var items: [Item]

  public struct Reason: Decodable, Equatable {
    public var code, text, itemId: String?
  }
  public struct Item: Decodable {
    public var id: String
    public var score: Double
    public var reason: Reason?
    public var title, url, image, currency: String?
    public var price: Double?
    enum K: String, CodingKey { case id, itemId, score, reason, title, url, image, currency, price }
    public init(from d: Decoder) throws {
      let c = try d.container(keyedBy: K.self)
      id = try c.decodeIfPresent(String.self, forKey: .id) ?? c.decode(String.self, forKey: .itemId)
      score = try c.decodeIfPresent(Double.self, forKey: .score) ?? 0 // protojson omits zero doubles
      reason = try c.decodeIfPresent(Reason.self, forKey: .reason)
      title = try c.decodeIfPresent(String.self, forKey: .title)
      url = try c.decodeIfPresent(String.self, forKey: .url)
      image = try c.decodeIfPresent(String.self, forKey: .image)
      currency = try c.decodeIfPresent(String.self, forKey: .currency)
      price = try c.decodeIfPresent(Double.self, forKey: .price)
    }
  }

  public init(recId: String?, strategy: String?, fallback: String?, items: [Item]) {
    self.recId = recId; self.strategy = strategy; self.fallback = fallback; self.items = items
  }

  enum K: String, CodingKey { case recId, strategy, fallback, items }
  public init(from d: Decoder) throws {
    let c = try d.container(keyedBy: K.self)
    recId = try c.decodeIfPresent(String.self, forKey: .recId)
    strategy = try c.decodeIfPresent(String.self, forKey: .strategy)
    fallback = try c.decodeIfPresent(String.self, forKey: .fallback)
    items = try c.decodeIfPresent([Item].self, forKey: .items) ?? []
  }
}

/// UUIDv7: the edge rejects any other event id version.
public func uuidv7(_ now: Date = Date()) -> String {
  var b = [UInt8](repeating: 0, count: 16)
  for i in 0..<16 { b[i] = UInt8.random(in: 0...255) }
  var t = UInt64(max(0, (now.timeIntervalSince1970 * 1000).rounded()))
  for i in stride(from: 5, through: 0, by: -1) { b[i] = UInt8(t & 0xff); t >>= 8 }
  b[6] = (b[6] & 0x0f) | 0x70
  b[8] = (b[8] & 0x3f) | 0x80
  let h = b.map { String(format: "%02x", $0) }.joined()
  let c = Array(h)
  return "\(String(c[0..<8]))-\(String(c[8..<12]))-\(String(c[12..<16]))-\(String(c[16..<20]))-\(String(c[20..<32]))"
}

public struct Flag: Decodable, Equatable {
  public struct Variant: Decodable, Equatable { public var key: String; public var weight: Double }
  public var key: String
  public var enabled: Bool
  public var defaultVariant: String
  public var variants: [Variant]
  public var audience: String?
  public var rolloutPct: Double?

  enum CodingKeys: String, CodingKey {
    case key, enabled, variants, audience
    case defaultVariant = "default_variant"
    case rolloutPct = "rollout_pct"
  }

  public init(key: String, enabled: Bool, defaultVariant: String, variants: [Variant], audience: String? = nil, rolloutPct: Double? = nil) {
    self.key = key; self.enabled = enabled; self.defaultVariant = defaultVariant
    self.variants = variants; self.audience = audience; self.rolloutPct = rolloutPct
  }
}

struct FlagDoc: Decodable { var flags: [Flag] }

/// Local flag evaluation; mirrors engine/crates/experiment and the browser SDK bit for bit.
public enum Flags {
  /// FNV-1a 64 over salt, flag and subject, each followed by 0xff; top 53 bits as [0, 1).
  public static func bucket(_ salt: String, _ flag: String, _ subject: String) -> Double {
    var h: UInt64 = 0xcbf29ce484222325
    for p in [salt, flag, subject] {
      for b in Array(p.utf8) + [0xff] { h = (h ^ UInt64(b)) &* 0x100000001b3 }
    }
    return Double(h >> 11) / Double(UInt64(1) << 53)
  }

  public static func evaluate(_ f: Flag, subject: String, segments: [String] = []) -> (variant: String, exposure: Bool) {
    let def = (f.defaultVariant, false)
    let total = f.variants.reduce(0) { $0 + $1.weight }
    if !f.enabled || total == 0 || subject.isEmpty { return def }
    if let a = f.audience, !a.isEmpty, !segments.contains(a) { return def }
    let pct = min(100, max(0, f.rolloutPct ?? 100))
    if bucket("rollout", f.key, subject) * 100 >= pct { return def }
    var at = bucket("variant", f.key, subject) * total
    for v in f.variants {
      if at < v.weight { return (v.key, true) }
      at -= v.weight
    }
    return def
  }

  /// 'interest.*' style glob: '*' matches any run of characters.
  public static func globMatch(_ pattern: String, _ s: String) -> Bool {
    let parts = pattern.components(separatedBy: "*").map { NSRegularExpression.escapedPattern(for: $0) }
    return s.range(of: "^" + parts.joined(separator: ".*") + "$", options: .regularExpression) != nil
  }
}
