// Listener supervisor for a server with a chosen interface (M4-NETIF-004, ADR M4-NETIF-001
// "Server semantics"). It owns the one listener the policy names, swaps it, feeds every
// accepted connection into the server's accept loop tagged with the listener that accepted
// it, and on a restore closes every fallback connection that is not the live session.
//
// The decisions are the policy's: KVMCore's `ServerInterfacePolicy` (M4-NETIF-002), which
// the app adapts to `ServerListenerPolicy`. MacPlatform is a separate package and cannot
// see KVMCore's `package` declarations, hence the protocol. Strict is the default; a
// fallback comes only from path evidence after the hysteresis; a port in use is fatal; any
// other listener failure waits the grace period for path evidence and is fatal without it.
//
// Two listeners never run at once: the old one is stopped and its port released before
// the next one starts. Every event is handled in order on one task, so path updates,
// listener events and deadlines cannot interleave. Status lines are fixed text; nothing
// here logs or reports a name, an index or an address.

import Foundation
import KVMContracts
import Network

/// The listener that runs, or that accepted a connection.
package enum ServerListenerRole: Equatable, Sendable {
  case chosenInterface
  case allInterfaces
}

/// Why a supervised server stops. Both end the server exactly as a dead listener does
/// today.
package enum ServerListenerStop: Equatable, Sendable {
  /// `EADDRINUSE` on either listener.
  case addressInUse
  /// Any other listener failure that path evidence did not explain as an interface loss.
  case listenerFailed
}

/// The policy's state, as the supervisor needs it. Mirrors `KVMCore.ServerInterfaceState`.
package enum ServerListenerPhase: Equatable, Sendable {
  case awaitingPath
  case listening
  case strictWaiting
  case waitingBeforeFallback
  case classifyingListenerFailure
  case fallbackListening
  case stopped(ServerListenerStop)

  /// The one listener this phase runs.
  package var listener: ServerListenerRole? {
    switch self {
    case .listening: .chosenInterface
    case .fallbackListening: .allInterfaces
    case .awaitingPath, .strictWaiting, .waitingBeforeFallback, .classifyingListenerFailure,
      .stopped:
      nil
    }
  }
}

/// The decisions of `KVMCore.ServerInterfacePolicy`. Times are readings of one monotonic
/// clock as durations since an origin.
package protocol ServerListenerPolicy: Sendable {
  var phase: ServerListenerPhase { get }
  /// When `advance(to:)` must be called next, if a wait is running.
  var nextDeadline: Duration? { get }
  mutating func advance(to now: Duration)
  mutating func pathChanged(chosenInterfaceAvailable: Bool, now: Duration)
  mutating func listenerFailed(addressInUse: Bool, now: Duration)
  /// A session completed its handshake, passed the allowlist and claimed the client slot.
  mutating func sessionBecameLive(acceptedBy listener: ServerListenerRole)
  mutating func sessionEnded()
}

/// The fixed status lines of a server with a chosen interface (ADR "Status vocabulary").
/// The launcher (M4-NETIF-008) matches them exactly; they never carry a name, an index or
/// an address.
package enum ServerInterfaceStatus: String, CaseIterable, Sendable {
  case listening = "listening on the chosen interface"
  case strictNotListening = "strict: the chosen interface is unavailable; not listening"
  case waitingBeforeFallback = "the chosen interface is unavailable; waiting before fallback"
  case fallbackListening = "fallback: listening on all interfaces"
  case clientConnectedDuringFallback = "a client connected during fallback"
  case restored = "the chosen interface is back; listening on it again"
  case liveSessionNotOnChosenInterface =
    "the live session did not arrive on the chosen interface"
}

/// A listener the supervisor can run. `MacTLSServerListener` in production.
package protocol SupervisedServerListener: AnyObject, Sendable {
  associatedtype Connection: Sendable
  /// Accepted connections; finishes when the listener stops or fails.
  var connections: AsyncStream<Connection> { get }
  /// Why the listener ended on its own; `nil` after a stop by the owner.
  var failure: MacTLSServerListenerFailure? { get }
  func start() async throws(CoreError)
  func stop()
  /// Returns once the listener no longer holds the port.
  func stopped() async
}

