// Permission watch for the installed server event tap (M2-001-FOLLOWUP-001, issue #412).
//
// macOS checks a tap's permissions when the tap is created, not for as long as it runs.
// When Accessibility changes for the process that is responsible for the server (the
// Launcher, for its child), WindowServer re-checks post-event access for the active tap
// and, once it is denied, holds keys and clicks back system-wide while pointer motion still
// moves; the tap callback, and with it the emergency chord, no longer runs. Only removing
// the tap, or the process exiting, gives input back (owner's Mac, 2026-12-07). So the
// owner cannot rely on the callback: this watch re-reads the permissions on its own queue,
// never the main thread, and reports the first reading that is not `ready` exactly once.

import Foundation

/// Re-checks the event-tap permissions while the tap is installed.
///
/// State lives behind one `NSLock`, hence `@unchecked Sendable`. `onRevoked` runs on the
/// watch's queue (or the caller of `check()`), at most once per watch; it must remove the
/// tap before anything that could wait.
///
/// The interval stays at 500 ms: one reading is a few tccd requests (about 22 ms of XPC,
/// off the main thread), and halving the longest lockout is worth more than that cost.
package final class EventTapPermissionWatch: @unchecked Sendable {
  /// How often a started watch reads the permissions: the longest a revoked permission
  /// can hold input back before the tap is removed.
  package static let defaultInterval = DispatchTimeInterval.milliseconds(500)

  private let readiness: @Sendable () -> EventTapReadiness
  private let onRevoked: @Sendable (EventTapReadiness) -> Void
  private let queue = DispatchQueue(
    label: "MacPlatform.EventTapPermissionWatch", qos: .userInteractive)
  private let lock = NSLock()
  private var timer: DispatchSourceTimer?
  private var revoked = false

  /// `readiness` is one non-prompting read of the permissions.
  package init(
    readiness: @escaping @Sendable () -> EventTapReadiness,
    onRevoked: @escaping @Sendable (EventTapReadiness) -> Void
  ) {
    self.readiness = readiness
    self.onRevoked = onRevoked
  }

  /// Watches `service.preflight()`.
  package convenience init(
    service: EventTapPermissionService,
    onRevoked: @escaping @Sendable (EventTapReadiness) -> Void
  ) {
    self.init(readiness: { service.preflight() }, onRevoked: onRevoked)
  }

  /// Reads the permissions once and returns the reading. The first reading that is not
  /// `ready` stops the timer, then calls `onRevoked`; later readings never call it again,
  /// even after a regrant. The owner re-checks for itself (`EventTapRevocationHandler`).
  @discardableResult
  package func check() -> EventTapReadiness {
    let reading = readiness()
    guard reading != .ready else { return reading }
    let first = lock.withLock {
      defer { revoked = true }
      return !revoked
    }
    if first {
      cancel()
      onRevoked(reading)
    }
    return reading
  }

  /// Starts reading every `interval` on the watch's own queue. Idempotent.
  package func start(interval: DispatchTimeInterval = defaultInterval) {
    let source: DispatchSourceTimer? = lock.withLock {
      guard timer == nil else { return nil }
      let source = DispatchSource.makeTimerSource(queue: queue)
      timer = source
      return source
    }
    guard let source else { return }
    source.setEventHandler { [weak self] in self?.check() }
    source.schedule(deadline: .now() + interval, repeating: interval)
    source.resume()
  }

  /// Stops reading. Idempotent; a check already running on the queue still completes.
  package func cancel() {
    lock.withLock {
      defer { timer = nil }
      return timer
    }?.cancel()
  }

  deinit {
    timer?.cancel()
  }
}
