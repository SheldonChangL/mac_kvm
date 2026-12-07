import Foundation
import KVMContracts
import Network
import Testing

@testable import MacPlatform

// M4-NETIF-004: `ServerListenerSupervisor` with a fake listener factory, a fake path source
// and a manual clock, so no test waits for real time. MacPlatform cannot see KVMCore's
// `package` declarations (it is a separate package), so the policy here is
// `ReferenceServerPolicy` (ReferenceServerPolicy.swift), a line-by-line transcription of
// `KVMCore.ServerInterfacePolicy`; `ServerPolicyDifferentialTests` in the root package's
// system tests checks it against the app's adapter over the real policy.

// MARK: - Manual clock

/// Readings and sleeps that move only when a test calls `advance(by:)`.
private final class ManualClock: @unchecked Sendable {
  private struct Sleeper {
    let deadline: Duration
    let continuation: CheckedContinuation<Void, Never>
  }

  private let lock = NSLock()
  private var elapsed = Duration.zero
  private var sleepers: [UInt64: Sleeper] = [:]
  private var serial: UInt64 = 0

  var now: Duration { lock.withLock { elapsed } }

  /// Returns once the reading is at least `deadline`, or on cancellation.
  func sleep(until deadline: Duration) async {
    let id: UInt64 = lock.withLock {
      serial += 1
      return serial
    }
    await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let due: Bool = lock.withLock {
          if deadline <= elapsed || Task.isCancelled { return true }
          sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
          return false
        }
        if due { continuation.resume() }
      }
    } onCancel: {
      lock.withLock { sleepers.removeValue(forKey: id) }?.continuation.resume()
    }
  }

  func advance(by duration: Duration) {
    let due: [CheckedContinuation<Void, Never>] = lock.withLock {
      elapsed += duration
      let ready = sleepers.filter { $0.value.deadline <= elapsed }
      for key in ready.keys { sleepers.removeValue(forKey: key) }
      return ready.values.map(\.continuation)
    }
    for continuation in due { continuation.resume() }
  }
}

// MARK: - Fake listener and connections

private final class FakeConnection: @unchecked Sendable {
  private let lock = NSLock()
  private var isClosed = false
  var closed: Bool { lock.withLock { isClosed } }
  func close() { lock.withLock { isClosed = true } }
}

/// Everything the factory's listeners did, in order.
private enum ListenerEvent: Equatable {
  case started(ServerListenerRole)
  case released(ServerListenerRole)
}

private final class ListenerLog: @unchecked Sendable {
  private let lock = NSLock()
  private var events: [ListenerEvent] = []
  private var running = 0
  private(set) var maximumRunning = 0
  private var listeners: [FakeListener] = []
  private var startFailures: [MacTLSServerListenerFailure] = []
  private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

  var all: [ListenerEvent] { lock.withLock { events } }
  var latest: FakeListener? { lock.withLock { listeners.last } }
  var maximumConcurrent: Int { lock.withLock { maximumRunning } }
  var currentlyRunning: Int { lock.withLock { running } }

  /// The next listener started fails at once with `failure`.
  func failNextStart(_ failure: MacTLSServerListenerFailure) {
    lock.withLock { startFailures.append(failure) }
  }

  func created(_ listener: FakeListener) { lock.withLock { listeners.append(listener) } }

  func started(_ role: ServerListenerRole) -> MacTLSServerListenerFailure? {
    record(.started(role)) {
      running += 1
      maximumRunning = max(maximumRunning, running)
      return startFailures.isEmpty ? nil : startFailures.removeFirst()
    }
  }

  func released(_ role: ServerListenerRole) {
    record(.released(role)) { running -= 1 }
  }

  private func record<T>(_ event: ListenerEvent, _ body: () -> T) -> T {
    let (value, ready): (T, [CheckedContinuation<Void, Never>]) = lock.withLock {
      let value = body()
      events.append(event)
      let ready = waiters.filter { $0.0 <= events.count }.map(\.1)
      waiters.removeAll { $0.0 <= events.count }
      return (value, ready)
    }
    for continuation in ready { continuation.resume() }
    return value
  }

  /// Waits until exactly `count` listeners run.
  func waitUntilRunning(_ count: Int) async {
    while true {
      let (running, recorded) = lock.withLock { (self.running, events.count) }
      if running == count { return }
      await waitForCount(recorded + 1)
    }
  }

  /// Waits until at least `count` events were recorded.
  func waitForCount(_ count: Int) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let ready: Bool = lock.withLock {
        if events.count >= count { return true }
        waiters.append((count, continuation))
        return false
      }
      if ready { continuation.resume() }
    }
  }
}

private final class FakeListener: SupervisedServerListener, @unchecked Sendable {
  let role: ServerListenerRole
  let connections: AsyncStream<FakeConnection>
  private let continuation: AsyncStream<FakeConnection>.Continuation
  private let log: ListenerLog
  private let lock = NSLock()
  private var recordedFailure: MacTLSServerListenerFailure?
  private var didStart = false
  private var didStop = false
  private var didRelease = false

  init(role: ServerListenerRole, log: ListenerLog) {
    self.role = role
    self.log = log
    (connections, continuation) = AsyncStream.makeStream(of: FakeConnection.self)
    log.created(self)
  }

  var failure: MacTLSServerListenerFailure? { lock.withLock { recordedFailure } }

