import XCTest
@testable import Bivrotha

/// The lookalike section of sdk/conformance.json (testdata/ in the mirror).
final class LookalikeTests: XCTestCase {
  func fixture() throws -> [[String: Any]] {
    let here = URL(fileURLWithPath: #filePath)
    let pkg = here.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let mirror = pkg.appendingPathComponent("testdata/conformance.json")
    let url = FileManager.default.fileExists(atPath: mirror.path)
      ? mirror : pkg.deletingLastPathComponent().appendingPathComponent("conformance.json")
    let whole = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    return (whole["lookalike"] as! [String: Any])["cases"] as! [[String: Any]]
  }

  func testConformance() async throws {
    for c in try fixture() {
      let name = c["name"] as! String
      var seen: [NSDictionary] = []
      let reply = try JSONSerialization.data(withJSONObject: c["response"] ?? [:], options: .fragmentsAllowed)
      let fetch: Bivrotha.Fetcher = { r in
        seen.append([
          "method": r.httpMethod ?? "", "path": r.url!.path,
          "body": try JSONSerialization.jsonObject(with: r.httpBody ?? Data("null".utf8)),
        ])
        return (reply, HTTPURLResponse(url: r.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
      }
      let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      let bv = Bivrotha(propertyKey: "pk", directory: dir, endpoint: "https://e", fetcher: fetch)
      let call = c["call"] as! [String: Any]
      let opts = call["options"] as? [String: Any] ?? [:]
      do {
        let out: [String: Any]
        if call["op"] as? String == "lookalike" {
          out = try await bv.lookalike(call["context"] as? [String: Any], options: opts)
        } else {
          out = try await bv.lookalikeScore(seed: call["seed"] as! String, options: opts)
        }
        XCTAssertNotEqual(c["error"] as? Bool, true, "\(name): want error")
        // result == response; compared after the same JSON round trip the fake edge applied
        let want = try JSONSerialization.jsonObject(with: reply) as? NSDictionary
        XCTAssertEqual(out as NSDictionary, want, name)
        XCTAssertEqual(seen, [c["request"] as! NSDictionary], name)
      } catch {
        XCTAssertEqual(c["error"] as? Bool, true, "\(name): \(error)")
        XCTAssertTrue(seen.isEmpty, name)
      }
    }
  }
}
