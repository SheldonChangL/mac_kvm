import Foundation
import KVMContracts
import KVMCore
import MacPlatform
import Testing

// M2-001-FOLLOWUP-001 (#412). The incident, without a real tap: a supervised server whose
// interface never appears has no listener and no session, its tap is installed, and then
// a permission the tap needs is revoked. The watch must take the tap out from its own
// queue, because the tap callback no longer runs once macOS holds input back. This wires
// `EventTapPermissionWatch` to `EventTapRevocationHandler` as `MacKVM serve` does, with a
// shutdown that never finishes, so only the hard deadline can exit.

private final class FakeTap: EventTapControl, @unchecked Sendable {
  private let lock = NSLock()
  private var installed = false
  private var removals = 0

  func install() throws(CoreError) { lock.withLock { installed = true } }
  func reenable() {}
  func remove() {
    lock.withLock {
      installed = false
      removals += 1
    }
  }

  var isInstalled: Bool { lock.withLock { installed } }
  var removeCount: Int { lock.withLock { removals } }
}

private final class Readiness: @unchecked Sendable {
  private let lock = NSLock()
  private var value = EventTapReadiness.ready
  func set(_ readiness: EventTapReadiness) { lock.withLock { value = readiness } }
  var current: EventTapReadiness { lock.withLock { value } }
}

/// What the handler's `stop` and `exit` received.
private final class Exits: @unchecked Sendable {
  private let lock = NSLock()
  private var stops: [Int32] = []
  private var exits: [Int32] = []
  func stopped(_ status: Int32) { lock.withLock { stops.append(status) } }
  func exited(_ status: Int32) { lock.withLock { exits.append(status) } }
  var stopStatuses: [Int32] { lock.withLock { stops } }
  var exitStatuses: [Int32] { lock.withLock { exits } }
}

@Suite("M2-001-FOLLOWUP-001 permission revoked while the tap runs")
struct EventTapPermissionRevocationTests {
  @Test("no listener, no session, permission revoked: the tap is removed without the callback")
  func revokedPermissionRemovesTheTap() throws {
    let tap = FakeTap()
    let lifecycle = try #require(EventTapLifecycle(control: tap, restartBudget: 10))
    try lifecycle.start()
    #expect(tap.isInstalled)

    let readiness = Readiness()
    let exits = Exits()
    let latch = FirstStatusLatch()
    let suppressor = LocalEventSuppressor(
      filter: try #require(SyntheticEventFilter(marker: 1, processID: 1)),
      isEmergencyEscape: { _ in false })
    suppressor.enableSuppression()
    let revocation = EventTapRevocationHandler(
      removeTap: { lifecycle.terminate() },
      stopSuppression: { suppressor.tapFailed() },
      recheck: { readiness.current },
      report: { _ in },
      // The orderly stop claims the status and never finishes, like a stuck shutdown.
      stop: { status in
        if latch.claim(status) { exits.stopped(status) }
      },
      exit: { status in exits.exited(latch.status ?? status) },
      after: { delay, work in
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { work() }
      })
    let watch = EventTapPermissionWatch(
      readiness: { readiness.current }, onRevoked: { revocation.handle($0) })
    watch.start(interval: .milliseconds(10))
    defer { watch.cancel() }

    // Ready: an idle server keeps its tap, however long nothing listens.
    Thread.sleep(forTimeInterval: 0.1)
    #expect(tap.isInstalled)

    readiness.set(.accessibilityDenied)
    let deadline = Date().addingTimeInterval(5)
    while tap.isInstalled, Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
    #expect(!tap.isInstalled)
    #expect(tap.removeCount == 1)
    #expect(!lifecycle.isRunning)
    #expect(!suppressor.isSuppressing)

    // The stop never completes; the deadline exits 77 anyway, about 1.6 s later.
    let exitBy = Date().addingTimeInterval(5)
    while exits.exitStatuses.isEmpty, Date() < exitBy { Thread.sleep(forTimeInterval: 0.01) }
    #expect(exits.stopStatuses == [77])
    #expect(exits.exitStatuses == [77])
    #expect(tap.removeCount == 1)
    // Terminated: nothing can install the tap again in this run.
    #expect(throws: CoreError.self) { try lifecycle.start() }
  }
}