  /// Like `MacTLSServerListener`: a listener stopped before it starts never binds.
  func start() async throws(CoreError) {
    let stoppedFirst: Bool = lock.withLock {
      if didStop { return true }
      didStart = true
      return false
    }
    if stoppedFirst {
      throw CoreError(
        code: .cancellation(.requested), severity: .info, retryDisposition: .never,
        cleanupDisposition: .completed)
    }
    if let failure = log.started(role) {
      lock.withLock { recordedFailure = failure }
      continuation.finish()
      throw CoreError(
        code: .transport(.unavailable), severity: .error,
        retryDisposition: .userActionRequired, cleanupDisposition: .completed)
    }
  }

  func stop() {
    lock.withLock { didStop = true }
    continuation.finish()
  }

  func stopped() async {
    let release: Bool = lock.withLock {
      guard didStart, !didRelease else { return false }
      didRelease = true
      return true
    }
    if release { log.released(role) }
  }

  /// A client connects.
  @discardableResult
  func accept() -> FakeConnection {
    let connection = FakeConnection()
    continuation.yield(connection)
    return connection
  }

  /// The listener fails on its own after it was ready.
  func fail(_ failure: MacTLSServerListenerFailure) {
    lock.withLock { recordedFailure = failure }
    continuation.finish()
  }
}

// MARK: - Harness

private typealias Supervisor = ServerListenerSupervisor<ReferenceServerPolicy, FakeListener, String>

private final class Harness: @unchecked Sendable {
  static let chosenName = "enx001122334455"

  let clock = ManualClock()
  let log = ListenerLog()
  let supervisor: Supervisor
  let statuses: AsyncStream<ServerInterfaceStatus>
  private let statusContinuation: AsyncStream<ServerInterfaceStatus>.Continuation
  private var statusIterator: AsyncStream<ServerInterfaceStatus>.Iterator
  let run: Task<ServerListenerStop?, Never>
  var accepted: AsyncStream<SupervisedConnection<FakeConnection>>.Iterator

  init(fallbackAllowed: Bool) {
    let clock = clock
    let log = log
    (statuses, statusContinuation) = AsyncStream.makeStream(of: ServerInterfaceStatus.self)
    statusIterator = statuses.makeAsyncIterator()
    let statusContinuation = statusContinuation
    supervisor = Supervisor(
      policy: ReferenceServerPolicy(fallbackAllowed: fallbackAllowed, now: clock.now),
      now: { clock.now }, sleepUntil: { await clock.sleep(until: $0) },
      makeListener: { request in
        switch request {
        case .chosenInterface(let handle):
          #expect(handle == Harness.chosenName)
          return FakeListener(role: .chosenInterface, log: log)
        case .allInterfaces:
          return FakeListener(role: .allInterfaces, log: log)
        }
      },
      closeConnection: { $0.close() },
      status: { statusContinuation.yield($0) })
    accepted = supervisor.connections.makeAsyncIterator()
    let supervisor = supervisor
    run = Task { await supervisor.run() }
  }

  /// The path monitor offers the interface or not; by default the kernel agrees.
  func path(available: Bool, kernelReportsUp: Bool? = nil) {
    supervisor.pathChanged(
      available ? Self.chosenName : nil, kernelConfirmsAbsence: !(kernelReportsUp ?? available))
  }

  func nextStatus() async -> ServerInterfaceStatus? { await statusIterator.next() }

  /// Waits until every event queued so far is handled.
  func settle() async { await supervisor.settled() }

  func nextAccepted() async -> SupervisedConnection<FakeConnection>? { await accepted.next() }
}

// MARK: - Tests