extension MacTLSServerListener: SupervisedServerListener {}

/// The production supervisor: TLS listeners scoped by `NWInterface` handles from
/// `MacInterfacePathMonitor`. The app names only this alias, so it never imports Network.
package typealias MacServerListenerSupervisor<Policy: ServerListenerPolicy> =
  ServerListenerSupervisor<Policy, MacTLSServerListener, NWInterface>

/// Which listener the factory must make.
package enum ServerListenerRequest<Handle: Sendable>: Sendable {
  /// Scoped to the chosen interface, whose current handle is given.
  case chosenInterface(Handle)
  /// Every interface (the opt-in fallback).
  case allInterfaces
}

/// An accepted connection, tagged with the listener that accepted it.
package struct SupervisedConnection<Connection: Sendable>: Sendable {
  /// Identifies the connection in `liveSessionStarted`, `liveSessionEnded` and
  /// `connectionFinished`.
  package let id: UInt64
  package let acceptedBy: ServerListenerRole
  package let connection: Connection
}

/// Runs the listener a `ServerListenerPolicy` names. State lives behind one `NSLock` and on
/// the single event task, hence `@unchecked Sendable`.
package final class ServerListenerSupervisor<
  Policy: ServerListenerPolicy, Listener: SupervisedServerListener, Handle: Sendable
