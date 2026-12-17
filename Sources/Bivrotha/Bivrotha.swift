import Foundation

public enum ConsentStatus: String { case granted, denied, unknown }

/// Zero-dependency mobile client. Consent starts `.unknown`: events wait in memory only,
/// nothing touches disk or network. `.denied` drops events; `.granted` persists the queue
/// to a file and sends batches. Feed the ATT / Play consent result into `setConsent`.
public final class Bivrotha {
  public typealias Transport = (URLRequest) async throws -> HTTPURLResponse

  struct Wire: Codable {
    var eventId: String
    var eventName: String
    var schemaVersion = 1
    var occurredAt: String
    var subject: [String: String]
    var context: [String: String]
    var attributes: [String: JSONValue]
    var provenance = ["sdk": "bivrotha-swift", "sdkVersion": "0.1.0"]
  }

  private let propertyKey: String
  private let endpoint: String
  private let dir: URL
  private let batchSize: Int
  private let maxQueue: Int
  private let transport: Transport
  private let lock = NSLock()
  private var status = ConsentStatus.unknown
  private var mem: [Wire] = []
  private var anon = UUID().uuidString.lowercased()
  private var accountId: String?

  public init(
    propertyKey: String, directory: URL, endpoint: String = "https://edge.bivrotha.com",
    batchSize: Int = 20, maxQueue: Int = 500, transport: Transport? = nil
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
  }

  private var queueFile: URL { dir.appendingPathComponent("bvr_q.json") }
  private var idFile: URL { dir.appendingPathComponent("bvr_aid") }

  public var consent: ConsentStatus { lock.withLock { status } }

  public func setConsent(_ s: ConsentStatus) async {
    let was: ConsentStatus = lock.withLock { let w = status; status = s; return w }
    if s == .granted && was != .granted {
      try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      if let saved = try? String(contentsOf: idFile) { lock.withLock { anon = saved } }
      else { try? lock.withLock { anon }.write(to: idFile, atomically: true, encoding: .utf8) }
      let pending: [Wire] = lock.withLock { let m = mem; mem = []; return m }
      save(load() + pending)
      await flush()
    } else if s != .granted && was == .granted {
      lock.withLock { mem = [] }
      try? FileManager.default.removeItem(at: queueFile)
      try? FileManager.default.removeItem(at: idFile)
      // revoke notice carries no profile data and is never stored
      _ = try? await post([make("consent.revoke", [:])])
    }
    if s == .denied { lock.withLock { mem = [] } }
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
    lock.withLock { accountId = nil; anon = UUID().uuidString.lowercased(); mem = [] }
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
    return Wire(
      eventId: UUID().uuidString.lowercased(), eventName: name,
      occurredAt: f.string(from: Date()), subject: subject,
      context: ["locale": Locale.current.identifier], attributes: attrs)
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
