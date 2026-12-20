import XCTest
@testable import Bivrotha
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// RC-50 paging and RC-58 mix: the typed request fields, the answer's `nextCursor`, `mix` and each
/// item's `strategy`, and `recommendationPages` (sdk/conformance.d/rc-p21.json, `requestsClient`).
final class RecommendPagingTests: XCTestCase {
  func tmp() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

  let pages = [
    #"{"recId":"r","strategy":"mix","mix":[{"strategy":"for_you","share":0.5,"served":1},{"strategy":"newest","share":0.5,"served":1,"fallback":"cold_start"}],"#
      + #""items":[{"id":"a","score":0.5,"strategy":"for_you"},{"id":"b","score":0.5,"strategy":"newest"}],"nextCursor":"c1"}"#,
    #"{"recId":"r","strategy":"mix","items":[{"id":"c","score":0.5,"strategy":"for_you"}],"nextCursor":"c2"}"#,
    #"{"recId":"r","strategy":"mix","items":[{"id":"d","score":0.5}]}"#,
  ]

  func testPagesFollowTheCursorUntilItIsAbsent() async throws {
    var bodies: [[String: Any]] = []
    let fetch: Bivrotha.Fetcher = { r in
      let b = try JSONSerialization.jsonObject(with: r.httpBody!) as! [String: Any]
      let page = (b["cursor"] as? String).map { $0 == "c1" ? 1 : 2 } ?? 0
      bodies.append(b)
      return (Data(self.pages[page].utf8), HTTPURLResponse(url: r.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let c = Bivrotha(propertyKey: "pk", directory: tmp(), endpoint: "https://e", transport: Edge().transport, fetcher: fetch)
    await c.setConsent(.granted)
    c.setPersonalization(true)
    var q = RecommendRequest(slot: "grid", limit: 2)
    q.fields = ["price"]
    var got: [[String]] = []
    var first: Recommendations?
    for try await page in c.recommendationPages(q) {
      first = first ?? page
      got.append(page.items.map(\.id))
    }
    XCTAssertEqual(got, [["a", "b"], ["c"], ["d"]])
    XCTAssertEqual(first?.nextCursor, "c1")
    XCTAssertEqual(first?.items.map(\.strategy), ["for_you", "newest"])
    XCTAssertEqual(first?.mix, [
      Recommendations.Served(strategy: "for_you", share: 0.5, served: 1, fallback: nil),
      Recommendations.Served(strategy: "newest", share: 0.5, served: 1, fallback: "cold_start"),
    ])
    XCTAssertEqual(bodies.count, 3)
    XCTAssertEqual(bodies[0]["paging"] as? Bool, true)
    XCTAssertEqual(bodies[0]["slot"] as? String, "grid")
    XCTAssertNotNil(bodies[0]["subject"])
    // a cursor continues its list: only limit, fields and cursor, never the subject
    for (i, cursor) in [(1, "c1"), (2, "c2")] {
      XCTAssertEqual(Set(bodies[i].keys), ["cursor", "limit", "fields"])
      XCTAssertEqual(bodies[i]["cursor"] as? String, cursor)
      XCTAssertEqual(bodies[i]["limit"] as? Int, 2)
    }
  }

  func testMixIsSentAsGiven() async throws {
    let r = ReadEdge(), e = Edge()
    r.routes["/v1/recommend"] = #"{"strategy":"mix","items":[]}"#
    let c = Bivrotha(propertyKey: "pk", directory: tmp(), endpoint: "https://e", transport: e.transport, fetcher: r.fetch)
    await c.setConsent(.granted)
    var q = RecommendRequest(slot: "home")
    q.mix = [.init(strategy: "for_you", share: 3), .init(strategy: "similar", share: 1, itemId: "sku-1")]
    _ = try await c.recommendations(q)
    let body = try JSONSerialization.jsonObject(with: r.requests.last!.httpBody!) as! [String: Any]
    let mix = body["mix"] as! [[String: Any]]
    XCTAssertEqual(mix.map { $0["strategy"] as? String }, ["for_you", "similar"])
    XCTAssertEqual(mix.map { $0["share"] as? Double }, [3, 1])
    XCTAssertEqual(mix[1]["itemId"] as? String, "sku-1")
    XCTAssertNil(mix[0]["itemId"])
  }
}