@Suite("M4-NETIF-004 listener supervisor", .timeLimit(.minutes(1)))
struct ServerListenerSupervisorTests {
  @Test("the status lines are the frozen fixed texts and carry no name")
  func fixedStatusLines() {
    #expect(
      ServerInterfaceStatus.allCases.map(\.rawValue) == [
        "listening on the chosen interface",
        "strict: the chosen interface is unavailable; not listening",
        "the chosen interface is unavailable; waiting before fallback",
        "fallback: listening on all interfaces",
        "a client connected during fallback",
        "the chosen interface is back; listening on it again",
        "the live session did not arrive on the chosen interface",
        "the chosen interface is unavailable; not listening",
      ])
  }

  @Test("before the first path update nothing listens and no hysteresis runs")
  func noListenerWithoutPathEvidence() async {
    let harness = Harness(fallbackAllowed: true)
    harness.clock.advance(by: .seconds(60))
    await harness.settle()
    #expect(harness.log.all.isEmpty)
    harness.supervisor.stop()
    #expect(await harness.run.value == nil)
  }

  @Test("happy path: the chosen interface is present, so the scoped listener runs and tags")
  func listensOnChosenInterface() async throws {
    let harness = Harness(fallbackAllowed: false)
    harness.path(available: true)
    #expect(await harness.nextStatus() == .listening)
    #expect(harness.log.all == [.started(.chosenInterface)])
    let listener = try #require(harness.log.latest)
    let connection = listener.accept()
    let accepted = try #require(await harness.nextAccepted())
    #expect(accepted.acceptedBy == .chosenInterface)
    #expect(accepted.connection === connection)
    harness.supervisor.stop()
    #expect(await harness.run.value == nil)
    #expect(harness.log.all == [.started(.chosenInterface), .released(.chosenInterface)])
    #expect(await harness.nextAccepted() == nil)
  }

  @Test("RED: port in use is fatal and never falls back, even when fallback is allowed")
  func portInUseIsFatal() async {
    let harness = Harness(fallbackAllowed: true)
    harness.log.failNextStart(.addressInUse)
    harness.path(available: true)
    #expect(await harness.run.value == .addressInUse)
    harness.clock.advance(by: .seconds(60))
    #expect(harness.log.all == [.started(.chosenInterface), .released(.chosenInterface)])
  }

  @Test("RED: port in use on the fallback listener is fatal too")
  func portInUseOnFallbackIsFatal() async {
    let harness = Harness(fallbackAllowed: true)
    harness.path(available: false)
    #expect(await harness.nextStatus() == .waitingBeforeFallback)
    harness.log.failNextStart(.addressInUse)
    harness.clock.advance(by: .seconds(10))
    #expect(await harness.run.value == .addressInUse)
    #expect(harness.log.all == [.started(.allInterfaces), .released(.allInterfaces)])
  }

  @Test("RED: a cable pull (listener failure before the path update) makes strict wait")
  func failureBeforePathUpdateWaits() async throws {
    let harness = Harness(fallbackAllowed: false)
    harness.path(available: true)
    #expect(await harness.nextStatus() == .listening)
    try #require(harness.log.latest).fail(.other)
    await harness.log.waitForCount(2)
    harness.clock.advance(by: .milliseconds(1_999))
    harness.path(available: false)
    #expect(await harness.nextStatus() == .strictNotListening)
    harness.clock.advance(by: .seconds(3_600))
    await harness.settle()
    #expect(harness.log.all == [.started(.chosenInterface), .released(.chosenInterface)])
    harness.path(available: true)
    #expect(await harness.nextStatus() == .restored)
    harness.supervisor.stop()
    #expect(await harness.run.value == nil)
  }

  @Test("RED: a listener failure while the path still shows the interface is fatal after 2 s")
  func failureWithPathAvailableIsFatalAfterGrace() async throws {
    let harness = Harness(fallbackAllowed: false)
    harness.path(available: true)
    #expect(await harness.nextStatus() == .listening)
    try #require(harness.log.latest).fail(.other)
    await harness.log.waitForCount(2)
    harness.path(available: true)
    await harness.settle()
    harness.clock.advance(by: .seconds(2))
    #expect(await harness.run.value == .listenerFailed)
    #expect(harness.log.all == [.started(.chosenInterface), .released(.chosenInterface)])
  }

  @Test("RED: a generic failure (ECONNABORTED) with the path available never starts all-interfaces")
  func genericFailureNeverWidens() async throws {
    let harness = Harness(fallbackAllowed: true)
    harness.path(available: true)
    #expect(await harness.nextStatus() == .listening)
    // ECONNABORTED classifies as `.other` (MacTLSServerListenerTests.classification).
    try #require(harness.log.latest).fail(.other)
    await harness.log.waitForCount(2)
    harness.clock.advance(by: .seconds(1))
    await harness.settle()
    harness.clock.advance(by: .seconds(1))
    #expect(await harness.run.value == .listenerFailed)
    harness.clock.advance(by: .seconds(60))
    #expect(!harness.log.all.contains(.started(.allInterfaces)))
  }

  @Test("RED: strict sequence: missing, appears, goes away, never all interfaces")
  func strictSequence() async {
    let harness = Harness(fallbackAllowed: false)
    harness.path(available: false)
    #expect(await harness.nextStatus() == .strictNotListening)
    #expect(harness.log.all.isEmpty)
    harness.clock.advance(by: .seconds(3_600))
    harness.path(available: true)
    #expect(await harness.nextStatus() == .restored)
    #expect(harness.log.all == [.started(.chosenInterface)])
    harness.path(available: false)
    #expect(await harness.nextStatus() == .strictNotListening)
    #expect(harness.log.all == [.started(.chosenInterface), .released(.chosenInterface)])
    harness.clock.advance(by: .seconds(3_600))
    await harness.settle()
    #expect(!harness.log.all.contains(.started(.allInterfaces)))
    harness.supervisor.stop()
    #expect(await harness.run.value == nil)
  }

  @Test("RED: opt-in fallback starts only at 10 s of continuous absence")
  func fallbackAfterHysteresis() async {
    let harness = Harness(fallbackAllowed: true)
    harness.path(available: true)
    #expect(await harness.nextStatus() == .listening)
    harness.path(available: false)
    #expect(await harness.nextStatus() == .waitingBeforeFallback)
    #expect(harness.log.all == [.started(.chosenInterface), .released(.chosenInterface)])
    harness.clock.advance(by: .milliseconds(9_999))
    await harness.settle()
    #expect(harness.log.all.count == 2)
    harness.clock.advance(by: .milliseconds(1))
    #expect(await harness.nextStatus() == .fallbackListening)
    #expect(harness.log.all.last == .started(.allInterfaces))
    harness.supervisor.stop()
    #expect(await harness.run.value == nil)
  }

  @Test("RED: flapping never leaks a listener or runs two at once")
  func flapping() async {
    let harness = Harness(fallbackAllowed: true)
    for round in 0..<40 {
      harness.path(available: round.isMultiple(of: 2))
      harness.clock.advance(by: .milliseconds(round.isMultiple(of: 3) ? 9_900 : 300))
    }
    await harness.settle()
    #expect(!harness.log.all.contains(.started(.allInterfaces)))
    #expect(harness.log.maximumConcurrent <= 1)
    // The last report was "absent": nothing listens.
    #expect(harness.log.currentlyRunning == 0)
    let before = harness.log.all.count
    harness.path(available: false)
    harness.clock.advance(by: .seconds(10))
    await harness.log.waitForCount(before + 1)
    #expect(harness.log.all.last == .started(.allInterfaces))
    harness.path(available: true)
    harness.path(available: false)
    harness.path(available: true)
    // Every event is handled; only the last chosen listener's start task may still run.
    await harness.settle()
    await harness.log.waitUntilRunning(1)
    #expect(harness.log.maximumConcurrent <= 1)
    #expect(harness.log.currentlyRunning == 1)
    #expect(harness.log.all.filter { $0 == .started(.allInterfaces) }.count == 1)
    harness.supervisor.stop()
    #expect(await harness.run.value == nil)
    #expect(harness.log.currentlyRunning == 0)
  }

  @Test("RED: restore closes a fallback connection still in its handshake")
  func restoreClosesPendingConnections() async throws {
    let harness = Harness(fallbackAllowed: true)
    harness.path(available: false)
    #expect(await harness.nextStatus() == .waitingBeforeFallback)
    harness.clock.advance(by: .seconds(10))
    #expect(await harness.nextStatus() == .fallbackListening)
    let pending = try #require(harness.log.latest).accept()
    let accepted = try #require(await harness.nextAccepted())
    #expect(accepted.acceptedBy == .allInterfaces)
    #expect(!pending.closed)

    harness.path(available: true)
    #expect(await harness.nextStatus() == .restored)
    #expect(pending.closed)
    #expect(
      harness.log.all == [
        .started(.allInterfaces), .released(.allInterfaces), .started(.chosenInterface),
      ])
    harness.supervisor.stop()
    #expect(await harness.run.value == nil)
  }

  @Test("RED: restore keeps and flags the live session and closes the rest")
  func restoreKeepsLiveSession() async throws {
    let harness = Harness(fallbackAllowed: true)
    harness.path(available: false)
    #expect(await harness.nextStatus() == .waitingBeforeFallback)
    harness.clock.advance(by: .seconds(10))
    #expect(await harness.nextStatus() == .fallbackListening)
    let fallback = try #require(harness.log.latest)
    let liveConnection = fallback.accept()
    let live = try #require(await harness.nextAccepted())
    let otherConnection = fallback.accept()
    _ = try #require(await harness.nextAccepted())

    harness.supervisor.liveSessionStarted(live.id)
    #expect(await harness.nextStatus() == .clientConnectedDuringFallback)

    harness.path(available: true)
    #expect(await harness.nextStatus() == .restored)
    #expect(await harness.nextStatus() == .liveSessionNotOnChosenInterface)
    #expect(!liveConnection.closed)
    #expect(otherConnection.closed)

    // The flag stays until the session ends; then the state line returns to normal.
    harness.path(available: true)
    await harness.settle()
    harness.supervisor.liveSessionEnded(live.id)
    #expect(await harness.nextStatus() == .listening)
    harness.supervisor.connectionFinished(live.id)
    harness.supervisor.stop()
    #expect(await harness.run.value == nil)
    #expect(!liveConnection.closed)
  }

  @Test("a session on the chosen interface is not flagged")
  func chosenInterfaceSessionNotFlagged() async throws {
    let harness = Harness(fallbackAllowed: true)
    harness.path(available: true)
    #expect(await harness.nextStatus() == .listening)
    try #require(harness.log.latest).accept()
    let accepted = try #require(await harness.nextAccepted())
    harness.supervisor.liveSessionStarted(accepted.id)
    harness.supervisor.liveSessionEnded(accepted.id)
    harness.path(available: false)
    #expect(await harness.nextStatus() == .waitingBeforeFallback)
    harness.supervisor.stop()
    #expect(await harness.run.value == nil)
  }

  @Test("a failure of the fallback listener is fatal and never widens again")
  func fallbackFailureIsFatal() async throws {
    let harness = Harness(fallbackAllowed: true)
    harness.path(available: false)
    #expect(await harness.nextStatus() == .waitingBeforeFallback)
    harness.clock.advance(by: .seconds(10))
    #expect(await harness.nextStatus() == .fallbackListening)
    try #require(harness.log.latest).fail(.other)
    #expect(await harness.run.value == .listenerFailed)
    #expect(harness.log.all.filter { $0 == .started(.allInterfaces) }.count == 1)
  }

  @Test("stop is idempotent, finishes the connections and releases the listener")
  func stopCleansUp() async throws {
    let harness = Harness(fallbackAllowed: false)
    harness.path(available: true)
    #expect(await harness.nextStatus() == .listening)
    harness.supervisor.stop()
    harness.supervisor.stop()
    #expect(await harness.run.value == nil)
    #expect(harness.log.currentlyRunning == 0)
    #expect(await harness.nextAccepted() == nil)
    // Late reports after the end are ignored.
    harness.supervisor.liveSessionStarted(1)
    harness.supervisor.liveSessionEnded(1)
    harness.path(available: false)
    await harness.settle()
  }

  // MARK: Kernel-confirmed absence (security review F1 of PR #397)

  @Test("RED: the path says gone but the kernel says up: never widens, at start or later")
  func unconfirmedAbsenceNeverWidens() async throws {
    let harness = Harness(fallbackAllowed: true)
    // A direct cable without a router: no monitor offers it, the kernel reports it up.
    harness.path(available: false, kernelReportsUp: true)
    // No hysteresis runs, so the line does not say "waiting before fallback".
    #expect(await harness.nextStatus() == .unconfirmedNotListening)
    harness.clock.advance(by: .seconds(3_600))
    await harness.settle()
    #expect(harness.log.all.isEmpty)
    // Listening, then the gateway is lost: the path is unsatisfied, the link is up.
    harness.path(available: true)
    #expect(await harness.nextStatus() == .listening)
    harness.path(available: false, kernelReportsUp: true)
    harness.clock.advance(by: .seconds(3_600))
    await harness.settle()
    #expect(harness.log.all == [.started(.chosenInterface)])
    harness.supervisor.stop()
    #expect(await harness.run.value == nil)
    #expect(!harness.log.all.contains(.started(.allInterfaces)))
  }

  @Test("RED: strict with unconfirmed absence reports not listening and never listens wide")
  func unconfirmedAbsenceStrict() async {
    let harness = Harness(fallbackAllowed: false)
    harness.path(available: false, kernelReportsUp: true)
    #expect(await harness.nextStatus() == .strictNotListening)
    harness.clock.advance(by: .seconds(3_600))
    await harness.settle()
    #expect(harness.log.all.isEmpty)
    harness.supervisor.stop()
    #expect(await harness.run.value == nil)
  }

  @Test("RED: path and kernel both say gone for 10 s: widens")
  func confirmedAbsenceWidens() async {
    let harness = Harness(fallbackAllowed: true)
    harness.path(available: false, kernelReportsUp: false)
    #expect(await harness.nextStatus() == .waitingBeforeFallback)
    harness.clock.advance(by: .seconds(10))
    #expect(await harness.nextStatus() == .fallbackListening)
    #expect(harness.log.all == [.started(.allInterfaces)])
    harness.supervisor.stop()
    #expect(await harness.run.value == nil)
  }

  @Test("RED: an unconfirmed report ends a running hysteresis; it restarts from zero")
  func unconfirmedAbsenceRestartsHysteresis() async {
    let harness = Harness(fallbackAllowed: true)
    harness.path(available: false)
    #expect(await harness.nextStatus() == .waitingBeforeFallback)
    harness.clock.advance(by: .seconds(5))
    harness.path(available: false, kernelReportsUp: true)
    #expect(await harness.nextStatus() == .unconfirmedNotListening)
    harness.clock.advance(by: .seconds(1))
    harness.path(available: false, kernelReportsUp: false)
    #expect(await harness.nextStatus() == .waitingBeforeFallback)
    harness.clock.advance(by: .seconds(9))
    await harness.settle()
    #expect(harness.log.all.isEmpty)
    harness.clock.advance(by: .seconds(1))
    #expect(await harness.nextStatus() == .fallbackListening)
    harness.supervisor.stop()
    #expect(await harness.run.value == nil)
  }

  @Test("RED: an unconfirmed report during fallback stops it, closes pending, keeps live")
  func unconfirmedAbsenceEndsFallback() async throws {
    let harness = Harness(fallbackAllowed: true)
    harness.path(available: false)
    #expect(await harness.nextStatus() == .waitingBeforeFallback)
    harness.clock.advance(by: .seconds(10))
    #expect(await harness.nextStatus() == .fallbackListening)
    let fallback = try #require(harness.log.latest)
    let liveConnection = fallback.accept()
    let live = try #require(await harness.nextAccepted())
    let pending = fallback.accept()
    _ = try #require(await harness.nextAccepted())
    harness.supervisor.liveSessionStarted(live.id)
    #expect(await harness.nextStatus() == .clientConnectedDuringFallback)

    harness.path(available: false, kernelReportsUp: true)
    #expect(await harness.nextStatus() == .unconfirmedNotListening)
    #expect(harness.log.all == [.started(.allInterfaces), .released(.allInterfaces)])
    #expect(pending.closed)
    #expect(!liveConnection.closed)
    // The flag survives the reset: the restore still reports it.
    harness.path(available: true)
    #expect(await harness.nextStatus() == .restored)
    #expect(await harness.nextStatus() == .liveSessionNotOnChosenInterface)
    harness.supervisor.stop()
    #expect(await harness.run.value == nil)
  }

  // MARK: Fallback connections whenever the fallback listener stops (security review F4)

  @Test("RED: a fatal stop of the fallback listener closes its pending connections")
  func fallbackFailureClosesPending() async throws {
    let harness = Harness(fallbackAllowed: true)
    harness.path(available: false)
    #expect(await harness.nextStatus() == .waitingBeforeFallback)
    harness.clock.advance(by: .seconds(10))
    #expect(await harness.nextStatus() == .fallbackListening)
    let fallback = try #require(harness.log.latest)
    let pending = fallback.accept()
    _ = try #require(await harness.nextAccepted())
    fallback.fail(.other)
    #expect(await harness.run.value == .listenerFailed)
    #expect(pending.closed)
  }

  @Test("RED: stop() during fallback closes its pending connections")
  func stopDuringFallbackClosesPending() async throws {
    let harness = Harness(fallbackAllowed: true)
    harness.path(available: false)
    #expect(await harness.nextStatus() == .waitingBeforeFallback)
    harness.clock.advance(by: .seconds(10))
    #expect(await harness.nextStatus() == .fallbackListening)
    let pending = try #require(harness.log.latest).accept()
    _ = try #require(await harness.nextAccepted())
    harness.supervisor.stop()
    #expect(await harness.run.value == nil)
    #expect(pending.closed)
  }

  // MARK: Exit status (Tier C F3)

  @Test("RED: every fatal stop exits 69 with a fixed reason and no name")
  func fatalStopsExitNonZero() {
    for stop in [ServerListenerStop.addressInUse, .listenerFailed] {
      #expect(stop.exitStatus == 69)
      #expect(!stop.reason.contains(Harness.chosenName))
    }
    #expect(ServerListenerStop.addressInUse.reason == "could not listen: the port is in use")
    #expect(ServerListenerStop.listenerFailed.reason == "could not listen: the listener failed")
  }

  // MARK: Kernel probe

  @Test("the kernel probe: loopback up; a missing name confirms absence")
  func kernelProbe() {
    #expect(MacKernelInterfaceState.read("lo0") == .up)
    #expect(MacKernelInterfaceState.read("zz9") == .missing)
    #expect(MacKernelInterfaceState.read("") == .missing)
    #expect(MacKernelInterfaceState.read("zz9").confirmsAbsence)
    #expect(!MacKernelInterfaceState.read("lo0").confirmsAbsence)
  }

  // MARK: Kernel read failures never confirm absence (security re-review R1 of PR #397)

  private static func system(
    socket: Int32 = 7, ioctlResult: Int32 = 0, flags: Int32 = 0
  ) -> MacKernelInterfaceState.System {
    MacKernelInterfaceState.System(
      nameToIndex: { _ in 9 },
      openSocket: { socket },
      getFlags: { _, request in
        request.ifr_ifru.ifru_flags = Int16(truncatingIfNeeded: flags)
        return ioctlResult
      },
      closeSocket: { _ in })
  }

  @Test("RED: a socket() failure (EMFILE) is unknown and does not confirm absence")
  func socketFailureIsUnknown() {
    let state = MacKernelInterfaceState.read("en9", system: Self.system(socket: -1))
    #expect(state == .unknown)
    #expect(!state.confirmsAbsence)
  }

  @Test("RED: an ioctl failure is unknown and does not confirm absence")
  func ioctlFailureIsUnknown() {
    let state = MacKernelInterfaceState.read("en9", system: Self.system(ioctlResult: -1))
    #expect(state == .unknown)
    #expect(!state.confirmsAbsence)
  }

  @Test("only a successful read without IFF_UP or IFF_RUNNING is down")
  func flagsDecideUpOrDown() {
    let running = Int32(IFF_UP | IFF_RUNNING)
    #expect(MacKernelInterfaceState.read("en9", system: Self.system(flags: running)) == .up)
    #expect(MacKernelInterfaceState.read("en9", system: Self.system(flags: Int32(IFF_UP))) == .down)
    #expect(
      MacKernelInterfaceState.read("en9", system: Self.system(flags: Int32(IFF_RUNNING)))
        == .down)
    #expect(
      MacKernelInterfaceState.read("en9", system: Self.system(flags: running)).confirmsAbsence
        == false)
    #expect(MacKernelInterfaceState.read("en9", system: Self.system(flags: 0)).confirmsAbsence)
  }

  @Test("RED: socket or ioctl failure readings never widen, even after an hour")
  func kernelReadFailuresNeverWiden() async {
    for system in [Self.system(socket: -1), Self.system(ioctlResult: -1)] {
      let harness = Harness(fallbackAllowed: true)
      let state = MacKernelInterfaceState.read(Harness.chosenName, system: system)
      harness.supervisor.pathChanged(nil, kernelConfirmsAbsence: state.confirmsAbsence)
      #expect(await harness.nextStatus() == .unconfirmedNotListening)
      harness.clock.advance(by: .seconds(3_600))
      await harness.settle()
      #expect(harness.log.all.isEmpty)
      harness.supervisor.stop()
      #expect(await harness.run.value == nil)
    }
  }
}

