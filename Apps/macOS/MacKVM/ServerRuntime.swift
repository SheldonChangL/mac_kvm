import BarrierCompatibility
import CoreGraphics
import Foundation
import KVMContracts
import KVMCore
import MacPlatform

/// KVMCore's server interface policy (M4-NETIF-002) as the supervisor's policy. A
/// one-to-one mapping: every call and every state passes through unchanged.
struct ServerPolicyAdapter: ServerListenerPolicy {
  private var policy: ServerInterfacePolicy

  init(_ policy: ServerInterfacePolicy) { self.policy = policy }

  var phase: ServerListenerPhase {
    switch policy.state {
    case .awaitingPath: .awaitingPath
    case .listening: .listening
    case .strictWaiting: .strictWaiting
    case .waitingBeforeFallback: .waitingBeforeFallback
    case .classifyingListenerFailure: .classifyingListenerFailure
    case .fallbackListening: .fallbackListening
    case .stopped(.addressInUse): .stopped(.addressInUse)
    case .stopped(.listenerFailed): .stopped(.listenerFailed)
    }
  }

  var nextDeadline: Duration? { policy.nextDeadline }

  mutating func advance(to now: Duration) { policy.advance(to: now) }

  mutating func pathChanged(chosenInterfaceAvailable: Bool, now: Duration) {
    policy.pathChanged(chosenInterfaceAvailable: chosenInterfaceAvailable, now: now)
  }

  mutating func listenerFailed(addressInUse: Bool, now: Duration) {
    policy.listenerFailed(addressInUse: addressInUse, now: now)
  }

  mutating func sessionBecameLive(acceptedBy listener: ServerListenerRole) {
    switch listener {
    case .chosenInterface: policy.liveSessionStarted(acceptedBy: .chosenInterface)
    case .allInterfaces: policy.liveSessionStarted(acceptedBy: .allInterfaces)
    }
  }

  mutating func sessionEnded() { policy.liveSessionEnded() }
}

typealias InterfaceSupervisor = MacServerListenerSupervisor<ServerPolicyAdapter>

/// Composes one server run: the TLS listener, the admission gate, the single
/// client session with its ordered outbox, the coordinator, and clipboard
/// sharing.
final class ServerRuntime: @unchecked Sendable {
  static let handshakeTimeout = Duration.seconds(5)
  static let connectTimeout = Duration.seconds(5)
  static let outboxCapacity = 1024
  static let tickInterval = Duration.milliseconds(20)
  /// How long a shutdown waits for queued releases and the leave to go out.
  static let flushTimeout = Duration.milliseconds(500)

  let configuration: ServerConfiguration
  let localScreen = ScreenID()
  let clientScreen = ScreenID()
  let desktop: CGRect
  let clients = ClientSlot()
  let effects: MacServerEffects
  let coordinator: ServerCoordinator
  private let clipboard: any ClipboardSync
  private let identity: MacServerIdentity
  /// The single listener of an automatic run (no `--interface=`).
  private let listener: MacTLSServerListener?
  /// The listener supervisor of a run with `--interface=<name>` (M4-NETIF-004).
  private let supervisor: InterfaceSupervisor?
  private let pathMonitor: MacInterfacePathMonitor?
  private let gate: BarrierListenerTransport
  private let lock = NSLock()
  private var tasks: [Task<Void, Never>] = []
  private var stopping = false
  private var onFailure: (@Sendable (String, Int32) -> Void)?

