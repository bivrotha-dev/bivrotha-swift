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
        guard case .api(_, let got, _, _) = err else { XCTFail("\(name): not .api"); continue }
        XCTAssertEqual(got, code, name)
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
}
