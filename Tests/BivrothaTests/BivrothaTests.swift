import XCTest
@testable import Bivrotha

final class Edge {
  var bodies: [[String: [[String: Any]]]] = []
  var status = 200
  var urls: [String] = []
  var fail = false
  func transport(_ r: URLRequest) async throws -> HTTPURLResponse {
    if fail { throw URLError(.notConnectedToInternet) }
    urls.append(r.url!.absoluteString)
    bodies.append(try JSONSerialization.jsonObject(with: r.httpBody!) as! [String: [[String: Any]]])
    return HTTPURLResponse(url: r.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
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

  // Shared with sdk/react-native: sdk/react-native/mobile-conformance.json
  func testSharedConformance() async throws {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("react-native/mobile-conformance.json")
    let cases = (try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any])["cases"] as! [[String: Any]]
    XCTAssertFalse(cases.isEmpty)
    for c in cases {
      let name = c["name"] as! String
      let e = Edge(), d = tmp()
      var offline = false
      e.status = 200
      let transport: Bivrotha.Transport = { r in
        if offline { throw URLError(.notConnectedToInternet) }
        return try await e.transport(r)
      }
      let mk = { Bivrotha(propertyKey: "pk", directory: d, endpoint: "https://e", transport: transport) }
      var client = mk()
      for st in c["steps"] as! [[String: String]] {
        switch st["do"]! {
        case "track": await client.track(st["name"]!)
        case "flush": await client.flush()
        case "consent": await client.setConsent(ConsentStatus(rawValue: st["state"]!)!)
        case "net": offline = st["state"] == "offline"; e.status = st["state"] == "503" ? 503 : 200
        case "restart": client = mk()
        default: XCTFail("\(name): unknown step")
        }
      }
      let want = c["expect"] as! [String: Any]
      let sent = e.bodies.map { $0["events"]!.map { $0["eventName"] as! String } }
      XCTAssertEqual(sent, want["sent"] as! [[String]], name)
      if let p = want["path"] as? String { XCTAssertEqual(e.urls.first, "https://e" + p, name) }
      let q = d.appendingPathComponent("bvr_q.json")
      if want["storageEmpty"] as? Bool == true { XCTAssertFalse(FileManager.default.fileExists(atPath: d.path), name) }
      if want["queueEmpty"] as? Bool == true {
        let rows = (try? Data(contentsOf: q)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [Any] } ?? []
        XCTAssertTrue(rows.isEmpty, name)
      }
    }
  }
}
