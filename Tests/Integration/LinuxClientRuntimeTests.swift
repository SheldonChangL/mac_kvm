#if os(Linux)
  import BarrierCompatibility
  import CX11
  import Crypto
  import Foundation
  import Glibc
  import KVMContracts
  import KVMCore
  import LinuxPlatform
  @testable import MacKVMClient
  import NIOCore
  import NIOPosix
  import NIOSSL
  import NIOTLS
  import Testing

  // M4-020-FOLLOWUP-001: the Linux client app. The parser matrix and exit codes; the composition
  // root against an in-process first-party Barrier server (`BarrierServerProtocolSession` under
  // `ServerSession`) over an in-memory duplex stream, with fake backends; the trust flow; the
  // h.3/h.5/h.8 obligations; and the systemd unit's structure. Every wait is cancellation-aware
  // and every suite has a time limit, so a broken build fails instead of hanging.

  // MARK: - Test doubles

  /// Waits for a condition over a growing record.
  private final class Recorder<Entry: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [Entry] = []
    private var waiters:
      [(id: Int, check: ([Entry]) -> Bool, done: CheckedContinuation<Void, Never>)] =
        []
    private var nextID = 0

    func append(_ entry: Entry) {
      let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
        entries.append(entry)
        let ready = waiters.filter { $0.check(entries) }
        waiters.removeAll { $0.check(entries) }
        return ready.map(\.done)
      }
      for waiter in ready { waiter.resume() }
    }

    var all: [Entry] { lock.withLock { entries } }

    /// Completes once `check` holds, or when the waiting task is cancelled (the time limit).
    func wait(until check: @escaping ([Entry]) -> Bool) async {
      let id = lock.withLock { () -> Int in
        nextID += 1
        return nextID
      }
      await withTaskCancellationHandler {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
          let now = lock.withLock { () -> Bool in
            if check(entries) || Task.isCancelled { return true }
            waiters.append((id, check, continuation))
            return false
          }
          if now { continuation.resume() }
        }
      } onCancel: {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
          guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
          return waiters.remove(at: index).done
        }
        waiter?.resume()
      }
    }
  }

  private enum InjectorEntry: Equatable, Sendable {
    case inject(KVMEvent)
    case release(KVMEvent)
    case sweep(held: Int)
    case close
  }

  /// An injector that records every call and tracks what it holds, as the X11 one does.
  private final class FakeInjector: ClientInjector, @unchecked Sendable {
    let log = Recorder<InjectorEntry>()
    private let lock = NSLock()
    private var heldKeys: Set<String> = []
    private var heldButtons: Set<String> = []
    private var failNext: CoreError?

    func failNextInjection(with error: CoreError) { lock.withLock { failNext = error } }

    /// When set, the next injection runs this hook and then blocks its thread for good, as a
    /// drain worker parked in Xlib's I/O error handler does.
    private var parkHook: (@Sendable () -> Void)?
    func parkNextInjection(after hook: @escaping @Sendable () -> Void) {
      lock.withLock { parkHook = hook }
    }

    var heldCount: Int { lock.withLock { heldKeys.count + heldButtons.count } }

    private func track(_ event: KVMEvent) {
      lock.withLock {
        switch event {
        case .key(let key, let phase, _):
          if phase == .down {
            heldKeys.insert("\(key)")
          } else if phase == .up {
            heldKeys.remove("\(key)")
          }
        case .mouseButton(let button, let phase):
          if phase == .down {
            heldButtons.insert("\(button)")
          } else {
            heldButtons.remove("\(button)")
          }
        default:
          break
        }
      }
    }

    func inject(_ event: KVMEvent) -> CoreResult<InjectionOutcome> {
      if let hook = lock.withLock({ () -> (@Sendable () -> Void)? in
        defer { parkHook = nil }
        return parkHook
      }) {
        hook()
        DispatchSemaphore(value: 0).wait()
      }
      if let error = lock.withLock({ () -> CoreError? in
        defer { failNext = nil }
        return failNext
      }) {
        return .failure(error)
      }
      if case .key(_, .repeatKey, _) = event { return .success(.unsupported(.repeatNotInjected)) }
      track(event)
      log.append(.inject(event))
      return .success(.injected)
    }

    func flush() -> CoreResult<Void> { .success(()) }

    func releaseAllHeld() -> CoreResult<Void> {
      let held = lock.withLock { () -> Int in
        defer {
          heldKeys.removeAll()
          heldButtons.removeAll()
        }
        return heldKeys.count + heldButtons.count
      }
      log.append(.sweep(held: held))
      return .success(())
    }

    func release(_ event: KVMEvent) throws(CoreError) {
      track(event)
      log.append(.release(event))
    }

    func releaseRemaining() throws(CoreError) {
      _ = releaseAllHeld()
    }

    func close() -> CoreResult<Void> {
      _ = releaseAllHeld()
      log.append(.close)
      return .success(())
    }
  }

  private let testGeometry = PlatformScreenGeometry(
    originX: 0, originY: 0, width: 1600, height: 900, cursorX: 800, cursorY: 450)

  private final class FakeScreen: ScreenBackend, @unchecked Sendable {
    let changes: AsyncStream<PlatformScreenGeometry>
    let continuation: AsyncStream<PlatformScreenGeometry>.Continuation
    let stops = Recorder<Bool>()

    init() {
      (changes, continuation) = AsyncStream.makeStream()
    }

    func currentGeometry() -> CoreResult<PlatformScreenGeometry> { .success(testGeometry) }

    func stop() async {
      stops.append(true)
      continuation.finish()
    }
  }

  private final class FakeClipboard: ClipboardBackend, @unchecked Sendable {
    let ownerChanges: AsyncStream<Void>
    let continuation: AsyncStream<Void>.Continuation
    let writes = Recorder<String>()
    private let lock = NSLock()
    private var text: String?

    init() {
      (ownerChanges, continuation) = AsyncStream.makeStream()
    }

    func setLocalText(_ value: String) { lock.withLock { text = value } }

    func readPlainText(limit: ClipboardByteLimit) async -> CoreResult<PlatformClipboardText?> {
      let value = lock.withLock { text }
      // The X11 backend's rule, so inbound and local hashes compare (M4-026-FOLLOWUP-001).
      return .success(
        value.map {
          PlatformClipboardText(text: $0, contentHash: LinuxX11ClipboardRules.contentHash(of: $0))
        })
    }

    func writePlainText(_ text: String, limit: ClipboardByteLimit) async -> CoreResult<Void> {
      writes.append(text)
      return .success(())
    }

    func stop() async { continuation.finish() }
  }

  private final class FakeLifecycle: ClientLifecycle, @unchecked Sendable {
    let signals: AsyncStream<LifecycleSignal>
    let continuation: AsyncStream<LifecycleSignal>.Continuation
    let polling = Recorder<Bool>()
    let stops = Recorder<Bool>()
    private let lock = NSLock()
    private var network = true

    init() {
      (signals, continuation) = AsyncStream.makeStream()
    }

    func start() {}
    var isNetworkAvailable: Bool { lock.withLock { network } }
    func setNetwork(_ value: Bool) { lock.withLock { network = value } }
    func setNetworkPolling(_ enabled: Bool) { polling.append(enabled) }

    func stop() {
      stops.append(true)
      continuation.finish()
    }
  }

  /// An in-memory trust store that counts writes.
  private final class FakeStore: SecureStorageBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [PeerKey: Data] = [:]
    private var writeCount = 0
    var unavailable = false

    init(_ records: [PeerKey: Data] = [:]) {
      self.records = records
    }

    var writes: Int { lock.withLock { writeCount } }
    func stored(_ peer: PeerKey) -> Data? { lock.withLock { records[peer] } }

    private static let failure = CoreError(
      code: .security(.secureStorageUnavailable), severity: .error,
      retryDisposition: .userActionRequired, cleanupDisposition: .notRequired)

    func loadTrustedFingerprint(for peer: PeerKey) async -> CoreResult<Data?> {
      lock.withLock { unavailable ? .failure(Self.failure) : .success(records[peer]) }
    }

    func insertTrustedFingerprintIfAbsent(_ fingerprint: Data, for peer: PeerKey) async
      -> CoreResult<TrustInsertOutcome>
    {
      lock.withLock {
        if unavailable { return .failure(Self.failure) }
        if let stored = records[peer] { return .success(.existing(storedFingerprint: stored)) }
        writeCount += 1
        records[peer] = fingerprint
        return .success(.inserted)
      }
    }

    func removeTrustedFingerprint(for peer: PeerKey) async -> CoreResult<Void> {
      lock.withLock {
        if unavailable { return .failure(Self.failure) }
        writeCount += 1
        records[peer] = nil
        return .success(())
      }
    }
  }

  /// One end of an in-memory duplex byte stream; closing either end closes both directions.
  private final class LoopbackEnd: Transport, @unchecked Sendable {
    let incomingBytes: AsyncThrowingStream<Data, any Error>
    private let inbox: AsyncThrowingStream<Data, any Error>.Continuation
    private let outbox: AsyncThrowingStream<Data, any Error>.Continuation
    private let lock = NSLock()
    private var closed = false
    let disconnects = Recorder<Bool>()

    init(
      incoming: (
        AsyncThrowingStream<Data, any Error>, AsyncThrowingStream<Data, any Error>.Continuation
      ),
      outgoing: AsyncThrowingStream<Data, any Error>.Continuation
    ) {
      (incomingBytes, inbox) = incoming
      outbox = outgoing
    }

    func connect() async throws(CoreError) {}

    func send(_ data: Data) async throws(CoreError) {
      guard lock.withLock({ !closed }) else {
        throw CoreError(
          code: .transport(.disconnected), severity: .error, retryDisposition: .backoff,
          cleanupDisposition: .notRequired)
      }
      outbox.yield(data)
    }

    func disconnect() async {
      lock.withLock { closed = true }
      inbox.finish()
      outbox.finish()
      disconnects.append(true)
    }

    /// Ends this end's inbound stream with `code`, as a transport whose connection broke.
    func fail(_ code: CoreErrorCode) {
      inbox.finish(
        throwing: CoreError(
          code: code, severity: .error, retryDisposition: .backoff,
          cleanupDisposition: .notRequired))
    }
  }

  /// The client end with the TLS trust step in front: `connect()` asks the evaluator about the
  /// server's fingerprint and fails closed unless it accepts, as `LinuxTLSTransport` does.
  private final class PinnedEnd: Transport, @unchecked Sendable {
    let inner: LoopbackEnd
    let fingerprint: Data
    let evaluator: @Sendable (Data) -> LinuxTLSTrustDecision

    init(
      inner: LoopbackEnd, fingerprint: Data,
      evaluator: @escaping @Sendable (Data) -> LinuxTLSTrustDecision
    ) {
      self.inner = inner
      self.fingerprint = fingerprint
      self.evaluator = evaluator
    }

    var incomingBytes: AsyncThrowingStream<Data, any Error> { inner.incomingBytes }

    func connect() async throws(CoreError) {
      if case .reject(let code) = evaluator(fingerprint) {
        await inner.disconnect()
        throw CoreError(
          code: .security(code), severity: .error, retryDisposition: .userActionRequired,
          cleanupDisposition: .completed)
      }
      try await inner.connect()
    }

    func send(_ data: Data) async throws(CoreError) { try await inner.send(data) }
    func disconnect() async { await inner.disconnect() }
  }

  /// A fake `KVMClock` whose sleeps end only on `fire()` or cancellation.
  private final class ManualClock: KVMClock, @unchecked Sendable {
    private let lock = NSLock()
    private var sleepers:
      [Int: (duration: Duration, continuation: CheckedContinuation<Bool, Never>)] = [:]
    private var nextID = 0

    func sleep(for duration: Duration) async throws(CoreError) {
      let id = lock.withLock { () -> Int in
        nextID += 1
        return nextID
      }
      let fired = await withTaskCancellationHandler {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
          let cancelled = lock.withLock { () -> Bool in
            if Task.isCancelled { return true }
            sleepers[id] = (duration, continuation)
            return false
          }
          if cancelled { continuation.resume(returning: false) }
        }
      } onCancel: {
        let sleeper = lock.withLock { sleepers.removeValue(forKey: id) }
        sleeper?.continuation.resume(returning: false)
      }
      guard fired else {
        throw CoreError(
          code: .cancellation(.requested), severity: .info, retryDisposition: .never,
          cleanupDisposition: .notRequired)
      }
    }

    /// Whether a sleep of `duration` is registered and waiting for `fire`.
    func isSleeping(_ duration: Duration) -> Bool {
      lock.withLock { sleepers.values.contains { $0.duration == duration } }
    }

    func fire(duration: Duration) {
      let due = lock.withLock { () -> [CheckedContinuation<Bool, Never>] in
        let selected = sleepers.filter { $0.value.duration == duration }
        for id in selected.keys { sleepers.removeValue(forKey: id) }
        return selected.values.map(\.continuation)
      }
      for sleeper in due { sleeper.resume(returning: true) }
    }
  }

  /// One in-process server connection.
  private final class ServerSide: @unchecked Sendable {
    let barrier: BarrierServerProtocolSession
    let session: ServerSession
    let end: LoopbackEnd
    let client: LoopbackEnd
    let inbound = Recorder<KVMEvent>()
    let started: Task<Bool, Never>

    init(barrier: BarrierServerProtocolSession, end: LoopbackEnd, client: LoopbackEnd) {
      self.barrier = barrier
      self.end = end
      self.client = client
      let session = ServerSession(id: SessionID(), screen: ScreenID(), protocolSession: barrier)
      self.session = session
      let inbound = inbound
      started = Task {
        do {
          try await session.start()
        } catch {
          return false
        }
        Task { _ = await session.monitorPeer { inbound.append($0) } }
        return true
      }
    }
  }

  /// A transport whose `connect()` fails with `code` (disposition `backoff`) before any byte,
  /// standing in for a bound attempt that fails in the transport (M4-NETIF-007).
  private final class FailingEnd: Transport, @unchecked Sendable {
    let code: CoreErrorCode
    let incomingBytes = AsyncThrowingStream<Data, any Error> { $0.finish() }

    init(code: CoreErrorCode) {
      self.code = code
    }

    func connect() async throws(CoreError) {
      throw CoreError(
        code: code, severity: .error, retryDisposition: .backoff, cleanupDisposition: .notRequired)
    }

    func send(_ data: Data) async throws(CoreError) {
      throw CoreError(
        code: .transport(.disconnected), severity: .error, retryDisposition: .backoff,
        cleanupDisposition: .notRequired)
    }

    func disconnect() async {}
  }

  /// Hands each client transport an in-process server over a loopback pair. Records the
  /// interface binding of every transport; a bound transport can be scripted to fail.
  private final class LoopbackConnector: ClientConnector, @unchecked Sendable {
    let servers = Recorder<ServerSide>()
    let bindings = Recorder<ClientInterfaceBinding?>()
    let fingerprint: Data
    let screenName: String
    /// When `false`, no server answers: the client's handshake waits.
    var serve = true
    private let scriptLock = NSLock()
    private var script: [CoreErrorCode?] = []
    private var failure: CoreErrorCode?

    init(fingerprint: Data, screenName: String) {
      self.fingerprint = fingerprint
      self.screenName = screenName
    }

    /// Bound transports fail with these codes in order (`nil` connects), then with `failure`
    /// (`nil` connects).
    func scriptBound(_ codes: [CoreErrorCode?], then failure: CoreErrorCode?) {
      scriptLock.withLock {
        script = codes
        self.failure = failure
      }
    }

    func makeTransport(
      interface binding: ClientInterfaceBinding?,
      evaluator: @escaping @Sendable (Data) -> LinuxTLSTrustDecision
    ) -> any Transport {
      bindings.append(binding)
      if binding != nil {
        let code = scriptLock.withLock { () -> CoreErrorCode? in
          script.isEmpty ? failure : script.removeFirst()
        }
        if let code { return FailingEnd(code: code) }
      }
      let toServer = AsyncThrowingStream<Data, any Error>.makeStream()
      let toClient = AsyncThrowingStream<Data, any Error>.makeStream()
      let serverEnd = LoopbackEnd(incoming: toServer, outgoing: toClient.continuation)
      let clientEnd = LoopbackEnd(incoming: toClient, outgoing: toServer.continuation)
      if serve,
        let barrier = BarrierServerProtocolSession(
          transport: serverEnd, expectedScreenNames: [screenName], clock: ManualClock(),
          handshakeTimeout: .seconds(30))
      {
        servers.append(ServerSide(barrier: barrier, end: serverEnd, client: clientEnd))
      } else {
        servers.append(
          ServerSide(
            barrier: BarrierServerProtocolSession(
              transport: LoopbackEnd(
                incoming: AsyncThrowingStream<Data, any Error>.makeStream(),
                outgoing: AsyncThrowingStream<Data, any Error>.makeStream().continuation),
              expectedScreenNames: [screenName], clock: ManualClock(),
              handshakeTimeout: .seconds(30))!,
            end: serverEnd, client: clientEnd))
      }
      return PinnedEnd(inner: clientEnd, fingerprint: fingerprint, evaluator: evaluator)
    }

    func server(_ index: Int) async -> ServerSide? {
      await servers.wait { $0.count > index }
      let all = servers.all
      return all.count > index ? all[index] : nil
    }
  }

  private enum OutputEntry: Equatable, Sendable {
    case status(String)
    case message(String)
    case error(String)
  }

  private final class RecordingOutput: ClientOutput, @unchecked Sendable {
    let lines = Recorder<OutputEntry>()
    func status(_ status: ClientStatus) { lines.append(.status(status.text)) }
    func message(_ text: String) { lines.append(.message(text)) }
    func error(_ text: String) { lines.append(.error(text)) }

    var text: String {
      lines.all.map { entry -> String in
        switch entry {
        case .status(let text), .message(let text), .error(let text): text
        }
      }.joined(separator: "\n")
    }
  }

  // MARK: - Harness

  private let secretHost = "mac-secret.example"
  private let screenName = "linux-desk"
  private let serverFingerprint = Data(
    (0..<32).map { (index: Int) -> UInt8 in UInt8(truncatingIfNeeded: index * 7 + 3) })
  private let otherFingerprint = Data(repeating: 0xEE, count: 32)
  private let none = ModifierState()

  private struct Harness {
    let clock = ManualClock()
    let injector = FakeInjector()
    let screen = FakeScreen()
    let clipboard = FakeClipboard()
    let lifecycle = FakeLifecycle()
    let output = RecordingOutput()
    let store: FakeStore
    let connector: LoopbackConnector
    let runtime: ClientRuntime
    let server = ClientServerAddress(secretHost)!

    init(
      trusted: Data? = serverFingerprint, interactive: Bool = false,
      prompt: @escaping @Sendable () async -> String? = { nil },
      interface: InterfacePreference = .automatic,
      resolve: @escaping @Sendable (InterfaceName) -> LinuxInterfaceResolution = { _ in
        .available(index: 2)
      },
      statusFile: LinuxClientStatusFile? = nil
    ) {
      let server = ClientServerAddress(secretHost)!
      store = FakeStore(trusted.map { [server.peerKey: $0] } ?? [:])
      connector = LoopbackConnector(fingerprint: serverFingerprint, screenName: screenName)
      var settings = ClientRuntimeSettings(
        server: server, screenName: screenName, interactive: interactive)
      settings.clock = clock
      settings.interface = interface
      settings.resolveInterface = resolve
      let output = output
      runtime = ClientRuntime(
        settings: settings,
        backends: ClientBackends(
          injector: injector, screen: screen, clipboard: clipboard, lifecycle: lifecycle,
          geometry: ClientGeometryCache(testGeometry)),
        connector: connector, trustStore: store,
        output: statusFile.map { ClientStatusFileOutput(inner: output, file: $0) } ?? output,
        prompt: prompt)
    }

    func start() -> Task<ClientExitCode, Never> {
      let runtime = runtime
      return Task { await runtime.run() }
    }

    /// The `index`-th server, set up with the client.
    func readyServer(_ index: Int) async throws -> ServerSide {
      let side = try #require(await connector.server(index))
      #expect(await side.started.value)
      await runtime.manager.waitForState { $0 == .connected }
      return side
    }

    func injected(_ event: KVMEvent) async {
      await injector.log.wait { $0.contains(.inject(event)) }
    }
  }

  /// Resolves once, with the runtime's code or with `nil` on cancellation.
  private final class ExitBox: @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Void, Never>?
    private var resolved = false
    private(set) var code: ClientExitCode?

    func install(_ continuation: CheckedContinuation<Void, Never>) {
      let now = lock.withLock { () -> Bool in
        if resolved { return true }
        waiter = continuation
        return false
      }
      if now { continuation.resume() }
    }

    func resolve(_ value: ClientExitCode?) {
      let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
        guard !resolved else { return nil }
        resolved = true
        code = value
        defer { waiter = nil }
        return waiter
      }
      continuation?.resume()
    }
  }

  /// The runtime's exit code, or `nil` when the waiting test is cancelled (its time limit), so
  /// a runtime that never ends fails a named test instead of hanging the run.
  private func finished(_ run: Task<ClientExitCode, Never>) async -> ClientExitCode? {
    let box = ExitBox()
    Task { box.resolve(await run.value) }
    await withTaskCancellationHandler {
      await withCheckedContinuation { box.install($0) }
    } onCancel: {
      box.resolve(nil)
    }
    return box.code
  }

  /// Polls `condition` every 10 ms for at most `seconds`; `false` when it never held.
  private func within(seconds: Int, _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
      if condition() { return true }
      try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
  }

  /// Fails within 5 s, naming the coordinator's clipboard counters, unless `count` inbound
  /// clipboards have been applied (M4-026-FOLLOWUP-001).
  private func requireApplied(_ harness: Harness, count: Int) async throws {
    let coordinator = harness.runtime.coordinator
    let applied = await within(seconds: 5) {
      coordinator.diagnostics.inboundClipboardApplied >= count
    }
    let counts = coordinator.diagnostics
    try #require(
      applied,
      """
      inbound clipboards applied \(counts.inboundClipboardApplied) of \(count), \
      loopRejected \(counts.inboundClipboardLoopRejected)
      """)
  }

  private func key(_ index: UInt8, _ phase: KeyPhase) -> KVMEvent {
    .key(key: .letter(index), phase: phase, modifiers: none)
  }

  private func clipboardPayload(_ text: String) -> ClipboardPayload {
    ClipboardPayload(
      transactionID: ClipboardTransactionID(), origin: .local, utf8Text: text, contentHash: "s")
  }

  // MARK: - Runtime

  @Suite("M4-020-FOLLOWUP-001 Linux client runtime", .serialized, .timeLimit(.minutes(1)))
  struct LinuxClientRuntimeTests {
    @Test("enter, move, key, button, leave and clipboard both ways through the composition root")
    func fullFlow() async throws {
      let harness = Harness()
      let run = harness.start()
      let server = try await harness.readyServer(0)
      #expect(server.barrier.clientScreen == BarrierClientScreen(width: 1600, height: 900))

      try await server.session.enter(at: NormalizedPoint(x: 0, y: 0.5))
      await harness.injected(.mouseMove(position: NormalizedPoint(x: 0, y: 450.0 / 899)))
      #expect(harness.runtime.coordinator.state == .active)

      try await server.session.forward(.mouseMove(position: NormalizedPoint(x: 0.25, y: 0.75)))
      await harness.injected(.mouseMove(position: NormalizedPoint(x: 400.0 / 1599, y: 674.0 / 899)))
      for phase in [ButtonPhase.down, .up] {
        try await server.session.forward(.mouseButton(button: .left, phase: phase))
        await harness.injected(.mouseButton(button: .left, phase: phase))
      }
      try await server.session.forward(key(2, .down))
      await harness.injected(key(2, .down))
      try await server.session.forward(key(2, .up))
      await harness.injected(key(2, .up))

      // Server to client clipboard reaches the local clipboard.
      try await server.session.forward(.clipboard(clipboardPayload("from the mac")))
      await harness.clipboard.writes.wait { $0.contains("from the mac") }

      // A local copy while active is sent to the server.
      harness.clipboard.setLocalText("from linux")
      harness.clipboard.continuation.yield()
      await server.inbound.wait { entries in
        entries.contains {
          if case .clipboard(let p) = $0 { p.utf8Text == "from linux" } else { false }
        }
      }

      // Leave: the screen goes inactive and later input is dropped.
      try await server.session.forward(key(3, .down))
      await harness.injected(key(3, .down))
      try await server.session.leave()
      await harness.injector.log.wait { $0.contains(.inject(key(3, .up))) }
      while harness.runtime.coordinator.state == .active, !Task.isCancelled { await Task.yield() }

      harness.runtime.requestTermination(signal: SIGTERM)
      #expect(await finished(run) == .success)
      #expect(harness.injector.log.all.last == .close)
      #expect(harness.lifecycle.stops.all.count == 1)
      #expect(harness.screen.stops.all.count == 1)

      // Status lines are the closed vocabulary: no host, port, screen name or fingerprint.
      let statusText = harness.output.lines.all.compactMap { entry -> String? in
        if case .status(let text) = entry { text } else { nil }
      }.joined(separator: "\n")
      #expect(!statusText.isEmpty)
      for secret in [secretHost, "24800", screenName, "from linux", "from the mac"] {
        #expect(!harness.output.text.contains(secret))
      }
    }

    // M4-026-FOLLOWUP-001: the protocol session leaves an inbound clipboard's content hash
    // empty, so before the fix every server clipboard after the first in a session compared
    // equal to the first in the loop guard and was dropped as `loopRejected`. Each step waits
    // at most 5 s on the coordinator's counters, so a regression fails fast and names them.
    @Test("M4-026-FOLLOWUP-001: a second server clipboard in one session, 600 KB, is applied")
    func secondServerClipboardInOneSession() async throws {
      let harness = Harness()
      let run = harness.start()
      defer { harness.runtime.requestTermination(signal: SIGTERM) }
      let server = try await harness.readyServer(0)
      try await server.session.enter(at: NormalizedPoint(x: 0, y: 0.5))
      await harness.injected(.mouseMove(position: NormalizedPoint(x: 0, y: 450.0 / 899)))

      let large = String(
        (0..<600_000).map { Character(UnicodeScalar(UInt8(0x61 + $0 % 26))) })
      // The last one: content seen earlier is applied again once the clipboard has moved on.
      for (index, text) in ["first", large, "first"].enumerated() {
        try await server.session.forward(.clipboard(clipboardPayload(text)))
        try await requireApplied(harness, count: index + 1)
        await harness.clipboard.writes.wait { $0.count == index + 1 }
      }
      #expect(harness.clipboard.writes.all == ["first", large, "first"])
      #expect(harness.runtime.coordinator.diagnostics.inboundClipboardLoopRejected == 0)

      harness.runtime.requestTermination(signal: SIGTERM)
      #expect(await finished(run) == .success)
    }

    // M4-026-FOLLOWUP-001 review F1: the inbound hash must equal the one a local read of the
    // same text carries (the fake reads with the X11 backend's rule), or another application
    // re-owning the applied text would send it back to the server.
    @Test("M4-026-FOLLOWUP-001: a local re-read of an applied server clipboard is not echoed")
    func appliedServerClipboardIsNotEchoed() async throws {
      let harness = Harness()
      let run = harness.start()
      defer { harness.runtime.requestTermination(signal: SIGTERM) }
      let server = try await harness.readyServer(0)
      try await server.session.enter(at: NormalizedPoint(x: 0, y: 0.5))
      await harness.injected(.mouseMove(position: NormalizedPoint(x: 0, y: 450.0 / 899)))

      try await server.session.forward(.clipboard(clipboardPayload("from the mac")))
      try await requireApplied(harness, count: 1)
      await harness.clipboard.writes.wait { $0.contains("from the mac") }
      harness.clipboard.setLocalText("from the mac")
      harness.clipboard.continuation.yield()
      let coordinator = harness.runtime.coordinator
      let rejected = await within(seconds: 5) {
        coordinator.diagnostics.outboundClipboardLoopRejected == 1
      }
      #expect(rejected, "the echo was not rejected")
      #expect(coordinator.diagnostics.outboundClipboardAdmitted == 0)
      #expect(
        !server.inbound.all.contains {
          if case .clipboard = $0 { true } else { false }
        })

      harness.runtime.requestTermination(signal: SIGTERM)
      #expect(await finished(run) == .success)
    }

    @Test("killing the server stream releases every held key and starts the next generation")
    func serverStreamKilled() async throws {
      let harness = Harness()
      let run = harness.start()
      let first = try await harness.readyServer(0)
      try await first.session.enter(at: NormalizedPoint(x: 0.5, y: 0.5))
      try await first.session.forward(.key(key: .shift, phase: .down, modifiers: none))
      try await first.session.forward(key(0, .down))
      try await first.session.forward(.mouseButton(button: .right, phase: .down))
      await harness.injected(.mouseButton(button: .right, phase: .down))
      #expect(harness.injector.heldCount == 3)

      await first.session.close(reason: .userRequested)
      await harness.injector.log.wait { $0.contains(.sweep(held: 0)) }
      #expect(harness.injector.heldCount == 0)
      let released = harness.injector.log.all.compactMap { entry -> KVMEvent? in
        if case .release(let event) = entry { event } else { nil }
      }
      #expect(released.contains(.mouseButton(button: .right, phase: .up)))
      #expect(released.contains { if case .key(.letter(0), .up, _) = $0 { true } else { false } })
      #expect(released.contains { if case .key(.shift, .up, _) = $0 { true } else { false } })

      // The manager waits its first backoff delay, then a new generation connects.
      await harness.runtime.manager.waitForState {
        if case .waiting = $0 { true } else { false }
      }
      await harness.lifecycle.polling.wait { $0.contains(true) }
      harness.clock.fire(duration: .seconds(1))
      let second = try await harness.readyServer(1)
      #expect(second.barrier.clientScreen != nil)
      #expect(harness.runtime.coordinator.diagnostics.sessions == 2)
      #expect(harness.runtime.coordinator.diagnostics.cleanupsRun == 1)

      harness.runtime.requestTermination(signal: SIGINT)
      #expect(await finished(run) == .success)
    }

    @Test("h.5: a wake while connected releases the old input before the new session injects")
    func wakeReleasesBeforeNewSession() async throws {
      let harness = Harness()
      let run = harness.start()
      let first = try await harness.readyServer(0)
      try await first.session.enter(at: NormalizedPoint(x: 0.5, y: 0.5))
      try await first.session.forward(key(4, .down))
      await harness.injected(key(4, .down))

      harness.lifecycle.continuation.yield(.didResume)
      let second = try #require(await harness.connector.server(1))
      #expect(await second.started.value)
      await harness.runtime.manager.waitForState { $0 == .connected }
      let fresh = NormalizedPoint(x: 0.25, y: 0.25)
      try await second.session.enter(at: fresh)
      let freshMove = KVMEvent.mouseMove(position: NormalizedPoint(x: 400.0 / 1599, y: 225.0 / 899))
      await harness.injected(freshMove)

      let log = harness.injector.log.all
      let releaseIndex = try #require(log.firstIndex(of: .release(key(4, .up))))
      let newIndex = try #require(log.firstIndex(of: .inject(freshMove)))
      #expect(releaseIndex < newIndex)
      #expect(first.end.disconnects.all.count >= 1)

      harness.runtime.requestTermination(signal: SIGHUP)
      #expect(await finished(run) == .success)
    }

    @Test("h.3: the network state is reported before each wake")
    func networkReportedBeforeWake() async throws {
      let harness = Harness()
      let run = harness.start()
      _ = try await harness.readyServer(0)
      harness.lifecycle.setNetwork(false)
      harness.lifecycle.continuation.yield(.didResume)
      let recovery = harness.runtime.recovery!
      while await !recovery.awaitingNetworkAfterWake, !Task.isCancelled { await Task.yield() }
      #expect(await recovery.awaitingNetworkAfterWake)
      #expect(await recovery.networkAvailable == false)
      #expect(harness.connector.servers.all.count == 1)

      harness.lifecycle.setNetwork(true)
      harness.lifecycle.continuation.yield(.networkAvailable)
      let second = try #require(await harness.connector.server(1))
      #expect(await second.started.value)

      harness.runtime.requestTermination(signal: SIGTERM)
      #expect(await finished(run) == .success)
    }

    @Test("h.3: a cancelled connection attempt runs the cleanup and closes its transport")
    func cancelledAttemptIsCleanedUp() async throws {
      let harness = Harness()
      harness.connector.serve = false
      let run = harness.start()
      let stuck = try #require(await harness.connector.server(0))
      await harness.runtime.manager.waitForState { $0 == .connecting }
      harness.connector.serve = true
      await harness.runtime.connect()
      await stuck.client.disconnects.wait { !$0.isEmpty }
      _ = try await harness.readyServer(1)
      #expect(harness.runtime.coordinator.diagnostics.cleanupsRun == 1)
      #expect(harness.runtime.coordinator.diagnostics.sessions == 2)

      harness.runtime.requestTermination(signal: SIGTERM)
      #expect(await finished(run) == .success)
    }

    @Test("h.3: termination stops the monitors and refuses later connects")
    func terminationRefusesConnect() async throws {
      let harness = Harness()
      let run = harness.start()
      _ = try await harness.readyServer(0)
      harness.runtime.requestTermination(signal: SIGTERM)
      #expect(await finished(run) == .success)
      #expect(harness.lifecycle.stops.all.count == 1)
      await harness.runtime.connect()
      await ClientReconnector(runtime: harness.runtime).connect()
      #expect(await harness.runtime.manager.state == .idle)
      #expect(harness.connector.servers.all.count == 1)
    }

    @Test("an injection failure that loses the display runs the cleanup and exits 69")
    func displayLossFromInjector() async throws {
      let harness = Harness()
      let run = harness.start()
      let server = try await harness.readyServer(0)
      try await server.session.enter(at: NormalizedPoint(x: 0.5, y: 0.5))
      try await server.session.forward(key(5, .down))
      await harness.injected(key(5, .down))
      harness.injector.failNextInjection(
        with: CoreError(
          code: .lifecycle(.subsystemUnavailable), severity: .error, retryDisposition: .never,
          cleanupDisposition: .notRequired))
      try await server.session.forward(key(6, .down))
      #expect(await finished(run) == .unavailable)
      #expect(harness.runtime.coordinator.diagnostics.cleanupsRun == 1)
      // After a display loss nothing touches Xlib: no release, no sweep, no close.
      let afterLoss = harness.injector.log.all.filter { entry in
        switch entry {
        case .inject: false
        case .release, .sweep, .close: true
        }
      }
      #expect(afterLoss.isEmpty)
      #expect(server.end.disconnects.all.count >= 1)
    }

    @Test("a screen stream that ends without a stop is a display loss: exit 69")
    func displayLossFromScreen() async throws {
      let harness = Harness()
      let run = harness.start()
      _ = try await harness.readyServer(0)
      harness.screen.continuation.finish()
      #expect(await finished(run) == .unavailable)
    }

    @Test("review: a drain worker parked by a display loss does not hang the cleanup; exit 69")
    func displayLossParksTheDrainWorker() async throws {
      let harness = Harness()
      let run = harness.start()
      let server = try await harness.readyServer(0)
      try await server.session.enter(at: NormalizedPoint(x: 0.5, y: 0.5))
      try await server.session.forward(key(8, .down))
      await harness.injected(key(8, .down))
      let runtime = harness.runtime
      harness.injector.parkNextInjection { runtime.displayLost() }
      try await server.session.forward(key(7, .down))
      #expect(await finished(run) == .unavailable)
      #expect(harness.runtime.coordinator.diagnostics.cleanupsRun == 1)
    }

    @Test("a lost display reported by Xlib's I/O error handler ends with exit 69")
    func displayLossFromXlib() async throws {
      let harness = Harness()
      let relay = ClientDisplayLossRelay()
      relay.set { [runtime = harness.runtime] in runtime.displayLost() }
      let run = harness.start()
      _ = try await harness.readyServer(0)
      ClientXErrorHandlers.install(
        setError: { _ in nil }, setIOError: { _ in nil }, onDisplayLost: { relay.fire() })
      #expect(ClientXErrorHandlers.handleIOError())
      #expect(!ClientXErrorHandlers.handleIOError())
      ClientXErrorHandlers.restore(setError: { _ in nil }, setIOError: { _ in nil })
      #expect(await finished(run) == .unavailable)
    }
  }

  // MARK: - Trust

  @Suite("M4-020-FOLLOWUP-001 Linux client trust flow", .serialized, .timeLimit(.minutes(1)))
  struct LinuxClientTrustTests {
    @Test("an unknown fingerprint exits 78 with instructions that name no host; nothing written")
    func unknownNonInteractive() async throws {
      let harness = Harness(trusted: nil)
      let run = harness.start()
      #expect(await finished(run) == .trustDecisionNeeded)
      #expect(harness.store.writes == 0)
      let text = harness.output.text
      let display = try #require(LinuxFingerprintText.canonicalDisplay(of: serverFingerprint))
      let hex = try #require(LinuxFingerprintText.lowercaseHex(of: serverFingerprint))
      #expect(text.contains(display))
      #expect(text.contains("mackvm-client fingerprint trust <host>[:port] \(hex)"))
      #expect(!text.contains(secretHost))
      #expect(!text.contains("24800"))
      #expect(!text.contains(screenName))
      // The handshake failed closed: the server never saw a set-up client.
      #expect(harness.connector.servers.all.first?.barrier.clientScreen == nil)
    }

    @Test("interactive: trust stores the presented fingerprint once and connects")
    func unknownInteractiveTrust() async throws {
      let harness = Harness(trusted: nil, interactive: true, prompt: { "trust" })
      let run = harness.start()
      _ = try await harness.readyServer(1)
      #expect(harness.store.writes == 1)
      #expect(harness.store.stored(harness.server.peerKey) == serverFingerprint)
      harness.runtime.requestTermination(signal: SIGTERM)
      #expect(await finished(run) == .success)
    }

    @Test(
      "review: a signal or a display loss while the prompt waits declines and exits",
      arguments: [false, true])
    func promptInterrupted(byDisplayLoss: Bool) async {
      let harness = Harness(
        trusted: nil, interactive: true,
        prompt: {
          try? await Task.sleep(nanoseconds: 3_600_000_000_000)
          return "trust"
        })
      let run = harness.start()
      await harness.output.lines.wait { lines in
        lines.contains { entry in
          if case .message(let text) = entry { text.contains("Type trust") } else { false }
        }
      }
      if byDisplayLoss {
        harness.runtime.displayLost()
      } else {
        harness.runtime.requestTermination(signal: SIGINT)
      }
      #expect(await finished(run) == (byDisplayLoss ? .unavailable : .success))
      #expect(harness.store.writes == 0)
    }

    @Test("interactive: stdin closed without an answer stores nothing and exits 78")
    func promptEndOfInput() async {
      let harness = Harness(trusted: nil, interactive: true, prompt: { nil })
      #expect(await finished(harness.start()) == .trustDecisionNeeded)
      #expect(harness.store.writes == 0)
    }

    @Test("interactive: any other answer stores nothing and exits 78")
    func unknownInteractiveDecline() async {
      let harness = Harness(trusted: nil, interactive: true, prompt: { "yes" })
      #expect(await finished(harness.start()) == .trustDecisionNeeded)
      #expect(harness.store.writes == 0)
    }

    @Test("a changed fingerprint is refused, both shown, nothing replaced, exit 78")
    func changedFingerprint() async throws {
      let harness = Harness(trusted: otherFingerprint, interactive: true, prompt: { "trust" })
      #expect(await finished(harness.start()) == .trustDecisionNeeded)
      #expect(harness.store.writes == 0)
      #expect(harness.store.stored(harness.server.peerKey) == otherFingerprint)
      let text = harness.output.text
      #expect(
        text.contains(try #require(LinuxFingerprintText.canonicalDisplay(of: serverFingerprint))))
      #expect(
        text.contains(try #require(LinuxFingerprintText.canonicalDisplay(of: otherFingerprint))))
      #expect(!text.contains(secretHost))
    }

    @Test("an unusable trust store fails closed with exit 78")
    func storeUnavailable() async {
      let harness = Harness()
      harness.store.unavailable = true
      #expect(await finished(harness.start()) == .trustDecisionNeeded)
      #expect(harness.connector.servers.all.isEmpty)
    }

    @Test("the evaluator accepts only the stored value")
    func evaluator() {
      let observation = ClientTrustObservation()
      #expect(
        observation.evaluate(stored: serverFingerprint, presented: serverFingerprint) == .accept)
      #expect(
        observation.evaluate(stored: nil, presented: serverFingerprint) == .reject(.identityUnknown)
      )
      #expect(
        observation.evaluate(stored: otherFingerprint, presented: serverFingerprint)
          == .reject(.identityChanged))
      #expect(observation.evaluate(stored: nil, presented: Data([1])) == .reject(.trustRejected))
    }
  }

  // MARK: - Command line

  private final class XlibRecorder: ClientXlibSetup, @unchecked Sendable {
    let calls = Recorder<String>()
    var threadsOK = true
    func initializeThreads() -> Bool {
      calls.append("XInitThreads")
      return threadsOK
    }
    func installHandlers(onDisplayLost: @escaping @Sendable () -> Void) {
      calls.append("installHandlers")
    }
    func restoreHandlers() { calls.append("restoreHandlers") }
  }

  private func failure(_ code: CoreErrorCode) -> CoreError {
    CoreError(
      code: code, severity: .error, retryDisposition: .never, cleanupDisposition: .notRequired)
  }

  private struct ProcessHarness {
    let output = RecordingOutput()
    let xlib = XlibRecorder()
    let store: FakeStore
    let connector = LoopbackConnector(fingerprint: serverFingerprint, screenName: screenName)
    var variables = ["DISPLAY": ":0", "HOME": "/home/u"]
    var euid: uid_t = 1000
    var injectorError: CoreError?
    /// The interface preference each runtime was started with (M4-NETIF-007).
    let started = Recorder<InterfacePreference>()
    var resolveInterface: @Sendable (InterfaceName) -> LinuxInterfaceResolution = { _ in
      .available(index: 2)
    }

    init(store: FakeStore = FakeStore()) {
      self.store = store
    }

    func process() -> ClientProcess {
      let xlib = xlib
      let injectorError = injectorError
      let factory = ClientBackendFactory(
        screen: { _ throws(CoreError) in
          xlib.calls.append("screen")
          return FakeScreen()
        },
        injector: { _, _ throws(CoreError) in
          xlib.calls.append("injector")
          if let injectorError { throw injectorError }
          return FakeInjector()
        },
        clipboard: { _ throws(CoreError) in
          xlib.calls.append("clipboard")
          return FakeClipboard()
        },
        lifecycle: { FakeLifecycle() })
      let connector = connector
      let started = started
      var process = ClientProcess(
        variables: variables, effectiveUserID: euid, stdinIsTerminal: false, output: output,
        trustStore: store, connector: { _ in connector }, xlib: xlib, factory: factory,
        prompt: { nil },
        runtimeStarted: {
          started.append($0.interfacePreference)
          $0.requestTermination(signal: SIGTERM)
        })
      process.resolveInterface = resolveInterface
      return process
    }

    func run(_ arguments: [String]) async -> ClientExitCode {
      await ClientMain.run(arguments, process: process())
    }
  }

  /// Command lines the parser must reject (built in statements for the type checker).
  private let rejectedCommandLines: [[String]] = {
    var lines: [[String]] = [[], ["serve"], ["connect"], ["connect", "--name", "x"]]
    lines.append(["connect", "mac"])
    lines.append(["connect", "mac", "--name"])
    lines.append(["connect", "mac", "--name", ""])
    lines.append(["connect", "mac", "--name", "has space"])
    lines.append(["connect", "mac", "--name", "\u{E9}"])
    lines.append(["connect", "mac", "--name", String(repeating: "n", count: 65)])
    lines.append(["connect", "mac", "--name", "a", "--name", "b"])
    lines.append(["connect", "mac", "--name", "a", "--display"])
    lines.append(["connect", "mac", "--name", "a", "--display", "0"])
    lines.append(["connect", "mac", "--name", "a", "--display", ":x"])
    lines.append(["connect", "mac", "--name", "a", "--non-interactive", "--non-interactive"])
    lines.append(["connect", "mac", "--name", "a", "--port", "1"])
    for server in [
      "mac:0", "mac:65536", "mac:024800", "mac:", "fe80::1", "[fe80::1", ":24800", "a/b",
    ] {
      lines.append(["connect", server, "--name", "a"])
    }
    lines.append(["fingerprint"])
    lines.append(["fingerprint", "show"])
    lines.append(["fingerprint", "list", "mac"])
    lines.append(["fingerprint", "show", "mac", "extra"])
    lines.append(["fingerprint", "trust", "mac"])
    lines.append(["fingerprint", "trust", "mac", String(repeating: "a", count: 63)])
    lines.append(["fingerprint", "trust", "mac", String(repeating: "g", count: 64)])
    let short = Array(repeating: "AB", count: 31).joined(separator: ":")
    lines.append(["fingerprint", "trust", "mac", short])
    lines.append(["fingerprint", "trust", "mac", "A:" + short])
    return lines
  }()

  @Suite("M4-020-FOLLOWUP-001 Linux client command line", .serialized, .timeLimit(.minutes(1)))
  struct LinuxClientCommandLineTests {
    @Test("the parser accepts the documented forms")
    func parserAccepts() throws {
      let mac = try #require(ClientServerAddress("mac.local"))
      #expect(mac.port == 24_800)
      #expect(mac.peerKey.rawValue == "mac.local:24800")
      #expect(ClientServerAddress("Mac.Local:4242")?.peerKey.rawValue == "mac.local:4242")
      #expect(ClientServerAddress("10.0.0.2:65535")?.port == 65_535)
      #expect(ClientServerAddress("[fe80::1]:24801")?.host == "fe80::1")
      #expect(ClientServerAddress("[::1]")?.port == 24_800)

      #expect(
        ClientConfiguration.parse(["connect", "mac.local", "--name", "linux-desk"])
          == .connect(
            ClientConnectOptions(server: mac, screenName: "linux-desk", displayName: nil)))
      #expect(
        ClientConfiguration.parse([
          "connect", "mac.local:24801", "--display", ":1", "--name", "A_b-9", "--non-interactive",
        ])
          == .connect(
            ClientConnectOptions(
              server: ClientServerAddress("mac.local:24801")!, screenName: "A_b-9",
              displayName: ":1", nonInteractive: true)))
      #expect(
        ClientConfiguration.parse(["connect", "h", "--name", String(repeating: "n", count: 64)])
          != nil)
      #expect(
        ClientConfiguration.parse(["fingerprint", "show", "mac.local"]) == .fingerprintShow(mac))
      #expect(
        ClientConfiguration.parse(["fingerprint", "forget", "mac.local"]) == .fingerprintForget(mac)
      )
      let hex = String(repeating: "ab", count: 32)
      let colons = Array(repeating: "AB", count: 32).joined(separator: ":")
      let digest = Data(repeating: 0xAB, count: 32)
      #expect(
        ClientConfiguration.parse(["fingerprint", "trust", "mac.local", hex])
          == .fingerprintTrust(mac, digest))
      #expect(
        ClientConfiguration.parse(["fingerprint", "trust", "mac.local", colons])
          == .fingerprintTrust(mac, digest))
      #expect(ClientConfiguration.isDisplayName(":0.1"))
      #expect(ClientConfiguration.isDisplayName("host-a:10"))
    }

    @Test("the parser rejects malformed command lines", arguments: rejectedCommandLines)
    func parserRejects(_ arguments: [String]) {
      #expect(ClientConfiguration.parse(arguments) == nil)
    }

    @Test("exit codes: usage 64, root refused, no X11 display 69")
    func earlyExitCodes() async {
      var harness = ProcessHarness()
      #expect(await harness.run(["connect"]) == .usage)
      #expect(await harness.run(["fingerprint", "show", "mac", "x"]) == .usage)

      harness.euid = 0
      #expect(await harness.run(["fingerprint", "forget", "mac"]) == .failure)
      #expect(harness.store.writes == 0)

      harness.euid = 1000
      harness.variables = [:]
      #expect(await harness.run(["connect", "mac", "--name", "n"]) == .unavailable)
      harness.variables = ["DISPLAY": ":0", "WAYLAND_DISPLAY": "wayland-0"]
      #expect(await harness.run(["connect", "mac", "--name", "n"]) == .unavailable)
      #expect(harness.xlib.calls.all.isEmpty)
    }

    @Test("h.8: XInitThreads, then the handlers, then the displays; missing XTest exits 69")
    func bootstrapOrder() async {
      var harness = ProcessHarness()
      harness.injectorError = failure(.permission(.capabilityUnavailable))
      #expect(await harness.run(["connect", "mac", "--name", "n"]) == .unavailable)
      #expect(
        harness.xlib.calls.all == [
          "XInitThreads", "installHandlers", "screen", "injector", "restoreHandlers",
        ])
    }

    @Test("h.8: a failed XInitThreads opens no display")
    func threadsFailure() async {
      let harness = ProcessHarness()
      harness.xlib.threadsOK = false
      #expect(
        await harness.run(["connect", "mac", "--name", "n", "--display", ":3"]) == .unavailable)
      #expect(harness.xlib.calls.all == ["XInitThreads"])
    }

    @Test("connect runs the runtime after the bootstrap and ends on a signal with 0")
    func connectAndSignal() async {
      let harness = ProcessHarness(
        store: FakeStore([ClientServerAddress("mac")!.peerKey: serverFingerprint]))
      #expect(await harness.run(["connect", "mac", "--name", screenName]) == .success)
      #expect(
        harness.xlib.calls.all == [
          "XInitThreads", "installHandlers", "screen", "injector", "clipboard", "restoreHandlers",
        ])
    }

    @Test("fingerprint trust, forget and show")
    func fingerprintCommands() async throws {
      let harness = ProcessHarness()
      let hex = try #require(LinuxFingerprintText.lowercaseHex(of: serverFingerprint))
      #expect(await harness.run(["fingerprint", "trust", "mac", hex]) == .success)
      #expect(await harness.run(["fingerprint", "trust", "mac", hex.uppercased()]) == .success)
      #expect(harness.store.writes == 1)
      let other = String(repeating: "ee", count: 32)
      #expect(await harness.run(["fingerprint", "trust", "mac", other]) == .trustDecisionNeeded)
      #expect(harness.store.stored(ClientServerAddress("mac")!.peerKey) == serverFingerprint)

      #expect(await harness.run(["fingerprint", "show", "mac"]) == .success)
      let display = try #require(LinuxFingerprintText.canonicalDisplay(of: serverFingerprint))
      #expect(harness.output.text.contains("presented SHA-256: \(display)"))
      // show never sets up a session: the handshake was refused before any byte.
      #expect(harness.connector.servers.all.first?.barrier.clientScreen == nil)

      #expect(await harness.run(["fingerprint", "forget", "mac"]) == .success)
      #expect(harness.store.stored(ClientServerAddress("mac")!.peerKey) == nil)
      harness.store.unavailable = true
      #expect(await harness.run(["fingerprint", "trust", "mac", hex]) == .trustDecisionNeeded)
      #expect(await harness.run(["fingerprint", "forget", "mac"]) == .trustDecisionNeeded)
    }
  }

  // MARK: - Xlib handlers and the unit file

  @Suite(
    "M4-020-FOLLOWUP-001 Linux client Xlib handlers and unit", .serialized, .timeLimit(.minutes(1)))
  struct LinuxClientPlatformTests {
    @Test("h.8: the root handlers keep the previous ones, ignore protocol errors and restore")
    func handlerChain() {
      final class Slots: @unchecked Sendable {
        var error: XErrorHandler?
        var ioError: XIOErrorHandler?
        var setCalls = 0
      }
      let slots = Slots()
      let previous: XErrorHandler = { _, _ in 7 }
      let previousIO: XIOErrorHandler = { _ in 9 }
      slots.error = previous
      slots.ioError = previousIO
      let setError: ClientXErrorHandlers.SetError = { handler in
        defer { slots.error = handler }
        slots.setCalls += 1
        return slots.error
      }
      let setIOError: ClientXErrorHandlers.SetIOError = { handler in
        defer { slots.ioError = handler }
        return slots.ioError
      }
      ClientXErrorHandlers.install(setError: setError, setIOError: setIOError, onDisplayLost: {})
      ClientXErrorHandlers.install(setError: setError, setIOError: setIOError, onDisplayLost: {})
      #expect(slots.setCalls == 1)
      #expect(slots.error?(nil, nil) == 0)
      #expect(ClientXErrorHandlers.handleError() == 0)
      ClientXErrorHandlers.restore(setError: setError, setIOError: setIOError)
      #expect(slots.error?(nil, nil) == 7)
      #expect(slots.ioError?(nil) == 9)
      ClientXErrorHandlers.restore(setError: setError, setIOError: setIOError)
      #expect(slots.setCalls == 2)
    }

    @Test("the systemd user unit has the required keys and nothing unexpected")
    func unitFile() throws {
      let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
      let text = try String(
        contentsOf: root.appendingPathComponent("Apps/Linux/systemd/mackvm-client.service"),
        encoding: .utf8)
      var sections: [String: [String: String]] = [:]
      var order: [String] = []
      var current: String?
      for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line.hasPrefix("#") { continue }
        if line.hasPrefix("[") {
          #expect(line.hasSuffix("]"))
          current = String(line.dropFirst().dropLast())
          order.append(current!)
          continue
        }
        let section = try #require(current)
        let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
        #expect(parts.count == 2)
        #expect(sections[section, default: [:]][parts[0]] == nil)
        sections[section, default: [:]][parts[0]] = parts[1]
      }
      #expect(order == ["Unit", "Service", "Install"])
      let unit = sections["Unit"] ?? [:]
      #expect(unit["Description"]?.contains("Barrier-compatible") == true)
      #expect(unit["After"] == "graphical-session.target")
      #expect(unit["PartOf"] == "graphical-session.target")
      let service = sections["Service"] ?? [:]
      let exec = try #require(service["ExecStart"])
      #expect(exec.hasPrefix("%h/.local/bin/mackvm-client connect "))
      #expect(exec.contains(" --name "))
      #expect(exec.hasSuffix(" --non-interactive"))
      #expect(service["Restart"] == "on-failure")
      #expect(service["RestartSec"] == "5")
      #expect(service["RestartPreventExitStatus"] == "64 69 78")
      #expect(service["Environment"] == nil)
      #expect(service["NoNewPrivileges"] == "yes")
      #expect(service["LockPersonality"] == "yes")
      #expect(service["RestrictSUIDSGID"] == "yes")
      #expect(service["RestrictAddressFamilies"] == "AF_UNIX AF_INET AF_INET6")
      // M4-NETIF-007 (ADR decision 9): the client resolves interfaces without netlink, so the
      // unit never gains AF_NETLINK; and its ExecStart stays unchanged (no interface flag).
      #expect(!text.contains("AF_NETLINK"))
      #expect(!exec.contains("--interface"))
      #expect(service["UMask"] == "0077")
      #expect(service["User"] == nil)
      #expect(
        Set(service.keys) == [
          "ExecStart", "Restart", "RestartSec", "RestartPreventExitStatus", "NoNewPrivileges",
          "LockPersonality", "RestrictSUIDSGID", "RestrictAddressFamilies", "UMask",
        ])
      #expect(sections["Install"] == ["WantedBy": "graphical-session.target"])
      #expect(text.contains("not supported as root") || text.contains("never as root"))
    }
  }

  // MARK: - M1-055-FOLLOWUP-002: real TLS transport

  /// The server end of an accepted NIOSSL child channel as a `Transport`, for the in-process
  /// Barrier server. Test-only: its inbound stream is unbounded because the client side under
  /// test sends only small messages.
  private final class ChannelEnd: Transport, @unchecked Sendable {
    let incomingBytes: AsyncThrowingStream<Data, any Error>
    let inbox: AsyncThrowingStream<Data, any Error>.Continuation
    let channel: any Channel

    init(channel: any Channel) {
      self.channel = channel
      (incomingBytes, inbox) = AsyncThrowingStream<Data, any Error>.makeStream()
    }

    func connect() async throws(CoreError) {}

    func send(_ data: Data) async throws(CoreError) {
      guard !data.isEmpty else { return }
      // Not awaited, as a completion-based server send is not: a large clipboard reaches the
      // socket as fast as the loopback takes it.
      channel.writeAndFlush(ByteBuffer(bytes: data), promise: nil)
    }

    func disconnect() async {
      inbox.finish()
      try? await channel.close()
    }
  }

  private final class ChannelEndHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    let end: ChannelEnd
    let ready: @Sendable (ChannelEnd) -> Void

    init(end: ChannelEnd, ready: @escaping @Sendable (ChannelEnd) -> Void) {
      self.end = end
      self.ready = ready
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
      if case .handshakeCompleted = event as? TLSUserEvent { ready(end) }
      context.fireUserInboundEventTriggered(event)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
      end.inbox.yield(Data(unwrapInboundIn(data).readableBytesView))
    }

    func channelInactive(context: ChannelHandlerContext) {
      end.inbox.finish()
      context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
      context.close(promise: nil)
    }
  }

  /// One Barrier server connection over TLS.
  private final class TLSServerSide: @unchecked Sendable {
    let barrier: BarrierServerProtocolSession
    let session: ServerSession
    let started: Task<Bool, Never>

    init(barrier: BarrierServerProtocolSession) {
      self.barrier = barrier
      let session = ServerSession(id: SessionID(), screen: ScreenID(), protocolSession: barrier)
      self.session = session
      started = Task {
        do {
          try await session.start()
        } catch {
          return false
        }
        Task { _ = await session.monitorPeer { _ in } }
        return true
      }
    }
  }

  /// An in-process NIOSSL server on 127.0.0.1 with an ephemeral `openssl` identity, running a
  /// first-party `BarrierServerProtocolSession` on each accepted connection.
  private struct TLSBarrierServer {
    let channel: any Channel
    let servers: Recorder<TLSServerSide>
    let leafPin: Data
    var port: UInt16 { UInt16(channel.localAddress!.port!) }

    static func start(group: any EventLoopGroup) async throws -> TLSBarrierServer {
      let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("m1-055-followup-002-\(UUID().uuidString)")
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: directory) }
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
      process.arguments = [
        "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes",
        "-keyout", "key.pem", "-out", "cert.pem", "-days", "1", "-subj", "/CN=m1-055-f2-test",
      ]
      process.currentDirectoryURL = directory
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      try process.run()
      process.waitUntilExit()
      guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
      let chain = try NIOSSLCertificate.fromPEMFile(
        directory.appendingPathComponent("cert.pem").path)
      let key = try NIOSSLPrivateKey(
        file: directory.appendingPathComponent("key.pem").path, format: .pem)
      let leafPin = Data(SHA256.hash(data: try chain[0].toDERBytes()))
      let context = try NIOSSLContext(
        configuration: TLSConfiguration.makeServerConfiguration(
          certificateChain: chain.map { .certificate($0) }, privateKey: .privateKey(key)))
      let servers = Recorder<TLSServerSide>()
      let channel = try await ServerBootstrap(group: group)
        .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
        .childChannelInitializer { channel in
          channel.eventLoop.makeCompletedFuture {
            let end = ChannelEnd(channel: channel)
            try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: context))
            try channel.pipeline.syncOperations.addHandler(
              ChannelEndHandler(end: end) { end in
                let barrier = BarrierServerProtocolSession(
                  transport: end, expectedScreenNames: [screenName], clock: ManualClock(),
                  handshakeTimeout: .seconds(30))!
                servers.append(TLSServerSide(barrier: barrier))
              })
          }
        }
        .bind(host: "127.0.0.1", port: 0).get()
      return TLSBarrierServer(channel: channel, servers: servers, leafPin: leafPin)
    }
  }

  /// The production connector, counting the transports it makes: one per connection attempt.
  private final class CountingConnector: ClientConnector, @unchecked Sendable {
    let inner: ClientTLSConnector
    let made = Recorder<Bool>()
    let bindings = Recorder<ClientInterfaceBinding?>()
    init(inner: ClientTLSConnector) { self.inner = inner }
    func makeTransport(
      interface binding: ClientInterfaceBinding?,
      evaluator: @escaping @Sendable (Data) -> LinuxTLSTrustDecision
    ) -> any Transport {
      made.append(true)
      bindings.append(binding)
      return inner.makeTransport(interface: binding, evaluator: evaluator)
    }
  }

  @Suite(
    "M1-055-FOLLOWUP-002 Linux client runtime over LinuxTLSTransport", .serialized,
    .timeLimit(.minutes(1)))
  struct LinuxClientTLSLargeClipboardTests {
    @Test("a 600 KB server clipboard on enter reaches the local clipboard with no reconnect")
    func largeClipboardOnEnter() async throws {
      let group = MultiThreadedEventLoopGroup.singleton
      let tlsServer = try await TLSBarrierServer.start(group: group)
      let address = try #require(ClientServerAddress("127.0.0.1:\(tlsServer.port)"))
      let connector = CountingConnector(
        inner: ClientTLSConnector(server: address, group: group))
      let clipboard = FakeClipboard()
      let lifecycle = FakeLifecycle()
      let output = RecordingOutput()
      var settings = ClientRuntimeSettings(
        server: address, screenName: screenName, interactive: false)
      settings.clock = ManualClock()
      let runtime = ClientRuntime(
        settings: settings,
        backends: ClientBackends(
          injector: FakeInjector(), screen: FakeScreen(), clipboard: clipboard,
          lifecycle: lifecycle, geometry: ClientGeometryCache(testGeometry)),
        connector: connector,
        trustStore: FakeStore([address.peerKey: tlsServer.leafPin]),
        output: output, prompt: { nil })
      let run = Task { await runtime.run() }

      await tlsServer.servers.wait { !$0.isEmpty }
      let server = try #require(tlsServer.servers.all.first)
      #expect(await server.started.value)
      await runtime.manager.waitForState { $0 == .connected }

      // 600 KB of text below the 1 MiB clipboard limit, sent on enter as the Mac server does.
      let text = String(
        (0..<600_000).map { Character(UnicodeScalar(UInt8(0x61 + $0 % 26))) })
      try await server.session.enter(at: NormalizedPoint(x: 0.5, y: 0.5))
      try await server.session.forward(.clipboard(clipboardPayload(text)))
      await clipboard.writes.wait { $0.contains(text) }
      #expect(clipboard.writes.all.contains(text))
      #expect(connector.made.all.count == 1)
      #expect(!output.text.contains("resourceExhausted"))

      runtime.requestTermination(signal: SIGTERM)
      #expect(await finished(run) == .success)
      try? await tlsServer.channel.close()
    }
  }

  // MARK: - M4-NETIF-005 interface commands and settings precedence

  /// Counts reads of the settings file and records writes.
  private final class SettingsSpy: @unchecked Sendable {
    private let lock = NSLock()
    private var readCount = 0
    private var written: [LinuxClientSettingsRecord] = []
    var result: LinuxClientSettingsReadResult

    init(_ result: LinuxClientSettingsReadResult = .absent) {
      self.result = result
    }

    var reads: Int { lock.withLock { readCount } }
    var writes: [LinuxClientSettingsRecord] { lock.withLock { written } }

    func environment(catalog: [LinuxNetworkInterface]? = []) -> ClientInterfaceEnvironment {
      ClientInterfaceEnvironment(
        readSettings: {
          self.lock.withLock {
            self.readCount += 1
            return self.result
          }
        },
        writeSettings: { record in
          self.lock.withLock { self.written.append(record) }
          return true
        },
        catalog: { catalog })
    }
  }

  /// A temporary configuration home with the real settings store.
  private final class SettingsHome: @unchecked Sendable {
    let base: String

    init() {
      base =
        FileManager.default.temporaryDirectory
        .appendingPathComponent("mackvm-netif-\(UUID().uuidString)").path
      precondition(mkdir(base, 0o700) == 0)
    }

    deinit { try? FileManager.default.removeItem(atPath: base) }

    var file: String { base + "/mackvm/client-settings.json" }

    var store: LinuxClientSettingsStore {
      LinuxClientSettingsStore(
        environment: LinuxClientSettingsEnvironment(variables: ["XDG_CONFIG_HOME": base]))
    }

    func environment(catalog: [LinuxNetworkInterface]? = []) -> ClientInterfaceEnvironment {
      let store = store
      return ClientInterfaceEnvironment(
        readSettings: { store.read() }, writeSettings: { store.write($0) }, catalog: { catalog })
    }

    func write(_ content: String, mode: mode_t = 0o600) {
      _ = mkdir(base + "/mackvm", 0o700)
      precondition(FileManager.default.createFile(atPath: file, contents: Data(content.utf8)))
      precondition(chmod(file, mode) == 0)
    }

    var content: String? {
      FileManager.default.contents(atPath: file).map { String(decoding: $0, as: UTF8.self) }
    }
  }

  private let refusedLine = "interface settings refused: unsafe file"
  private let unreadableLine = "interface settings unreadable; using automatic selection"
  /// The interim lines of M4-NETIF-005, removed by M4-NETIF-007: no output may contain them.
  private let interimLines = [
    "strict interface selection is not available in this build; not connecting",
    "the chosen interface is not applied in this build; connecting automatically",
  ]
  private let eth0 = LinuxNetworkInterface(name: "eth0", kind: .wiredEthernet, state: .up)
  private let wlan0 = LinuxNetworkInterface(name: "wlan0", kind: .wifi, state: .down)

  extension ProcessHarness {
    func run(_ arguments: [String], interfaces: ClientInterfaceEnvironment) async
      -> ClientExitCode
    {
      await ClientCommandLine.run(arguments, process: process(), interfaces: interfaces)
    }
  }

  private func connectLine(_ extra: String...) -> [String] {
    ["connect", "mac", "--name", screenName] + extra
  }

  /// Usage errors (exit 64) of the interface options and commands.
  private let interfaceUsageLines: [[String]] = {
    var lines: [[String]] = []
    lines.append(connectLine("--interface=auto", "--strict-interface"))
    lines.append(connectLine("--strict-interface"))
    lines.append(connectLine("--interface", "eth0"))
    lines.append(connectLine("--interface"))
    lines.append(connectLine("--interface="))
    lines.append(connectLine("--interface=-x"))
    lines.append(connectLine("--interface=--strict-interface"))
    lines.append(connectLine("--interface=a b"))
    lines.append(connectLine("--interface=eth0;id"))
    lines.append(connectLine("--interface=\u{E9}th0"))
    lines.append(connectLine("--interface=" + String(repeating: "e", count: 16)))
    lines.append(connectLine("--interface=.."))
    lines.append(connectLine("--interface=eth0", "--interface=eth1"))
    lines.append(connectLine("--interface=eth0", "--strict-interface", "--strict-interface"))
    lines.append(connectLine("--interfaces=eth0"))
    lines.append(["settings"])
    lines.append(["settings", "list"])
    lines.append(["settings", "show", "extra"])
    lines.append(["settings", "set-interface"])
    lines.append(["settings", "set-interface", "auto", "--strict"])
    lines.append(["settings", "set-interface", "-x"])
    lines.append(["settings", "set-interface", "--strict"])
    lines.append(["settings", "set-interface", "--"])
    lines.append(["settings", "set-interface", "--", "--strict"])
    lines.append(["settings", "set-interface", "--", "-x"])
    lines.append(["settings", "set-interface", "--", "--", "eth0"])
    lines.append(["settings", "set-interface", "--", "eth0", "extra"])
    lines.append(["settings", "set-interface", "--", "eth0", "--strict"])
    lines.append(["settings", "set-interface", "--", "auto", "--strict"])
    lines.append(["settings", "set-interface", "--strict", "--", "auto"])
    lines.append(["settings", "set-interface", "eth0", "--strict", "--strict"])
    lines.append(["settings", "set-interface", "eth0", "extra"])
    lines.append(["settings", "set-interface", "--interface=eth0"])
    lines.append(["settings", "set-interface", String(repeating: "e", count: 16)])
    lines.append(["settings", "set-interface", ""])
    lines.append(["interfaces", "extra"])
    lines.append(["interfaces", "--json"])
    lines.append(["interfaces", "--details", "extra"])
    lines.append(["interfaces", "--details", "--details"])
    lines.append(["interfaces", "--details=yes"])
    lines.append(["status", "extra"])
    lines.append(["status", "--json"])
    return lines
  }()

  @Suite("M4-NETIF-005 Linux interface command line", .serialized, .timeLimit(.minutes(1)))
  struct LinuxClientInterfaceCommandLineTests {
    @Test("connect accepts --interface=<name> one token, --strict-interface, and auto")
    func parserAccepts() throws {
      let name = try #require(InterfaceName("eth0"))
      func interface(_ extra: String...) -> InterfacePreference?? {
        guard case .connect(let options)? = ClientConfiguration.parse(connectLine() + extra)
        else { return .none }
        return .some(options.interface)
      }
      #expect(interface() == .some(nil))
      #expect(interface("--interface=eth0") == .some(.named(name, fallback: true)))
      #expect(
        interface("--strict-interface", "--interface=eth0") == .some(.named(name, fallback: false)))
      #expect(interface("--interface=auto") == .some(.automatic))
      #expect(
        interface("--interface=" + String(repeating: "e", count: 15)) != .some(nil))
      #expect(
        ClientConfiguration.parseInterfaceCommand(["settings", "set-interface", "auto"])
          == .command(.settingsSetInterface(.automatic)))
      #expect(
        ClientConfiguration.parseInterfaceCommand(["settings", "set-interface", "eth0", "--strict"])
          == .command(.settingsSetInterface(.named(name, fallback: false))))
      #expect(
        ClientConfiguration.parseInterfaceCommand(["settings", "set-interface", "eth0"])
          == .command(.settingsSetInterface(.named(name, fallback: true))))
      #expect(ClientConfiguration.parseInterfaceCommand(["interfaces"]) == .command(.interfaces))
      #expect(
        ClientConfiguration.parseInterfaceCommand(["settings", "show"]) == .command(.settingsShow))
      #expect(
        ClientConfiguration.parseInterfaceCommand(connectLine()) == .notInterfaceCommand)
      // `--` ends the options (security review F5); `--strict` may come first.
      for line in [
        ["settings", "set-interface", "--", "eth0"],
        ["settings", "set-interface", "--strict", "--", "eth0"],
        ["settings", "set-interface", "--strict", "eth0"],
      ] {
        let strict = line.contains("--strict")
        #expect(
          ClientConfiguration.parseInterfaceCommand(line)
            == .command(.settingsSetInterface(.named(name, fallback: !strict))))
      }
      #expect(
        ClientConfiguration.parseInterfaceCommand(["settings", "set-interface", "--", "auto"])
          == .command(.settingsSetInterface(.automatic)))
      #expect(
        ClientConfiguration.usage.contains("settings set-interface [--strict] [--] <name|auto>"))
      #expect(ClientConfiguration.usage.contains("--interface=<name|auto> [--strict-interface]"))
    }

    @Test("usage errors exit 64 and touch no settings", arguments: interfaceUsageLines)
    func usageMatrix(_ arguments: [String]) async {
      let harness = ProcessHarness()
      let spy = SettingsSpy(.refused)
      #expect(await harness.run(arguments, interfaces: spy.environment(catalog: [eth0])) == .usage)
      #expect(spy.reads == 0)
      #expect(spy.writes.isEmpty)
      #expect(harness.output.lines.all == [.error(ClientConfiguration.usage)])
    }

    @Test("exit codes: interfaces 0 or 1, settings 0 or 78, root refused before any read")
    func exitCodes() async {
      var harness = ProcessHarness()
      let spy = SettingsSpy()
      #expect(await harness.run(["interfaces"], interfaces: spy.environment()) == .success)
      #expect(
        await harness.run(["interfaces"], interfaces: spy.environment(catalog: nil)) == .failure)
      #expect(harness.output.text.contains("the interface list is unavailable"))
      #expect(await harness.run(["settings", "show"], interfaces: spy.environment()) == .success)
      #expect(
        await harness.run(["settings", "set-interface", "auto"], interfaces: spy.environment())
          == .success)
      let failing = ClientInterfaceEnvironment(
        readSettings: { .absent }, writeSettings: { _ in false }, catalog: { [] })
      #expect(
        await harness.run(["settings", "set-interface", "eth0"], interfaces: failing)
          == .trustDecisionNeeded)
      #expect(ClientExitCode.configurationUnusable.rawValue == 78)

      harness.euid = 0
      let rootSpy = SettingsSpy(.refused)
      for arguments in [
        ["interfaces"], ["settings", "show"], ["settings", "set-interface", "eth0"],
        connectLine("--interface=eth0"), connectLine(),
      ] {
        #expect(await harness.run(arguments, interfaces: rootSpy.environment()) == .failure)
      }
      #expect(rootSpy.reads == 0)
      #expect(rootSpy.writes.isEmpty)
    }

    @Test("interfaces prints name, kind and state per line; hostile names never appear")
    func interfacesOutput() async throws {
      let harness = ProcessHarness()
      #expect(
        await harness.run(
          ["interfaces"], interfaces: SettingsSpy().environment(catalog: [eth0, wlan0]))
          == .success)
      #expect(harness.output.lines.all == [.message("eth0\twiredEthernet\tup\nwlan0\twifi\tdown")])

      // The app's catalog applies KVMCore's name rule to whatever sysfs holds.
      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("mackvm-sysfs-\(UUID().uuidString)").path
      precondition(mkdir(root, 0o700) == 0)
      defer { try? FileManager.default.removeItem(atPath: root) }
      let hostile = [
        "auto", "-rf", "--strict", ".hidden", "_x", "a b", "a;b", "a$b", "e\u{E9}", "a\tb",
        String(repeating: "e", count: 16), "en0\nfake\tethernet\tup",
      ]
      let accepted = ["eth0", "en0.1", "Wl-a_n0", String(repeating: "e", count: 15)]
      for name in hostile + accepted {
        precondition(mkdir(root + "/" + name, 0o700) == 0)
      }
      let looked = Recorder<String>()
      let catalog = ClientInterfaceEnvironment.catalog(
        root: root,
        index: { name in
          looked.append(name)
          return 1
        })
      let names = try #require(catalog.interfaces()).map(\.name)
      #expect(names == accepted.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) })
      #expect(Set(looked.all) == Set(accepted))
    }

    @Test("interfaces --details adds a route column: default, none or unknown (M4-NETIF-014)")
    func interfacesDetailsOutput() async {
      #expect(
        ClientConfiguration.parseInterfaceCommand(["interfaces", "--details"])
          == .command(.interfaceDetails))
      #expect(ClientConfiguration.usage.contains("mackvm-client interfaces [--details]"))
      let lan = LinuxNetworkInterface(name: "enp3s0", kind: .wiredEthernet, state: .noAddress)
      let known = ClientInterfaceEnvironment(
        readSettings: { .absent }, writeSettings: { _ in false },
        catalog: { [eth0, lan, wlan0] }, defaultRoutes: { ["eth0", "wlan0"] })
      var harness = ProcessHarness()
      #expect(await harness.run(["interfaces", "--details"], interfaces: known) == .success)
      let expected = [
        "eth0\twiredEthernet\tup\tdefault", "enp3s0\twiredEthernet\tnoAddress\tnone",
        "wlan0\twifi\tdown\tdefault",
      ]
      #expect(harness.output.lines.all == [.message(expected.joined(separator: "\n"))])
      // Without --details the three-column contract is unchanged.
      harness = ProcessHarness()
      #expect(await harness.run(["interfaces"], interfaces: known) == .success)
      #expect(
        harness.output.lines.all == [
          .message("eth0\twiredEthernet\tup\nenp3s0\twiredEthernet\tnoAddress\nwlan0\twifi\tdown")
        ])
      // Unreadable route tables are unknown, never "none".
      harness = ProcessHarness()
      let unknown = ClientInterfaceEnvironment(
        readSettings: { .absent }, writeSettings: { _ in false }, catalog: { [eth0] },
        defaultRoutes: { nil })
      #expect(await harness.run(["interfaces", "--details"], interfaces: unknown) == .success)
      #expect(harness.output.lines.all == [.message("eth0\twiredEthernet\tup\tunknown")])
      harness = ProcessHarness()
      let failing = ClientInterfaceEnvironment(
        readSettings: { .absent }, writeSettings: { _ in false }, catalog: { nil },
        defaultRoutes: { [] })
      #expect(await harness.run(["interfaces", "--details"], interfaces: failing) == .failure)
      #expect(harness.output.text.contains("the interface list is unavailable"))
    }

    @Test("the live catalog through the app lists lo and eth0")
    func liveInterfaces() async throws {
      let harness = ProcessHarness()
      let environment = ClientInterfaceEnvironment(
        readSettings: { .absent }, writeSettings: { _ in false },
        catalog: { ClientInterfaceEnvironment.catalog().interfaces() })
      #expect(await harness.run(["interfaces"], interfaces: environment) == .success)
      let lines = harness.output.text.split(separator: "\n").map(String.init)
      #expect(lines.contains("lo\tloopback\tup"))
      #expect(lines.contains { $0.hasPrefix("eth0\t") })
    }
  }

  @Suite("M4-NETIF-005 Linux interface settings precedence", .serialized, .timeLimit(.minutes(1)))
  struct LinuxClientInterfaceSettingsTests {
    @Test("resolution: flag > file > automatic; refused and unreadable have their own lines")
    func resolution() throws {
      let name = try #require(InterfaceName("eth1"))
      let flag = InterfacePreference.named(name, fallback: false)
      var reads = 0
      let refused = ClientInterfaceResolution.resolve(flag: flag) {
        reads += 1
        return .refused
      }
      #expect(refused == ClientInterfaceResolution(preference: flag, status: nil))
      #expect(
        ClientInterfaceResolution.resolve(flag: .automatic) {
          reads += 1
          return .loaded(LinuxClientSettingsRecord(interface: "eth1", strict: true))
        } == ClientInterfaceResolution(preference: .automatic, status: nil))
      #expect(reads == 0)

      func resolve(_ result: LinuxClientSettingsReadResult) -> ClientInterfaceResolution {
        ClientInterfaceResolution.resolve(flag: nil) { result }
      }
      #expect(resolve(.absent) == ClientInterfaceResolution(preference: .automatic, status: nil))
      #expect(
        resolve(.loaded(LinuxClientSettingsRecord(interface: "eth1", strict: true)))
          == ClientInterfaceResolution(preference: flag, status: nil))
      #expect(
        resolve(.loaded(LinuxClientSettingsRecord(interface: "eth1", strict: false)))
          == ClientInterfaceResolution(preference: .named(name, fallback: true), status: nil))
      #expect(
        resolve(.loaded(LinuxClientSettingsRecord(interface: nil, strict: false)))
          == ClientInterfaceResolution(preference: .automatic, status: nil))
      #expect(
        resolve(.refused)
          == ClientInterfaceResolution(preference: .automatic, status: .interfaceSettingsRefused))
      #expect(
        resolve(.unreadable)
          == ClientInterfaceResolution(preference: .automatic, status: .interfaceSettingsUnreadable)
      )
      for record in [
        LinuxClientSettingsRecord(interface: "eth1", strict: nil),
        LinuxClientSettingsRecord(interface: nil, strict: nil),
        LinuxClientSettingsRecord(interface: "auto", strict: false),
        LinuxClientSettingsRecord(interface: nil, strict: true),
        LinuxClientSettingsRecord(interface: "-x", strict: false),
        LinuxClientSettingsRecord(interface: String(repeating: "e", count: 16), strict: false),
      ] {
        #expect(
          resolve(.loaded(record))
            == ClientInterfaceResolution(
              preference: .automatic, status: .interfaceSettingsUnreadable))
      }
      #expect(ClientStatus.interfaceSettingsRefused.text == refusedLine)
      #expect(ClientStatus.interfaceSettingsUnreadable.text == unreadableLine)
      #expect(refusedLine != unreadableLine)
    }

    @Test("connect with --interface= never reads the file; without it the file's line is shown")
    func connectPrecedence() async throws {
      let name = try #require(InterfaceName("eth0"))
      let store = FakeStore([ClientServerAddress("mac")!.peerKey: serverFingerprint])
      for (flag, preference) in [
        ("--interface=eth0", InterfacePreference.named(name, fallback: true)),
        ("--interface=auto", .automatic),
      ] {
        let harness = ProcessHarness(store: store)
        let spy = SettingsSpy(.refused)
        #expect(await harness.run(connectLine(flag), interfaces: spy.environment()) == .success)
        #expect(spy.reads == 0)
        #expect(!harness.output.text.contains(refusedLine))
        // M4-NETIF-007: the preference reaches the runtime; the interim line is gone.
        #expect(harness.started.all == [preference])
        for line in interimLines { #expect(!harness.output.text.contains(line)) }
      }
      for (result, line) in [
        (LinuxClientSettingsReadResult.refused, refusedLine), (.unreadable, unreadableLine),
      ] {
        let harness = ProcessHarness(store: store)
        let spy = SettingsSpy(result)
        #expect(await harness.run(connectLine(), interfaces: spy.environment()) == .success)
        #expect(spy.reads == 1)
        #expect(harness.output.lines.all.first == .status(line))
        #expect(harness.started.all == [.automatic])
      }
      let harness = ProcessHarness(store: store)
      let spy = SettingsSpy(.loaded(LinuxClientSettingsRecord(interface: "eth0", strict: false)))
      #expect(await harness.run(connectLine(), interfaces: spy.environment()) == .success)
      #expect(spy.reads == 1)
      #expect(harness.started.all == [.named(name, fallback: true)])
      #expect(!harness.output.text.contains("interface settings"))
      for line in interimLines { #expect(!harness.output.text.contains(line)) }
    }

    @Test("M4-NETIF-007: strict from the flag or the file reaches the runtime as strict")
    func strictReachesRuntime() async throws {
      let name = try #require(InterfaceName("eth0"))
      let store = FakeStore([ClientServerAddress("mac")!.peerKey: serverFingerprint])
      let flagged = ProcessHarness(store: store)
      let unread = SettingsSpy(.absent)
      #expect(
        await flagged.run(
          connectLine("--interface=eth0", "--strict-interface"), interfaces: unread.environment())
          == .success)
      #expect(unread.reads == 0)
      #expect(flagged.started.all == [.named(name, fallback: false)])
      #expect(!flagged.xlib.calls.all.isEmpty)

      let filed = ProcessHarness(store: store)
      let spy = SettingsSpy(.loaded(LinuxClientSettingsRecord(interface: "eth0", strict: true)))
      #expect(await filed.run(connectLine(), interfaces: spy.environment()) == .success)
      #expect(filed.started.all == [.named(name, fallback: false)])

      // A flag overrides a strict file.
      let overridden = ProcessHarness(store: store)
      #expect(
        await overridden.run(connectLine("--interface=auto"), interfaces: spy.environment())
          == .success)
      #expect(spy.reads == 1)
      #expect(overridden.started.all == [.automatic])
      for harness in [flagged, filed, overridden] {
        for line in interimLines { #expect(!harness.output.text.contains(line)) }
      }
      #expect(!ClientConfiguration.usage.contains("does not bind"))
    }

    @Test("an unknown or renamed stored kind keeps the interface and shows no kind")
    func unknownStoredKind() async {
      let home = SettingsHome()
      home.write(#"{"interface":"eth0","interfaceKind":"ethernet","strict":false}"#)
      let harness = ProcessHarness()
      #expect(await harness.run(["settings", "show"], interfaces: home.environment()) == .success)
      #expect(
        harness.output.lines.all == [.message("interface=eth0\nkind=\nstrict=false\nfile=ok")])
    }

    @Test("settings show reports a missing file as file=missing")
    func showMissing() async {
      let home = SettingsHome()
      let harness = ProcessHarness()
      #expect(await harness.run(["settings", "show"], interfaces: home.environment()) == .success)
      #expect(
        harness.output.lines.all == [.message("interface=\nkind=\nstrict=false\nfile=missing")])
    }

    @Test("set-interface stores the catalog's kind and strict; auto stores no interface")
    func setInterfaceStoresKind() async {
      let home = SettingsHome()
      let harness = ProcessHarness()
      let environment = home.environment(catalog: [eth0, wlan0])
      #expect(
        await harness.run(
          ["settings", "set-interface", "eth0", "--strict"], interfaces: environment)
          == .success)
      #expect(
        home.content == #"{"interface":"eth0","interfaceKind":"wiredEthernet","strict":true}"#
          + "\n")
      #expect(await harness.run(["settings", "show"], interfaces: environment) == .success)
      #expect(
        harness.output.lines.all.last
          == .message("interface=eth0\nkind=wiredEthernet\nstrict=true\nfile=ok"))

      // A valid name the catalog does not list is stored without a kind.
      #expect(
        await harness.run(["settings", "set-interface", "usb0"], interfaces: environment)
          == .success)
      #expect(home.content == #"{"interface":"usb0","strict":false}"# + "\n")

      #expect(
        await harness.run(["settings", "set-interface", "auto"], interfaces: environment)
          == .success)
      #expect(home.content == #"{"strict":false}"# + "\n")
      #expect(await harness.run(["settings", "show"], interfaces: environment) == .success)
      #expect(harness.output.lines.all.last == .message("interface=\nkind=\nstrict=false\nfile=ok"))
      // The success text never names the interface.
      #expect(!harness.output.lines.all.contains(.message("eth0")))
      #expect(harness.output.lines.all.contains(.message(ClientInterfaceText.saved)))
    }

    @Test("an old file without a kind shows an empty kind, exit 0")
    func showWithoutKind() async {
      let home = SettingsHome()
      home.write(#"{"interface":"eth0","strict":false}"#)
      let harness = ProcessHarness()
      #expect(await harness.run(["settings", "show"], interfaces: home.environment()) == .success)
      #expect(
        harness.output.lines.all == [.message("interface=eth0\nkind=\nstrict=false\nfile=ok")])
    }

    @Test(
      "a corrupt file or a missing strict is automatic with the unreadable line",
      arguments: [
        "{", #"{"interface":"eth0"}"#, #"{"interface":"auto","strict":false}"#,
        #"{"strict":true}"#, #"{"interface":"-x","strict":false}"#,
        #"{"interface":"eth0","strict":false,"interface":"lo"}"#,
        #"{"interface":null,"strict":false}"#,
      ])
    func corruptFile(_ content: String) async {
      let home = SettingsHome()
      home.write(content)
      let harness = ProcessHarness()
      #expect(await harness.run(["settings", "show"], interfaces: home.environment()) == .success)
      #expect(
        harness.output.lines.all == [
          .error(unreadableLine), .message("interface=\nkind=\nstrict=false\nfile=unreadable"),
        ])
      let resolution = ClientInterfaceResolution.resolve(flag: nil) { home.store.read() }
      #expect(
        resolution
          == ClientInterfaceResolution(preference: .automatic, status: .interfaceSettingsUnreadable)
      )
    }

    @Test("a refused file is automatic with the refused line, distinct from unreadable")
    func refusedFile() async {
      let home = SettingsHome()
      home.write(#"{"interface":"eth0","strict":true}"#, mode: 0o666)
      let harness = ProcessHarness()
      #expect(await harness.run(["settings", "show"], interfaces: home.environment()) == .success)
      #expect(
        harness.output.lines.all == [
          .error(refusedLine), .message("interface=\nkind=\nstrict=false\nfile=refused"),
        ])
      let store = FakeStore([ClientServerAddress("mac")!.peerKey: serverFingerprint])
      let connect = ProcessHarness(store: store)
      #expect(await connect.run(connectLine(), interfaces: home.environment()) == .success)
      #expect(connect.output.lines.all.first == .status(refusedLine))
      // No status line or error carries the stored name.
      for entry in harness.output.lines.all + connect.output.lines.all {
        if case .status(let text) = entry { #expect(!text.contains("eth0")) }
        if case .error(let text) = entry { #expect(!text.contains("eth0")) }
      }
    }
  }

  // MARK: - M4-NETIF-007 runtime interface choice, fallback and status file

  private let chosenLine = "connecting through the chosen interface"
  private let missingLine =
    "the chosen interface is missing; connecting automatically for this attempt"
  private let fallbackLine =
    "the chosen interface failed 3 times; connecting automatically until a session established"
    + " this way ends"
  private let strictWaitingLine = "strict: waiting for the chosen interface"
  private let notPermittedLine =
    "the chosen interface cannot be applied: the kernel refused to bind to it"
  private let interfaceLines = [
    chosenLine, missingLine, fallbackLine, strictWaitingLine, notPermittedLine,
  ]

  private let chosenName = InterfaceName("eth0")!
  private let fallbackPreference = InterfacePreference.named(chosenName, fallback: true)
  private let strictPreference = InterfacePreference.named(chosenName, fallback: false)
  private let bound = ClientInterfaceBinding(index: 2, strict: false)
  private let boundStrict = ClientInterfaceBinding(index: 2, strict: true)

  /// A resolver answer the test changes between attempts.
  private final class ResolutionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: LinuxInterfaceResolution

    init(_ value: LinuxInterfaceResolution) {
      current = value
    }

    var value: LinuxInterfaceResolution {
      get { lock.withLock { current } }
      set { lock.withLock { current = newValue } }
    }

    var resolve: @Sendable (InterfaceName) -> LinuxInterfaceResolution {
      { _ in self.value }
    }
  }

  /// A private 0700 `XDG_RUNTIME_DIR` for the status file, removed when the test ends.
  private final class RuntimeDirectory: @unchecked Sendable {
    let base: String

    init() {
      base =
        FileManager.default.temporaryDirectory
        .appendingPathComponent("mackvm-run-\(UUID().uuidString)").path
      precondition(mkdir(base, 0o700) == 0)
      precondition(chmod(base, 0o700) == 0)
    }

    deinit { try? FileManager.default.removeItem(atPath: base) }

    var statusFile: LinuxClientStatusFile {
      LinuxClientStatusFile(variables: ["XDG_RUNTIME_DIR": base])
    }

    /// The record in the file, read directly (#405). `statusFile.read()` once took a shared
    /// lock that could make the client skip its last record; since M4-NETIF-013 it takes no
    /// lock either. The writer replaces the file by rename, so a read sees one whole record.
    var record: LinuxClientStatusRecord? {
      FileManager.default.contents(atPath: base + "/mackvm-client/status")
        .flatMap { LinuxClientStatusFile.parse(Array($0)) }
    }

    var content: String {
      FileManager.default.contents(atPath: base + "/mackvm-client/status")
        .map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
  }

  /// Ends every backoff wait of `manager` on `clock` until `condition` holds; `false` after
  /// 20 s. Only a registered sleep of the waiting delay is fired, so no wait is lost.
  private func drive(
    _ manager: ReconnectManager, _ clock: ManualClock, until condition: () -> Bool
  ) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(20)
    while !condition() {
      guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
      if case .waiting(_, let delay) = await manager.state, clock.isSleeping(delay) {
        clock.fire(duration: delay)
      }
      try? await Task.sleep(for: .milliseconds(2))
    }
    return true
  }

  extension Harness {
    /// Drives the backoff until `count` transports were made, and returns their bindings.
    func attempts(_ count: Int) async throws -> [ClientInterfaceBinding?] {
      let connector = connector
      try #require(
        await drive(runtime.manager, clock) { connector.bindings.all.count >= count },
        "\(connector.bindings.all.count) of \(count) attempts")
      return Array(connector.bindings.all.prefix(count))
    }

    func count(_ line: String) -> Int {
      output.lines.all.filter { $0 == .status(line) }.count
    }
  }

  /// Every frozen code, from the contract enums, so a new case is covered without editing.
  private let everyCode: [CoreErrorCode] = {
    var codes: [CoreErrorCode] = []
    codes += CancellationReason.allCases.map { .cancellation($0) }
    codes += TimeoutErrorCode.allCases.map { .timeout($0) }
    codes += TransportErrorCode.allCases.map { .transport($0) }
    codes += ProtocolErrorCode.allCases.map { .protocolViolation($0) }
    codes += SecurityErrorCode.allCases.map { .security($0) }
    codes += PermissionErrorCode.allCases.map { .permission($0) }
    codes += InputSafetyErrorCode.allCases.map { .inputSafety($0) }
    codes += ClipboardErrorCode.allCases.map { .clipboard($0) }
    codes += LifecycleErrorCode.allCases.map { .lifecycle($0) }
    codes += InternalErrorCode.allCases.map { .internalFailure($0) }
    return codes
  }()

  /// The ADR's counting table, written out again with exhaustive switches and no `default`:
  /// only the three connect-phase codes count.
  private func countsTowardFallback(_ code: CoreErrorCode) -> Bool {
    switch code {
    case .transport(let value):
      switch value {
      case .unavailable, .refused: true
      case .disconnected, .reset, .resourceExhausted: false
      }
    case .timeout(let value):
      switch value {
      case .connect: true
      case .handshake, .read, .write, .keepalive, .cleanup: false
      }
    case .cancellation(let value):
      switch value {
      case .requested, .superseded, .shutdown: false
      }
    case .protocolViolation(let value):
      switch value {
      case .malformed, .oversized, .unsupportedVersion, .unsupportedMessage, .invariantViolation:
        false
      }
    case .security(let value):
      switch value {
      case .identityUnknown, .identityChanged, .identityRevoked, .trustRejected,
        .secureStorageUnavailable:
        false
      }
    case .permission(let value):
      switch value {
      case .accessibilityDenied, .capabilityUnavailable: false
      }
    case .inputSafety(let value):
      switch value {
      case .cleanupRequired, .cleanupPartial, .cleanupFailed, .localStateRestoreFailed: false
      }
    case .clipboard(let value):
      switch value {
      case .unsupportedType, .invalidUTF8, .oversized, .loopRejected: false
      }
    case .lifecycle(let value):
      switch value {
      case .sleep, .wake, .termination, .subsystemUnavailable: false
      }
    case .internalFailure(let value):
      switch value {
      case .unclassified, .preconditionFailed, .stateInvariantViolation: false
      }
    }
  }

  @Suite(
    "M4-NETIF-007 Linux client interface fallback", .serialized, .timeLimit(.minutes(1)))
  struct LinuxClientInterfaceFallbackTests {
    @Test("automatic binds nothing, prints no interface line, and the status file says so")
    func automaticBindsNothing() async throws {
      let directory = RuntimeDirectory()
      let harness = Harness(statusFile: directory.statusFile)
      let run = harness.start()
      _ = try await harness.readyServer(0)
      #expect(harness.connector.bindings.all == [nil])
      for line in interfaceLines { #expect(harness.count(line) == 0) }
      #expect(
        await within(seconds: 5) {
          directory.record == LinuxClientStatusRecord(connection: .connected, interface: .automatic)
        })
      harness.runtime.requestTermination(signal: SIGTERM)
      #expect(await finished(run) == .success)
      #expect(
        directory.record == LinuxClientStatusRecord(connection: .stopped, interface: .automatic))
    }

    @Test(
      "RED: 3 connect failures on the chosen interface, then automatic, connected; the status file shows the fallback"
    )
    func fallbackAfterThreeFailures() async throws {
      let directory = RuntimeDirectory()
      let harness = Harness(interface: fallbackPreference, statusFile: directory.statusFile)
      harness.connector.scriptBound([], then: .timeout(.connect))
      let run = harness.start()
      #expect(try await harness.attempts(4) == [bound, bound, bound, nil])
      _ = try await harness.readyServer(0)
      #expect(harness.count(chosenLine) == 3)
      #expect(harness.count(fallbackLine) == 1)
      #expect(
        await within(seconds: 5) {
          directory.record
            == LinuxClientStatusRecord(connection: .connected, interface: .fallbackAfterFailures)
        })
      #expect(!directory.content.contains("eth0"))
      #expect(directory.content.hasPrefix(#"{"schemaVersion":1,"#))
      for entry in harness.output.lines.all {
        if case .status(let text) = entry { #expect(!text.contains("eth0")) }
      }
      harness.runtime.requestTermination(signal: SIGTERM)
      #expect(await finished(run) == .success)
    }

    @Test(
      "RED: after the fallback session ends, the next attempt uses the chosen interface with a fresh counter"
    )
    func returnsAfterSessionEnds() async throws {
      let harness = Harness(interface: fallbackPreference)
      harness.connector.scriptBound([], then: .timeout(.connect))
      let run = harness.start()
      #expect(try await harness.attempts(4) == [bound, bound, bound, nil])
      let first = try await harness.readyServer(0)

      // The live session reached by fallback is never dropped to return; it ends on its own.
      await first.session.close(reason: .userRequested)
      #expect(try await harness.attempts(5)[4] == bound)
      // A fresh counter: three more counted failures before the next fallback.
      #expect(try await harness.attempts(8)[5...] == [bound, bound, nil])
      _ = try await harness.readyServer(1)
      #expect(harness.count(fallbackLine) == 2)
      harness.runtime.requestTermination(signal: SIGTERM)
      #expect(await finished(run) == .success)
    }

    @Test(
      "review F1: a fallback session that ends with an error also returns to the chosen interface",
      arguments: [CoreErrorCode.transport(.disconnected), .transport(.reset)])
    func returnsAfterSessionFails(_ code: CoreErrorCode) async throws {
      let harness = Harness(interface: fallbackPreference)
      harness.connector.scriptBound([], then: .timeout(.connect))
      let run = harness.start()
      #expect(try await harness.attempts(4) == [bound, bound, bound, nil])
      let first = try await harness.readyServer(0)

      // The connection breaks: the session ends through the attempt's error path.
      first.client.fail(code)
      #expect(try await harness.attempts(5)[4] == bound)
      #expect(harness.output.text.contains("connection ended (\(ClientReport.name(of: code)))"))
      #expect(try await harness.attempts(8)[5...] == [bound, bound, nil])
      _ = try await harness.readyServer(1)
      #expect(harness.count(fallbackLine) == 2)
      harness.runtime.requestTermination(signal: SIGTERM)
      #expect(await finished(run) == .success)
    }

    @Test("O2: a chosen interface that is up without a usable address is automatic at once")
    func noUsableAddressIsAutomatic() async throws {
      let resolver = LinuxInterfaceResolver(
        index: { _ in 2 }, flags: { _ in 0x1 | 0x40 }, hasAddress: { _ in false },
        bindProbe: { _ in 0 })
      let harness = Harness(
        interface: fallbackPreference, resolve: { resolver.resolve($0.rawValue) })
      let run = harness.start()
      _ = try await harness.readyServer(0)
      #expect(harness.connector.bindings.all == [nil])
      #expect(harness.count(missingLine) == 1)
      harness.runtime.requestTermination(signal: SIGTERM)
      #expect(await finished(run) == .success)
    }

    @Test(
      "RED: a new ReconnectManager generation (a wake) returns to the chosen interface with a fresh counter"
    )
    func returnsOnNewGeneration() async throws {
      let harness = Harness(interface: fallbackPreference)
      harness.connector.scriptBound([], then: .timeout(.connect))
      let run = harness.start()
      #expect(try await harness.attempts(4) == [bound, bound, bound, nil])
      _ = try await harness.readyServer(0)

      // The new generation's first attempt starts at once; no backoff is driven meanwhile, so
      // no attempt of the old generation can start.
      harness.lifecycle.continuation.yield(.didResume)
      await harness.connector.bindings.wait { $0.count >= 5 }
      #expect(try await harness.attempts(5)[4] == bound)
      #expect(try await harness.attempts(8)[5...] == [bound, bound, nil])
      _ = try await harness.readyServer(1)

      // Two counted failures, then a new generation: the count starts again from zero.
      await harness.connector.servers.all[1].session.close(reason: .userRequested)
      #expect(try await harness.attempts(10)[8...] == [bound, bound])
      harness.lifecycle.continuation.yield(.didResume)
      await harness.connector.bindings.wait { $0.count >= 11 }
      #expect(try await harness.attempts(13)[10...] == [bound, bound, bound])
      #expect(try await harness.attempts(14)[13] == nil)
      harness.runtime.requestTermination(signal: SIGTERM)
      #expect(await finished(run) == .success)
    }

    @Test(
      "RED: a TLS stall, a disconnect or a reset after TCP never counts",
      arguments: [
        CoreErrorCode.timeout(.handshake), .transport(.disconnected), .transport(.reset),
      ])
    func postTCPFailuresNeverCount(_ code: CoreErrorCode) async throws {
      let directory = RuntimeDirectory()
      let harness = Harness(interface: fallbackPreference, statusFile: directory.statusFile)
      harness.connector.scriptBound([], then: code)
      let run = harness.start()
      #expect(try await harness.attempts(6) == Array(repeating: bound, count: 6))
      #expect(harness.count(fallbackLine) == 0)
      #expect(directory.record?.interface == .chosenInterface)
      harness.runtime.requestTermination(signal: SIGTERM)
      #expect(await finished(run) == .success)
    }

    @Test("RED: an unknown identity on the chosen interface still exits 78, with no fallback")
    func trustUnknownExits78() async throws {
      let harness = Harness(trusted: nil, interface: fallbackPreference)
      // Two counted failures, then the chosen interface reaches the server, which presents an
      // identity this client does not trust.
      harness.connector.scriptBound([.timeout(.connect), .transport(.refused), nil], then: nil)
      let run = harness.start()
      _ = try await harness.attempts(3)
      #expect(await finished(run) == .trustDecisionNeeded)
      #expect(harness.connector.bindings.all == [bound, bound, bound])
      #expect(harness.count(fallbackLine) == 0)
      #expect(harness.store.writes == 0)
      #expect(harness.output.text.contains("stopped (security.identityUnknown)"))
    }

    @Test("RED: strict never falls back: counted failures, a missing interface, EPERM")
    func strictNeverFallsBack() async throws {
      let directory = RuntimeDirectory()
      let resolution = ResolutionBox(.available(index: 2))
      let harness = Harness(
        interface: strictPreference, resolve: resolution.resolve,
        statusFile: directory.statusFile)
      harness.connector.scriptBound([], then: .transport(.unavailable))
      let run = harness.start()
      #expect(try await harness.attempts(6) == Array(repeating: boundStrict, count: 6))

      // Missing: an ordinary failed attempt under the backoff, with no transport at all.
      resolution.value = .missing
      try #require(
        await drive(harness.runtime.manager, harness.clock) {
          harness.count(strictWaitingLine) >= 3
        })
      #expect(harness.connector.bindings.all.count <= 7)
      #expect(directory.record?.interface == .strictWaiting)

      // EPERM: still bound and strict, with its own line.
      resolution.value = .bindingNotPermitted(index: 2)
      let seen = harness.connector.bindings.all.count
      #expect(try await harness.attempts(seen + 3)[seen...].allSatisfy { $0 == boundStrict })
      #expect(harness.count(notPermittedLine) >= 2)

      // Back and working: strict connects through the chosen interface.
      resolution.value = .available(index: 2)
      harness.connector.scriptBound([], then: nil)
      try #require(
        await drive(harness.runtime.manager, harness.clock) {
          !harness.connector.servers.all.isEmpty
        })
      _ = try await harness.readyServer(0)
      #expect(harness.connector.bindings.all.last == boundStrict)
      #expect(!harness.connector.bindings.all.contains(nil))
      #expect(!harness.connector.bindings.all.contains(bound))
      #expect(harness.count(fallbackLine) == 0)
      #expect(harness.count(missingLine) == 0)
      #expect(
        await within(seconds: 5) {
          directory.record
            == LinuxClientStatusRecord(connection: .connected, interface: .chosenInterface)
        })
      harness.runtime.requestTermination(signal: SIGTERM)
      #expect(await finished(run) == .success)
    }

    @Test("a missing interface connects automatically for that attempt only, and never counts")
    func missingInterfaceThisAttemptOnly() async throws {
      let directory = RuntimeDirectory()
      let resolution = ResolutionBox(.available(index: 2))
      let harness = Harness(
        interface: fallbackPreference, resolve: resolution.resolve,
        statusFile: directory.statusFile)
      harness.connector.scriptBound([.timeout(.connect), .timeout(.connect)], then: nil)
      let run = harness.start()
      #expect(try await harness.attempts(2) == [bound, bound])
      resolution.value = .missing
      #expect(try await harness.attempts(3)[2] == nil)
      let first = try await harness.readyServer(0)
      #expect(harness.count(missingLine) == 1)
      #expect(
        await within(seconds: 5) {
          directory.record
            == LinuxClientStatusRecord(connection: .connected, interface: .chosenInterfaceMissing)
        })

      // Two counted failures before the missing attempt did not carry over into a fallback:
      // the session ended, the interface is back, and one more failure is not the third.
      resolution.value = .available(index: 2)
      harness.connector.scriptBound([.timeout(.connect)], then: nil)
      await first.session.close(reason: .userRequested)
      #expect(try await harness.attempts(5)[3...] == [bound, bound])
      _ = try await harness.readyServer(1)
      #expect(harness.count(fallbackLine) == 0)
      harness.runtime.requestTermination(signal: SIGTERM)
      #expect(await finished(run) == .success)
    }

    @Test(
      "RED: EPERM (Linux before 5.7) shows its own status, in the status file too, then falls back")
    func bindingNotPermitted() async throws {
      let directory = RuntimeDirectory()
      let harness = Harness(
        interface: fallbackPreference, resolve: { _ in .bindingNotPermitted(index: 2) },
        statusFile: directory.statusFile)
      // EPERM reaches the runtime from the transport as transport(.unavailable), a counted code.
      harness.connector.scriptBound([], then: .transport(.unavailable))
      let run = harness.start()
      #expect(try await harness.attempts(2) == [bound, bound])
      #expect(directory.record?.interface == .bindingNotPermitted)
      #expect(try await harness.attempts(4) == [bound, bound, bound, nil])
      _ = try await harness.readyServer(0)
      #expect(harness.count(notPermittedLine) == 3)
      #expect(harness.count(chosenLine) == 0)
      #expect(harness.count(fallbackLine) == 1)
      #expect(ClientStatus.interfaceBindingNotPermitted.text == notPermittedLine)
      #expect(!notPermittedLine.contains("eth0"))
      harness.runtime.requestTermination(signal: SIGTERM)
      #expect(await finished(run) == .success)
    }

    @Test(
      "RED: the counting table over every frozen code, through the runtime", arguments: everyCode)
    func countingTable(_ code: CoreErrorCode) async throws {
      #expect(
        (InterfaceFallbackPolicy.counting(for: code) == .counted) == countsTowardFallback(code))
      let harness = Harness(interface: fallbackPreference)
      harness.connector.scriptBound([code, code, code], then: nil)
      let run = harness.start()
      let fourth = try await harness.attempts(4)[3]
      #expect(fourth == (countsTowardFallback(code) ? nil : bound), "\(code)")
      harness.runtime.requestTermination(signal: SIGTERM)
      #expect(await finished(run) == .success)
    }

    @Test("the fixed texts of the ADR's client vocabulary, with the frozen threshold")
    func vocabulary() {
      #expect(InterfaceFallbackPolicy.clientFailureThreshold == 3)
      #expect(ClientStatus.interfaceChosen.text == chosenLine)
      #expect(ClientStatus.interfaceMissing.text == missingLine)
      #expect(ClientStatus.interfaceFallback.text == fallbackLine)
      #expect(ClientStatus.interfaceStrictWaiting.text == strictWaitingLine)
      #expect(ClientStatus.interfaceBindingNotPermitted.text == notPermittedLine)
      #expect(Set(interfaceLines).count == interfaceLines.count)
    }
  }

  // MARK: - M4-NETIF-007 the real transport

  @Suite(
    "M4-NETIF-007 Linux client fallback over LinuxTLSTransport", .serialized,
    .timeLimit(.minutes(1)))
  struct LinuxClientTLSInterfaceFallbackTests {
    @Test(
      "RED: preferred eth0 with a loopback TLS server: 3 failures, fallback, connected",
      .enabled(if: if_nametoindex("eth0") > 0))
    func eth0FallsBackToLoopback() async throws {
      let group = MultiThreadedEventLoopGroup.singleton
      let tlsServer = try await TLSBarrierServer.start(group: group)
      let address = try #require(ClientServerAddress("127.0.0.1:\(tlsServer.port)"))
      let connector = CountingConnector(
        inner: ClientTLSConnector(
          server: address, group: group, connectTimeout: .milliseconds(500)))
      let directory = RuntimeDirectory()
      let output = RecordingOutput()
      let clock = ManualClock()
      var settings = ClientRuntimeSettings(
        server: address, screenName: screenName, interactive: false)
      settings.clock = clock
      settings.interface = fallbackPreference
      // The live resolver: if_nametoindex, SIOCGIFFLAGS and the binding probe.
      let runtime = ClientRuntime(
        settings: settings,
        backends: ClientBackends(
          injector: FakeInjector(), screen: FakeScreen(), clipboard: FakeClipboard(),
          lifecycle: FakeLifecycle(), geometry: ClientGeometryCache(testGeometry)),
        connector: connector,
        trustStore: FakeStore([address.peerKey: tlsServer.leafPin]),
        output: ClientStatusFileOutput(inner: output, file: directory.statusFile),
        prompt: { nil })
      let run = Task { await runtime.run() }

      try #require(await drive(runtime.manager, clock) { connector.bindings.all.count >= 4 })
      let eth0 = ClientInterfaceBinding(index: if_nametoindex("eth0"), strict: false)
      #expect(Array(connector.bindings.all.prefix(4)) == [eth0, eth0, eth0, nil])
      await tlsServer.servers.wait { !$0.isEmpty }
      #expect(tlsServer.servers.all.count == 1)
      await runtime.manager.waitForState { $0 == .connected }
      #expect(output.text.contains("connection ended (timeout.connect)"))
      #expect(output.lines.all.contains(.status(fallbackLine)))
      #expect(
        await within(seconds: 5) {
          directory.record
            == LinuxClientStatusRecord(connection: .connected, interface: .fallbackAfterFailures)
        })
      #expect(!directory.content.contains("eth0"))

      runtime.requestTermination(signal: SIGTERM)
      #expect(await finished(run) == .success)
      try? await tlsServer.channel.close()
    }
  }

  // MARK: - M4-NETIF-007 `mackvm-client status`

  @Suite("M4-NETIF-007 Linux client status command", .serialized, .timeLimit(.minutes(1)))
  struct LinuxClientStatusCommandTests {
    private func environment(_ directory: RuntimeDirectory) -> ClientInterfaceEnvironment {
      ClientInterfaceEnvironment(
        readSettings: { .absent }, writeSettings: { _ in false }, catalog: { [] },
        statusFile: directory.statusFile)
    }

    @Test("status prints the fixed texts of a valid file, exit 0")
    func statusPrintsFixedText() async {
      let directory = RuntimeDirectory()
      #expect(
        directory.statusFile.write(
          LinuxClientStatusRecord(connection: .connected, interface: .fallbackAfterFailures)))
      let harness = ProcessHarness()
      #expect(await harness.run(["status"], interfaces: environment(directory)) == .success)
      #expect(
        harness.output.lines.all == [
          .message("connection: connected\ninterface: \(fallbackLine)")
        ])
      #expect(ClientConfiguration.parseInterfaceCommand(["status"]) == .command(.status))
      #expect(ClientConfiguration.usage.contains("mackvm-client status"))
    }

    @Test("every state has one fixed text; none names an interface")
    func everyStateText() {
      var seen = Set<String>()
      for connection in LinuxClientConnectionState.allCases {
        for interface in LinuxClientInterfaceState.allCases {
          let text = ClientInterfaceText.status(
            LinuxClientStatusRecord(connection: connection, interface: interface))
          #expect(seen.insert(text).inserted)
          #expect(!text.contains("eth0"))
        }
      }
    }

    @Test("no file, a refused file and an unreadable file each have their own text, exit 1")
    func statusFailures() async {
      let missing = RuntimeDirectory()
      let harness = ProcessHarness()
      #expect(await harness.run(["status"], interfaces: environment(missing)) == .failure)
      #expect(harness.output.lines.all.last == .message(ClientInterfaceText.statusAbsent))

      let refused = RuntimeDirectory()
      precondition(chmod(refused.base, 0o755) == 0)
      #expect(await harness.run(["status"], interfaces: environment(refused)) == .failure)
      #expect(harness.output.lines.all.last == .message(ClientInterfaceText.statusRefused))

      let unreadable = RuntimeDirectory()
      precondition(mkdir(unreadable.base + "/mackvm-client", 0o700) == 0)
      precondition(
        FileManager.default.createFile(
          atPath: unreadable.base + "/mackvm-client/status", contents: Data("{".utf8)))
      precondition(chmod(unreadable.base + "/mackvm-client/status", 0o600) == 0)
      #expect(await harness.run(["status"], interfaces: environment(unreadable)) == .failure)
      #expect(harness.output.lines.all.last == .message(ClientInterfaceText.statusUnreadable))
      #expect(
        Set([
          ClientInterfaceText.statusAbsent, ClientInterfaceText.statusRefused,
          ClientInterfaceText.statusUnreadable,
        ]).count == 3)

      // M4-NETIF-013: `status` takes no lock, so a lock held elsewhere never hides the file.
      let held = RuntimeDirectory()
      let connected = LinuxClientStatusRecord(connection: .connected, interface: .automatic)
      #expect(held.statusFile.write(connected))
      let holder = open(held.base + "/mackvm-client", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
      precondition(holder >= 0 && flock(holder, LOCK_EX) == 0)
      #expect(await harness.run(["status"], interfaces: environment(held)) == .success)
      #expect(harness.output.lines.all.last == .message(ClientInterfaceText.status(connected)))
      close(holder)

      var root = ProcessHarness()
      root.euid = 0
      #expect(await root.run(["status"], interfaces: environment(missing)) == .failure)
      #expect(root.output.lines.all == [.error(ClientTrustText.rootUnsupported)])
    }

    @Test("L-2: a held status-file lock never blocks a status line; the next line writes it")
    func statusLineNeverBlocks() async {
      let directory = RuntimeDirectory()
      let inner = RecordingOutput()
      let output = ClientStatusFileOutput(inner: inner, file: directory.statusFile)
      output.status(.starting)
      #expect(
        directory.record == LinuxClientStatusRecord(connection: .starting, interface: .automatic))
      let holder = open(directory.base + "/mackvm-client", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
      precondition(holder >= 0 && flock(holder, LOCK_EX) == 0)
      let started = ContinuousClock.now
      output.status(.connected)
      #expect(ContinuousClock.now - started < .milliseconds(200))
      #expect(inner.lines.all.last == .status(ClientStatus.connected.text))
      close(holder)
      // Any later line, even one that changes no state, writes the pending record.
      output.status(.screenActive)
      #expect(
        directory.record == LinuxClientStatusRecord(connection: .connected, interface: .automatic))
    }

    @Test("M4-NETIF-013: a status read that overlaps the connected write leaves no stale file")
    func statusReadOverlapsConnectedWrite() async {
      let directory = RuntimeDirectory()
      let inner = RecordingOutput()
      let output = ClientStatusFileOutput(inner: inner, file: directory.statusFile)
      output.status(.starting)
      output.status(.connecting)
      #expect(
        directory.record
          == LinuxClientStatusRecord(connection: .connecting, interface: .automatic))
      // The settings dialog runs `status` while the client prints `connected`, its last line
      // for the session: the write lands inside the production read.
      let reading = LinuxClientStatusFile(
        variables: ["XDG_RUNTIME_DIR": directory.base], whileReading: { output.status(.connected) })
      let harness = ProcessHarness()
      let status = await harness.run(
        ["status"],
        interfaces: ClientInterfaceEnvironment(
          readSettings: { .absent }, writeSettings: { _ in false }, catalog: { [] },
          statusFile: reading))
      #expect(inner.lines.all.last == .status(ClientStatus.connected.text))
      let connected = LinuxClientStatusRecord(connection: .connected, interface: .automatic)
      // No further status line comes; the file must already hold the last state.
      #expect(directory.record == connected)
      #expect(status == .success)
      #expect(harness.output.lines.all == [.message(ClientInterfaceText.status(connected))])
    }

    @Test("connect writes the status file; a refused settings file is visible in it")
    func connectWritesStatus() async {
      let directory = RuntimeDirectory()
      let store = FakeStore([ClientServerAddress("mac")!.peerKey: serverFingerprint])
      let harness = ProcessHarness(store: store)
      let refused = ClientInterfaceEnvironment(
        readSettings: { .refused }, writeSettings: { _ in false }, catalog: { [] },
        statusFile: directory.statusFile)
      #expect(await harness.run(connectLine(), interfaces: refused) == .success)
      #expect(
        directory.record
          == LinuxClientStatusRecord(connection: .stopped, interface: .settingsRefused))

      let unreadable = ClientInterfaceEnvironment(
        readSettings: { .unreadable }, writeSettings: { _ in false }, catalog: { [] },
        statusFile: directory.statusFile)
      #expect(await harness.run(connectLine(), interfaces: unreadable) == .success)
      #expect(
        directory.record
          == LinuxClientStatusRecord(connection: .stopped, interface: .settingsUnreadable))

      let status = ProcessHarness()
      #expect(await status.run(["status"], interfaces: environment(directory)) == .success)
      #expect(
        status.output.lines.all == [
          .message("connection: stopped\ninterface: \(unreadableLine)")
        ])
    }
  }
#endif
