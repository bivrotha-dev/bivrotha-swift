import XCTest
@testable import Bivrotha
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// DX-81: the shared errorModel cases (sdk/conformance.d, merged into conformance.json), then the
/// batch retry loop that follows them.
final class ErrorModelTests: XCTestCase {
  func tmp() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

  func bodyData(_ body: Any?) throws -> Data {
    if let s = body as? String { return Data(s.utf8) }
    guard let b = body else { return Data() }
    return try JSONSerialization.data(withJSONObject: b)
  }

  func testSharedErrorModel() throws {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("conformance.json")
    let root = (try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any])["errorModel"] as! [String: Any]
    let cases = root["cases"] as! [[String: Any]]
    XCTAssertFalse(cases.isEmpty)
    for c in cases {
      let name = c["name"] as! String
      let headers = c["headers"] as? [String: String] ?? [:]
      let err = BivrothaError.failure(
        status: c["status"] as! Int, body: try bodyData(c["body"]),
        retryAfterHeader: headers.first { $0.key.lowercased() == "retry-after" }?.value)
      let want = c["expect"] as! [String: Any]
      if let r = want["retryable"] as? Bool { XCTAssertEqual(err.retryable, r, name) }
      if want.keys.contains("retryAfter") { XCTAssertEqual(err.retryAfter, want["retryAfter"] as? Int, name) }
      if let code = want["code"] as? String {
        // a quota_exceeded answer is its own case; every other coded answer is .api, as before
        if code == "quota_exceeded" {
          guard case .quotaExceeded = err else { XCTFail("\(name): not .quotaExceeded"); continue }
        } else {
          guard case .api(_, let got, _, _) = err else { XCTFail("\(name): not .api"); continue }
          XCTAssertEqual(got, code, name)
        }
      }
    }
  }

  /// A batch that is answered with a non-retryable 5xx is dropped; a retryable 4xx stays, and a
  /// retryAfter holds the next flush back.
  func testFlushFollowsRetryable() async {
    var status = 503
    var body = #"{"error":"profile_unavailable","retryable":false}"#
    var headers: [String: String] = [:]
    var sends = 0
    let bt: Bivrotha.Fetcher = { r in
      sends += 1
      return (Data(body.utf8), HTTPURLResponse(url: r.url!, statusCode: status, httpVersion: nil, headerFields: headers)!)
    }
    let c = Bivrotha(propertyKey: "pk", directory: tmp(), batchTransport: bt)
    await c.setConsent(.granted)
    await c.track("a")
    await c.flush()
    let first = sends
    XCTAssertGreaterThan(first, 0)
    await c.flush() // the 503 said retryable: false, so the batch was dropped: nothing left to send
    XCTAssertEqual(sends, first)
    status = 409
    body = #"{"error":"busy","retryable":true,"retryAfter":60}"#
    headers = [:]
    await c.track("b")
    await c.flush() // retryable: kept, and the wait of 60 s holds the next flush
    let second = sends
    await c.flush()
    XCTAssertEqual(sends, second)
  }

  /// OP-45: a 429 quota_exceeded is never retried and exposes the quota; rate_limited is retried.
  func testQuotaExceededIsNotRetriedAndExposesTheQuota() {
    let body = #"{"error":"quota_exceeded","meter":"accepted_events","scope":"plan","limit":100000,"used":100000,"resetsAt":"2027-01-01T00:00:00Z","upgradeUrl":"https://app.bivrotha.com/billing?orgId=o1","retryable":false,"retryAfter":1080000}"#
    let err = BivrothaError.failure(status: 429, body: Data(body.utf8), retryAfterHeader: "1080000")
    guard case .quotaExceeded(let q) = err else { return XCTFail("not .quotaExceeded: \(err)") }
    XCTAssertEqual(q.meter, "accepted_events")
    XCTAssertEqual(q.scope, "plan")
    XCTAssertEqual(q.limit, 100000)
    XCTAssertEqual(q.used, 100000)
    XCTAssertEqual(q.resetsAt, "2027-01-01T00:00:00Z")
    XCTAssertEqual(q.upgradeUrl, "https://app.bivrotha.com/billing?orgId=o1")
    XCTAssertEqual(err.retryAfter, 1080000)
    XCTAssertFalse(err.retryable)
    // an older server's body does not say retryable: false
    let old = BivrothaError.failure(status: 429, body: Data(#"{"error":"quota_exceeded"}"#.utf8), retryAfterHeader: nil)
    XCTAssertFalse(old.retryable)
    let rl = BivrothaError.failure(status: 429, body: Data(#"{"error":"rate_limited"}"#.utf8), retryAfterHeader: nil)
    XCTAssertTrue(rl.retryable)
    if case .quotaExceeded = rl { XCTFail("rate_limited is not a quota stop") }
  }
}