>: @unchecked Sendable {
  /// Accepted connections in arrival order. Finishes when the supervisor ends.
  package let connections: AsyncStream<SupervisedConnection<Listener.Connection>>

  private enum Event {
    case path(Handle?, Duration)
    case started(generation: UInt64, failure: MacTLSServerListenerFailure?)
    case ended(generation: UInt64, failure: MacTLSServerListenerFailure?, Duration)
    case accepted(generation: UInt64, Listener.Connection)
    case deadline(UInt64)
    case live(UInt64)
    case liveEnded(UInt64)
    case finished(UInt64)
    case barrier(CheckedContinuation<Void, Never>)
    case stop
  }

  private enum Outcome {
    case proceed
    case end(ServerListenerStop?)
  }

  private struct Running {
    let generation: UInt64
    let role: ServerListenerRole
    let listener: Listener
  }

  private let now: @Sendable () -> Duration
  private let sleepUntil: @Sendable (Duration) async -> Void
  private let makeListener: @Sendable (ServerListenerRequest<Handle>) -> Listener
  private let closeConnection: @Sendable (Listener.Connection) async -> Void
  private let status: @Sendable (ServerInterfaceStatus) -> Void
  private let events: AsyncStream<Event>
  private let eventSink: AsyncStream<Event>.Continuation
  private let output: AsyncStream<SupervisedConnection<Listener.Connection>>.Continuation

  private let lock = NSLock()
  private var finished = false

  // Owned by the event task only.
  private var policy: Policy
  private var chosenHandle: Handle?
  private var running: Running?
  private var generation: UInt64 = 0
  /// The line the chosen listener announces when ready: `listening` straight after the
  /// first path update, `restored` after any wait or fallback.
  private var chosenReadyLine = ServerInterfaceStatus.listening
  private var timer: (token: UInt64, task: Task<Void, Never>)?
  private var timerSerial: UInt64 = 0
  private var connectionSerial: UInt64 = 0
  private var roles: [UInt64: ServerListenerRole] = [:]
  private var fallbackConnections: [UInt64: Listener.Connection] = [:]
  private var liveConnection: UInt64?

  /// - Parameters:
  ///   - policy: made with the time `now` reads, before the first path update.
  ///   - now: monotonic readings (`InterfacePolicyTimeSource` in the app).
  ///   - sleepUntil: returns once `now` reads at least the given deadline, or on
  ///     cancellation. An absolute deadline, so a reading taken before the sleep cannot
  ///     drift it.
  ///   - makeListener: one new, not yet started listener per request.
  ///   - closeConnection: closes a fallback connection on a restore.
  ///   - status: receives each fixed status line.
  package init(
    policy: Policy, now: @escaping @Sendable () -> Duration,
    sleepUntil: @escaping @Sendable (Duration) async -> Void,
    makeListener: @escaping @Sendable (ServerListenerRequest<Handle>) -> Listener,
    closeConnection: @escaping @Sendable (Listener.Connection) async -> Void,
    status: @escaping @Sendable (ServerInterfaceStatus) -> Void
  ) {
    self.policy = policy
    self.now = now
    self.sleepUntil = sleepUntil
    self.makeListener = makeListener
    self.closeConnection = closeConnection
    self.status = status
    (events, eventSink) = AsyncStream.makeStream(of: Event.self)
    (connections, output) = AsyncStream.makeStream(
      of: SupervisedConnection<Listener.Connection>.self,
      bufferingPolicy: .bufferingOldest(MacTLSServerListener.backlogLimit))
  }

  // MARK: Inputs (any thread)

  /// The path monitor's view of the chosen interface: its handle, or `nil` when it is
  /// absent, down or unsatisfied.
  package func pathChanged(_ handle: Handle?) {
    eventSink.yield(.path(handle, now()))
  }

  /// The connection `id` became the live session.
  package func liveSessionStarted(_ id: UInt64) { eventSink.yield(.live(id)) }

  /// The live session on connection `id` ended.
  package func liveSessionEnded(_ id: UInt64) { eventSink.yield(.liveEnded(id)) }

  /// The server is done with connection `id`; the supervisor forgets it.
  package func connectionFinished(_ id: UInt64) { eventSink.yield(.finished(id)) }

  /// Stops the listener and ends `run()`. Idempotent.
  package func stop() { eventSink.yield(.stop) }

  /// Returns once every input given before the call is handled, or at once after the end.
  package func settled() async {
    await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
      if lock.withLock({ finished }) {
        waiter.resume()
        return
      }
      if case .terminated = eventSink.yield(.barrier(waiter)) { waiter.resume() }
    }
  }

  // MARK: Event task

  /// Handles events until `stop()` (returns `nil`) or a fatal listener failure. Call once.
  package func run() async -> ServerListenerStop? {
    var iterator = events.makeAsyncIterator()
    var result: ServerListenerStop?
    loop: while let event = await iterator.next() {
      switch await process(event) {
      case .proceed: continue
      case .end(let stop):
        result = stop
        break loop
      }
    }
    lock.withLock { finished = true }
    eventSink.finish()
    timer?.task.cancel()
    timer = nil
    await stopRunning()
    output.finish()
    // Inputs that raced the end are released: barriers resume, late connections close.
    while let event = await iterator.next() {
      switch event {
      case .barrier(let waiter): waiter.resume()
      case .accepted(_, let connection): await closeConnection(connection)
      default: break
      }
    }
    return result
  }

  private func process(_ event: Event) async -> Outcome {
    switch event {
    case .path(let handle, let time):
      chosenHandle = handle
      return await apply { $0.pathChanged(chosenInterfaceAvailable: handle != nil, now: time) }
    case .started(let started, let failure):
      guard let current = running, current.generation == started else { return .proceed }
      guard let failure else {
        announceReady(current.role)
        return .proceed
      }
      return await listenerFailed(failure, at: now())
    case .ended(let ended, let failure, let time):
      guard running?.generation == ended else { return .proceed }
      return await listenerFailed(failure ?? .other, at: time)
    case .accepted(let acceptedBy, let connection):
      await accept(connection, from: acceptedBy)
      return .proceed
    case .deadline(let token):
      guard timer?.token == token else { return .proceed }
      timer = nil
      return await apply { [now] in $0.advance(to: now()) }
    case .live(let id):
      guard let role = roles[id] else { return .proceed }
      liveConnection = id
      policy.sessionBecameLive(acceptedBy: role)
      if role == .allInterfaces {
        status(
          policy.phase == .fallbackListening
            ? .clientConnectedDuringFallback : .liveSessionNotOnChosenInterface)
      }
      return .proceed
    case .liveEnded(let id):
      guard liveConnection == id else { return .proceed }
      liveConnection = nil
      policy.sessionEnded()
      // A flagged session is over: the state line returns to the current state.
      if roles[id] == .allInterfaces, let line = stateLine(policy.phase) { status(line) }
      return .proceed
    case .finished(let id):
      roles.removeValue(forKey: id)
      fallbackConnections.removeValue(forKey: id)
      if liveConnection == id {
        liveConnection = nil
        policy.sessionEnded()
      }
      return .proceed
    case .barrier(let waiter):
      waiter.resume()
      return .proceed
    case .stop:
      return .end(nil)
    }
  }

  private func listenerFailed(_ failure: MacTLSServerListenerFailure, at time: Duration)
    async -> Outcome
  {
    await apply { $0.listenerFailed(addressInUse: failure == .addressInUse, now: time) }
  }

  /// Applies one policy call and makes the listener match it.
  private func apply(_ change: (inout Policy) -> Void) async -> Outcome {
    let before = policy.phase
    change(&policy)
    let after = policy.phase

    if running?.role != after.listener {
      await stopRunning()
      if before.listener == .allInterfaces, after.listener == .chosenInterface {
        await closeFallbackConnections()
      }
      if after.listener == .chosenInterface {
        chosenReadyLine = before == .awaitingPath ? .listening : .restored
      }
      if let role = after.listener, !start(role) {
        // Unreachable: `listening` follows only a path update that carried a handle.
        // Fail closed as an unexplained listener failure.
        return await listenerFailed(.other, at: now())
      }
    }
    if before != after, let line = notListeningLine(after) { status(line) }
    schedule()
    if case .stopped(let stop) = after { return .end(stop) }
    return .proceed
  }

  /// Starts the listener for `role`; false when the chosen interface has no handle.
  private func start(_ role: ServerListenerRole) -> Bool {
    let request: ServerListenerRequest<Handle>
    switch role {
    case .chosenInterface:
      guard let chosenHandle else { return false }
      request = .chosenInterface(chosenHandle)
    case .allInterfaces:
      request = .allInterfaces
    }
    generation += 1
    let current = generation
    let listener = makeListener(request)
    running = Running(generation: current, role: role, listener: listener)
    let sink = eventSink
    let now = now
    Task {
      for await connection in listener.connections {
        sink.yield(.accepted(generation: current, connection))
      }
      sink.yield(.ended(generation: current, failure: listener.failure, now()))
    }
    Task {
      do throws(CoreError) {
        try await listener.start()
        sink.yield(.started(generation: current, failure: nil))
      } catch {
        sink.yield(.started(generation: current, failure: listener.failure ?? .other))
      }
    }
    return true
  }

  /// Stops the running listener and waits until its port is free.
  private func stopRunning() async {
    guard let current = running else { return }
    running = nil
    current.listener.stop()
    await current.listener.stopped()
  }

  private func announceReady(_ role: ServerListenerRole) {
    switch role {
    case .chosenInterface:
      status(chosenReadyLine)
      if liveConnection.flatMap({ roles[$0] }) == .allInterfaces {
        status(.liveSessionNotOnChosenInterface)
      }
    case .allInterfaces:
      status(.fallbackListening)
    }
  }

  private func accept(_ connection: Listener.Connection, from acceptedBy: UInt64) async {
    guard let current = running, current.generation == acceptedBy else {
      // Accepted by a listener that has been stopped since.
      await closeConnection(connection)
      return
    }
    connectionSerial += 1
    let id = connectionSerial
    roles[id] = current.role
    if current.role == .allInterfaces { fallbackConnections[id] = connection }
    let tagged = SupervisedConnection(id: id, acceptedBy: current.role, connection: connection)
    switch output.yield(tagged) {
    case .enqueued:
      break
    case .dropped, .terminated:
      roles.removeValue(forKey: id)
      fallbackConnections.removeValue(forKey: id)
      await closeConnection(connection)
    @unknown default:
      roles.removeValue(forKey: id)
      fallbackConnections.removeValue(forKey: id)
      await closeConnection(connection)
    }
  }

  /// The restore: every fallback connection that is not the live session is closed.
  private func closeFallbackConnections() async {
    let closing = fallbackConnections.filter { $0.key != liveConnection }
    for (id, connection) in closing.sorted(by: { $0.key < $1.key }) {
      fallbackConnections.removeValue(forKey: id)
      await closeConnection(connection)
    }
  }

  private func schedule() {
    guard let deadline = policy.nextDeadline else {
      timer?.task.cancel()
      timer = nil
      return
    }
    timerSerial += 1
    let token = timerSerial
    timer?.task.cancel()
    let (sink, sleepUntil) = (eventSink, sleepUntil)
    timer = (
      token,
      Task {
        await sleepUntil(deadline)
        guard !Task.isCancelled else { return }
        sink.yield(.deadline(token))
      }
    )
  }

  private func notListeningLine(_ phase: ServerListenerPhase) -> ServerInterfaceStatus? {
    switch phase {
    case .strictWaiting: .strictNotListening
    case .waitingBeforeFallback: .waitingBeforeFallback
    case .awaitingPath, .listening, .classifyingListenerFailure, .fallbackListening, .stopped:
      nil
    }
  }

  private func stateLine(_ phase: ServerListenerPhase) -> ServerInterfaceStatus? {
    switch phase {
    case .listening: .listening
    case .fallbackListening: .fallbackListening
    case .strictWaiting: .strictNotListening
    case .waitingBeforeFallback: .waitingBeforeFallback
    case .awaitingPath, .classifyingListenerFailure, .stopped: nil
    }
  }
}

