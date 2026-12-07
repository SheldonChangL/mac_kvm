import Foundation
import KVMContracts
import KVMCore
import MacPlatform
import Testing

// M2-001-FOLLOWUP-001 (#412). The incident, without a real tap: a supervised server whose
// interface never appears has no listener and no session, its tap is installed, and then
// a permission the tap needs is revoked. The watch must take the tap out from its own
// queue, because the tap callback no longer runs once macOS holds input back. The serve
// command wires `EventTapPermissionWatch` to `EventTapLifecycle.terminate()` the same way.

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

@Suite("M2-001-FOLLOWUP-001 permission revoked while the tap runs")
struct EventTapPermissionRevocationTests {
  @Test("no listener, no session, permission revoked: the tap is removed without the callback")
  func revokedPermissionRemovesTheTap() throws {
    let tap = FakeTap()
    let lifecycle = try #require(EventTapLifecycle(control: tap, restartBudget: 10))
    try lifecycle.start()
    #expect(tap.isInstalled)

    let readiness = Readiness()
    let watch = EventTapPermissionWatch(
      readiness: { readiness.current }, onRevoked: { _ in lifecycle.terminate() })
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
    // Terminated: nothing can install the tap again in this run.
    #expect(throws: CoreError.self) { try lifecycle.start() }
  }
}
