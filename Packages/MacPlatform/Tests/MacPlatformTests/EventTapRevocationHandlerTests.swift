import Foundation
import Testing

@testable import MacPlatform

/// Records every step of the handler in order, and holds the scheduled work so a test
/// decides when (and whether) time passes.
private final class Script: @unchecked Sendable {
  private let lock = NSLock()
  private var steps: [String] = []
  private var pending: [(DispatchTimeInterval, @Sendable () -> Void)] = []
  private var reading: EventTapReadiness

  init(recheck: EventTapReadiness) { reading = recheck }

  func record(_ step: String) { lock.withLock { steps.append(step) } }
  var log: [String] { lock.withLock { steps } }
  var delays: [DispatchTimeInterval] { lock.withLock { pending.map(\.0) } }

  func schedule(_ delay: DispatchTimeInterval, _ work: @escaping @Sendable () -> Void) {
    lock.withLock { pending.append((delay, work)) }
    record("after \(delay)")
  }

  /// Runs the oldest scheduled work, if any.
  func advance() {
    let next: (@Sendable () -> Void)? = lock.withLock {
      pending.isEmpty ? nil : pending.removeFirst().1
    }
    next?()
  }

  var recheck: EventTapReadiness { lock.withLock { reading } }

  func handler() -> EventTapRevocationHandler {
    EventTapRevocationHandler(
      removeTap: { self.record("removeTap") },
      stopSuppression: { self.record("stopSuppression") },
      recheck: {
        self.record("recheck")
        return self.recheck
      },
      report: { self.record("report \($0)") },
      stop: { self.record("stop \($0)") },
      exit: { self.record("exit \($0)") },
      after: { self.schedule($0, $1) })
  }
}

// M2-001-FOLLOWUP-001 (#412), review of PR #413: the revocation handler `MacKVM serve` runs.
@Suite("M2-001-FOLLOWUP-001 EventTapRevocationHandler")
struct EventTapRevocationHandlerTests {
  @Test("a confirmed revocation removes the tap first, then stops with 77 under a deadline")
  func confirmedRevocation() {
    let script = Script(recheck: .accessibilityDenied)
    script.handler().handle(.accessibilityDenied)
    // Nothing waits before the tap is gone.
    #expect(Array(script.log.prefix(2)) == ["removeTap", "stopSuppression"])
    #expect(script.log.count == 4)
    #expect(script.delays == [EventTapRevocationHandler.recheckDelay])

    script.advance()  // the re-check, about 100 ms later
    let log = script.log
    let recheck = log.firstIndex(of: "recheck")
    let deadline = log.lastIndex(of: "after \(EventTapRevocationHandler.exitDeadline)")
    let stop = log.firstIndex(of: "stop 77")
    #expect(recheck != nil && deadline != nil && stop != nil)
    if let recheck, let deadline, let stop {
      // The deadline is armed before `stop`, because `stop` may block.
      #expect(recheck < deadline && deadline < stop)
    }
    #expect(!log.contains { $0.hasPrefix("exit") })
  }

  @Test("a shutdown that never completes still exits 77 at the deadline")
  func deadlineExit() {
    let script = Script(recheck: .listenAccessDenied)
    script.handler().handle(.listenAccessDenied)
    script.advance()
    #expect(script.delays == [EventTapRevocationHandler.exitDeadline])
    script.advance()  // `stop` never exited: the deadline fires
    #expect(script.log.last == "exit 77")
  }

  @Test("one bad reading that recovers stops with a distinct status, never re-arming the tap")
  func transientReading() {
    let script = Script(recheck: .ready)
    script.handler().handle(.accessibilityDenied)
    script.advance()
    script.advance()
    let log = script.log
    #expect(log.first == "removeTap")
    #expect(log.contains("stop \(EventTapRevocationHandler.transientStatus)"))
    #expect(log.last == "exit \(EventTapRevocationHandler.transientStatus)")
    #expect(!log.contains("stop 77"))
    #expect(EventTapRevocationHandler.transientStatus != 77)
    #expect(EventTapRevocationHandler.transientStatus != 0)
    // Removed once, never installed again.
    #expect(log.filter { $0 == "removeTap" }.count == 1)
  }

  @Test("timings: re-check after 100 ms, hard exit 1.5 s after the stop starts")
  func timings() {
    #expect(EventTapRevocationHandler.recheckDelay == .milliseconds(100))
    #expect(EventTapRevocationHandler.exitDeadline == .milliseconds(1500))
    #expect(EventTapRevocationHandler.revokedStatus == 77)
  }
}

@Suite("M2-001-FOLLOWUP-001 FirstStatusLatch")
struct FirstStatusLatchTests {
  @Test("the first stop's status wins; later stops are refused")
  func firstWins() {
    let latch = FirstStatusLatch()
    #expect(latch.status == nil)
    #expect(latch.claim(77))
    #expect(!latch.claim(0))
    #expect(!latch.claim(69))
    #expect(latch.status == 77)
  }

  @Test("concurrent stops: exactly one claim succeeds")
  func concurrent() {
    let latch = FirstStatusLatch()
    let wins = Counter()
    DispatchQueue.concurrentPerform(iterations: 64) { index in
      if latch.claim(Int32(index)) { wins.increment() }
    }
    #expect(wins.value == 1)
    #expect(latch.status != nil)
  }
}

private final class Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  func increment() { lock.withLock { count += 1 } }
  var value: Int { lock.withLock { count } }
}
