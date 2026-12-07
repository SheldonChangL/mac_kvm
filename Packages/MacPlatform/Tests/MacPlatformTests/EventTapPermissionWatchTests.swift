import Foundation
import Testing

@testable import MacPlatform

/// The permissions a fake environment reports; tests flip them while a watch runs.
private final class Grants: @unchecked Sendable {
  private let lock = NSLock()
  private var listen = true
  private var accessibility = true
  private var postEvent = true

  func set(listen: Bool? = nil, accessibility: Bool? = nil, postEvent: Bool? = nil) {
    lock.withLock {
      if let listen { self.listen = listen }
      if let accessibility { self.accessibility = accessibility }
      if let postEvent { self.postEvent = postEvent }
    }
  }

  var service: EventTapPermissionService {
    EventTapPermissionService(
      environment: EventTapPermissionEnvironment(
        preflightListenAccess: { [self] in lock.withLock { listen } },
        requestListenAccess: { false },
        isAccessibilityTrusted: { [self] in lock.withLock { accessibility } },
        preflightPostEventAccess: { [self] in lock.withLock { postEvent } }))
  }
}

/// What `onRevoked` received, and on which thread.
private final class Revocations: @unchecked Sendable {
  private let lock = NSLock()
  private var seen: [EventTapReadiness] = []
  private var onMain: [Bool] = []

  func record(_ readiness: EventTapReadiness) {
    lock.withLock {
      seen.append(readiness)
      onMain.append(Thread.isMainThread)
    }
  }

  var readings: [EventTapReadiness] { lock.withLock { seen } }
  var ranOnMain: [Bool] { lock.withLock { onMain } }

  /// Waits up to `limit` of wall time for at least `count` calls.
  func wait(for count: Int, limit: TimeInterval = 5) -> Bool {
    let deadline = Date().addingTimeInterval(limit)
    while Date() < deadline {
      if readings.count >= count { return true }
      Thread.sleep(forTimeInterval: 0.005)
    }
    return readings.count >= count
  }
}

// M2-001-FOLLOWUP-001 (#412). The owner's Mac took only pointer motion for six minutes
// after Accessibility was changed for the Launcher while its server's HID tap was
// installed: WindowServer re-checked post-event access and got "denied", and the tap
// stayed installed until the process exited. These pin the watch that removes it.
@Suite("M2-001-FOLLOWUP-001 EventTapPermissionWatch")
struct EventTapPermissionWatchTests {
  @Test("while every permission holds, a check reports ready and never calls onRevoked")
  func grantedIsQuiet() {
    let grants = Grants()
    let revocations = Revocations()
    let watch = EventTapPermissionWatch(service: grants.service) { revocations.record($0) }
    #expect(watch.check() == .ready)
    #expect(watch.check() == .ready)
    #expect(revocations.readings.isEmpty)
  }

  @Test(
    "the owner's trigger: Accessibility (post-event access) revoked while the tap runs",
    arguments: [
      (false, true, true, EventTapReadiness.listenAccessDenied),
      (true, false, true, EventTapReadiness.accessibilityDenied),
      (true, true, false, EventTapReadiness.accessibilityDenied),
    ])
  func revocationIsReportedOnce(
    listen: Bool, accessibility: Bool, postEvent: Bool, expected: EventTapReadiness
  ) {
    let grants = Grants()
    let revocations = Revocations()
    let watch = EventTapPermissionWatch(service: grants.service) { revocations.record($0) }
    #expect(watch.check() == .ready)
    grants.set(listen: listen, accessibility: accessibility, postEvent: postEvent)
    #expect(watch.check() == expected)
    // Once: the owner stops the server on the first call; a regrant does not re-arm it.
    #expect(watch.check() == expected)
    grants.set(listen: true, accessibility: true, postEvent: true)
    #expect(watch.check() == .ready)
    #expect(revocations.readings == [expected])
  }

  @Test("a started watch notices a revocation by itself, off the main thread")
  func startedWatchFiresOffMain() {
    let grants = Grants()
    let revocations = Revocations()
    let watch = EventTapPermissionWatch(service: grants.service) { revocations.record($0) }
    watch.start(interval: .milliseconds(10))
    defer { watch.cancel() }
    grants.set(postEvent: false)
    #expect(revocations.wait(for: 1))
    #expect(revocations.readings == [.accessibilityDenied])
    #expect(revocations.ranOnMain == [false])
  }

  @Test("after a revocation the watch stops reading before onRevoked runs (PR #413 review)")
  func revocationStopsTheTimer() {
    let reads = ReadCounter()
    let revocations = Revocations()
    let watch = EventTapPermissionWatch(
      readiness: { reads.read() }, onRevoked: { revocations.record($0) })
    watch.start(interval: .milliseconds(10))
    defer { watch.cancel() }
    #expect(revocations.wait(for: 1))
    let after = reads.count
    Thread.sleep(forTimeInterval: 0.1)
    #expect(reads.count == after)
  }

  @Test("a cancelled watch checks no more")
  func cancelStops() {
    let grants = Grants()
    let revocations = Revocations()
    let watch = EventTapPermissionWatch(service: grants.service) { revocations.record($0) }
    watch.start(interval: .milliseconds(10))
    watch.cancel()
    grants.set(accessibility: false)
    #expect(!revocations.wait(for: 1, limit: 0.2))
    watch.cancel()
  }

  @Test("the default interval keeps a lockout under a second")
  func defaultInterval() {
    #expect(EventTapPermissionWatch.defaultInterval == .milliseconds(500))
  }
}

/// Counts readings; every reading is a revocation.
private final class ReadCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var reads = 0
  func read() -> EventTapReadiness {
    lock.withLock { reads += 1 }
    return .accessibilityDenied
  }
  var count: Int { lock.withLock { reads } }
}
