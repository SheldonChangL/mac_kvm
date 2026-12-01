import Foundation
import KVMContracts
import Testing

@testable import MacPlatform

// M4-NETIF-004: `ServerListenerSupervisor` with a fake listener factory, a fake path source
// and a manual clock, so no test waits for real time. MacPlatform cannot see KVMCore's
// `package` declarations (it is a separate package), so the policy here is
// `ReferencePolicy`, a line-by-line transcription of `KVMCore.ServerInterfacePolicy`
// (M4-NETIF-002); the app wraps the real one in a one-to-one adapter.

// MARK: - Reference policy (transcribes KVMCore.ServerInterfacePolicy)

private struct ReferencePolicy: ServerListenerPolicy {
  static let hysteresis = Duration.seconds(10)
  static let grace = Duration.seconds(2)

  enum State: Equatable {
    case awaitingPath, listening, strictWaiting, fallbackListening
    case waitingBeforeFallback(since: Duration)
    case classifying(since: Duration)
    case stopped(ServerListenerStop)
  }

  let fallbackAllowed: Bool
  var state = State.awaitingPath
  var latest: Duration
  var live: ServerListenerRole?

  init(fallbackAllowed: Bool, now: Duration) {
    self.fallbackAllowed = fallbackAllowed
    latest = now
  }

  var phase: ServerListenerPhase {
    switch state {
    case .awaitingPath: .awaitingPath
    case .listening: .listening
    case .strictWaiting: .strictWaiting
    case .fallbackListening: .fallbackListening
    case .waitingBeforeFallback: .waitingBeforeFallback
    case .classifying: .classifyingListenerFailure
    case .stopped(let stop): .stopped(stop)
    }
  }

  var nextDeadline: Duration? {
    switch state {
    case .waitingBeforeFallback(let since): since + Self.hysteresis
    case .classifying(let since): since + Self.grace
    default: nil
    }
  }

  mutating func advance(to now: Duration) {
    latest = max(latest, now)
    switch state {
    case .waitingBeforeFallback(let since) where latest - since >= Self.hysteresis:
      state = .fallbackListening
    case .classifying(let since) where latest - since >= Self.grace:
      state = .stopped(.listenerFailed)
    default: break
    }
  }

  mutating func pathChanged(chosenInterfaceAvailable available: Bool, now: Duration) {
    advance(to: now)
    switch (state, available) {
    case (.stopped, _), (.listening, true), (.classifying, true): return
    case (.awaitingPath, true), (.strictWaiting, true), (.waitingBeforeFallback, true),
      (.fallbackListening, true):
      state = .listening
    case (.strictWaiting, false), (.waitingBeforeFallback, false), (.fallbackListening, false):
      return
    case (.awaitingPath, false), (.listening, false):
      state = fallbackAllowed ? .waitingBeforeFallback(since: latest) : .strictWaiting
    case (.classifying(let since), false):
      state = fallbackAllowed ? .waitingBeforeFallback(since: since) : .strictWaiting
    }
  }

  mutating func listenerFailed(addressInUse: Bool, now: Duration) {
    advance(to: now)
    switch state {
    case .listening:
      state = addressInUse ? .stopped(.addressInUse) : .classifying(since: latest)
    case .fallbackListening:
      state = .stopped(addressInUse ? .addressInUse : .listenerFailed)
    default: return
    }
  }

  mutating func sessionBecameLive(acceptedBy listener: ServerListenerRole) { live = listener }
  mutating func sessionEnded() { live = nil }
}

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

private typealias Supervisor = ServerListenerSupervisor<ReferencePolicy, FakeListener, String>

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
      policy: ReferencePolicy(fallbackAllowed: fallbackAllowed, now: clock.now),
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

  func path(available: Bool) { supervisor.pathChanged(available ? Self.chosenName : nil) }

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
    await harness.settle()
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
}
