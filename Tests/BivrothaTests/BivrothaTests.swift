import XCTest
@testable import Bivrotha
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class Edge {
  /// The events of each accepted batch with its `defaults` applied (the long form).
  var bodies: [[String: [[String: Any]]]] = []
  /// The bodies as sent, with `defaults` (EV-20).
  var raw: [[String: Any]] = []
  var status = 200
  var urls: [String] = []
  var appHeaders: [String?] = []
  var fail = false
  func transport(_ r: URLRequest) async throws -> HTTPURLResponse {
    if fail { throw URLError(.notConnectedToInternet) }
    urls.append(r.url!.absoluteString)
    appHeaders.append(r.value(forHTTPHeaderField: "X-Bivrotha-App"))
    let body = try JSONSerialization.jsonObject(with: r.httpBody!) as! [String: Any]
    raw.append(body)
    bodies.append(["events": Edge.applyDefaults(body)])
    return HTTPURLResponse(url: r.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
  }
}

extension Edge {
  /// Subject, context and provenance merge one level deep; every other key is a whole value the event's own wins over.
  static func applyDefaults(_ body: [String: Any]) -> [[String: Any]] {
    let d = body["defaults"] as? [String: Any] ?? [:]
    return (body["events"] as! [[String: Any]]).map { ev in
      var out = ev
      for (k, v) in d where k != "sentAt" {
        if let dv = v as? [String: Any], ["context", "subject", "provenance"].contains(k) {
          out[k] = dv.merging(ev[k] as? [String: Any] ?? [:]) { _, own in own }
        } else if ev[k] == nil { out[k] = v }
      }
      return out
    }
  }
}

final class BivrothaTests: XCTestCase {
  func tmp() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

  func testNothingSentBeforeConsent() async {
    let e = Edge(), d = tmp()
    let c = Bivrotha(propertyKey: "pk", directory: d, endpoint: "https://e/", transport: e.transport)
    await c.track("a")
    await c.flush()
    XCTAssertTrue(e.bodies.isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: d.path))
    await c.setConsent(.granted)
    XCTAssertEqual(e.urls, ["https://e/v1/batch?k=pk"])
    let ev = e.bodies[0]["events"]![0]
    XCTAssertEqual(ev["eventName"] as? String, "a")
    XCTAssertEqual((ev["provenance"] as? [String: String])?["sdk"], "bivrotha-swift")
  }

  func testDeniedDrops() async {
    let e = Edge()
    let c = Bivrotha(propertyKey: "pk", directory: tmp(), transport: e.transport)
    await c.setConsent(.denied)
    await c.track("a")
    await c.setConsent(.granted)
    XCTAssertTrue(e.bodies.isEmpty)
  }

  func testDiskQueueSurvivesRestart() async {
    let e = Edge(), d = tmp()
    e.fail = true
    let c1 = Bivrotha(propertyKey: "pk", directory: d, transport: e.transport)
    await c1.setConsent(.granted)
    await c1.track("a"); await c1.track("b")
    e.fail = false
    let c2 = Bivrotha(propertyKey: "pk", directory: d, transport: e.transport)
    await c2.setConsent(.granted)
    XCTAssertEqual(e.bodies[0]["events"]!.map { $0["eventName"] as! String }, ["a", "b"])
  }

  func testRevokePurges() async {
    let e = Edge(), d = tmp()
    e.status = 503
    let c = Bivrotha(propertyKey: "pk", directory: d, transport: e.transport)
    await c.setConsent(.granted)
    await c.track("a")
    XCTAssertTrue(FileManager.default.fileExists(atPath: d.appendingPathComponent("bvr_q.json").path))
    e.status = 200
    await c.setConsent(.denied)
    XCTAssertFalse(FileManager.default.fileExists(atPath: d.appendingPathComponent("bvr_q.json").path))
    XCTAssertEqual(e.bodies.last!["events"]![0]["eventName"] as? String, "consent.revoke")
  }

  // The one mobile suite, shared with every mobile SDK: sdk/conformance.json (mobile section)
  func testSharedConformance() async throws {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("conformance.json")
    let root = (try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any])["mobile"] as! [String: Any]
    let cases = root["cases"] as! [[String: Any]]
    let inv = root["invariants"] as! [String: Any]
    XCTAssertFalse(cases.isEmpty)
    for v in root["bucket"] as! [[String: String]] {
      XCTAssertEqual(String(format: "%.12f", Flags.bucket(v["salt"]!, v["flag"]!, v["subject"]!)), v["value"]!)
    }
    for c in cases {
      // a case that `requires` an ability (e.g. "timer": a fake clock) is skipped: this runner has none
      if c["requires"] != nil { continue }
      let name = c["name"] as! String
      let e = Edge(), d = tmp()
      var offline = false
      var failing = false
      let transport: Bivrotha.Transport = { r in
        if offline { throw URLError(.notConnectedToInternet) }
        // only accepted (2xx) batches are recorded
        if failing { return HTTPURLResponse(url: r.url!, statusCode: 503, httpVersion: nil, headerFields: nil)! }
        return try await e.transport(r)
      }
      let mk = { Bivrotha(propertyKey: "pk", directory: d, endpoint: "https://e", transport: transport) }
      var client = mk()
      for st in c["steps"] as! [[String: Any]] {
        switch st["do"] as! String {
        case "track": for _ in 0..<(st["times"] as? Int ?? 1) { await client.track(st["name"] as! String) }
        case "flush": await client.flush()
        case "consent": await client.setConsent(ConsentStatus(rawValue: st["state"] as! String)!)
        case "net": offline = st["state"] as? String == "offline"; failing = st["state"] as? String == "503"
        case "restart": client = mk()
        default: XCTFail("\(name): unknown step")
        }
      }
      let want = c["expect"] as! [String: Any]
      let sent = e.bodies.map { $0["events"]!.map { $0["eventName"] as! String } }
      if let w = want["sent"] as? [[String]] { XCTAssertEqual(sent, w, name) }
      if let w = want["sentCounts"] as? [Int] { XCTAssertEqual(sent.map(\.count), w, name) }
      let re = try NSRegularExpression(pattern: inv["eventId"] as! String)
      for ev in e.bodies.flatMap({ $0["events"]! }) {
        let id = ev["eventId"] as! String
        XCTAssertNotNil(re.firstMatch(in: id, range: NSRange(id.startIndex..., in: id)), name)
        XCTAssertTrue((ev["purposes"] as? [String] ?? []).contains(inv["purpose"] as! String), name)
        XCTAssertEqual(ev["schemaVersion"] as? Int, inv["schemaVersion"] as? Int, name)
      }
      if let p = want["path"] as? String { XCTAssertEqual(e.urls.first, "https://e" + p, name) }
      // EV-20: the first accepted body carries the shared fields once, plus sentAt
      if let w = want["wire"] as? [String: [String]], let body = e.raw.first {
        let defaults = body["defaults"] as? [String: Any] ?? [:]
        for k in w["defaults"] ?? [] { XCTAssertNotNil(defaults[k], "\(name): defaults.\(k)") }
        for ev in body["events"] as! [[String: Any]] {
          for k in w["eventsOmit"] ?? [] { XCTAssertNil(ev[k], "\(name): \(k) hoisted") }
        }
      }
      let q = d.appendingPathComponent("bvr_q.json")
      if want["storageEmpty"] as? Bool == true { XCTAssertFalse(FileManager.default.fileExists(atPath: d.path), name) }
      if want["queueEmpty"] as? Bool == true {
        let rows = (try? Data(contentsOf: q)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [Any] } ?? []
        XCTAssertTrue(rows.isEmpty, name)
      }
    }
  }

  // The app id header (EV-70): sdk/conformance.json "appId" section; a case naming `sdks` without swift is skipped.
  func testAppIdConformance() async throws {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("conformance.json")
    let root = (try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any])["appId"] as! [String: Any]
    for c in root["cases"] as! [[String: Any]] {
      if let sdks = c["sdks"] as? [String], !sdks.contains("swift") { continue }
      let name = c["name"] as! String
      let e = Edge()
      let client = Bivrotha(propertyKey: "pk", directory: tmp(), endpoint: "https://e", transport: e.transport, appId: c["appId"] as? String)
      for st in c["steps"] as! [[String: Any]] {
        switch st["do"] as! String {
        case "track": await client.track(st["name"] as! String)
        case "flush": await client.flush()
        case "consent": await client.setConsent(ConsentStatus(rawValue: st["state"] as! String)!)
        default: XCTFail("\(name): unknown step")
        }
      }
      XCTAssertFalse(e.appHeaders.isEmpty, name)
      let want = (c["expect"] as! [String: Any])["header"] as? String
      for h in e.appHeaders { XCTAssertEqual(h, want, name) }
    }
  }
}
