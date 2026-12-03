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
}
