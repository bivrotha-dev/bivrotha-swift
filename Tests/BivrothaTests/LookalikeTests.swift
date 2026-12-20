import XCTest
@testable import Bivrotha
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The lookalike section of sdk/conformance.json (testdata/ in the mirror).
final class LookalikeTests: XCTestCase {
  func fixture(_ section: String = "lookalike") throws -> [[String: Any]] {
    let here = URL(fileURLWithPath: #filePath)
    let pkg = here.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let mirror = pkg.appendingPathComponent("testdata/conformance.json")
    let url = FileManager.default.fileExists(atPath: mirror.path)
      ? mirror : pkg.deletingLastPathComponent().appendingPathComponent("conformance.json")
    let whole = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    return (whole[section] as! [String: Any])["cases"] as! [[String: Any]]
  }

  func testConformance() async throws {
    for c in try fixture() {
      let name = c["name"] as! String
      var seen: [NSDictionary] = []
      let want = c["request"] as? [String: Any]
      let status = c["status"] as? Int ?? 200
      let reply = try JSONSerialization.data(withJSONObject: c["response"] ?? [:], options: .fragmentsAllowed)
      let fetch: Bivrotha.Fetcher = { r in
        var rec: [String: Any] = [
          "method": r.httpMethod ?? "", "path": r.url!.path,
          "body": try JSONSerialization.jsonObject(with: r.httpBody ?? Data("null".utf8)),
        ]
        if let h = want?["headers"] as? [String: String] {
          rec["headers"] = h.keys.reduce(into: [String: String]()) { $0[$1] = r.value(forHTTPHeaderField: $1) ?? "" }
        }
        seen.append(rec as NSDictionary)
        return (reply, HTTPURLResponse(url: r.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
      }
      let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      let bv = Bivrotha(propertyKey: "pk", directory: dir, endpoint: "https://e", fetcher: fetch)
      if let t = c["visitorToken"] as? String { bv.setVisitorToken(t) }
      let call = c["call"] as! [String: Any]
      let opts = call["options"] as? [String: Any] ?? [:]
      do {
        let out: [String: Any]
        if call["op"] as? String == "lookalike" {
          out = try await bv.lookalike(call["context"] as? [String: Any], options: opts)
        } else {
          out = try await bv.lookalikeScore(seed: call["seed"] as! String, options: opts)
        }
        XCTAssertNil(c["error"], "\(name): want error")
        // result == response; compared after the same JSON round trip the fake edge applied
        let wantOut = try JSONSerialization.jsonObject(with: reply) as? NSDictionary
        XCTAssertEqual(out as NSDictionary, wantOut, name)
        XCTAssertEqual(seen, [want! as NSDictionary], name)
      } catch {
        if let typed = c["error"] as? [String: Any] {
          guard case .api(let st, let code, _, _)? = error as? BivrothaError else { XCTFail("\(name): \(error)"); continue }
          XCTAssertEqual(st, typed["status"] as! Int, name)
          XCTAssertEqual(code, typed["code"] as! String, name)
          XCTAssertEqual(seen, [want! as NSDictionary], name)
        } else {
          XCTAssertEqual(c["error"] as? Bool, true, "\(name): \(error)")
          XCTAssertTrue(seen.isEmpty, name)
        }
      }
    }
  }

  /// The recommend section: candidates pass through, removed comes back typed.
  func testRecommendConformance() async throws {
    for c in try fixture("recommend") {
      let name = c["name"] as! String
      let call = (c["call"] as! [String: Any])["body"] as! [String: Any]
      let want = (c["request"] as! [String: Any])["body"] as! [String: Any]
      var sent: [String: Any] = [:]
      let reply = try JSONSerialization.data(withJSONObject: c["response"]!)
      let fetch: Bivrotha.Fetcher = { r in
        sent = try JSONSerialization.jsonObject(with: r.httpBody!) as! [String: Any]
        XCTAssertEqual(r.url!.path, (c["request"] as! [String: Any])["path"] as? String, name)
        return (reply, HTTPURLResponse(url: r.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
      }
      let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      let bv = Bivrotha(propertyKey: "pk", directory: dir, endpoint: "https://e", fetcher: fetch)
      await bv.setConsent(.granted)
      var q = RecommendRequest(catalog: call["catalog"] as? String, limit: call["limit"] as? Int)
      q.candidates = call["candidates"] as? [[String: Any]]
      let out = try await bv.recommendations(q)
      // subject is the SDK's own (consent-gated); the rest of the body passes through
      for k in ["catalog", "candidates", "limit"] {
        XCTAssertEqual(sent[k] as? NSObject, want[k] as? NSObject, "\(name): \(k)")
      }
      let result = c["result"] as! [String: Any]
      // most cases of the section do not name `removed`; the ones that do pin it
      if let rows = result["removed"] as? [[String: String]] {
        XCTAssertEqual(out.removed, rows.map { Recommendations.Removed(id: $0["id"]!, reason: $0["reason"]!) }, name)
      }
      XCTAssertEqual(out.recId, result["recId"] as? String, name)
      XCTAssertEqual(out.strategy, result["strategy"] as? String, name)
      XCTAssertEqual(out.variant, result["variant"] as? String, name)
      XCTAssertEqual(out.fallback, result["fallback"] as? String, name)
      XCTAssertEqual(out.personalized, result["personalized"] as? Bool, name)
    }
  }
}
