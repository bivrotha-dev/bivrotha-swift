#if canImport(UIKit) && !os(watchOS)
import UIKit

extension Bivrotha {
  /// Tracks `app_opened` (cold now, then on every return to foreground) and `app_backgrounded`
  /// plus a flush when the app leaves the foreground. Keep the returned tokens; pass them to
  /// `NotificationCenter.default.removeObserver` to detach.
  @discardableResult
  public func attachLifecycle(center: NotificationCenter = .default) -> [NSObjectProtocol] {
    Task { await appOpened(cold: true) }
    let fg = center.addObserver(
      forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil
    ) { [weak self] _ in Task { await self?.appOpened(cold: false) } }
    let bg = center.addObserver(
      forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil
    ) { [weak self] _ in Task { await self?.appBackgrounded() } }
    return [fg, bg]
  }
}
#endif