/// Watches the path monitor for one interface name and reports its handle, or `nil` when
/// it is absent, down or unsatisfied. One `NWPathMonitor` per interface type, as in the
/// catalog (M4-NETIF-003); the first report waits for every monitor's first update.
/// Nothing here logs; the name never leaves this type.
package final class MacInterfacePathMonitor: @unchecked Sendable {
  private static let monitoredTypes: [NWInterface.InterfaceType] = [
    .wifi, .wiredEthernet, .cellular, .loopback, .other,
  ]

  /// The chosen interface's handle on every change; never the same value twice in a row.
  package let updates: AsyncStream<NWInterface?>

  private let name: String
  private let continuation: AsyncStream<NWInterface?>.Continuation
  private let queue = DispatchQueue(label: "MacPlatform.MacInterfacePathMonitor")
  private let monitors: [NWPathMonitor]
  private let lock = NSLock()
  private var latest: [Int: [NWInterface]] = [:]
  private var reported: NWInterface??

  package init(name: String) {
    self.name = name
    (updates, continuation) = AsyncStream.makeStream(
      of: NWInterface?.self, bufferingPolicy: .bufferingNewest(1))
    monitors = Self.monitoredTypes.map { NWPathMonitor(requiredInterfaceType: $0) }
  }

  package func start() {
    for (index, monitor) in monitors.enumerated() {
      monitor.pathUpdateHandler = { [weak self] path in
        self?.update(index, path.status == .unsatisfied ? [] : path.availableInterfaces)
      }
      monitor.start(queue: queue)
    }
  }

  package func cancel() {
    for monitor in monitors { monitor.cancel() }
    continuation.finish()
  }

  private func update(_ index: Int, _ interfaces: [NWInterface]) {
    let next: NWInterface?? = lock.withLock {
      latest[index] = interfaces
      guard latest.count == monitors.count else { return nil }
      let found = monitors.indices.lazy.compactMap { [latest, name] in
        latest[$0]?.first { $0.name == name }
      }.first
      if let reported, reported == found { return nil }
      reported = .some(found)
      return .some(found)
    }
    if let next { continuation.yield(next) }
  }
}
