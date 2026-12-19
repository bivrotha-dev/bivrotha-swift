import XCTest
@testable import Bivrotha
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// EV-18 eventIdFrom, EV-20 batch defaults, DX-107 trace, EV-21/22 typed context and session id:
/// the shared sections of sdk/conformance.json, then focused cases.
final class ContextTests: XCTestCase {
  func tmp() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

  func section(_ name: String) throws -> [String: Any] {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("conformance.json")
    return (try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any])[name] as! [String: Any]
  }

  func cases(_ name: String) throws -> [[String: Any]] {
    // a case naming `sdks` without swift is not for this runner
    (try section(name)["cases"] as! [[String: Any]]).filter { ($0["sdks"] as? [String])?.contains("swift") ?? true }
  }

  func testEventIdFromConformance() throws {
    let all = try cases("eventIdFrom")
    XCTAssertFalse(all.isEmpty)
    for c in all {
      let id = try eventIdFrom(c["namespace"] as! String, parts: c["parts"] as! [String])
      XCTAssertEqual(id, c["expected"] as? String, c["name"] as! String)
    }
    XCTAssertEqual(try eventIdFrom("orders", "shop-1", "o-1"), "d72073ef-d70a-5982-b204-85f530e3f834")
    XCTAssertThrowsError(try eventIdFrom("", "x"))
  }

  func testTraceConformance() async throws {
    for c in try cases("trace") {
      if c["requestHeader"] != nil { continue } // server middleware only
      let name = c["name"] as! String
      for perEvent in [false, true] {
        let e = Edge()
        let given = c["traceparent"] as? String
        let client = Bivrotha(
          propertyKey: "pk", directory: tmp(), endpoint: "https://e", transport: e.transport,
          traceparent: perEvent ? nil : { given })
        await client.setConsent(.granted)
        if perEvent { await client.track("t", traceparent: given) } else { await client.track("t") }
        await client.flush()
        let ev = e.bodies.flatMap { $0["events"]! }
        XCTAssertEqual(ev.count, 1, name) // an invalid value never drops the event
        let want = (c["expect"] as! [String: Any])["traceparent"] as? String
        XCTAssertEqual(ev[0]["traceparent"] as? String, want, name)
      }
    }
  }

  func testThrowingTraceparentOptionSendsNone() async {
    struct Boom: Error {}
    let e = Edge()
    let c = Bivrotha(propertyKey: "pk", directory: tmp(), transport: e.transport, traceparent: { throw Boom() })
    await c.setConsent(.granted)
    await c.track("a")
    await c.flush()
    let ev = e.bodies.flatMap { $0["events"]! }
    XCTAssertEqual(ev.count, 1)
    XCTAssertNil(ev[0]["traceparent"])
  }

  func testTypedContextConformance() async throws {
    for c in try cases("typedContext") {
      let name = c["name"] as! String
      // init options other than sessionId (surface, app, host) are for the browser and react-native SDKs
      let opts = c["init"] as? [String: Any] ?? [:]
      if opts.keys.contains(where: { $0 != "sessionId" }) { continue }
      let e = Edge()
      let host = opts["sessionId"] as? String
      let client = Bivrotha(
        propertyKey: "pk", directory: tmp(), endpoint: "https://e", transport: e.transport,
        sessionId: host.map { h in { h } })
      for st in c["steps"] as! [[String: Any]] {
        switch st["do"] as! String {
        case "track": await client.track(st["name"] as! String)
        case "flush": await client.flush()
        case "consent": await client.setConsent(ConsentStatus(rawValue: st["state"] as! String)!)
        default: XCTFail("\(name): unknown step")
        }
      }
      let want = c["expect"] as! [String: Any]
      let evs = e.bodies.flatMap { $0["events"]! }
      let sent = e.bodies.map { $0["events"]!.map { $0["eventName"] as! String } }
      XCTAssertEqual(sent, want["sent"] as? [[String]], name)
      let ids = evs.map { ($0["context"] as! [String: Any])["sessionId"] as? String }
      if let s = want["sessionId"] as? String {
        if s == "same" { XCTAssertEqual(Set(ids.map { $0 ?? "" }).count, 1, name); XCTAssertNotNil(ids[0], name) }
        else { XCTAssertEqual(ids, ids.map { _ in s }, name) }
      }
    }
  }

  func testSessionRollsOnTheLocalThenRemoteTimeout() async throws {
    var t = Date(timeIntervalSince1970: 1_800_000_000)
    let e = Edge()
    let fetch: Bivrotha.Fetcher = { r in
      (Data(#"{"sessionTimeoutSeconds":120}"#.utf8), HTTPURLResponse(url: r.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let c = Bivrotha(
      propertyKey: "pk", directory: tmp(), batchSize: 1, transport: e.transport, fetcher: fetch,
      sessionTimeoutSeconds: 600, now: { t })
    await c.setConsent(.granted)
    func sid() -> String? { (e.bodies.last!["events"]!.last!["context"] as! [String: Any])["sessionId"] as? String }
    await c.track("a"); let first = sid()
    t += 500; await c.track("b")
    XCTAssertEqual(sid(), first) // inside the 600 s timeout
    t += 700; await c.track("c")
    let second = sid()
    XCTAssertNotEqual(second, first) // past it
    _ = try await c.refreshConfig() // the property's 120 s wins over the init value
    t += 200; await c.track("d")
    let third = sid()
    XCTAssertNotEqual(third, second)
    t += 100; await c.track("e")
    XCTAssertEqual(sid(), third)
    c.reset()
    await c.track("f")
    XCTAssertNotNil(sid())
  }

  func testRemoteSessionTimeoutOutOfRangeIsIgnored() async throws {
    var t = Date(timeIntervalSince1970: 1_800_000_000)
    let e = Edge()
    let fetch: Bivrotha.Fetcher = { r in
      (Data(#"{"sessionTimeoutSeconds":5}"#.utf8), HTTPURLResponse(url: r.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let c = Bivrotha(propertyKey: "pk", directory: tmp(), batchSize: 1, transport: e.transport, fetcher: fetch, now: { t })
    await c.setConsent(.granted)
    _ = try await c.refreshConfig()
    await c.track("a")
    t += 60
    await c.track("b")
    let ids = e.bodies.flatMap { $0["events"]! }.map { ($0["context"] as! [String: Any])["sessionId"] as! String }
    XCTAssertEqual(ids[0], ids[1])
  }

  func testTypedContextFieldsNetworkScreenAndCampaign() async {
    let e = Edge()
    let host = HostInfo(
      os: "ios", osVersion: "18.1", deviceModel: "iPhone17,2", appName: "buyer", appVersion: "3.2.0",
      appBuild: "412", appNamespace: "com.example.buyer", installSource: "store")
    let c = Bivrotha(propertyKey: "pk", directory: tmp(), batchSize: 1, transport: e.transport, host: host)
    await c.setConsent(.granted)
    c.setNetworkType("wifi")
    await c.screen("Home")
    await c.openURL(URL(string: "myapp://p?utm_source=mail&utm_campaign=spring&x=1")!)
    let evs = e.bodies.flatMap { $0["events"]! }
    let ctx = evs[0]["context"] as! [String: Any]
    XCTAssertEqual(ctx["surface"] as? String, "ios")
    XCTAssertEqual(ctx["app"] as? [String: String],
      ["name": "buyer", "version": "3.2.0", "build": "412", "namespace": "com.example.buyer", "installSource": "store"])
    XCTAssertEqual(ctx["os"] as? [String: String], ["name": "iOS", "version": "18.1"])
    XCTAssertEqual(ctx["device"] as? [String: String], ["model": "iPhone17,2", "type": "mobile"])
    XCTAssertEqual(ctx["network"] as? [String: String], ["type": "wifi"])
    XCTAssertEqual(ctx["screen"] as? [String: String], ["name": "Home"])
    XCTAssertNil(ctx["campaign"])
    let link = evs[1]["context"] as! [String: Any]
    XCTAssertEqual(link["campaign"] as? [String: String], ["source": "mail", "name": "spring"])
  }

  func testRevokeNoticeCarriesNoSession() async {
    let e = Edge()
    let c = Bivrotha(propertyKey: "pk", directory: tmp(), transport: e.transport)
    await c.setConsent(.granted)
    await c.setConsent(.denied)
    let ctx = e.bodies.last!["events"]![0]["context"] as! [String: Any]
    XCTAssertNil(ctx["sessionId"])
  }

  func testValidTraceparent() {
    let ok = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"
    XCTAssertEqual(validTraceparent(ok), ok)
    XCTAssertNil(validTraceparent(nil))
    XCTAssertNil(validTraceparent(ok.uppercased()))
    XCTAssertNil(validTraceparent("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7"))
    XCTAssertNil(validTraceparent("ff-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"))
  }

  func testToWireBatch() {
    let a: [String: Any] = ["eventName": "a", "purposes": ["P"], "subject": ["id": "1"], "context": ["l": "x", "s": "a"]]
    var b = a; b["eventName"] = "b"; b["context"] = ["l": "x", "s": "b"]
    let w = toWireBatch([a, b], sentAt: "2026-01-01T00:00:00.000Z")
    let d = w["defaults"] as! [String: Any]
    XCTAssertEqual(d["sentAt"] as? String, "2026-01-01T00:00:00.000Z")
    XCTAssertEqual(d["purposes"] as? [String], ["P"])
    XCTAssertEqual(d["subject"] as? [String: String], ["id": "1"])
    XCTAssertEqual(d["context"] as? [String: String], ["l": "x"])
    let evs = w["events"] as! [[String: Any]]
    XCTAssertNil(evs[0]["purposes"])
    XCTAssertNil(evs[0]["subject"])
    XCTAssertEqual(evs[1]["context"] as? [String: String], ["s": "b"])
    // one event hoists nothing; only sentAt rides along
    let one = toWireBatch([a], sentAt: "t")
    XCTAssertEqual(Set((one["defaults"] as! [String: Any]).keys), ["sentAt"])
    XCTAssertNotNil((one["events"] as! [[String: Any]])[0]["purposes"])
  }

  func testQueueWrittenByAnOlderSdkStillSends() async throws {
    let d = tmp(), e = Edge()
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    let old = #"[{"eventId":"018f3c1e-7b2a-7c4d-9e1f-2a3b4c5d6e7f","eventName":"old","schemaVersion":1,"occurredAt":"2026-01-01T00:00:00.000Z","subject":{"propertyIdScoped":"a"},"purposes":["PURPOSE_ANALYTICS"],"context":{"locale":"en_US","timezone":"UTC"},"attributes":{},"provenance":{"sdk":"bivrotha-swift","sdkVersion":"0.4.1"}}]"#
    try Data(old.utf8).write(to: d.appendingPathComponent("bvr_q.json"))
    let c = Bivrotha(propertyKey: "pk", directory: d, transport: e.transport)
    await c.setConsent(.granted)
    let ev = e.bodies.flatMap { $0["events"]! }
    XCTAssertEqual(ev.map { $0["eventName"] as? String }, ["old"])
    XCTAssertEqual((ev[0]["context"] as? [String: Any])?["locale"] as? String, "en_US")
    XCTAssertNotNil((e.raw[0]["defaults"] as? [String: Any])?["sentAt"])
  }
}
