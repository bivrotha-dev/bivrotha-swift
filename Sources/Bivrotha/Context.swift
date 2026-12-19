import Foundation
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

/// What the host knows about the app and the device, sent as the typed event context (EV-21):
/// `context.surface`, `app`, `os` and `device`. `HostInfo.current()` reads them from the platform;
/// pass your own to `Bivrotha(host:)` to override. Never a device or advertising id.
public struct HostInfo: Equatable {
  /// "ios", "macos", "tvos", "watchos" or "android"; another value sends surface "other".
  public var os: String
  public var osVersion: String?
  /// Hardware model, for example "iPhone17,2".
  public var deviceModel: String?
  /// "tablet", "desktop", "tv", "watch" or "mobile"; nil derives it from `os` and `isTablet`.
  public var deviceType: String?
  public var isTablet = false
  public var appName, appVersion, appBuild, appNamespace: String?
  /// Where the install came from, for example "store", "testflight" or "sideload".
  public var installSource: String?

  public init(
    os: String, osVersion: String? = nil, deviceModel: String? = nil, deviceType: String? = nil,
    isTablet: Bool = false, appName: String? = nil, appVersion: String? = nil, appBuild: String? = nil,
    appNamespace: String? = nil, installSource: String? = nil
  ) {
    self.os = os; self.osVersion = osVersion; self.deviceModel = deviceModel; self.deviceType = deviceType
    self.isTablet = isTablet; self.appName = appName; self.appVersion = appVersion
    self.appBuild = appBuild; self.appNamespace = appNamespace; self.installSource = installSource
  }

  /// Read from the platform: UIDevice, Bundle, ProcessInfo and `uname`.
  public static func current(installSource: String? = nil) -> HostInfo {
    #if os(iOS)
    let os = "ios"
    #elseif os(tvOS)
    let os = "tvos"
    #elseif os(watchOS)
    let os = "watchos"
    #elseif os(macOS)
    let os = "macos"
    #else
    let os = "linux"
    #endif
    let v = ProcessInfo.processInfo.operatingSystemVersion
    var version = "\(v.majorVersion).\(v.minorVersion)"
    if v.patchVersion != 0 { version += ".\(v.patchVersion)" }
    var u = utsname()
    uname(&u)
    let model = withUnsafeBytes(of: &u.machine) { b in String(decoding: b.prefix { $0 != 0 }, as: UTF8.self) }
    var tablet = false
    #if os(iOS)
    tablet = UIDevice.current.userInterfaceIdiom == .pad
    #endif
    let info = Bundle.main.infoDictionary ?? [:]
    func text(_ k: String) -> String? { (info[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
    var source = installSource
    #if os(iOS)
    // a TestFlight build carries a sandbox receipt; the store build's is "receipt"
    if source == nil, let r = Bundle.main.appStoreReceiptURL?.lastPathComponent {
      source = r == "sandboxReceipt" ? "testflight" : "store"
    }
    #endif
    return HostInfo(
      os: os, osVersion: version, deviceModel: model.isEmpty ? nil : model, isTablet: tablet,
      appName: text("CFBundleDisplayName") ?? text("CFBundleName"),
      appVersion: text("CFBundleShortVersionString"), appBuild: text("CFBundleVersion"),
      appNamespace: Bundle.main.bundleIdentifier, installSource: source)
  }

  /// The typed context fields: only proto Context keys, only what is known.
  var context: [String: JSONValue] {
    var c: [String: JSONValue] = [:]
    c["surface"] = .string(os == "ios" || os == "android" ? os : (os == "macos" ? "desktop" : "other"))
    var app: [String: JSONValue] = [:]
    for (k, v) in [("name", appName), ("version", appVersion), ("build", appBuild),
                   ("namespace", appNamespace), ("installSource", installSource)] {
      if let v, !v.isEmpty { app[k] = .string(v) }
    }
    if !app.isEmpty { c["app"] = .object(app) }
    let names = ["ios": "iOS", "android": "Android", "macos": "macOS", "tvos": "tvOS", "watchos": "watchOS"]
    var o: [String: JSONValue] = ["name": .string(names[os] ?? os)]
    if let osVersion, !osVersion.isEmpty { o["version"] = .string(osVersion) }
    c["os"] = .object(o)
    var d: [String: JSONValue] = [:]
    if let deviceModel, !deviceModel.isEmpty { d["model"] = .string(deviceModel) }
    switch os {
    case "macos": d["type"] = .string("desktop")
    case "tvos": d["type"] = .string("tv")
    case "watchos": d["type"] = .string("watch")
    default: d["type"] = .string(isTablet ? "tablet" : "mobile")
    }
    if let deviceType, !deviceType.isEmpty { d["type"] = .string(deviceType) }
    c["device"] = .object(d)
    return c
  }
}
