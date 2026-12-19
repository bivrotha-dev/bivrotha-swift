import XCTest
@testable import Bivrotha
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class ParityTests: XCTestCase {
  func tmp() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  }

  func testGroupAndAliasAndLifecycle() async {
    let e = Edge()
    let c = Bivrotha(propertyKey: "pk", directory: tmp(), batchSize: 1, transport: e.transport)
    await c.setConsent(.granted)
    await c.group("g1", ["plan": .string("pro")])
    await c.alias("old")
    await c.appOpened(cold: true)
    await c.appBackgrounded()
    let evs = e.bodies.flatMap { $0["events"]! }
    let names = evs.map { $0["eventName"] as! String }
    XCTAssertEqual(names, ["group", "alias", "app_opened", "app_backgrounded"])
    XCTAssertEqual((evs[1]["attributes"] as? [String: Any])?["$group_id"] as? String, "g1")
    XCTAssertEqual((evs[1]["attributes"] as? [String: Any])?["previousId"] as? String, "old")
  }

  func testKillSwitchDropsEverything() async throws {
    let e = Edge()
    let fetch: Bivrotha.Fetcher = { r in
      XCTAssertTrue(r.url!.absoluteString.hasSuffix("/v1/sdk-config?k=pk"))
      let ok = HTTPURLResponse(url: r.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
      return (Data(#"{"enabled":false}"#.utf8), ok)
    }
    let c = Bivrotha(propertyKey: "pk", directory: tmp(), transport: e.transport, fetcher: fetch)
    await c.track("held")
    let cfg = try await c.refreshConfig()
    XCTAssertEqual(cfg["enabled"], .bool(false))
    await c.setConsent(.granted)
    await c.track("a")
    await c.flush()
    XCTAssertTrue(e.bodies.isEmpty)
  }
}
