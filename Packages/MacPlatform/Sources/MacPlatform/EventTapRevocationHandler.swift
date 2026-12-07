// What `MacKVM serve` does when its permission watch reports a revocation
// (M2-001-FOLLOWUP-001, issue #412; review of PR #413). Every effect is injected, so the
// order, the exit status and the deadline are tested without a real tap or a real exit.

import Foundation

/// The first stop's exit status wins; every later stop is refused. Signals, listener
/// failures and a revocation can race to stop the server.
package final class FirstStatusLatch: @unchecked Sendable {
  private let lock = NSLock()
  private var claimed: Int32?

  package init() {}

  /// `true` for the first caller only, which then owns the stop.
  package func claim(_ status: Int32) -> Bool {
    lock.withLock {
      guard claimed == nil else { return false }
      claimed = status
      return true
    }
  }

  /// The winning status, once a stop has claimed it.
  package var status: Int32? { lock.withLock { claimed } }
}

/// Responds to a non-ready permission reading while the tap is installed.
///
/// 1. Removes the tap and stops suppression at once: input is local before anything waits.
/// 2. Re-reads the permissions `recheckDelay` later, so one bad read (tccd around sleep or
///    wake) is told apart from a revocation.
/// 3. Arms a hard `exit` at `exitDeadline`, then calls `stop`: 77 when the second read is
///    not ready either, `transientStatus` when it recovered, `unconfirmedStatus` when the
///    fresh probe still could not confirm the permissions (it is not a revocation). The deadline is armed first
///    because `stop` may block, and the network shutdown has no deadline of its own.
///
/// The tap is never installed again in this run: a recovered reading still stops the
/// server, with its own status, and the user starts sharing again.
package struct EventTapRevocationHandler: Sendable {
  package static let revokedStatus: Int32 = 77
  /// EX_TEMPFAIL: one permission read failed and the next one recovered.
  package static let transientStatus: Int32 = 75
  /// The permissions could not be confirmed because the fresh probe kept failing
  /// (M2-001-FOLLOWUP-002). Not a revocation; the Launcher says so.
  package static let unconfirmedStatus: Int32 = 78
  package static let recheckDelay = DispatchTimeInterval.milliseconds(100)
  package static let exitDeadline = DispatchTimeInterval.milliseconds(1500)

  private let removeTap: @Sendable () -> Void
  private let stopSuppression: @Sendable () -> Void
  private let recheck: @Sendable () -> EventTapReadiness
  private let report: @Sendable (String) -> Void
  private let stop: @Sendable (Int32) -> Void
  private let exit: @Sendable (Int32) -> Void
  private let after: @Sendable (DispatchTimeInterval, @escaping @Sendable () -> Void) -> Void

  /// - Parameters:
  ///   - stop: the server's orderly stop with an exit status; may block or never finish.
  ///   - exit: ends the process with a status; called only at the deadline.
  ///   - after: runs work once after a delay, on any queue but the main one.
  package init(
    removeTap: @escaping @Sendable () -> Void,
    stopSuppression: @escaping @Sendable () -> Void,
    recheck: @escaping @Sendable () -> EventTapReadiness,
    report: @escaping @Sendable (String) -> Void,
    stop: @escaping @Sendable (Int32) -> Void,
    exit: @escaping @Sendable (Int32) -> Void,
    after: @escaping @Sendable (DispatchTimeInterval, @escaping @Sendable () -> Void) -> Void
  ) {
    self.removeTap = removeTap
    self.stopSuppression = stopSuppression
    self.recheck = recheck
    self.report = report
    self.stop = stop
    self.exit = exit
    self.after = after
  }

  package func handle(_ reading: EventTapReadiness) {
    removeTap()
    stopSuppression()
    if reading == .unconfirmed {
      report(
        "could not confirm input permissions (the permission probe failed);"
          + " the event tap is removed")
    } else {
      report("an input permission is not granted (\(reading.rawValue)); the event tap is removed")
    }
    let (recheck, report, stop, exit, after) = (recheck, report, stop, exit, after)
    after(Self.recheckDelay) {
      let second = recheck()
      let status: Int32
      if second == .ready {
        status = Self.transientStatus
        report("stopping: an input permission read failed once; input is local, start again")
      } else if second == .unconfirmed {
        status = Self.unconfirmedStatus
        report(
          "stopping: could not confirm input permissions (the permission probe failed);"
            + " input is local")
      } else {
        status = Self.revokedStatus
        report("stopping: an input permission was revoked (\(second.rawValue)); input is local")
      }
      after(Self.exitDeadline) { exit(status) }
      stop(status)
    }
  }
}
