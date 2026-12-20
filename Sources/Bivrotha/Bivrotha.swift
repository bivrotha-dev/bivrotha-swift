import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking // URLSession lives here on Linux
#endif

public enum ConsentStatus: String { case granted, denied, unknown }

/// Zero-dependency mobile client. Consent starts `.unknown`: events wait in memory only,
/// nothing touches disk or network. `.denied` drops events; `.granted` persists the queue
/// to a file and sends batches. Feed the ATT / Play consent result into `setConsent`.
public final class Bivrotha {
  public static let sdkVersion = "0.4.1"
  public typealias Transport = (URLRequest) async throws -> HTTPURLResponse
  /// Reads a response body (flags, features, recommendations). Defaults to URLSession.
  public typealias Fetcher = (URLRequest) async throws -> (Data, HTTPURLResponse)

  struct Wire: Codable {
    var eventId: String
    var eventName: String
    var occurredAt: String
    var subject: [String: String]
    // the edge rejects events without a purpose; events only leave after analytics consent
    var purposes = ["PURPOSE_ANALYTICS"]
    // context is a closed proto message on the edge (locale, timezone, ...): unknown keys reject the event
    // typed (EV-21): strings plus the nested app, os, device, screen, campaign and network objects;
    // a queue file written by an older SDK holds only strings and still decodes
    var context: [String: JSONValue]
    var attributes: [String: JSONValue]
    var provenance = ["sdk": "bivrotha-swift", "sdkVersion": Bivrotha.sdkVersion]
    /// W3C trace context (DX-107); only a valid value is ever stored.
    var traceparent: String?
  }

  private let propertyKey: String
  private let endpoint: String
  private let dir: URL
  private let batchSize: Int
  private let maxQueue: Int
  private let transport: Transport
  private let fetcher: Fetcher
  private let sender: Fetcher
  private var retryNotBefore: Date?
  private let lock = NSLock()
  private var status = ConsentStatus.unknown
  private var personalizationOn = false
  private var mem: [Wire] = []
  private var anon = uuidv7()
  private var accountId: String?
  private var visitorToken: String?
  /// Write proof (EV-23): returns the visitor token your backend minted for this anonymous id.
  private let visitorTokenProvider: ((String) async -> String?)?
  private var providedToken: String?
  private var screenName: String?
  private var lastPush: (token: String, provider: String)?
  /// App life-cycle events the SDK sends itself (EV-48); false leaves them to `attachLifecycle` and the manual calls.
  public let autoLifecycle: Bool
  /// The version seen at start that is not stored yet (consent was not granted when it was seen).
  private var pendingVersion: (version: String, build: String)?
  // internal: Lifecycle.swift keeps the one wiring a client has and its single cold app_opened
  var lifecycleObservers: [(NotificationCenter, NSObjectProtocol)] = []
  var coldOpened = false
  func withLifecycleState<T>(_ f: () -> T) -> T { lock.withLock(f) }
  private var flagDoc: [String: Flag]?
  private var flagEnv: String?
  private var exposed = Set<String>()
  private var groupId: String?
  private var killed = false
  private var remoteCap: Int?
  private let hostContext: [String: JSONValue]
  private let hostSessionId: (() -> String)?
  private let traceparentOption: (() throws -> String?)?
  private let clock: () -> Date
  private let sessionTimeoutSeconds: Int
  private var remoteSessionTimeoutSeconds: Int?
  private var sessionIdValue = uuidv7()
  private var sessionAt: Date?
  private var networkType: String?
  private var campaign: [String: JSONValue] = [:]
  /// Shared-device protection (ID-4): at most this many accounts are linked to one anonymous id;
  /// an account beyond the cap gets a fresh anonymous id first. 0 = no cap. A remote
  /// `maxAccountsPerDevice` from `refreshConfig` wins.
  public let maxAccountsPerDevice: Int

  /// Set when a secret key (`bvk_`) or management token (`bvpat_`) was passed as `propertyKey` (DX-11):
  /// `.api(status: 0, code: "secret_key_in_client")`. The initializer cannot throw without breaking
  /// every caller, so such a client sends nothing and makes no request; check this after init.
  public let credentialError: BivrothaError?

  public init(
    propertyKey: String, directory: URL, endpoint: String = "https://edge.bivrotha.com",
    batchSize: Int = 20, maxQueue: Int = 500, transport: Transport? = nil, fetcher: Fetcher? = nil,
    maxAccountsPerDevice: Int = 3, batchTransport: Fetcher? = nil, appId: String? = nil,
    host: HostInfo? = nil, sessionTimeoutSeconds: Int = 1800, sessionId: (() -> String)? = nil,
    traceparent: (() throws -> String?)? = nil, now: (() -> Date)? = nil,
    visitorTokenProvider: ((String) async -> String?)? = nil, autoLifecycle: Bool = true
  ) {
    self.autoLifecycle = autoLifecycle
    self.visitorTokenProvider = visitorTokenProvider
    // Typed app context (EV-21): what the platform says about the app and device, or the host's own.
    self.hostContext = (host ?? HostInfo.current()).context
    self.hostSessionId = sessionId
    self.traceparentOption = traceparent
    self.clock = now ?? { Date() }
    self.sessionTimeoutSeconds = sessionTimeoutSeconds > 0 ? sessionTimeoutSeconds : 1800
    // The app's bundle id goes on every request in X-Bivrotha-App (EV-70); `appId` overrides it.
    let app = appId ?? Bundle.main.bundleIdentifier
    func tagged(_ r: URLRequest) -> URLRequest {
      guard let app, !app.isEmpty else { return r }
      var r = r
      r.setValue(app, forHTTPHeaderField: "X-Bivrotha-App")
      return r
    }
    self.maxAccountsPerDevice = maxAccountsPerDevice
    // Credential kind by prefix (DX-11): never print the key.
    let secret = propertyKey.hasPrefix("bvk_") || propertyKey.hasPrefix("bvpat_")
    if secret {
      credentialError = .api(status: 0, code: "secret_key_in_client")
      NSLog("bivrotha: secret_key_in_client: a secret key was passed to a client SDK; use the public bvp_ key and rotate this secret")
    } else {
      credentialError = nil
      if !propertyKey.hasPrefix("bvp_") { NSLog("bivrotha: propertyKey should start with bvp_") }
    }
    self.propertyKey = secret ? "" : propertyKey
    self.killed = secret
    self.endpoint = endpoint.hasSuffix("/") ? String(endpoint.dropLast()) : endpoint
    self.dir = directory
    self.batchSize = batchSize
    self.maxQueue = maxQueue
    let send = transport ?? { req in
      let (_, r) = try await URLSession.shared.data(for: req)
      return r as! HTTPURLResponse
    }
    self.transport = { req in try await send(tagged(req)) }
    let fetch: Fetcher = fetcher ?? { req in
      let (d, r) = try await URLSession.shared.data(for: req)
      return (d, r as! HTTPURLResponse)
    }
    let tf: Fetcher = { req in try await fetch(tagged(req)) }
    self.fetcher = tf
    // Batch sends read the answer body (retryable, retryAfter). A custom status-only `transport`
    // still works: its answer just carries no body, so the status decides.
    if let bt = batchTransport { self.sender = { req in try await bt(tagged(req)) } }
    else if transport != nil { self.sender = { req in (Data(), try await send(tagged(req))) } }
    else { self.sender = tf }
    #if canImport(UIKit) && !os(watchOS)
    if autoLifecycle && !secret { startAutoLifecycle() }
    #endif
  }

