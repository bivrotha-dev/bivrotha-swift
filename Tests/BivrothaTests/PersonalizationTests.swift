import XCTest
@testable import Bivrotha

/// Fake edge for read routes: path -> JSON body, every request recorded.
final class ReadEdge {
  var routes: [String: String] = [:]
  var requests: [URLRequest] = []
  var status = 200
  func fetch(_ r: URLRequest) async throws -> (Data, HTTPURLResponse) {
    requests.append(r)
    let body = routes.first { r.url!.path.hasSuffix($0.key) }?.value ?? "{}"
    return (Data(body.utf8), HTTPURLResponse(url: r.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
  }
}

final class PersonalizationTests: XCTestCase {
  func tmp() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
  let flagJSON = #"{"flags":[{"key":"checkout","enabled":true,"default_variant":"control","variants":[{"key":"treatment","weight":1}]}]}"#

  func make(_ r: ReadEdge, _ e: Edge, dir: URL? = nil) -> Bivrotha {
    Bivrotha(propertyKey: "pk", directory: dir ?? tmp(), endpoint: "https://e", batchSize: 1,
             transport: e.transport, fetcher: r.fetch)
  }

  func testFailsClosedWithoutPersonalization() async throws {
    let r = ReadEdge(), e = Edge()
    r.routes["/v1/flags"] = flagJSON
    let c = make(r, e)
    let v0 = await c.variant("checkout")
    XCTAssertEqual(v0, "control")
    await c.setConsent(.granted)
    let v1 = await c.variant("checkout", fallback: "off")
    XCTAssertEqual(v1, "off")
    let f = try await c.features(["*"])
    XCTAssertTrue(f.isEmpty)
    let recs = try await c.recommend(candidateIds: ["a"])
    XCTAssertTrue(recs.isEmpty)
    XCTAssertTrue(r.requests.isEmpty)
  }

  func testFlagsEvaluateLocallyWithOneExposure() async {
    let r = ReadEdge(), e = Edge()
    r.routes["/v1/flags"] = flagJSON
    let c = make(r, e)
    await c.setConsent(.granted)
    c.setPersonalization(true)
    let a = await c.variant("checkout"), b = await c.variant("checkout")
    XCTAssertEqual([a, b], ["treatment", "treatment"])
    XCTAssertEqual(r.requests.count, 1)
    let names = e.bodies.flatMap { $0["events"]! }.map { $0["eventName"] as! String }
    XCTAssertEqual(names.filter { $0 == "$exposure" }.count, 1)
  }

  func testFlagReadFailureReturnsFallback() async {
    let r = ReadEdge(), e = Edge()
    r.status = 500
    let c = make(r, e)
    await c.setConsent(.granted)
    c.setPersonalization(true)
    let v = await c.variant("checkout", fallback: "safe")
    XCTAssertEqual(v, "safe")
  }

  func testFeaturesAndRecommend() async throws {
    let r = ReadEdge(), e = Edge()
    r.routes["/features"] = #"{"features":[{"key":"interest.shoes","value":0.7},{"key":"interest.bags"},{"key":"ltv","value":3}]}"#
    r.routes["/v1/recommend"] = #"{"items":[{"itemId":"b","score":2},{"itemId":"a"}]}"#
    let c = make(r, e)
    await c.setConsent(.granted)
    c.setPersonalization(true)
    await c.identify("acct 1")
    let f = try await c.features(["interest.*"])
    XCTAssertEqual(f, ["interest.shoes": 0.7, "interest.bags": 0])
    XCTAssertEqual(r.requests.last!.url!.absoluteString,
                   "https://e/v1/profiles/acct%201/features?k=pk&purpose=personalization")
    let recs = try await c.recommend(candidateIds: ["a", "b"], limit: 2)
    XCTAssertEqual(recs.map(\.id), ["b", "a"])
    XCTAssertEqual(recs.map(\.score), [2, 0])
    let body = try JSONSerialization.jsonObject(with: r.requests.last!.httpBody!) as! [String: Any]
    XCTAssertEqual(body["subject"] as? String, "acct 1")
    XCTAssertEqual(body["candidateIds"] as? [String], ["a", "b"])
    XCTAssertNil(body["subjectId"])
  }

  func testRecommendSendsTheOneBodyAndIsNonPersonalWithoutPersonalization() async throws {
    let r = ReadEdge(), e = Edge()
    r.routes["/v1/recommend"] =
      #"{"recId":"r1","strategy":"trending","fallback":"no_subject","items":[{"id":"x","score":3,"#
      + #""reason":{"code":"trending","text":"Trending now"},"title":"Shoe","price":89}]}"#
    let c = make(r, e)
    let none = try await c.recommend(RecommendRequest(slot: "home"))
    XCTAssertTrue(none.items.isEmpty && r.requests.isEmpty) // no consent: nothing sent
    await c.setConsent(.granted)
    var q = RecommendRequest(catalog: "shop", strategy: "similar", itemId: "sku-1", limit: 4)
    q.filters = ["inStock": true]
    let out = try await c.recommend(q)
    XCTAssertEqual(out.recId, "r1")
    XCTAssertEqual(out.items.first?.reason?.code, "trending")
    XCTAssertEqual(out.items.first?.title, "Shoe")
    let body = try JSONSerialization.jsonObject(with: r.requests.last!.httpBody!) as! [String: Any]
    XCTAssertNil(body["subject"]) // personalization off: non-personal answer
    XCTAssertEqual(body["catalog"] as? String, "shop")
    XCTAssertEqual(body["strategy"] as? String, "similar")
    XCTAssertEqual(body["itemId"] as? String, "sku-1")
    XCTAssertEqual(body["limit"] as? Int, 4)
    XCTAssertEqual((body["filters"] as? [String: Bool])?["inStock"], true)
  }

  func testPersonalizationSurvivesRestartAndRevokePurges() async {
    let r = ReadEdge(), e = Edge(), d = tmp()
    let c = make(r, e, dir: d)
    await c.setConsent(.granted)
    c.setPersonalization(true)
    let c2 = make(r, e, dir: d)
    await c2.setConsent(.granted)
    XCTAssertTrue(c2.personalization)
    await c2.setConsent(.denied)
    XCTAssertFalse(c2.personalization)
    XCTAssertFalse(FileManager.default.fileExists(atPath: d.appendingPathComponent("bvr_pz").path))
  }

  func testEvaluateAudienceRolloutAndGlob() {
    let f = Flag(key: "checkout", enabled: true, defaultVariant: "control", variants: [.init(key: "t", weight: 1)])
    var aud = f; aud.audience = "vip"
    XCTAssertEqual(Flags.evaluate(aud, subject: "u1").variant, "control")
    XCTAssertEqual(Flags.evaluate(aud, subject: "u1", segments: ["vip"]).variant, "t")
    var off = f; off.rolloutPct = 0
    XCTAssertFalse(Flags.evaluate(off, subject: "u1").exposure)
    XCTAssertTrue(Flags.globMatch("a.b*", "a.bc"))
    XCTAssertFalse(Flags.globMatch("a.b*", "axbc"))
  }

  func testScreensDeepLinksPushAndWireShape() async {
    let r = ReadEdge(), e = Edge()
    let c = make(r, e)
    await c.setConsent(.granted)
    await c.screen("Home")
    await c.screen("Cart")
    await c.openURL(URL(string: "myapp://product/1?utm_source=mail&token=secret#x")!)
    await c.setPushToken("abcd")
    let evs = e.bodies.flatMap { $0["events"]! }
    XCTAssertEqual(evs[1]["attributes"] as? [String: String], ["screen": "Cart", "from": "Home"])
    XCTAssertEqual(evs[2]["attributes"] as? [String: String], ["link": "myapp://product/1", "utm_source": "mail"])
    XCTAssertEqual(evs[3]["attributes"] as? [String: String], ["provider": "apns", "token": "abcd"])
    for ev in evs {
      XCTAssertEqual(ev["purposes"] as? [String], ["PURPOSE_ANALYTICS"])
      XCTAssertEqual(Set((ev["context"] as! [String: String]).keys), ["locale", "timezone"])
    }
  }

  func testUuidv7Layout() {
    let id = uuidv7(Date(timeIntervalSince1970: Double(0x0123456789ab) / 1000))
    XCTAssertTrue(id.hasPrefix("01234567-89ab-7"), id)
    XCTAssertTrue("89ab".contains(Array(id)[19]), id)
  }
}
