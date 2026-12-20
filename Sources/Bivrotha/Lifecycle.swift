#if canImport(UIKit) && !os(watchOS)
import UIKit

extension Bivrotha {
  /// Tracks `app_opened` (cold now, then on every return to foreground) and `app_backgrounded`
  /// plus a flush when the app leaves the foreground. Keep the returned tokens; pass them to
  /// `NotificationCenter.default.removeObserver` to detach. A client has one wiring: a second call
  /// (the app's own, after the automatic one `init` makes, see `autoLifecycle`) replaces the first
  /// and does not repeat the cold `app_opened`.
  @discardableResult
  public func attachLifecycle(center: NotificationCenter = .default) -> [NSObjectProtocol] {
    let (old, cold): ([(NotificationCenter, NSObjectProtocol)], Bool) = withLifecycleState {
      let o = lifecycleObservers; lifecycleObservers = []
      let c = !coldOpened; coldOpened = true
      return (o, c)
    }
    for (c, t) in old { c.removeObserver(t) }
    if cold { Task { await appOpened(cold: true) } }
    let fg = center.addObserver(
      forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil
    ) { [weak self] _ in Task { await self?.appOpened(cold: false) } }
    let bg = center.addObserver(
      forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil
    ) { [weak self] _ in Task { await self?.appBackgrounded() } }
    withLifecycleState { lifecycleObservers = [(center, fg), (center, bg)] }
    return [fg, bg]
  }

  /// The automatic wiring (`autoLifecycle`): install or update detection, then `attachLifecycle`.
  func startAutoLifecycle() {
    Task {
      await trackInstallOrUpdate()
      attachLifecycle()
    }
  }
}
#endif
