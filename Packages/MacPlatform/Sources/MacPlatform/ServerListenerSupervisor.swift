// Listener supervisor for a server with a chosen interface (M4-NETIF-004, ADR M4-NETIF-001
// "Server semantics"). It owns the one listener the policy names, swaps it, feeds every
// accepted connection into the server's accept loop tagged with the listener that accepted
// it, and whenever the all-interfaces listener stops it closes every connection that
// listener accepted, except the live session.
//
// The decisions are the policy's: KVMCore's `ServerInterfacePolicy` (M4-NETIF-002), which
// the app adapts to `ServerListenerPolicy`. MacPlatform is a separate package and cannot
// see KVMCore's `package` declarations, hence the protocol. Strict is the default; a
// fallback comes only from path evidence after the hysteresis; a port in use is fatal; any
// other listener failure waits the grace period for path evidence and is fatal without it.
//
// "Absent" is evidence only when the kernel confirms it (security review F1 of PR #397):
// the path monitor misses an up interface that has no default route, and reports
// `.unsatisfied` when only the gateway is lost. When the path monitor offers no handle and
// the kernel does not confirm the absence (it reports the interface up, or could not be
// read), the evidence is unconfirmed: it never starts or continues the hysteresis, and it
// ends a running hysteresis or fallback.
//
// "Present" has a second source (#399): when no path monitor offers the interface, the
// kernel shows it up with a usable address and the handle is built from that address
// (`MacInterfacePresence`). Presence only narrows; it never widens exposure.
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

  /// The server's exit status: every fatal listener failure is 69 (`EX_UNAVAILABLE`), as
  /// when the automatic listener cannot bind, so the launcher can tell it from a stop.
  package var exitStatus: Int32 { 69 }

  /// The fixed reason line.
  package var reason: String {
    switch self {
    case .addressInUse: "could not listen: the port is in use"
    case .listenerFailed: "could not listen: the listener failed"
    }
  }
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
  /// A new policy in `awaitingPath`.
  init(fallbackAllowed: Bool, now: Duration)
  var fallbackAllowed: Bool { get }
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
  /// Opted in, but the absence is unconfirmed (the kernel reports the interface up, or
  /// could not be read): not listening, and no fallback is pending.
  case unconfirmedNotListening = "the chosen interface is unavailable; not listening"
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
    case path(Handle?, kernelConfirmsAbsence: Bool, Duration)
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
  /// True once the not-listening line for unconfirmed evidence was shown in this
  /// `awaitingPath` stretch.
  private var unconfirmedAnnounced = false
  /// True once the policy left its first `awaitingPath`; a later `awaitingPath` (after an
  /// unconfirmed report ended a fallback) makes the next chosen listener a restore.
  private var leftFirstAwaitingPath = false

  /// - Parameters:
  ///   - policy: made with the time `now` reads, before the first path update.
  ///   - now: monotonic readings (`InterfacePolicyTimeSource` in the app).
  ///   - sleepUntil: returns once `now` reads at least the given deadline, or on
  ///     cancellation. An absolute deadline, so a reading taken before the sleep cannot
  ///     drift it.
  ///   - makeListener: one new, not yet started listener per request.
  ///   - closeConnection: closes a fallback connection when the fallback listener stops.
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

  /// The evidence about the chosen interface: its handle (the path monitor's, else the
  /// kernel's, `MacInterfacePresence`, #399; `nil` when neither shows it present) and whether the kernel confirms the interface absent
  /// (`MacKernelInterfaceState.confirmsAbsence`). A handle means available; no handle is
  /// absence only when the kernel confirms it.
  package func pathChanged(_ handle: Handle?, kernelConfirmsAbsence: Bool) {
    eventSink.yield(.path(handle, kernelConfirmsAbsence: kernelConfirmsAbsence, now()))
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
    case .path(let handle, let kernelConfirmsAbsence, let time):
      chosenHandle = handle
      if handle != nil {
        return await apply { $0.pathChanged(chosenInterfaceAvailable: true, now: time) }
      }
      if kernelConfirmsAbsence {
        return await apply { $0.pathChanged(chosenInterfaceAvailable: false, now: time) }
      }
      return await unconfirmedAbsence(at: time)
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

  /// The path monitor offers no handle and the kernel does not confirm the absence (it
  /// reports the interface up, or could not be read). A running
  /// hysteresis or fallback ends (a fresh policy, keeping the live session's flag); every
  /// other state is unchanged. Not listening is announced once.
  private func unconfirmedAbsence(at time: Duration) async -> Outcome {
    let outcome: Outcome
    switch policy.phase {
    case .waitingBeforeFallback, .fallbackListening:
      let liveRole = liveConnection.flatMap { roles[$0] }
      outcome = await apply { policy in
        policy = Policy(fallbackAllowed: policy.fallbackAllowed, now: time)
        if let liveRole { policy.sessionBecameLive(acceptedBy: liveRole) }
      }
    case .awaitingPath, .listening, .strictWaiting, .classifyingListenerFailure, .stopped:
      outcome = .proceed
    }
    if policy.phase == .awaitingPath, !unconfirmedAnnounced {
      unconfirmedAnnounced = true
      // No hysteresis runs, so the opted-in line is not "waiting before fallback".
      status(policy.fallbackAllowed ? .unconfirmedNotListening : .strictNotListening)
    }
    return outcome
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

    defer { if after != .awaitingPath { leftFirstAwaitingPath = true } }
    if after != .awaitingPath { unconfirmedAnnounced = false }
    if running?.role != after.listener {
      await stopRunning()
      if after.listener == .chosenInterface {
        chosenReadyLine =
          before == .awaitingPath && !leftFirstAwaitingPath ? .listening : .restored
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

  /// Stops the running listener and waits until its port is free. When it is the
  /// all-interfaces listener, every connection it accepted is closed, except the live
  /// session (security review F4 of PR #397).
  private func stopRunning() async {
    guard let current = running else { return }
    running = nil
    current.listener.stop()
    await current.listener.stopped()
    if current.role == .allInterfaces { await closeFallbackConnections() }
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

  /// Every fallback connection that is not the live session is closed.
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

/// The kernel's view of an interface name.
///
/// Only two readings confirm an absence: `if_nametoindex` does not find the name
/// (`missing`), or `SIOCGIFFLAGS` succeeds and lacks `IFF_UP` or `IFF_RUNNING` (`down`).
/// Every other failure (no socket, for example under `EMFILE`; a failed `ioctl`) is
/// `unknown`, which does NOT confirm an absence: treating a failure as "down" would
/// confirm it and could let an attacker who exhausts descriptors force a fallback
/// (security re-review R1 of PR #397). `unknown` therefore takes the unconfirmed path, with
/// no hysteresis.
package enum MacKernelInterfaceState: Equatable, Sendable {
  case missing
  case down
  case up
  case unknown

  /// True only for `missing` and `down`.
  package var confirmsAbsence: Bool {
    switch self {
    case .missing, .down: true
    case .up, .unknown: false
    }
  }

  /// `_IOWR('i', 17, struct ifreq)`.
  private static let getFlagsRequest: UInt = 0xC020_6911

  /// The system calls behind `read`, replaceable in tests.
  struct System: Sendable {
    var nameToIndex: @Sendable (String) -> UInt32
    var openSocket: @Sendable () -> Int32
    /// `ioctl(SIOCGIFFLAGS)`: 0 on success, with the flags written into the request.
    var getFlags: @Sendable (Int32, inout ifreq) -> Int32
    var closeSocket: @Sendable (Int32) -> Void

    static let live = System(
      nameToIndex: { if_nametoindex($0) },
      openSocket: { socket(AF_INET, SOCK_DGRAM, 0) },
      getFlags: { descriptor, request in
        ioctl(descriptor, MacKernelInterfaceState.getFlagsRequest, &request)
      },
      closeSocket: { _ = close($0) })
  }

  package static func read(_ name: String) -> MacKernelInterfaceState {
    read(name, system: .live)
  }

  static func read(_ name: String, system: System) -> MacKernelInterfaceState {
    guard system.nameToIndex(name) != 0 else { return .missing }
    var request = ifreq()
    let bytes = Array(name.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: request.ifr_name) else { return .unknown }
    let socketDescriptor = system.openSocket()
    guard socketDescriptor >= 0 else { return .unknown }
    defer { system.closeSocket(socketDescriptor) }
    withUnsafeMutableBytes(of: &request.ifr_name) { buffer in
      for (index, byte) in bytes.enumerated() { buffer[index] = byte }
    }
    guard system.getFlags(socketDescriptor, &request) == 0 else { return .unknown }
    let flags = Int32(request.ifr_ifru.ifru_flags)
    let required = Int32(IFF_UP | IFF_RUNNING)
    return flags & required == required ? .up : .down
  }
}

/// Where the chosen interface's handle comes from (#399, ADR M4-NETIF-001 "Server
/// semantics").
///
/// The path monitor never offers an up interface that has no default route, such as a
/// direct cable with a manual address. For that case the kernel is the presence source: the
/// interface is up and running (`SIOCGIFFLAGS`), its media is not reported inactive
/// (`SIOCGIFMEDIA`), and it has an address outside the link-local ranges. The handle is then
/// the `NWInterface` that Network resolves from the name alone (`0.0.0.0%<name>`: Network
/// resolves the scope by name, so no address text is built), accepted only when it carries
/// exactly that name.
///
/// Presence only ever narrows: a handle starts or restores the listener scoped to the chosen
/// interface. Absence, the only evidence that can widen, is unchanged: no handle, and the
/// kernel confirms it (`MacKernelInterfaceState.confirmsAbsence`).
package enum MacInterfacePresence {
  /// The evidence `MacInterfacePathMonitor` reports. The handle is the path monitor's when it
  /// offers one; otherwise the kernel's, only when the kernel reads `up`, the media is not
  /// reported inactive (`nil`, no media status, does not block) and the interface has a
  /// usable address. `resolveByName` is not called otherwise. Absence is confirmed only by
  /// the kernel reading, whatever the handle.
  package static func evidence<Handle>(
    pathHandle: Handle?, kernel: MacKernelInterfaceState, linkActive: Bool?,
    hasUsableAddress: Bool, resolveByName: () -> Handle?
  ) -> (handle: Handle?, kernelConfirmsAbsence: Bool) {
    let handle: Handle?
    if let pathHandle {
      handle = pathHandle
    } else if kernel == .up, linkActive != false, hasUsableAddress {
      handle = resolveByName()
    } else {
      handle = nil
    }
    return (handle, kernel.confirmsAbsence)
  }

  /// True when the records of `name` include an IPv4 address outside `169.254.0.0/16` or an
  /// IPv6 address outside `fe80::/10` (link-local addresses alone are not reachable by a
  /// client, owner decision O1).
  package static func hasUsableAddress(name: String, records: [MacInterfaceAddressRecord])
    -> Bool
  {
    records.contains { $0.name == name && ($0.family == .ipv4 || $0.family == .ipv6) }
  }

  /// The handle Network resolves for `name`, or `nil` unless it carries exactly `name`.
  static func resolve(name: String) -> NWInterface? {
    let interface = IPv4Address("0.0.0.0%" + name)?.interface
    return interface?.name == name ? interface : nil
  }
}

/// What the supervisor needs to know about the chosen interface.
package struct MacInterfaceEvidence: Equatable, Sendable {
  /// The interface's handle (`MacInterfacePresence.evidence`): the path monitor's, else the
  /// kernel's (#399); `nil` when neither shows the interface present.
  package let handle: NWInterface?
  /// `MacKernelInterfaceState.read(name).confirmsAbsence`.
  package let kernelConfirmsAbsence: Bool
}

/// Watches the path monitors and the kernel for one interface name. One `NWPathMonitor`
/// per interface type, as in the catalog (M4-NETIF-003); the first report waits for every
/// monitor's first update. The kernel state is read on every path update and, from a
/// timer, every second whatever the path monitors report, because they may never update
/// again; an unchanged reading is not reported. When no monitor offers the interface, the
/// kernel's handle stands in (`MacInterfacePresence`, #399). Nothing here logs; the name never leaves
/// this type.
package final class MacInterfacePathMonitor: @unchecked Sendable {
  private static let monitoredTypes: [NWInterface.InterfaceType] = [
    .wifi, .wiredEthernet, .cellular, .loopback, .other,
  ]
  private static let kernelPollInterval = DispatchTimeInterval.seconds(1)

  /// The evidence on every change; never the same value twice in a row.
  package let updates: AsyncStream<MacInterfaceEvidence>

  private let name: String
  private let continuation: AsyncStream<MacInterfaceEvidence>.Continuation
  private let queue = DispatchQueue(label: "MacPlatform.MacInterfacePathMonitor")
  private let monitors: [NWPathMonitor]
  private let timer: DispatchSourceTimer
  private let lock = NSLock()
  private var latest: [Int: [NWInterface]] = [:]
  private var reported: MacInterfaceEvidence?

  package init(name: String) {
    self.name = name
    (updates, continuation) = AsyncStream.makeStream(
      of: MacInterfaceEvidence.self, bufferingPolicy: .bufferingNewest(1))
    monitors = Self.monitoredTypes.map { NWPathMonitor(requiredInterfaceType: $0) }
    timer = DispatchSource.makeTimerSource(queue: queue)
  }

  package func start() {
    for (index, monitor) in monitors.enumerated() {
      monitor.pathUpdateHandler = { [weak self] path in
        self?.update(index, path.status == .unsatisfied ? [] : path.availableInterfaces)
      }
      monitor.start(queue: queue)
    }
    timer.setEventHandler { [weak self] in self?.update(nil, []) }
    timer.schedule(deadline: .now() + Self.kernelPollInterval, repeating: Self.kernelPollInterval)
    timer.resume()
  }

  package func cancel() {
    for monitor in monitors { monitor.cancel() }
    timer.cancel()
    continuation.finish()
  }

  /// `index` is the monitor that delivered `interfaces`; `nil` for a kernel poll.
  private func update(_ index: Int?, _ interfaces: [NWInterface]) {
    let kernel = MacKernelInterfaceState.read(name)
    let linkActive = kernel == .up ? MacSystemNetworkInterfaceProbe.liveLinkActive(name) : nil
    // Read outside the lock; used only when no path monitor offers the interface (#399).
    let records = (try? MacSystemNetworkInterfaceProbe().addressRecords()) ?? []
    let hasUsableAddress = MacInterfacePresence.hasUsableAddress(name: name, records: records)
    let next: MacInterfaceEvidence? = lock.withLock {
      if let index { latest[index] = interfaces }
      guard latest.count == monitors.count else { return nil }
      let pathHandle = monitors.indices.lazy.compactMap { [latest, name] in
        latest[$0]?.first { $0.name == name }
      }.first
      let (handle, kernelConfirmsAbsence) = MacInterfacePresence.evidence(
        pathHandle: pathHandle, kernel: kernel, linkActive: linkActive,
        hasUsableAddress: hasUsableAddress,
        resolveByName: { [name] in MacInterfacePresence.resolve(name: name) })
      let evidence = MacInterfaceEvidence(
        handle: handle, kernelConfirmsAbsence: kernelConfirmsAbsence)
      if reported == evidence { return nil }
      reported = evidence
      return evidence
    }
    if let next { continuation.yield(next) }
  }
}