// MARK: - #399 (M4-NETIF-012): a direct cable the path monitor never offers

/// A handle the fake kernel source builds, so a test can tell it from a path handle.
private let kernelBuilt = Harness.chosenName

@Suite(
  "M4-NETIF-012 kernel presence for an interface the path monitor misses", .timeLimit(.minutes(1)))
struct DirectCablePresenceTests {
  private static let name = "en8"

  /// One row of the composition `MacInterfacePathMonitor.update` runs.
  private struct Row {
    let path: String?
    let kernel: MacKernelInterfaceState
    let linkActive: Bool?
    let address: Bool
    let handle: String?
    let confirmsAbsence: Bool
    let resolves: Bool
  }

  @Test("RED: the evidence table: kernel presence only when up, media not inactive, an address")
  func evidenceTable() {
    let rows: [Row] = [
      // A path handle always wins; the name is not resolved.
      Row(
        path: "path", kernel: .up, linkActive: true, address: true,
        handle: "path", confirmsAbsence: false, resolves: false),
      Row(
        path: "path", kernel: .unknown, linkActive: nil, address: false,
        handle: "path", confirmsAbsence: false, resolves: false),
      // The direct cable (#399).
      Row(
        path: nil, kernel: .up, linkActive: true, address: true,
        handle: "kernel", confirmsAbsence: false, resolves: true),
      Row(
        path: nil, kernel: .up, linkActive: nil, address: true,
        handle: "kernel", confirmsAbsence: false, resolves: true),
      // Unconfirmed: present to the kernel, but no presence evidence.
      Row(
        path: nil, kernel: .up, linkActive: false, address: true,
        handle: nil, confirmsAbsence: false, resolves: false),
      Row(
        path: nil, kernel: .up, linkActive: true, address: false,
        handle: nil, confirmsAbsence: false, resolves: false),
      Row(
        path: nil, kernel: .unknown, linkActive: nil, address: true,
        handle: nil, confirmsAbsence: false, resolves: false),
      // Confirmed absence, the only evidence that can widen.
      Row(
        path: nil, kernel: .down, linkActive: nil, address: true,
        handle: nil, confirmsAbsence: true, resolves: false),
      Row(
        path: nil, kernel: .missing, linkActive: nil, address: false,
        handle: nil, confirmsAbsence: true, resolves: false),
    ]
    for row in rows {
      var resolved = false
      let evidence = MacInterfacePresence.evidence(
        pathHandle: row.path, kernel: row.kernel, linkActive: row.linkActive,
        hasUsableAddress: row.address,
        resolveByName: {
          resolved = true
          return "kernel"
        })
      #expect(evidence.handle == row.handle, "\(row)")
      #expect(evidence.kernelConfirmsAbsence == row.confirmsAbsence, "\(row)")
      #expect(resolved == row.resolves, "\(row)")
      // A handle and a confirmed absence never come together.
      #expect(!(evidence.handle != nil && evidence.kernelConfirmsAbsence), "\(row)")
    }
  }

