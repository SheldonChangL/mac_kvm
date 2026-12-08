// Secure input gate (M2-035-FOLLOWUP-001, #419). While any app has secure event input on,
// input must stay on this Mac (MacSecureInput). An app that switches it on and off every
// few milliseconds used to hand input back on each 20 ms tick and print a line per switch.
// The gate blocks at once on an "on" reading and allows capture again only after secure
// input has read off continuously for `releaseDelay`; it reports one `blocked` and one
// `released` per episode. Pure: the caller supplies the readings and a monotonic clock.

package struct SecureInputGate: Sendable {
  /// A transition worth one status line.
  package enum Report: Equatable, Sendable {
    case blocked
    case released
  }

  package let releaseDelay: Duration
  private var blocked = false
  /// When secure input first read off in the current wait; `nil` while it reads on.
  private var offSince: Duration?

  package init(releaseDelay: Duration) {
    self.releaseDelay = releaseDelay
  }

  /// Feeds one reading. `allowsCapture` is false while blocked; `report` is set only on a
  /// transition.
  package mutating func observe(secure: Bool, at now: Duration)
    -> (allowsCapture: Bool, report: Report?)
  {
    if secure {
      offSince = nil
      guard !blocked else { return (false, nil) }
      blocked = true
      return (false, .blocked)
    }
    guard blocked else { return (true, nil) }
    let since = offSince ?? now
    offSince = since
    // A reading earlier than the start of the wait never releases.
    guard now >= since, now - since >= releaseDelay else { return (false, nil) }
    blocked = false
    offSince = nil
    return (true, .released)
  }
}