  private var queueFile: URL { dir.appendingPathComponent("bvr_q.json") }
  private var idFile: URL { dir.appendingPathComponent("bvr_aid") }
  private var pzFile: URL { dir.appendingPathComponent("bvr_pz") }
  private var accFile: URL { dir.appendingPathComponent("bvr_acc.json") }
  private var verFile: URL { dir.appendingPathComponent("bvr_ver.json") }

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
      storeVersion()
      await flush()
    } else if s != .granted && was == .granted {
      lock.withLock { mem = []; personalizationOn = false; flagDoc = nil }
      try? FileManager.default.removeItem(at: queueFile)
      try? FileManager.default.removeItem(at: idFile)
      try? FileManager.default.removeItem(at: pzFile)
      try? FileManager.default.removeItem(at: accFile)
      try? FileManager.default.removeItem(at: verFile)
      lock.withLock { pendingVersion = nil }
      // revoke notice carries no profile data and is never stored
      _ = try? await post([lock.withLock { make("consent.revoke", [:], nil, nil) }])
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
    lock.withLock { lastPush = (token, provider) }
    await track("$push_token", ["provider": .string(provider), "token": .string(token)])
  }

  /// Switches the token last given to `setPushToken` off (false) or on (true); the token is kept. Nothing is sent before a token was registered.
  public func setPushSubscribed(_ subscribed: Bool) async {
    guard let last = lock.withLock({ lastPush }) else { return }
    await track("$push_token", ["provider": .string(last.provider), "token": .string(last.token), "subscribed": .bool(subscribed)])
  }

  /// Reports `push_opened` from the notification's userInfo (the keys Bivrotha put there). Returns false, sending nothing, for a notification Bivrotha did not send.
  @discardableResult
  public func trackPushOpened(_ userInfo: [AnyHashable: Any]) async -> Bool {
    guard let id = userInfo["bivrotha_message_id"] as? String else { return false }
    var a: [String: JSONValue] = ["message_id": .string(id)]
    if let j = userInfo["journey_id"] as? String { a["journey_id"] = .string(j) }
    if let s = userInfo["step"] as? String { a["step"] = .string(s) }
    await track("push_opened", a)
    return true
  }

  /// The notification's data object in the shapes the push APIs hand over (the userInfo itself, a
  /// response, a request's content ...): the first dictionary that holds `bivrotha_message_id`.
  static func pushData(_ p: Any?) -> [AnyHashable: Any]? {
    var queue: [Any?] = [p]
    var i = 0
    while i < queue.count && i < 64 {  // each map queues six slots, nil or not: 8 stopped before content.data
      defer { i += 1 }
      guard let d = queue[i] as? [AnyHashable: Any] else { continue }
      if d["bivrotha_message_id"] is String { return d }
      for k in ["data", "userInfo", "response", "notification", "request", "content"] { queue.append(d[k]) }
    }
    return nil
  }

  /// The ids Bivrotha attached to a notification, as the attributes the push events carry.
  private static func pushAttrs(_ d: [AnyHashable: Any]) -> [String: JSONValue] {
    var a: [String: JSONValue] = ["message_id": .string(d["bivrotha_message_id"] as? String ?? "")]
    for k in ["campaign_id", "journey_id"] { if let v = d[k] as? String, !v.isEmpty { a[k] = .string(v) } }
    return a
  }

  /// Reports that a notification reached the device: `push_received` with the message, campaign and
  /// journey ids Bivrotha put in its data (`channel: "push"`). Pass the userInfo, or a notification
  /// or response holding it. Returns false, sending nothing, for a notification Bivrotha did not send.
  @discardableResult
  public func pushReceived(_ payload: Any?) async -> Bool {
    guard let d = Bivrotha.pushData(payload) else { return false }
    var a = Bivrotha.pushAttrs(d)
    a["channel"] = .string("push")
    await track("push_received", a)
    return true
  }

  /// Reports that the person opened the app from a notification: `push_opened` with the message,
  /// campaign and journey ids (and `action` when one of its buttons was pressed), then `app_opened`
  /// with `from: "push"`. Returns false, sending nothing, for a notification Bivrotha did not send.
  @discardableResult
  public func pushOpened(_ payload: Any?, action: String? = nil) async -> Bool {
    guard let d = Bivrotha.pushData(payload) else { return false }
    var a = Bivrotha.pushAttrs(d)
    if let action, !action.isEmpty { a["action"] = .string(action) }
    await track("push_opened", a)
    await track("app_opened", ["from": .string("push")])
    return true
  }

  /// First start of this install -> `app_installed`; a different version or build than the last
  /// start -> `app_updated {previous_version, previous_build}`. The version and build default to the
  /// app's bundle (`host`) and are kept in the SDK's directory once consent is granted (until then
  /// in memory). Returns "installed", "updated" or nil.
  @discardableResult
  public func trackInstallOrUpdate(version: String? = nil, build: String? = nil) async -> String? {
    func text(_ v: JSONValue?) -> String { if case .string(let s)? = v { return s }; return "" }
    var app: [String: JSONValue] = [:]
    if case .object(let a)? = hostContext["app"] { app = a }
    let ver = version ?? text(app["version"])
    let bld = build ?? text(app["build"])
    if ver.isEmpty && bld.isEmpty { return nil } // nothing to compare: say nothing
    let last = (try? Data(contentsOf: verFile)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
    var sent: String?
    if let last {
      if (last["version"] ?? "") != ver || (last["build"] ?? "") != bld {
        var a: [String: JSONValue] = [:]
        if let v = last["version"], !v.isEmpty { a["previous_version"] = .string(v) }
        if let b = last["build"], !b.isEmpty { a["previous_build"] = .string(b) }
        await track("app_updated", a)
        sent = "updated"
      }
    } else {
      await track("app_installed")
      sent = "installed"
    }
    lock.withLock { pendingVersion = (ver, bld) }
    storeVersion()
    return sent
  }

  /// Writes the version seen at start once consent is granted.
  private func storeVersion() {
    let p: (version: String, build: String)? = lock.withLock {
      guard status == .granted, let p = pendingVersion else { return nil }
      pendingVersion = nil
      return p
    }
    guard let p else { return }
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    if let d = try? JSONEncoder().encode(["version": p.version, "build": p.build]) { try? d.write(to: verFile, options: .atomic) }
  }

  /// Tracks `deep_link_opened` with utm_* attribution; the rest of the query is never sent.
  public func openURL(_ url: URL) async {
    let a = Bivrotha.attribution(from: url)
    var c: [String: JSONValue] = [:]
    for (k, f) in [("utm_source", "source"), ("utm_medium", "medium"), ("utm_campaign", "name"),
                   ("utm_term", "term"), ("utm_content", "content")] {
      if let v = a[k] { c[f] = v }
    }
    // the campaign rides on the events of the session (context.campaign); a later link replaces it
    if !c.isEmpty { lock.withLock { campaign = c } }
    await track("deep_link_opened", a)
  }

  /// The connection type events carry as `context.network.type`: "wifi", "cellular", "ethernet" or
  /// "offline"; any other text is "other"; nil or "" forgets it. Feed it from NWPathMonitor.
  public func setNetworkType(_ type: String?) {
    let known: Set<String> = ["wifi", "cellular", "ethernet", "offline"]
    let t: String? = (type ?? "").isEmpty ? nil : (known.contains(type!) ? type! : "other")
    lock.withLock { networkType = t }
  }

  private func appTraceparent() -> String? {
    guard let f = traceparentOption else { return nil }
    return (try? f()) ?? nil // a throwing option sends none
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

  /// `traceparent` is a W3C trace context for this event (DX-107); it wins over the client's
  /// `traceparent` option, and an invalid value is not sent (the event still is).
  public func track(_ name: String, _ attrs: [String: JSONValue] = [:], traceparent: String? = nil) async {
    // user closures run before the lock is taken, so they may call back into the client
    let tp = validTraceparent(traceparent ?? appTraceparent())
    let sid = hostSessionId?()
    let (st, off, e) = lock.withLock { (status, killed, make(name, attrs, tp, sid)) }
    if off { return } // remote kill switch: not even held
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
    if lock.withLock({ accountId }) != id { deviceAccount(id) }
    lock.withLock { accountId = id }
    await track("identify")
  }

  /// Accounts linked to this device; past the cap the device gets a fresh anonymous id (ID-4).
  private func deviceAccount(_ id: String) {
    let granted = consent == .granted
    var list: [String] = []
    if granted, let d = try? Data(contentsOf: accFile) {
      list = (try? JSONDecoder().decode([String].self, from: d)) ?? []
    }
    if list.contains(id) { return }
    let cap = lock.withLock { remoteCap } ?? maxAccountsPerDevice
    if cap > 0 && list.count >= cap {
      let fresh = uuidv7()
      lock.withLock { anon = fresh; flagDoc = nil; exposed = [] }
      if granted { try? fresh.write(to: idFile, atomically: true, encoding: .utf8) }
      list = Array(list.suffix(cap - 1)) // forget the oldest so the list stays at the cap
    }
    list.append(id)
    if granted, let d = try? JSONEncoder().encode(list) { try? d.write(to: accFile, options: .atomic) }
  }

  /// Links a previous id (for example a pre-login anonymous id) to the current subject.
  public func alias(_ previousId: String) async {
    await track("alias", ["previousId": .string(previousId)])
  }

  /// Associates the user with a group (company, store, team); later events carry `$group_id`.
  public func group(_ id: String, _ traits: [String: JSONValue] = [:]) async {
    lock.withLock { groupId = id }
    var t = traits
    t["groupId"] = .string(id)
    await track("group", t)
  }

  /// App lifecycle: call from the app's foreground hook (`cold` on first launch).
  public func appOpened(cold: Bool = false) async {
    await track("app_opened", ["cold": .bool(cold)])
  }

  /// App lifecycle: call when the app leaves the foreground; tracks and flushes.
  public func appBackgrounded() async {
    await track("app_backgrounded")
    await flush()
  }

  /// Fetches the property's remote SDK config. `enabled: false` is the kill switch: queued
  /// events are purged and nothing is tracked until a later config re-enables it.
  @discardableResult
  public func refreshConfig() async throws -> [String: JSONValue] {
    let (d, r) = try await get(Routes.sdkConfig, [URLQueryItem(name: "k", value: propertyKey)])
    guard (200..<300).contains(r.statusCode) else { throw BivrothaError.status(r.statusCode) }
    let cfg = (try? JSONDecoder().decode([String: JSONValue].self, from: d)) ?? [:]
    let off = cfg["enabled"] == .bool(false)
    var cap: Int?
    if case .number(let n)? = cfg["maxAccountsPerDevice"] { cap = Int(n) }
    // the property's session timeout (event policy, 60 to 86400 s) overrides the init value (EV-22)
    var sessionTimeout: Int?
    if case .number(let n)? = cfg["sessionTimeoutSeconds"], n >= 60, n <= 86_400 { sessionTimeout = Int(n) }
    lock.withLock { killed = off; remoteCap = cap; remoteSessionTimeoutSeconds = sessionTimeout; if off { mem = [] } }
    if off { try? FileManager.default.removeItem(at: queueFile) }
    return cfg
  }

  public func reset() {
    lock.withLock { groupId = nil }
    lock.withLock {
      accountId = nil; anon = uuidv7(); mem = []; flagDoc = nil; flagEnv = nil; exposed = []
      sessionIdValue = uuidv7(); sessionAt = nil; campaign = [:]
    }
    try? FileManager.default.removeItem(at: queueFile)
    if consent == .granted { try? lock.withLock { anon }.write(to: idFile, atomically: true, encoding: .utf8) }
  }

  /// At-least-once: a batch leaves the disk queue only after a 2xx or a permanent 4xx.
  public func flush() async {
    guard consent == .granted else { return }
    // the server asked for a wait (Retry-After / retryAfter): nothing leaves before it passes
    if let t = lock.withLock({ retryNotBefore }), Date() < t { return }
    while true {
      let q = load()
      if q.isEmpty { return }
      let batch = Array(q.prefix(batchSize))
      guard let (body, res) = try? await post(batch) else { return }
      if !(200..<300).contains(res.statusCode) {
        // An answer that is not retryable (the body says so; else a 4xx other than 408/429) is permanent: drop it.
        let err = BivrothaError.failure(
          status: res.statusCode, body: body, retryAfterHeader: res.value(forHTTPHeaderField: "Retry-After"))
        // a quota stop keeps the queue and sends nothing until the meter resets, no retry before then
        if case .quotaExceeded(let q) = err {
          let until = q.resetsAt.flatMap { ISO8601DateFormatter().date(from: $0) }
            ?? q.retryAfter.map { Date().addingTimeInterval(Double($0)) }
          if let until { lock.withLock { retryNotBefore = until } }
          return
        }
        // a refusal of the write proof keeps the events for the next flush (EV-23)
        if res.statusCode < 400 || err.retryable || (visitorTokenProvider != nil && Bivrotha.visitorRefused(body, res)) {
          if let w = err.retryAfter { lock.withLock { retryNotBefore = Date().addingTimeInterval(Double(w)) } }
          return
        }
      }
      lock.withLock { retryNotBefore = nil }
      save(Array(load().dropFirst(batch.count)))
    }
  }

  private var canPersonalize: Bool { lock.withLock { status == .granted && personalizationOn } }

  /// Flag decision for `key`, evaluated locally (ruleset v2: ordered rules, typed values, schedule,
  /// environment). Bucketed by the account id once identified, so the variant follows the person
  /// across devices (FLG-3). Fails closed to `fallback` without personalization consent.
  public func decision(
    _ key: String, segments: [String] = [], traits: [String: JSONValue] = [:], fallback: String = "control"
  ) async -> FlagDecision {
    let miss = FlagDecision(variant: fallback, value: .string(fallback), exposure: false)
    guard canPersonalize else { return miss }
    var doc = lock.withLock { flagDoc }
    if doc == nil {
      guard let res = try? await get(Routes.flags, [URLQueryItem(name: "k", value: propertyKey)]),
        (200..<300).contains(res.1.statusCode),
        let parsed = try? JSONDecoder().decode(FlagDoc.self, from: res.0)
      else { return miss } // a flag read must never crash the app
      doc = Dictionary(parsed.flags.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
      lock.withLock { flagDoc = doc; flagEnv = parsed.environment }
    }
    guard let flag = doc?[key] else { return miss }
    let subject = subjectId
    let ctx = FlagContext(
      subject: subject, segments: segments, traits: traits, environment: lock.withLock { flagEnv },
      now: Int64(Date().timeIntervalSince1970 * 1000))
    let d = Flags.evaluate(flag, ctx)
    if d.exposure {
      let first: Bool = lock.withLock { exposed.insert("\(key)\u{0}\(d.variant)\u{0}\(subject)\u{0}\(flag.epoch ?? 0)").inserted }
      if first { await track("$exposure", ["flag": .string(key), "variant": .string(d.variant)]) }
    }
    return d
  }

  /// Variant key for `key`; see `decision`.
  public func variant(
    _ key: String, segments: [String] = [], traits: [String: JSONValue] = [:], fallback: String = "control"
  ) async -> String {
    await decision(key, segments: segments, traits: traits, fallback: fallback).variant
  }

  /// Typed value (FLG-5): `fallback` without consent, for an unknown flag or a value of another type.
  public func value(
    _ key: String, fallback: JSONValue, segments: [String] = [], traits: [String: JSONValue] = [:]
  ) async -> JSONValue {
    let miss = "\u{0}miss"
    let d = await decision(key, segments: segments, traits: traits, fallback: miss)
    if d.variant == miss || d.value == .null { return fallback }
    switch (d.value, fallback) {
    case (.string, .string), (.number, .number), (.bool, .bool), (.array, .array), (.object, .object), (_, .null):
      return d.value
    default: return fallback
    }
  }

  /// Re-reads the flag document on the next `variant` call.
  public func refreshFlags() { lock.withLock { flagDoc = nil } }

  /// Profile features matching any glob (e.g. "affinity:*"); empty without personalization consent.
  public func features(_ patterns: [String]) async throws -> [String: Double] {
    guard canPersonalize else { return [:] }
    let sid = subjectId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? ""
    let (d, r) = try await get("/v1/profiles/\(sid)/features",
      [URLQueryItem(name: "k", value: propertyKey), URLQueryItem(name: "purpose", value: "personalization")]
        + patterns.map { URLQueryItem(name: "keys", value: $0) })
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
  public func recommendations(_ q: RecommendRequest) async throws -> Recommendations {
    let (ok, personal) = lock.withLock {
      (status == .granted, status == .granted && personalizationOn)
    }
    guard ok else {
      return Recommendations(recId: nil, strategy: nil, fallback: "no_consent", items: [], personalized: false)
    }
    var c = URLComponents(string: endpoint + Routes.recommend)!
    c.queryItems = [URLQueryItem(name: "k", value: propertyKey)]
    var req = URLRequest(url: c.url!)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "content-type")
    // a cursor continues its list: the person is the one it was issued for
    req.httpBody = try JSONSerialization.data(withJSONObject: q.body(subject: personal && q.cursor == nil ? subjectId : nil))
    let (d, r) = try await fetcher(req)
    guard (200..<300).contains(r.statusCode) else { throw BivrothaError.status(r.statusCode) }
    return try JSONDecoder().decode(Recommendations.self, from: d)
  }

  /// Pages through one ranked list (RC-50): sends `q` with `paging: true`, then each page's
  /// `nextCursor` (with `limit` and `fields`), and yields every page until the last. `limit` (1 to
  /// 100) is the page size, so a list reaches up to 1000 items.
  public func recommendationPages(_ q: RecommendRequest = RecommendRequest()) -> AsyncThrowingStream<Recommendations, Error> {
    AsyncThrowingStream { out in
      let task = Task {
        do {
          var first = q
          first.paging = true
          first.cursor = nil
          var page = try await self.recommendations(first)
          out.yield(page)
          while let next = page.nextCursor {
            var r = RecommendRequest(limit: q.limit)
            r.cursor = next
            r.fields = q.fields
            page = try await self.recommendations(r)
            out.yield(page)
          }
          out.finish()
        } catch { out.finish(throwing: error) }
      }
      out.onTermination = { _ in task.cancel() }
    }
  }

  /// The same call as `recommendations(_:)`, under its earlier name.
  public func recommend(_ q: RecommendRequest) async throws -> Recommendations {
    try await recommendations(q)
  }

  /// Re-ranks candidate item ids for this user (`candidateIds` mode of `recommendations`). Returns
  /// `recommendations(...).items`: use `recommendations(_:)` for `recId`, `strategy`, `variant`,
  /// `fallback`, `personalized` and `removed`.
  public func recommend(candidateIds: [String], limit: Int = 6) async throws -> [(id: String, score: Double)] {
    guard canPersonalize else { return [] }
    var q = RecommendRequest()
    q.candidateIds = candidateIds
    q.limit = limit
    return try await recommendations(q).items.map { ($0.id, $0.score) }
  }

  /// What users like this one went on to do (POST /v1/lookalike, docs/lookalikes.md): aggregates
  /// over at least 50 similar past users, never ids. `context` is the first request and session
  /// (referrer, utm, userAgent, landingUrl, localHour, events); `options` may hold subject, consent,
  /// scope, outcomes and explain. Nothing is attached for you: without subject and consent this is
  /// an anonymous, context-only query.
  public func lookalike(_ context: [String: Any]? = nil, options: [String: Any] = [:]) async throws
    -> [String: Any]
  {
    var body = options
    body["context"] = context
    return try await postJSON(Routes.lookalike, body)
  }

  /// Similarity to a seed (segment, audience, list, `best_customers`): `score`, `percentile`.
  /// `options` names who is scored: `subject` or `context`.
  public func lookalikeScore(seed: String, options: [String: Any] = [:]) async throws -> [String: Any] {
    guard !seed.isEmpty else { throw BivrothaError.invalid("seed is required") }
    var body = options
    body["seed"] = seed
    return try await postJSON(Routes.lookalikeScore, body)
  }

  /// App-to-web handoff: `url` with a handoff token (`_bvh`) added, for a link the app opens in the
  /// browser. Returns `url` unchanged without analytics consent, when the edge refuses (the host is not a
  /// property with handoff on) or does not answer, so a link always works.
  public func handoffToken(forUrl url: String) async -> String {
    guard lock.withLock({ status }) == .granted, var u = URLComponents(string: url),
      let scheme = u.scheme, scheme == "https" || scheme == "http", let host = u.host
    else { return url }
    let origin = "\(scheme)://\(host)" + (u.port.map { ":\($0)" } ?? "")
    guard
      let j = try? await postJSON(
        Routes.handoffIssue, ["subject": subjectId, "audience": origin]),
      let token = j["token"] as? String
    else { return url }
    var q = (u.queryItems ?? []).filter { $0.name != "_bvh" }
    q.append(URLQueryItem(name: "_bvh", value: token))
    u.queryItems = q
    return u.string ?? url
  }

  /// Redeems the token of a link that opened the app: `networkId`, `sameOrg`, and the source property and
  /// anonymous id when `sameOrg`. Nil when the link carries none, there is no consent, or the edge refuses.
  public func redeemHandoff(_ url: URL) async -> [String: Any]? {
    guard lock.withLock({ status }) == .granted,
      let token = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
        .first(where: { $0.name == "_bvh" })?.value,
      let j = try? await postJSON(Routes.handoffRedeem, ["token": token, "subject": subjectId]),
      let nid = j["network_id"] as? String
    else { return nil }
    var out: [String: Any] = ["networkId": nid, "sameOrg": j["same_org"] as? Bool ?? false]
    if let p = j["source_property_id"] as? String { out["sourcePropertyId"] = p }
    if let s = j["subject"] as? String { out["subject"] = s }
    return out
  }

  private func postJSON(_ route: String, _ fields: [String: Any]) async throws -> [String: Any] {
    var c = URLComponents(string: endpoint + route)!
    c.queryItems = [URLQueryItem(name: "k", value: propertyKey)]
    var req = URLRequest(url: c.url!)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "content-type")
    req.httpBody = try JSONSerialization.data(withJSONObject: fields.filter { !($0.value is NSNull) })
    let (d, r) = try await fetcher(withVisitor(req))
    guard (200..<300).contains(r.statusCode) else {
      // The edge's code (server_only, visitor_token_invalid, ...) rides in .api.
      throw BivrothaError.failure(
        status: r.statusCode, body: d, retryAfterHeader: r.value(forHTTPHeaderField: "Retry-After"))
    }
    return try JSONSerialization.jsonObject(with: d) as? [String: Any] ?? [:]
  }

  private var subjectPath: String {
    subjectId.addingPercentEncoding(
      withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? ""
  }

  /// The user's profile document (GET /v1/profiles/{subject}): only granted purposes, never
  /// identifiers. Nil without personalization consent.
  public func profile(include: [String] = [], keys: [String] = [], explain: Bool = false)
    async throws -> [String: Any]?
  {
    guard canPersonalize else { return nil }
    var q = [URLQueryItem(name: "k", value: propertyKey),
             URLQueryItem(name: "purpose", value: "personalization")]
    if !include.isEmpty { q.append(URLQueryItem(name: "include", value: include.joined(separator: ","))) }
    if !keys.isEmpty { q.append(URLQueryItem(name: "keys", value: keys.joined(separator: ","))) }
    if explain { q.append(URLQueryItem(name: "explain", value: "1")) }
    let (d, r) = try await get("/v1/profiles/\(subjectPath)", q)
    guard (200..<300).contains(r.statusCode) else { throw BivrothaError.status(r.statusCode) }
    return try JSONSerialization.jsonObject(with: d) as? [String: Any]
  }

  /// The user's stated preferences. Only analytics consent (a stable id) is needed: a person
  /// can always see what they told us. Nil before consent.
  public func preferences() async throws -> [String: Any]? { try await prefs("GET", nil) }

  /// Sets preferences; `.null` clears one key.
  public func setPreferences(_ values: [String: JSONValue]) async throws -> [String: Any]? {
    try await prefs("PUT", try JSONEncoder().encode(["values": values]))
  }

  /// Sets the `sizes` preference: the person's sizes per garment domain and sizing system.
  public func setSizes(_ sizes: [SizeEntry]) async throws -> [String: Any]? {
    try await setPreferences(["sizes": .array(sizes.map(\.json))])
  }

  /// The user's saved searches (MK-43): standing queries that alert them to new and back-in-stock
  /// items, oldest first. Empty without consent.
  public func savedSearches() async throws -> [[String: Any]] {
    let j = try await standing("GET", nil, nil)
    return (j?["queries"] as? [[String: Any]]) ?? []
  }

  /// Saves a search (creates or replaces `id`): `{catalog?, query?, filters?, alerts?: instant|daily|never}`,
  /// a text or at least one filter.
  public func saveSearch(id: String, _ search: [String: Any]) async throws -> [String: Any]? {
    try await standing("PUT", id, try JSONSerialization.data(withJSONObject: search))
  }

  /// Removes a saved search and the alerts it had not yet sent.
  public func removeSearch(id: String) async throws -> [String: Any]? { try await standing("DELETE", id, nil) }

  /// Clears every stated preference.
  public func clearPreferences() async throws -> [String: Any]? { try await prefs("DELETE", nil) }

  /// Native in-app channel: unread journey messages for this user, newest first. Sending already
  /// required the journey's consent purpose, so reading needs only consent (a stable id).
  public func messages(limit: Int? = nil) async throws -> [[String: Any]] {
    guard consent == .granted else { return [] }
    var q = [URLQueryItem(name: "k", value: propertyKey)]
    if let limit { q.append(URLQueryItem(name: "limit", value: String(limit))) }
    let (d, r) = try await get(Routes.messages.replacingOccurrences(of: "{subject}", with: subjectPath), q)
    guard (200..<300).contains(r.statusCode) else { throw BivrothaError.status(r.statusCode) }
    return ((try JSONSerialization.jsonObject(with: d) as? [String: Any])?["messages"] as? [[String: Any]]) ?? []
  }

  /// Marks messages read once shown or dismissed; returns how many changed.
  public func markRead(_ ids: [String]) async throws -> Int {
    guard consent == .granted, !ids.isEmpty else { return 0 }
    var c = URLComponents(string: endpoint)!
    c.percentEncodedPath += Routes.messages.replacingOccurrences(of: "{subject}", with: subjectPath) + "/read"
    c.queryItems = [URLQueryItem(name: "k", value: propertyKey)]
    var req = URLRequest(url: c.url!)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "content-type")
    req.httpBody = try JSONSerialization.data(withJSONObject: ["ids": Array(ids.prefix(100))])
    let (d, r) = try await fetcher(withVisitor(req))
    guard (200..<300).contains(r.statusCode) else { throw BivrothaError.status(r.statusCode) }
    return ((try JSONSerialization.jsonObject(with: d) as? [String: Any])?["read"] as? Int) ?? 0
  }

  /// Sets the visitor token (PRO-6) your server minted for this app's anonymous id with
  /// POST /v1/visitor-tokens. It is sent as X-Bivrotha-Visitor on profile, preference, feature and
  /// lookalike calls; the edge refuses those calls from a public key without one. Nil clears it.
  public func setVisitorToken(_ token: String?) { lock.withLock { visitorToken = token } }

  private func withVisitor(_ req: URLRequest) -> URLRequest {
    var req = req
    if let t = lock.withLock({ visitorToken }) {
      req.setValue(t, forHTTPHeaderField: "X-Bivrotha-Visitor")
    }
    return req
  }

  private func prefs(_ method: String, _ body: Data?) async throws -> [String: Any]? {
    guard consent == .granted else { return nil }
    var c = URLComponents(string: endpoint)!
    c.percentEncodedPath += "/v1/profiles/\(subjectPath)/preferences"
    c.queryItems = [URLQueryItem(name: "k", value: propertyKey)]
    var req = URLRequest(url: c.url!)
    req.httpMethod = method
    if let body {
      req.setValue("application/json", forHTTPHeaderField: "content-type")
      req.httpBody = body
    }
    let (d, r) = try await fetcher(withVisitor(req))
    guard (200..<300).contains(r.statusCode) else { throw BivrothaError.status(r.statusCode) }
    return try JSONSerialization.jsonObject(with: d) as? [String: Any]
  }

  private func standing(_ method: String, _ id: String?, _ body: Data?) async throws -> [String: Any]? {
    guard consent == .granted else { return nil }
    var c = URLComponents(string: endpoint)!
    c.percentEncodedPath += "/v1/profiles/\(subjectPath)/standing-queries"
    if let id {
      c.percentEncodedPath += "/" + (id.addingPercentEncoding(
        withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? "")
    }
    c.queryItems = [URLQueryItem(name: "k", value: propertyKey)]
    var req = URLRequest(url: c.url!)
    req.httpMethod = method
    if let body {
      req.setValue("application/json", forHTTPHeaderField: "content-type")
      req.httpBody = body
    }
    let (d, r) = try await fetcher(withVisitor(req))
    guard (200..<300).contains(r.statusCode) else { throw BivrothaError.status(r.statusCode) }
    return try JSONSerialization.jsonObject(with: d) as? [String: Any]
  }

  private func get(_ path: String, _ q: [URLQueryItem]) async throws -> (Data, HTTPURLResponse) {
    if let e = credentialError { throw e }
    var c = URLComponents(string: endpoint)!
    c.percentEncodedPath += path
    c.queryItems = q
    return try await fetcher(withVisitor(URLRequest(url: c.url!)))
  }

  private func post(_ events: [Wire]) async throws -> (Data, HTTPURLResponse) {
    if let e = credentialError { throw e }
    var c = URLComponents(string: endpoint + Routes.batch)!
    c.queryItems = [URLQueryItem(name: "k", value: propertyKey)]
    var req = URLRequest(url: c.url!)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "content-type")
    // EV-20: the fields the events share go once in `defaults`, with one sentAt stamped now, as the
    // batch leaves (never when an event was queued). The queue file keeps the long form.
    let enc = JSONEncoder()
    let objs = try events.map { try JSONSerialization.jsonObject(with: enc.encode($0)) as? [String: Any] ?? [:] }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    req.httpBody = try JSONSerialization.data(withJSONObject: toWireBatch(objs, sentAt: f.string(from: clock())))
    guard visitorTokenProvider != nil else { return try await sender(req) }
    // Write proof (EV-23): send the provider's token; on visitor_token_required / _invalid ask for a new
    // one and send the same batch once more.
    func send(renew: Bool) async throws -> (Data, HTTPURLResponse) {
      var r = req
      if let t = await providerToken(renew: renew) { r.setValue(t, forHTTPHeaderField: "X-Bivrotha-Visitor") }
      return try await sender(r)
    }
    let first = try await send(renew: false)
    guard Bivrotha.visitorRefused(first.0, first.1) else { return first }
    return try await send(renew: true)
  }

  /// A valid token of the provider: the cached one until it expires (`v1.<expiry epoch seconds>.<sig>`).
  private func providerToken(renew: Bool) async -> String? {
    if !renew, let t = lock.withLock({ providedToken }) {
      let exp = t.split(separator: ".").dropFirst().first.flatMap { Double($0) } ?? 0
      if exp > clock().timeIntervalSince1970 { return t }
    }
    let t = await visitorTokenProvider?(lock.withLock { anon })
    lock.withLock { providedToken = t }
    return t
  }

  static func visitorRefused(_ body: Data, _ res: HTTPURLResponse) -> Bool {
    guard res.statusCode == 401 || res.statusCode == 403,
      case .api(_, let code, _, _) = BivrothaError.failure(status: res.statusCode, body: body, retryAfterHeader: nil)
    else { return false }
    return code == "visitor_token_required" || code == "visitor_token_invalid"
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
  private func make(_ name: String, _ attrs: [String: JSONValue], _ traceparent: String?, _ hostSession: String?) -> Wire {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var subject = ["propertyIdScoped": anon]
    if let a = accountId { subject["accountId"] = a }
    let now = clock()
    var a = attrs
    if let g = groupId, name != "consent.revoke", a["$group_id"] == nil {
      a["$group_id"] = .string(g)
    }
    return Wire(
      eventId: uuidv7(now), eventName: name,
      occurredAt: f.string(from: now), subject: subject,
      context: context(name, now, hostSession),
      attributes: a, traceparent: traceparent)
  }

  /// context is a closed proto message on the edge: every key below is a field of it.
  private func context(_ name: String, _ now: Date, _ hostSession: String?) -> [String: JSONValue] {
    var c = hostContext
    c["locale"] = .string(Locale.current.identifier)
    c["timezone"] = .string(TimeZone.current.identifier)
    if let n = networkType { c["network"] = .object(["type": .string(n)]) }
    // the revoke notice carries no profile data: no session, screen or campaign
    if name == "consent.revoke" { return c }
    c["sessionId"] = .string(hostSession ?? touchSession(now))
    if let s = screenName { c["screen"] = .object(["name": .string(s)]) }
    if !campaign.isEmpty { c["campaign"] = .object(campaign) }
    return c
  }

  /// One id for a burst of events; a new one after the property's session timeout without an event.
  private func touchSession(_ now: Date) -> String {
    let timeout = remoteSessionTimeoutSeconds ?? sessionTimeoutSeconds
    if let at = sessionAt, now.timeIntervalSince(at) > Double(timeout) {
      sessionIdValue = uuidv7(now)
      campaign = [:]
    }
    sessionAt = now
    return sessionIdValue
  }
}

/// One entry of the `sizes` preference (PF-72): a size in one garment domain. At most 100
/// entries, none twice. `domain` is shoes (or footwear), tops, bottoms, dresses or outerwear;
/// `value` is the size as written in its system (1 to 32 characters); `system` is us, uk, eu, fr,
/// it, jp, au, intl, alpha, cm, in or mondopoint (without one the catalog's or org's system is
/// assumed); `scale` is mens, womens, kids or unisex. `width` and `length` are kept, not compared.
public struct SizeEntry: Equatable {
  public var domain: String
  public var value: String
  public var system: String?
  public var scale: String?
  public var width: String?
  public var length: String?

  public init(domain: String, value: String, system: String? = nil, scale: String? = nil,
              width: String? = nil, length: String? = nil) {
    self.domain = domain; self.value = value; self.system = system; self.scale = scale
    self.width = width; self.length = length
  }

  var json: JSONValue {
    var o: [String: JSONValue] = ["domain": .string(domain), "value": .string(value)]
    if let system { o["system"] = .string(system) }
    if let scale { o["scale"] = .string(scale) }
    if let width { o["width"] = .string(width) }
    if let length { o["length"] = .string(length) }
    return .object(o)
  }
}

public enum JSONValue: Codable, Equatable {
  case string(String), number(Double), bool(Bool), null
  /// Flag values and traits may be any JSON (FLG-5).
  case array([JSONValue]), object([String: JSONValue])

  public init(from decoder: Decoder) throws {
    let c = try decoder.singleValueContainer()
    if c.decodeNil() { self = .null }
    else if let b = try? c.decode(Bool.self) { self = .bool(b) }
    else if let n = try? c.decode(Double.self) { self = .number(n) }
    else if let s = try? c.decode(String.self) { self = .string(s) }
    else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
    else { self = .object(try c.decode([String: JSONValue].self)) }
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.singleValueContainer()
    switch self {
    case .string(let s): try c.encode(s)
    case .number(let n): try c.encode(n)
    case .bool(let b): try c.encode(b)
    case .null: try c.encodeNil()
    case .array(let a): try c.encode(a)
    case .object(let o): try c.encode(o)
    }
  }
}

/// 429 `quota_exceeded` (OP-45): the plan's quota on `meter` is used up until `resetsAt` (RFC 3339).
/// `scope` is `plan` or `dev_allowance`. Never retried; `retryAfter` is the seconds to the reset.
public struct QuotaExceeded: Equatable {
  public let status: Int
  public let meter: String?
  public let scope: String?
  public let limit: Int?
  public let used: Int?
  public let resetsAt: String?
  public let upgradeUrl: String?
  public let retryAfter: Int?
}

/// `.api` carries the edge's error code, e.g. 403 `server_only` (a public key named a known user),
/// and the body's `retryable` (else true for 408, 429, 5xx) and `retryAfter` (body, else the
/// Retry-After header, in seconds).
public enum BivrothaError: Error, Equatable {
  case status(Int), invalid(String), api(status: Int, code: String, retryable: Bool = false, retryAfter: Int? = nil)
  /// A 429 `quota_exceeded`: never retried, even when an older server's body lacks `retryable: false`.
  case quotaExceeded(QuotaExceeded)

  /// The API error code of `.api` and `.quotaExceeded`; nil for `.status` and `.invalid`.
  public var code: String? {
    switch self {
    case .api(_, let c, _, _): return c
    case .quotaExceeded: return "quota_exceeded"
    case .status, .invalid: return nil
    }
  }

  /// The error for a non-2xx answer: `.api` when the body names a code, else `.status`.
  static func failure(status: Int, body: Data, retryAfterHeader: String?) -> BivrothaError {
    let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    guard let code = obj?["error"] as? String else { return .status(status) }
    let byStatus = status == 408 || status == 429 || status >= 500
    let wait = [obj?["retryAfter"] as? Int, retryAfterHeader.flatMap { Int($0) }].compactMap { $0 }.first { $0 > 0 }
    if status == 429 && code == "quota_exceeded" {
      return .quotaExceeded(QuotaExceeded(
        status: status, meter: obj?["meter"] as? String, scope: obj?["scope"] as? String,
        limit: (obj?["limit"] as? NSNumber)?.intValue, used: (obj?["used"] as? NSNumber)?.intValue,
        resetsAt: obj?["resetsAt"] as? String, upgradeUrl: obj?["upgradeUrl"] as? String, retryAfter: wait))
    }
    return .api(status: status, code: code, retryable: obj?["retryable"] as? Bool ?? byStatus, retryAfter: wait)
  }

  public var retryable: Bool {
    switch self {
    case .api(_, _, let r, _): return r
    case .status(let s): return s == 408 || s == 429 || s >= 500
    case .invalid, .quotaExceeded: return false
    }
  }

  public var retryAfter: Int? {
    if case .api(_, _, _, let w) = self { return w }
    if case .quotaExceeded(let q) = self { return q.retryAfter }
    return nil
  }
}

/// The one recommend body (docs/recommendations.md). Every field is optional.
public struct RecommendRequest {
  public var slot, catalog, strategy, itemId, segmentId, purpose: String?
  public var candidateIds, seenIds, fields: [String]?
  /// Re-rank with attributes: id, brand, size, category, price (number or ["amount", "currency"]), ...
  public var candidates: [[String: Any]]?
  /// Sent as-is: see docs/recommendations.md section 6.
  public var filters, rules: [String: Any]?
  public var limit: Int?
  /// `true` stores the whole ranked list (up to 1000 items) for 30 minutes after its last read and
  /// answers `nextCursor` (RC-50); send it as `cursor` for the next page, or use `recommendationPages`.
  /// Not with `candidateIds`, `candidates` or a `mix`.
  public var paging: Bool?
  /// The `nextCursor` of an earlier paged answer: the next `limit` items of the same list. Only `limit`
  /// and `fields` may accompany it; an expired list answers 410 `cursor_expired`.
  public var cursor: String?
  /// Blend 2 to 5 strategies into one list (RC-58), interleaved by `share`. Not with `strategy`,
  /// `candidateIds` or `candidates`. The answer's strategy is `mix`.
  public var mix: [MixEntry]?
  /// Paid candidates placed at fixed positions among the organic items (RC-69): `{candidates: [{id, bid}], positions, minRelevance, max}`. Placed items answer `sponsored: true` and reason `sponsored`; always show the Sponsored label.
  public var sponsored: [String: Any]?
  /// RC-62, `visually_similar`: rank against this instead of the anchor's stored vector: `{space?, values?, text?}`: `values` (exactly the space's dimension) or `text` (a computed space).
  public var vector: [String: Any]?

  /// One component of a `mix`: the shares are relative and normalised to sum to 1.
  public struct MixEntry {
    public var strategy: String
    /// Greater than 0.
    public var share: Double
    /// Anchor item of this component alone.
    public var itemId: String?
    /// Anchor items of this component alone (at most 50).
    public var itemIds: [String]?
    /// Segment of this component alone (popular_in_segment).
    public var segmentId: String?
    public init(strategy: String, share: Double, itemId: String? = nil, itemIds: [String]? = nil, segmentId: String? = nil) {
      self.strategy = strategy; self.share = share; self.itemId = itemId; self.itemIds = itemIds; self.segmentId = segmentId
    }
    var body: [String: Any] {
      var b: [String: Any] = ["strategy": strategy, "share": share]
      if let itemId { b["itemId"] = itemId }
      if let itemIds { b["itemIds"] = itemIds }
      if let segmentId { b["segmentId"] = segmentId }
      return b
    }
  }

  public init(slot: String? = nil, catalog: String? = nil, strategy: String? = nil, itemId: String? = nil,
              limit: Int? = nil) {
    self.slot = slot; self.catalog = catalog; self.strategy = strategy; self.itemId = itemId; self.limit = limit
  }

  func body(subject: String?) -> [String: Any] {
    var b: [String: Any] = [:]
    let pairs: [(String, Any?)] = [
      ("subject", subject), ("slot", slot), ("catalog", catalog), ("strategy", strategy), ("itemId", itemId),
      ("segmentId", segmentId), ("candidateIds", candidateIds), ("candidates", candidates), ("seenIds", seenIds), ("filters", filters),
      ("rules", rules), ("limit", limit), ("purpose", purpose), ("fields", fields),
      ("paging", paging), ("cursor", cursor), ("mix", mix?.map { $0.body }), ("sponsored", sponsored),
      ("vector", vector),
    ]
    for (k, v) in pairs { if let v { b[k] = v } }
    return b
  }
}

/// The recommend response. Send `recId` with recommendation_shown / clicked / converted.
public struct Recommendations: Decodable {
  public var recId, strategy, fallback, variant: String?
  /// False when the list was built without the person's profile (no consent, or no signal).
  public var personalized: Bool? = nil
  public var items: [Item]
  /// Re-rank mode: candidates you sent that were left out, and why (seen, viewed, purchased, ...).
  public var removed: [Removed]? = nil
  /// Paged answers (RC-50): the cursor of the next page (send it as `cursor`); nil on the last page.
  public var nextCursor: String? = nil
  /// Blended answers (RC-58): how many items each component served.
  public var mix: [Served]? = nil

  /// What one component of a blended answer served.
  public struct Served: Decodable, Equatable {
    public var strategy: String
    public var share: Double
    public var served: Int
    /// Why it served nothing: `no_subject`, `no_consent`, `cold_start`, `unknown_item` ...
    public var fallback: String?
  }

  public struct Removed: Decodable, Equatable {
    public var id, reason: String
  }

  public struct Reason: Decodable, Equatable {
    /// `owner` is the followed owner behind a `followed_owner` reason.
    public var code, text, itemId, owner: String?
  }
  public struct Item: Decodable {
    public var id: String
    public var score: Double
    public var reason: Reason?
    public var title, url, image, currency: String?
    /// Blended answers (RC-58): the component (strategy) that supplied this item.
    public var strategy: String?
    public var price: Double?
    enum K: String, CodingKey { case id, itemId, score, reason, title, url, image, currency, price, strategy }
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
      strategy = try c.decodeIfPresent(String.self, forKey: .strategy)
    }
  }

  public init(
    recId: String?, strategy: String?, fallback: String?, items: [Item], variant: String? = nil,
    personalized: Bool? = nil
  ) {
    self.recId = recId; self.strategy = strategy; self.fallback = fallback; self.items = items
    self.variant = variant; self.personalized = personalized
  }

  enum K: String, CodingKey { case recId, strategy, fallback, variant, personalized, items, removed, nextCursor, mix }
  public init(from d: Decoder) throws {
    let c = try d.container(keyedBy: K.self)
    recId = try c.decodeIfPresent(String.self, forKey: .recId)
    strategy = try c.decodeIfPresent(String.self, forKey: .strategy)
    fallback = try c.decodeIfPresent(String.self, forKey: .fallback)
    variant = try c.decodeIfPresent(String.self, forKey: .variant)
    personalized = try c.decodeIfPresent(Bool.self, forKey: .personalized)
    items = try c.decodeIfPresent([Item].self, forKey: .items) ?? []
    removed = try c.decodeIfPresent([Removed].self, forKey: .removed)
    nextCursor = try c.decodeIfPresent(String.self, forKey: .nextCursor)
    mix = try c.decodeIfPresent([Served].self, forKey: .mix)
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

/// Flags ruleset v2 (docs/flags.md); mirrors engine/crates/experiment `Flag`.
public struct Flag: Decodable, Equatable {
  public struct Variant: Decodable, Equatable {
    public var key: String
    public var weight: Double
    /// Typed payload; nil = the variant key.
    public var value: JSONValue?
    public init(key: String, weight: Double, value: JSONValue? = nil) {
      self.key = key; self.weight = weight; self.value = value
    }
  }
  public struct Condition: Decodable, Equatable {
    /// `audience`, `environment`, `subject` or `trait.<name>`
    public var attr: String
    public var op: String
    public var value: JSONValue?
  }
  public struct Rule: Decodable, Equatable {
    public var id: String?
    public var conditions: [Condition]?
    public var variant: String?
    public var rolloutPct: Double?
    enum CodingKeys: String, CodingKey {
      case id, conditions, variant
      case rolloutPct = "rollout_pct"
    }
  }
  public var key: String
  public var enabled: Bool
  public var defaultVariant: String
  public var variants: [Variant]
  public var audience: String?
  public var rolloutPct: Double?
  public var type: String?
  public var rules: [Rule]?
  public var environments: [String]?
  public var startAt: String?
  public var endAt: String?
  /// AJ-83: raised each time an experiment on the flag starts or resumes; part of the exposure memory's key. Absent: 0.
  public var epoch: Int?

  enum CodingKeys: String, CodingKey {
    case key, enabled, variants, audience, type, rules, environments, epoch
    case defaultVariant = "default_variant"
    case rolloutPct = "rollout_pct"
    case startAt = "start_at"
    case endAt = "end_at"
  }

  public init(
    key: String, enabled: Bool, defaultVariant: String, variants: [Variant], audience: String? = nil,
    rolloutPct: Double? = nil, rules: [Rule]? = nil, environments: [String]? = nil
  ) {
    self.key = key; self.enabled = enabled; self.defaultVariant = defaultVariant
    self.variants = variants; self.audience = audience; self.rolloutPct = rolloutPct
    self.rules = rules; self.environments = environments
  }
}

struct FlagDoc: Decodable { var environment: String?; var flags: [Flag] }

/// One flag decision; `exposure` is true only for a random assignment (one `$exposure` is due).
public struct FlagDecision: Equatable {
  public var variant: String
  public var value: JSONValue
  public var exposure: Bool
}

/// Everything an evaluation may look at. `subject`: the account id once known, else anonymous id.
public struct FlagContext {
  public var subject: String
  public var personalization = true
  public var segments: [String] = []
  public var traits: [String: JSONValue] = [:]
  public var environment: String?
  /// Unix ms for the schedule check; nil skips it.
  public var now: Int64?
  public init(
    subject: String, personalization: Bool = true, segments: [String] = [],
    traits: [String: JSONValue] = [:], environment: String? = nil, now: Int64? = nil
  ) {
    self.subject = subject; self.personalization = personalization; self.segments = segments
    self.traits = traits; self.environment = environment; self.now = now
  }
}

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

  /// v1 signature kept for callers: no traits, environment or clock.
  public static func evaluate(_ f: Flag, subject: String, segments: [String] = []) -> (variant: String, exposure: Bool) {
    let d = evaluate(f, FlagContext(subject: subject, segments: segments))
    return (d.variant, d.exposure)
  }

  /// RFC 3339 to Unix ms; nil when malformed (the bound is then ignored, like the engine).
  static func parseMs(_ s: String?) -> Int64? {
    guard let s, !s.isEmpty else { return nil }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: s) { return Int64((d.timeIntervalSince1970 * 1000).rounded()) }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: s).map { Int64($0.timeIntervalSince1970) * 1000 }
  }

  /// One targeting condition; a missing attribute only satisfies the negative operators.
  public static func matches(_ c: Flag.Condition, _ ctx: FlagContext) -> Bool {
    var actual: JSONValue?
    switch c.attr {
    case "audience": actual = .array(ctx.segments.map { .string($0) })
    case "environment": actual = ctx.environment.map { .string($0) }
    case "subject": actual = .string(ctx.subject)
    default: if c.attr.hasPrefix("trait.") { actual = ctx.traits[String(c.attr.dropFirst(6))] }
    }
    if actual == .null { actual = nil }
    let want = c.value ?? .null
    var list = [want]
    if case .array(let a) = want { list = a }
    func anyIn(_ a: JSONValue) -> Bool {
      if case .array(let xs) = a { return xs.contains { list.contains($0) } }
      return list.contains(a)
    }
    func cmp(_ a: JSONValue) -> Int? {
      switch (a, want) {
      case (.number(let x), .number(let y)): return x == y ? 0 : (x < y ? -1 : 1)
      case (.string(let x), .string(let y)): return x == y ? 0 : (x < y ? -1 : 1)
      default: return nil
      }
    }
    switch c.op {
    case "exists", "known": return actual != nil
    case "not_exists", "unknown": return actual == nil
    case "not_in", "neq": return actual.map { !anyIn($0) } ?? true
    default: break
    }
    guard let a = actual else { return false }
    switch c.op {
    case "in", "eq": return anyIn(a)
    case "gt": return cmp(a).map { $0 > 0 } ?? false
    case "gte": return cmp(a).map { $0 >= 0 } ?? false
    case "lt": return cmp(a).map { $0 < 0 } ?? false
    case "lte": return cmp(a).map { $0 <= 0 } ?? false
    case "contains":
      if case .string(let s) = a, case .string(let n) = want { return s.contains(n) }
      if case .array(let xs) = a { return xs.contains(want) }
      return false
    default: return false
    }
  }

  /// Pure local evaluation of ruleset v2; mirrors the engine so server and SDK agree.
  public static func evaluate(_ f: Flag, _ ctx: FlagContext) -> FlagDecision {
    func decide(_ k: String, _ exposure: Bool) -> FlagDecision {
      FlagDecision(variant: k, value: f.variants.first { $0.key == k }?.value ?? .string(k), exposure: exposure)
    }
    let def = decide(f.defaultVariant, false)
    let total = f.variants.reduce(0) { $0 + $1.weight }
    if !ctx.personalization || !f.enabled || total == 0 || ctx.subject.isEmpty { return def }
    if let envs = f.environments, !envs.isEmpty {
      guard let e = ctx.environment, envs.contains(e) else { return def }
    }
    if let now = ctx.now {
      if let s = parseMs(f.startAt), now < s { return def }
      if let e = parseMs(f.endAt), now >= e { return def }
    }
    func split(_ pct: Double) -> FlagDecision {
      if bucket("rollout", f.key, ctx.subject) * 100 >= min(100, max(0, pct)) { return def }
      var at = bucket("variant", f.key, ctx.subject) * total
      for v in f.variants {
        if at < v.weight { return decide(v.key, true) }
        at -= v.weight
      }
      return def
    }
    for r in f.rules ?? [] where (r.conditions ?? []).allSatisfy({ matches($0, ctx) }) {
      if let v = r.variant { return decide(v, false) }
      return split(r.rolloutPct ?? 100)
    }
    if let a = f.audience, !a.isEmpty, !ctx.segments.contains(a) { return def }
    return split(f.rolloutPct ?? 100)
  }

  /// 'affinity:*' style glob: '*' matches any run of characters.
  public static func globMatch(_ pattern: String, _ s: String) -> Bool {
    let parts = pattern.components(separatedBy: "*").map { NSRegularExpression.escapedPattern(for: $0) }
    return s.range(of: "^" + parts.joined(separator: ".*") + "$", options: .regularExpression) != nil
  }
}