  @Test("an up interface whose name does not resolve gives no handle")
  func unresolvedNameNoHandle() {
    let evidence = MacInterfacePresence.evidence(
      pathHandle: String?.none, kernel: .up, linkActive: true, hasUsableAddress: true,
      resolveByName: { String?.none })
    #expect(evidence.handle == nil)
    #expect(!evidence.kernelConfirmsAbsence)
  }

  @Test("RED: a usable address is IPv4 or IPv6 outside link-local, on that name only")
  func usableAddress() {
    func record(_ name: String, _ family: MacInterfaceAddressRecord.Family)
      -> MacInterfaceAddressRecord
    {
      MacInterfaceAddressRecord(name: name, flags: 0, family: family)
    }
    let linkOnly = [
      record(Self.name, .link), record(Self.name, .ipv4LinkLocal),
      record(Self.name, .ipv6LinkLocal), record(Self.name, .other), record("en0", .ipv4),
    ]
    #expect(!MacInterfacePresence.hasUsableAddress(name: Self.name, records: linkOnly))
    #expect(
      MacInterfacePresence.hasUsableAddress(
        name: Self.name, records: linkOnly + [record(Self.name, .ipv4)]))
    #expect(
      MacInterfacePresence.hasUsableAddress(
        name: Self.name, records: linkOnly + [record(Self.name, .ipv6)]))
    #expect(!MacInterfacePresence.hasUsableAddress(name: Self.name, records: []))
  }

  @Test("resolution by name: lo0 resolves to lo0; a missing or numeric name to nothing")
  func resolveByName() {
    #expect(MacInterfacePresence.resolve(name: "lo0")?.name == "lo0")
    #expect(MacInterfacePresence.resolve(name: "zz9") == nil)
    #expect(MacInterfacePresence.resolve(name: "1") == nil)
  }

  // MARK: Supervisor, fed as `MacInterfacePathMonitor` feeds it

  /// The evidence the monitor reports when no path monitor offers the interface.
  private static func directCable(
    _ harness: Harness, kernel: MacKernelInterfaceState, linkActive: Bool? = true,
    hasAddress: Bool = true
  ) {
    let evidence = MacInterfacePresence.evidence(
      pathHandle: String?.none, kernel: kernel, linkActive: linkActive,
      hasUsableAddress: hasAddress, resolveByName: { kernelBuilt })
    harness.supervisor.pathChanged(
      evidence.handle, kernelConfirmsAbsence: evidence.kernelConfirmsAbsence)
  }

  @Test("RED: strict on a direct cable listens on the chosen interface at once")
  func strictListensAtOnce() async {
    let harness = Harness(fallbackAllowed: false)
    Self.directCable(harness, kernel: .up)
    #expect(await harness.nextStatus() == .listening)
    #expect(harness.log.all == [.started(.chosenInterface)])
    harness.supervisor.stop()
    #expect(await harness.run.value == nil)
  }

  @Test("RED: opt-in fallback on a direct cable listens on it and never widens, even after an hour")
  func fallbackListensAndNeverWidens() async {
    let harness = Harness(fallbackAllowed: true)
    Self.directCable(harness, kernel: .up)
    #expect(await harness.nextStatus() == .listening)
    harness.clock.advance(by: .seconds(3_600))
    await harness.settle()
    #expect(!harness.log.all.contains(.started(.allInterfaces)))
    harness.supervisor.stop()
    #expect(await harness.run.value == nil)
  }

  @Test(
    "RED: cable pulled (kernel down) then back: strict waits, then restores on the kernel's handle")
  func pullAndReplug() async {
    let harness = Harness(fallbackAllowed: false)
    Self.directCable(harness, kernel: .up)
    #expect(await harness.nextStatus() == .listening)
    Self.directCable(harness, kernel: .down, linkActive: nil)
    #expect(await harness.nextStatus() == .strictNotListening)
    Self.directCable(harness, kernel: .up)
    #expect(await harness.nextStatus() == .restored)
    #expect(!harness.log.all.contains(.started(.allInterfaces)))
    harness.supervisor.stop()
    #expect(await harness.run.value == nil)
  }

  @Test("media inactive while the kernel still reads up: unconfirmed, never listens, never widens")
  func mediaInactiveIsUnconfirmed() async {
    let harness = Harness(fallbackAllowed: true)
    Self.directCable(harness, kernel: .up, linkActive: false)
    #expect(await harness.nextStatus() == .unconfirmedNotListening)
    harness.clock.advance(by: .seconds(3_600))
    await harness.settle()
    #expect(harness.log.all.isEmpty)
    harness.supervisor.stop()
    #expect(await harness.run.value == nil)
  }

  @Test("opt-in fallback still widens after 10 s when the kernel confirms the cable gone")
  func confirmedAbsenceStillWidens() async {
    let harness = Harness(fallbackAllowed: true)
    Self.directCable(harness, kernel: .missing, linkActive: nil)
    #expect(await harness.nextStatus() == .waitingBeforeFallback)
    harness.clock.advance(by: .seconds(10))
    #expect(await harness.nextStatus() == .fallbackListening)
    harness.supervisor.stop()
    #expect(await harness.run.value == nil)
  }

  // MARK: Owner-hardware check (skipped unless the variable names a direct-cable interface)

  private static let liveVariable = "MACKVM_LIVE_DIRECT_CABLE_INTERFACE"

  @Test(
    "LIVE: the monitor reports the direct-cable interface and a listener on it refuses loopback",
    .enabled(if: ProcessInfo.processInfo.environment[liveVariable] != nil))
  func liveDirectCable() async throws {
    let name = try #require(ProcessInfo.processInfo.environment[Self.liveVariable])
    let monitor = MacInterfacePathMonitor(name: name)
    monitor.start()
    defer { monitor.cancel() }
    var updates = monitor.updates.makeAsyncIterator()
    let evidence = try #require(await updates.next())
    let handle = try #require(evidence.handle)
    #expect(handle.name == name)
    #expect(!evidence.kernelConfirmsAbsence)
    let result = try LiveScopedListener.check(handle)
    #expect(result.acceptsOwnAddress)
    #expect(result.refusesLoopback)
  }
}