  /// Builds the runtime; `nil` with a reported reason when the configuration
  /// or the desktop geometry is unusable.
  init?(
    configuration: ServerConfiguration, identity: MacServerIdentity, desktop: CGRect,
    suppressor: LocalEventSuppressor?, cursor: CursorRestorer?,
    clipboard: any ClipboardSync, inputCapturable: @escaping @Sendable () -> Bool
  ) {
    self.configuration = configuration
    self.identity = identity
    self.desktop = desktop
    self.clipboard = clipboard
    effects = MacServerEffects(
      desktop: desktop, edge: configuration.edge, suppressor: suppressor, cursor: cursor,
      clients: clients)
    guard
      let edgeDetection = EdgeDetector.Configuration(
        activationDelay: .milliseconds(50), cornerDeadZone: 20),
      let coordinatorConfiguration = ServerCoordinatorConfiguration(
        localScreen: localScreen,
        localSize: EdgeDetector.ScreenSize(width: desktop.width, height: desktop.height),
        links: [ScreenLink(from: localScreen, edge: configuration.edge, to: clientScreen)],
        edgeDetection: edgeDetection, entryInset: 1, reentryInset: 2),
      let coordinator = ServerCoordinator(
        configuration: coordinatorConfiguration, effects: effects,
        canForward: BarrierServerProtocolSession.canSend, inputCapturable: inputCapturable),
      let policy = try? BarrierListenerPolicy(
        maximumConcurrentConnections: 2, connectTimeout: Self.connectTimeout)
    else {
      report("unusable configuration or desktop geometry")
      return nil
    }
    self.coordinator = coordinator
    switch configuration.interface {
    case .automatic:
      listener = MacTLSServerListener(
        port: configuration.port, scope: configuration.scope, identity: identity)
      supervisor = nil
      pathMonitor = nil
    case .named(let name, let allowFallback):
      listener = nil
      let time = InterfacePolicyTimeSource.continuous()
      let port = configuration.port
      // Built before the first path update, so no hysteresis starts on non-evidence.
      supervisor = InterfaceSupervisor(
        policy: ServerPolicyAdapter(
          ServerInterfacePolicy(fallbackAllowed: allowFallback, now: time.now())),
        now: time.now,
        sleepUntil: { deadline in
          // `ContinuousClock` readings, as `time.now` takes them.
          while !Task.isCancelled, case let delay = deadline - time.now(), delay > .zero {
            try? await ContinuousKVMClock().sleep(for: delay)
          }
        },
        makeListener: { request in
          switch request {
          case .chosenInterface(let interface):
            MacTLSServerListener(port: port, scope: .interface(interface), identity: identity)
          case .allInterfaces:
            MacTLSServerListener(port: port, scope: .anyInterface, identity: identity)
          }
        },
        closeConnection: { await $0.disconnect() },
        status: { report($0.rawValue) })
      pathMonitor = MacInterfacePathMonitor(name: name)
    }
    gate = BarrierListenerTransport(policy: policy, clock: ContinuousKVMClock())
    effects.onEnterTimeout { [weak coordinator] screen in coordinator?.enterTimedOut(screen) }
  }

  /// Called once if the server cannot go on, with the reason and the exit status.
  func onFailure(_ handler: @escaping @Sendable (String, Int32) -> Void) {
    lock.withLock { onFailure = handler }
  }

  /// Starts listening and the background tasks. With a chosen interface the supervisor
  /// listens once the path monitor reports the interface, so this returns at once.
  func start() async throws(CoreError) {
    guard let supervisor, let pathMonitor else {
      try await startAutomatic()
      return
    }
    report("the client is beyond the \(configuration.edge.rawValue) edge")
    let accept = Task { [self] in
      for await accepted in supervisor.connections {
        Task { await self.serve(accepted.connection, supervised: accepted.id) }
      }
    }
    let paths = Task {
      for await interface in pathMonitor.updates { supervisor.pathChanged(interface) }
    }
    let run = Task { [self] in
      let stop = await supervisor.run()
      pathMonitor.cancel()
      let (stopping, failure) = lock.withLock { (self.stopping, self.onFailure) }
      guard !stopping else { return }
      switch stop {
      // A port in use stays fatal, with the status of a first listener that cannot bind.
      case .addressInUse: failure?("could not listen: the port is in use", 69)
      case .listenerFailed, nil: failure?("the listener stopped", 0)
      }
    }
    lock.withLock { tasks = [accept, paths, run, makeTicker()] }
    pathMonitor.start()
  }

  private func startAutomatic() async throws(CoreError) {
    guard let listener else { return }
    try await listener.start()
    report(
      "listening" + (configuration.scope == .loopback ? " on loopback only" : "")
        + "; the client is beyond the \(configuration.edge.rawValue) edge")
    let accept = Task { [self] in
      for await transport in listener.connections {
        Task { await self.serve(transport, supervised: nil) }
      }
      let (stopping, failure) = lock.withLock { (self.stopping, self.onFailure) }
      if !stopping { failure?("the listener stopped", 0) }
    }
    lock.withLock { tasks = [accept, makeTicker()] }
  }

  private func makeTicker() -> Task<Void, Never> {
    Task { [coordinator] in
      while !Task.isCancelled {
        try? await Task.sleep(for: Self.tickInterval)
        coordinator.tick(at: uptime())
      }
    }
  }

