import XCTest
@testable import Bivrotha
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// EV-48: install and update detection, the life-cycle events and the push receipts, driven by the
/// `appLifecycle` and `pushReceipts` sections of sdk/conformance.d/ev-p17.json.
final class AppLifecycleTests: XCTestCase {
  func tmp() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

  func fixture(_ name: String) throws -> [[String: Any]] {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("conformance.d/ev-p17.json")
    let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    return (root[name] as! [String: Any])["cases"] as! [[String: Any]]
  }

  static let kept: Set<String> = [
    "cold", "from", "previous_version", "previous_build", "link", "utm_source", "utm_medium",
    "message_id", "campaign_id", "journey_id", "channel", "action",
  ]

  /// [eventName, attributes] of every event the edge got, attributes narrowed to the ones the cases name.
  func shape(_ e: Edge) -> [[Any]] {
    e.bodies.flatMap { $0["events"]! }.map { ev in
      let a = (ev["attributes"] as? [String: Any] ?? [:]).filter { AppLifecycleTests.kept.contains($0.key) }
      return [ev["eventName"] as! String, a]
    }
  }

  func assertEvents(_ got: [[Any]], _ want: [Any], _ name: String) {
    XCTAssertEqual(got.count, want.count, name)
    for (g, w) in zip(got, want) {
      let w = w as! [Any]
      XCTAssertEqual(g[0] as? String, w[0] as? String, name)
      XCTAssertEqual(NSDictionary(dictionary: g[1] as! [String: Any]), NSDictionary(dictionary: w[1] as! [String: Any]), name)
    }
  }

  func testAppLifecycleConformance() async throws {
    for c in try fixture("appLifecycle") {
      let name = c["name"] as! String
      let app = c["app"] as! [String: String]
      let dir = tmp()
      let verFile = dir.appendingPathComponent("bvr_ver.json")
      if let s = c["stored"] as? [String: String] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(s).write(to: verFile)
      }
      let e = Edge()
      let bvr = Bivrotha(
        propertyKey: "pk", directory: dir, batchSize: 100, transport: e.transport,
        host: HostInfo(os: "ios", appVersion: app["version"], appBuild: app["build"]),
        autoLifecycle: c["autoLifecycle"] as? Bool ?? true)
      if c["consent"] as? String == "granted" { await bvr.setConsent(.granted) }
      for s in c["steps"] as! [[String: Any]] where bvr.autoLifecycle {
        switch s["do"] as! String {
        case "start":
          await bvr.trackInstallOrUpdate()
          await bvr.appOpened(cold: true)
        case "foreground": await bvr.appOpened(cold: false)
        case "background": await bvr.appBackgrounded()
        default: await bvr.openURL(URL(string: s["url"] as! String)!)
        }
      }
      await bvr.flush()
      assertEvents(shape(e), (c["expect"] as! [String: Any])["events"] as! [Any], name)
      let stored = (try? Data(contentsOf: verFile)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
      let want = ((c["expect"] as! [String: Any])["stored"] ?? c["stored"]) as? [String: String]
      XCTAssertEqual(stored, want, name)
    }
  }

  func testVersionSeenBeforeConsentIsWrittenWhenGranted() async {
    let dir = tmp()
    let e = Edge()
    let bvr = Bivrotha(
      propertyKey: "pk", directory: dir, batchSize: 100, transport: e.transport,
      host: HostInfo(os: "ios", appVersion: "2.4.1", appBuild: "311"))
    let sent = await bvr.trackInstallOrUpdate()
    XCTAssertEqual(sent, "installed")
    XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path)) // nothing on disk before consent
    await bvr.setConsent(.granted)
    XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("bvr_ver.json").path))
    await bvr.flush()
    XCTAssertEqual(shape(e).map { $0[0] as! String }, ["app_installed"])
  }

  func testAppWithoutAVersionSaysNothingAboutInstalls() async {
    let e = Edge()
    let bvr = Bivrotha(propertyKey: "pk", directory: tmp(), transport: e.transport, host: HostInfo(os: "ios"))
    await bvr.setConsent(.granted)
    let sent = await bvr.trackInstallOrUpdate()
    XCTAssertNil(sent)
    await bvr.flush()
    XCTAssertTrue(e.bodies.isEmpty)
  }

  func testPushReceiptsConformance() async throws {
    for c in try fixture("pushReceipts") {
      let name = c["name"] as! String
      let e = Edge()
      let bvr = Bivrotha(propertyKey: "pk", directory: tmp(), batchSize: 100, transport: e.transport)
      if c["consent"] as? String == "granted" { await bvr.setConsent(.granted) }
      for s in c["steps"] as! [[String: Any]] {
        if s["do"] as? String == "pushReceived" { await bvr.pushReceived(s["payload"]) }
        else { await bvr.pushOpened(s["payload"], action: s["action"] as? String) }
      }
      await bvr.flush()
      assertEvents(shape(e), (c["expect"] as! [String: Any])["events"] as! [Any], name)
    }
  }
}