/// A plain TCP listener scoped to `handle`, probed with BSD connects: once to the interface's
/// own IPv4 address and once to loopback. Used only by the LIVE owner-hardware test; the
/// address is never printed.
private enum LiveScopedListener {
  struct Result {
    let acceptsOwnAddress: Bool
    let refusesLoopback: Bool
  }

  static func check(_ handle: NWInterface) throws -> Result {
    let parameters = NWParameters.tcp
    parameters.requiredInterface = handle
    parameters.includePeerToPeer = false
    let listener = try NWListener(using: parameters, on: .any)
    let queue = DispatchQueue(label: "LiveScopedListener")
    let ready = DispatchSemaphore(value: 0)
    listener.stateUpdateHandler = { state in
      switch state {
      case .ready, .failed, .cancelled: ready.signal()
      default: break
      }
    }
    listener.newConnectionHandler = { connection in
      connection.start(queue: queue)
      connection.cancel()
    }
    listener.start(queue: queue)
    defer { listener.cancel() }
    _ = ready.wait(timeout: .now() + 5)
    let port = try #require(listener.port).rawValue
    let own = try #require(ownIPv4(handle.name))
    return Result(
      acceptsOwnAddress: connects(own, port),
      refusesLoopback: !connects(inet_addr("127.0.0.1"), port))
  }

  private static func ownIPv4(_ name: String) -> in_addr_t? {
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0 else { return nil }
    defer { freeifaddrs(head) }
    var cursor = head
    while let entry = cursor {
      defer { cursor = entry.pointee.ifa_next }
      guard String(cString: entry.pointee.ifa_name) == name, let address = entry.pointee.ifa_addr,
        Int32(address.pointee.sa_family) == AF_INET
      else { continue }
      return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
        $0.pointee.sin_addr.s_addr
      }
    }
    return nil
  }

  private static func connects(_ address: in_addr_t, _ port: UInt16) -> Bool {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return false }
    defer { close(descriptor) }
    var timeout = timeval(tv_sec: 3, tv_usec: 0)
    setsockopt(
      descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var target = sockaddr_in()
    target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    target.sin_family = sa_family_t(AF_INET)
    target.sin_port = port.bigEndian
    target.sin_addr.s_addr = address
    return withUnsafePointer(to: &target) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
      }
    }
  }
}
