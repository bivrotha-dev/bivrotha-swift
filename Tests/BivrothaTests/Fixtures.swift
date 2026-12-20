import Foundation

/// The shared fixtures: testdata/<name> in a mirror (tools/sdk-ci/overlay.py copies them there), else the
/// monorepo's sdk/<name> next to this package.
enum Fixtures {
  static func url(_ name: String, file: String = #filePath) -> URL {
    let pkg = URL(fileURLWithPath: file).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let mirror = pkg.appendingPathComponent("testdata/\(name)")
    return FileManager.default.fileExists(atPath: mirror.path) ? mirror : pkg.deletingLastPathComponent().appendingPathComponent(name)
  }

  /// One top-level section of sdk/conformance.json.
  static func section(_ name: String, file: String = #filePath) throws -> [String: Any] {
    let whole = try JSONSerialization.jsonObject(with: Data(contentsOf: url("conformance.json", file: file))) as! [String: Any]
    return whole[name] as! [String: Any]
  }
}