  /// Returns input to local, sends what is queued for the client, then closes
  /// everything.
  func shutdown(_ trigger: InputLifecycleTrigger) async {
    lock.withLock { stopping = true }
    coordinator.dispatch(.lifecycle(trigger))
    if let outbox = clients.outbox {
      let deadline = ContinuousClock.now + Self.flushTimeout
      while outbox.count > 0, ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(10))
      }
      // The last dequeued write may still be in flight.
      try? await Task.sleep(for: .milliseconds(100))
    }
    for task in lock.withLock({ tasks }) { task.cancel() }
    listener?.stop()
    supervisor?.stop()
    pathMonitor?.cancel()
    await clients.session?.close(reason: .applicationTermination)
    await gate.stop()
  }

  // MARK: Sessions

  /// `supervised` is the supervisor's id for the connection; `nil` in an automatic run.
  private func serve(_ transport: MacTLSTransport, supervised: UInt64?) async {
    defer { if let supervised { supervisor?.connectionFinished(supervised) } }
    let admission: BarrierListenerAdmission
    do {
      admission = try await gate.admit(transport)
    } catch {
      report("connection refused before the handshake: \(error)")
      return
    }
    guard
      let protocolSession = BarrierServerProtocolSession(
        transport: transport, expectedScreenNames: [configuration.clientName],
        clock: ContinuousKVMClock(), handshakeTimeout: Self.handshakeTimeout),
      let outbox = CaptureQueue(capacity: Self.outboxCapacity)
    else {
      await transport.disconnect()
      await gate.release(admission)
      return
    }
    let session = ServerSession(
      id: SessionID(), screen: clientScreen, protocolSession: protocolSession)
    do {
      try await session.start()
    } catch {
      report("client handshake failed: \(error.code)")
      await gate.release(admission)
      return
    }
    guard let size = protocolSession.clientScreen,
      clients.claim(screen: clientScreen, session: session, outbox: outbox)
    else {
      report("a client is already connected; refusing another")
      await session.close(reason: .userRequested)
      await gate.release(admission)
      return
    }
    // Live: the handshake completed, the screen name passed and the slot is claimed.
    if let supervised { supervisor?.liveSessionStarted(supervised) }
    let sender = Task { await self.send(outbox, through: session) }
    guard coordinator.clientReady(clientScreen, width: size.width, height: size.height) else {
      report("the client reported an unusable screen size; disconnecting")
      await session.close(reason: .userRequested)
      outbox.close()
      clients.release(clientScreen)
      if let supervised { supervisor?.liveSessionEnded(supervised) }
      await sender.value
      await gate.release(admission)
      return
    }
    report("client ready (\(size.width)x\(size.height))")

    let reason = await session.monitorPeer { [clipboard, clientScreen] event in
      guard case .clipboard(let payload) = event else { return }
      if clipboard.inbound(payload, from: clientScreen) {
        report("clipboard received from the client")
      }
    }
    outbox.close()
    clients.release(clientScreen)
    if let supervised { supervisor?.liveSessionEnded(supervised) }
    coordinator.clientGone(clientScreen)
    await sender.value
    // After the sender: a late enter could otherwise record this client again.
    clipboard.forget(clientScreen)
    await gate.release(admission)
    report("client disconnected: \(Self.describe(reason))")
  }

  /// Writes the outbox to the session in order and reports the outcomes.
  private func send(_ outbox: CaptureQueue, through session: ServerSession) async {
    while true {
      let next: KVMEvent?
      do {
        next = try await outbox.next()
      } catch {
        // Overflow: the coordinator has already failed open and the producer
        // resets the queue before it queues the releases and the leave.
        await Task.yield()
        continue
      }
      guard let event = next else { return }
      switch event {
      case .enterScreen(_, let position):
        do {
          try await session.enter(at: position)
          coordinator.enterCompleted(clientScreen, success: true)
        } catch {
          coordinator.enterCompleted(clientScreen, success: false)
          continue
        }
        // Like Barrier, the clipboard follows the enter when it changed.
        guard let payload = clipboard.outbound(to: clientScreen) else { continue }
        do {
          try await session.forward(.clipboard(payload))
          report("clipboard sent to the client")
        } catch {
          coordinator.deliveryFailed(clientScreen)
        }
      case .leaveScreen:
        try? await session.leave()
        coordinator.leaveCompleted(clientScreen)
      default:
        do {
          try await session.forward(event)
        } catch {
          coordinator.deliveryFailed(clientScreen)
        }
      }
    }
  }

  private static func describe(_ reason: DisconnectReason) -> String {
    switch reason {
    case .userRequested: "closed by the server"
    case .transportClosed: "connection closed"
    case .cancellation(let why): "cancelled (\(why))"
    case .failure(let error): "failed (\(error.code))"
    case .applicationTermination: "server quitting"
    }
  }
}
