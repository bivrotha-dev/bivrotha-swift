import XCTest
@testable import Bivrotha
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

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

  /// The vectors of sdk/conformance.json `credentialPrefix`, client = browser.
  func testSecretKeyIsRefusedAndNothingIsSent() async throws {
    for key in ["bvk_topsecret", "bvpat_x"] {
      let r = ReadEdge(), e = Edge()
      let c = Bivrotha(propertyKey: key, directory: tmp(), endpoint: "https://e", batchSize: 1,
                       transport: e.transport, fetcher: r.fetch)
      XCTAssertEqual(c.credentialError, .api(status: 0, code: "secret_key_in_client"))
      await c.setConsent(.granted)
      await c.track("x")
      await c.flush()
      XCTAssertEqual(e.bodies.count, 0)
      XCTAssertEqual(r.requests.count, 0)
    }
    XCTAssertNil(Bivrotha(propertyKey: "bvp_x", directory: tmp()).credentialError)
    XCTAssertNil(Bivrotha(propertyKey: "pk_live_x", directory: tmp()).credentialError)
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

  // AJ-83: the epoch is part of the exposure memory's key: a raised epoch sends the exposure again
  func testARaisedEpochSendsTheExposureAgainAndTheSameEpochDoesNot() async {
    func doc(_ epoch: Int) -> String {
      #"{"flags":[{"key":"checkout","enabled":true,"default_variant":"control","variants":[{"key":"treatment","weight":1}],"epoch":\#(epoch)}]}"#
    }
    let r = ReadEdge(), e = Edge()
    r.routes["/v1/flags"] = doc(0)
    let c = make(r, e)
    await c.setConsent(.granted)
    c.setPersonalization(true)
    func exposures() -> Int {
      e.bodies.flatMap { $0["events"]! }.map { $0["eventName"] as! String }.filter { $0 == "$exposure" }.count
    }
    for _ in 0..<2 { _ = await c.variant("checkout") }
    XCTAssertEqual(exposures(), 1)
    r.routes["/v1/flags"] = doc(1)
    c.refreshFlags()
    for _ in 0..<2 { _ = await c.variant("checkout") }
    XCTAssertEqual(exposures(), 2)
    c.refreshFlags()
    for _ in 0..<2 { _ = await c.variant("checkout") }
    XCTAssertEqual(exposures(), 2)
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
    r.routes["/features"] = #"{"features":[{"key":"affinity:commerce.footwear","value":0.7},{"key":"affinity:commerce.bags"},{"key":"ltv","value":3}]}"#
    r.routes["/v1/recommend"] = #"{"items":[{"itemId":"b","score":2},{"itemId":"a"}]}"#
    let c = make(r, e)
    await c.setConsent(.granted)
    c.setPersonalization(true)
    await c.identify("acct 1")
    let f = try await c.features(["affinity:*"])
    XCTAssertEqual(f, ["affinity:commerce.footwear": 0.7, "affinity:commerce.bags": 0])
    XCTAssertEqual(r.requests.last!.url!.absoluteString,
                   "https://e/v1/profiles/acct%201/features?k=pk&purpose=personalization&keys=affinity:*")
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

  func testRecommendationsCarriesTheWholeResponse() async throws {
    let r = ReadEdge(), e = Edge()
    r.routes["/v1/recommend"] =
      #"{"recId":"r1","strategy":"trending","variant":"b","fallback":"no_consent","personalized":false,"#
      + #""items":[{"id":"x","score":3}],"removed":[{"id":"z","reason":"seen"}]}"#
    let c = make(r, e)
    let none = try await c.recommendations(RecommendRequest(slot: "home"))
    XCTAssertTrue(none.items.isEmpty && r.requests.isEmpty) // no consent: nothing sent
    XCTAssertEqual(none.fallback, "no_consent")
    XCTAssertEqual(none.personalized, false)
    await c.setConsent(.granted)
    let out = try await c.recommendations(RecommendRequest(slot: "home"))
    XCTAssertEqual(out.recId, "r1")
    XCTAssertEqual(out.strategy, "trending")
    XCTAssertEqual(out.variant, "b")
    XCTAssertEqual(out.fallback, "no_consent")
    XCTAssertEqual(out.personalized, false)
    XCTAssertEqual(out.items.map(\.id), ["x"])
    XCTAssertEqual(out.removed, [Recommendations.Removed(id: "z", reason: "seen")])
    let old = try await c.recommend(RecommendRequest(slot: "home")) // the earlier name
    XCTAssertEqual(old.recId, "r1")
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

  // Flags ruleset v2, shared with the engine and every SDK: sdk/flags-v2-vectors.json
  func testSharedFlagsV2Vectors() throws {
    struct Ctx: Decodable {
      var subject: String?; var personalization: Bool?; var segments: [String]?
      var traits: [String: JSONValue]?; var environment: String?; var now: Int64?
    }
    struct Expect: Decodable { var variant: String; var value: JSONValue; var exposure: Bool }
    struct Case: Decodable { var name: String; var flag: String; var ctx: Ctx; var expect: Expect }
    struct Bucket: Decodable { var salt: String; var flag: String; var subject: String; var value: String }
    struct Vectors: Decodable { var bucket: [Bucket]; var flags: [Flag]; var cases: [Case] }
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("flags-v2-vectors.json")
    let v = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
    for b in v.bucket {
      XCTAssertEqual(String(format: "%.12f", Flags.bucket(b.salt, b.flag, b.subject)), b.value)
    }
    XCTAssertFalse(v.cases.isEmpty)
    for c in v.cases {
      let f = v.flags.first { $0.key == c.flag }!
      let ctx = FlagContext(
        subject: c.ctx.subject ?? "", personalization: c.ctx.personalization ?? false,
        segments: c.ctx.segments ?? [], traits: c.ctx.traits ?? [:], environment: c.ctx.environment,
        now: c.ctx.now)
      let d = Flags.evaluate(f, ctx)
      XCTAssertEqual(d, FlagDecision(variant: c.expect.variant, value: c.expect.value, exposure: c.expect.exposure), c.name)
    }
  }

  func testRuleVariantsAndTypedValues() async {
    let r = ReadEdge(), e = Edge()
    r.routes["/v1/flags"] = #"{"environment":"prod","flags":[{"key":"limit","enabled":true,"default_variant":"low","type":"number","rollout_pct":0,"variants":[{"key":"low","weight":1,"value":10},{"key":"high","weight":1,"value":20}],"rules":[{"conditions":[{"attr":"trait.plan","op":"eq","value":"pro"}],"variant":"high"}]}]}"#
    let c = make(r, e)
    await c.setConsent(.granted)
    c.setPersonalization(true)
    let pro: [String: JSONValue] = ["plan": .string("pro")]
    let hi = await c.variant("limit", traits: pro)
    XCTAssertEqual(hi, "high")
    let v20 = await c.value("limit", fallback: .number(0), traits: pro)
    XCTAssertEqual(v20, .number(20))
    let v10 = await c.value("limit", fallback: .number(0))
    XCTAssertEqual(v10, .number(10))
    let wrongType = await c.value("limit", fallback: .string("x"))
    XCTAssertEqual(wrongType, .string("x"))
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
      // context is a closed proto message on the edge: only its fields (EV-21)
      let keys = Set((ev["context"] as! [String: Any]).keys)
      XCTAssertTrue(keys.isSubset(of: ["locale", "timezone", "surface", "app", "os", "device", "screen", "campaign", "network", "sessionId"]), "\(keys)")
      XCTAssertTrue(keys.isSuperset(of: ["locale", "timezone", "sessionId", "os"]))
    }
  }

  func testUuidv7Layout() {
    let id = uuidv7(Date(timeIntervalSince1970: Double(0x0123456789ab) / 1000))
    XCTAssertTrue(id.hasPrefix("01234567-89ab-7"), id)
    XCTAssertTrue("89ab".contains(Array(id)[19]), id)
  }

  func testAccountCapProfileAndPreferences() async throws {
    let r = ReadEdge(), e = Edge()
    r.routes["/v1/sdk-config"] = #"{"maxAccountsPerDevice":2}"#
    r.routes["/preferences"] = #"{"values":{"tone":"short"}}"#
    let c = make(r, e)
    await c.setConsent(.granted)
    try await c.refreshConfig()
    await c.identify("a1")
    await c.identify("a2")
    c.reset()
    let anon = c.subjectId
    await c.identify("a3") // third account on a cap of 2: fresh anonymous id
    let last = e.bodies.flatMap { $0["events"]! }.last!
    XCTAssertNotEqual((last["subject"] as! [String: Any])["propertyIdScoped"] as? String, anon)
    let none = try await c.profile()
    XCTAssertNil(none)
    c.setPersonalization(true)
    r.routes["/" + c.subjectId] = #"{"known":true}"#
    let doc = try await c.profile(explain: true)
    XCTAssertEqual(doc?["known"] as? Bool, true)
    XCTAssertTrue(r.requests.last!.url!.query!.contains("explain=1"))
    let p = try await c.setPreferences(["tone": .string("short")])
    XCTAssertNotNil(p?["values"])
    XCTAssertEqual(r.requests.last!.httpMethod, "PUT")
  }

  func testSetSizesSendsEntriesWithoutUnsetKeys() async throws {
    let r = ReadEdge(), e = Edge()
    r.routes["/preferences"] = #"{"values":{}}"#
    let c = make(r, e)
    await c.setConsent(.granted)
    _ = try await c.setSizes([
      SizeEntry(domain: "shoes", value: "10.5", system: "us", scale: "mens"),
      SizeEntry(domain: "tops", value: "M"),
    ])
    let req = r.requests.last!
    XCTAssertEqual(req.httpMethod, "PUT")
    let body = try JSONSerialization.jsonObject(with: req.httpBody!) as! [String: Any]
    let values = body["values"] as! [String: Any]
    let sizes = values["sizes"] as! [[String: Any]]
    XCTAssertEqual(sizes.count, 2)
    XCTAssertEqual(sizes[0]["system"] as? String, "us")
    XCTAssertEqual(sizes[0]["scale"] as? String, "mens")
    XCTAssertEqual(Set(sizes[1].keys), ["domain", "value"])
  }

  func testSavedSearchesListSaveRemove() async throws {
    let r = ReadEdge(), e = Edge()
    r.routes["/standing-queries"] = #"{"queries":[{"id":"coats","alerts":"instant"}]}"#
    let c = make(r, e)
    await c.setConsent(.granted)
    let list = try await c.savedSearches()
    XCTAssertEqual(list.first?["id"] as? String, "coats")
    _ = try await c.saveSearch(id: "coats", ["query": "wool coat", "alerts": "daily"])
    var req = r.requests.last!
    XCTAssertEqual(req.httpMethod, "PUT")
    XCTAssertTrue(req.url!.path.hasSuffix("/standing-queries/coats"))
    XCTAssertEqual((try JSONSerialization.jsonObject(with: req.httpBody!) as! [String: Any])["alerts"] as? String, "daily")
    _ = try await c.removeSearch(id: "coats")
    req = r.requests.last!
    XCTAssertEqual(req.httpMethod, "DELETE")
  }

  func testCandidatesAndRemoved() throws {
    var q = RecommendRequest()
    q.candidates = [["id": "n", "brand": "Nike", "size": 10.5]]
    XCTAssertEqual((q.body(subject: "s1")["candidates"] as? [[String: Any]])?.first?["brand"] as? String, "Nike")
    let r = try JSONDecoder().decode(Recommendations.self, from: Data(#"{"items":[],"removed":[{"id":"v1","reason":"seen"}]}"#.utf8))
    XCTAssertEqual(r.removed, [.init(id: "v1", reason: "seen")])
  }
}
