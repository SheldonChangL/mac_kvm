// TLS listener for the Barrier server role (M2-024). The protocol module only sees
// abstract transports (M1-ARCH-001), so the socket lives here: each accepted
// connection becomes a not yet connected `MacTLSTransport` whose `connect()` runs
// the server side of the handshake with the Keychain identity. Client
// certificates are not requested; which client may stay is decided by the
// Barrier screen-name allowlist after the handshake. The backlog of unclaimed
// connections is bounded, and a connection beyond it is cancelled at once.
//
// M4-NETIF-004 adds the interface scope (`requiredInterface`, which the tests show refuses
// inbound connections addressed to any other interface), tells a port in use apart from
// every other listener failure, and lets the owner wait until the port is released, so a
// swap between listeners on the same port never overlaps. `allowLocalEndpointReuse` stays
// off: the swap tests pass without it.

import Foundation
import KVMContracts
import Network
import Security

/// Which interfaces the listener binds.
package enum MacTLSServerListenerScope: Equatable, Sendable {
  /// Loopback only, for local relays and tests.
  case loopback
  /// Every interface, for clients on the network.
  case anyInterface
  /// Only the given interface (M4-NETIF-004): `NWParameters.requiredInterface`. A
  /// connection addressed to another interface is refused.
  case interface(NWInterface)
}

/// Why a listener ended on its own. Carries no platform detail.
package enum MacTLSServerListenerFailure: Equatable, Sendable {
  /// `EADDRINUSE`: the port is taken. Always fatal for the server.
  case addressInUse
  /// Any other failure, including a lost interface.
  case other
}

/// Accepts TLS connections on one TCP port.
///
/// State lives behind one `NSLock`, hence `@unchecked Sendable`. No closure or
/// continuation runs while the lock is held. Nothing logs, and no failure
/// carries an address, port or platform diagnostic.
package final class MacTLSServerListener: @unchecked Sendable {
  /// Accepted connections not yet taken by the consumer.
  static let backlogLimit = 4

  /// Accepted, not yet connected transports. Finishes when the listener stops
  /// or fails.
  package let connections: AsyncStream<MacTLSTransport>

  private enum Phase {
    case idle
    case starting(NWListener, CheckedContinuation<Result<Void, CoreError>, Never>?)
    case ready(NWListener)
    case stopped
  }

  private let port: UInt16
  private let scope: MacTLSServerListenerScope
  private let protocolParameters: @Sendable () -> NWParameters?
  private let continuation: AsyncStream<MacTLSTransport>.Continuation
  private let queue = DispatchQueue(label: "MacPlatform.MacTLSServerListener")
  private let lock = NSLock()
  private var phase = Phase.idle
  private var recordedFailure: MacTLSServerListenerFailure?
  /// True once no socket of this listener can hold the port: it never made an
  /// `NWListener`, or its `NWListener` reached `.cancelled`.
  private var released = true
  /// True once `NWListener.start(queue:)` was called; before that a cancel
  /// delivers no `.cancelled` state, and nothing is bound.
  private var listenerStarted = false
  private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

  package convenience init(
    port: UInt16, scope: MacTLSServerListenerScope, identity: MacServerIdentity
  ) {
    self.init(port: port, scope: scope, protocolParameters: { Self.tlsParameters(identity) })
  }

  /// Test seam: the protocol stack without the scope. Production always uses TLS.
  init(
    port: UInt16, scope: MacTLSServerListenerScope,
    protocolParameters: @escaping @Sendable () -> NWParameters?
  ) {
    self.port = port
    self.scope = scope
    self.protocolParameters = protocolParameters
    (connections, continuation) = AsyncStream.makeStream(
      of: MacTLSTransport.self, bufferingPolicy: .bufferingOldest(Self.backlogLimit))
  }

  /// Why the listener ended on its own; `nil` while it runs and after a stop by
  /// the owner. Read it after `start()` throws or after `connections` finishes.
  package var failure: MacTLSServerListenerFailure? {
    lock.withLock { recordedFailure }
  }

  private static func tlsParameters(_ identity: MacServerIdentity) -> NWParameters? {
    guard let localIdentity = sec_identity_create(identity.secIdentity) else { return nil }
    let tls = NWProtocolTLS.Options()
    sec_protocol_options_set_local_identity(tls.securityProtocolOptions, localIdentity)
    sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
    sec_protocol_options_set_peer_authentication_required(tls.securityProtocolOptions, false)
    let tcp = NWProtocolTCP.Options()
    // Input frames are a few bytes each; Nagle would hold them back.
    tcp.noDelay = true
    return NWParameters(tls: tls, tcp: tcp)
  }

  /// Restricts `parameters` to `scope`. Peer-to-peer stays off in every scope, and
  /// nothing is advertised.
  static func applyScope(_ scope: MacTLSServerListenerScope, to parameters: NWParameters) {
    parameters.includePeerToPeer = false
    switch scope {
    case .anyInterface:
      break
    case .loopback:
      parameters.requiredInterfaceType = .loopback
    case .interface(let interface):
      parameters.requiredInterface = interface
    }
  }

  /// Only `EADDRINUSE` is a port in use; everything else is `.other`.
  static func failure(for error: NWError) -> MacTLSServerListenerFailure {
    if case .posix(let code) = error, code == .EADDRINUSE { return .addressInUse }
    return .other
  }

  /// Binds and starts listening. Fails if the port is unusable or already
  /// bound (then `failure` is `.addressInUse`), or if called twice.
  package func start() async throws(CoreError) {
    guard port != 0, let endpointPort = NWEndpoint.Port(rawValue: port),
      let parameters = protocolParameters()
    else { throw Self.unavailableFailure }
    Self.applyScope(scope, to: parameters)

    let listener: NWListener
    do {
      listener = try NWListener(using: parameters, on: endpointPort)
    } catch {
      throw Self.unavailableFailure
    }
    let claimed: Bool = lock.withLock {
      guard case .idle = phase else { return false }
      phase = .starting(listener, nil)
      released = false
      return true
    }
    guard claimed else {
      listener.cancel()
      throw Self.misuseFailure
    }

    listener.newConnectionHandler = { [weak self] connection in
      guard let self else {
        connection.cancel()
        return
      }
      self.accept(connection)
    }
    listener.stateUpdateHandler = { [weak self] state in self?.handle(state) }

    let outcome: Result<Void, CoreError> = await withTaskCancellationHandler {
      await withCheckedContinuation { waiter in
        let installed: Bool = lock.withLock {
          guard case .starting(let current, nil) = phase else { return false }
          phase = .starting(current, waiter)
          listenerStarted = true
          return true
        }
        guard installed else {
          waiter.resume(returning: .failure(Self.cancellationFailure))
          return
        }
        listener.start(queue: queue)
      }
    } onCancel: { [weak self] in
      self?.stop()
    }
    try outcome.get()
  }

  /// Stops listening and finishes `connections`. Transports already handed
  /// out stay with their owners. Idempotent.
  package func stop() {
    end(with: Self.cancellationFailure)
  }

  /// Returns once this listener no longer holds the port. Call it after `stop()`
  /// (or after a failure) before another listener binds the same port: Network
  /// framework closes the socket asynchronously, and a bind before that fails
  /// with `EADDRINUSE`. Returns at once for a listener that never bound.
  package func stopped() async {
    await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
      let done: Bool = lock.withLock {
        if released { return true }
        releaseWaiters.append(waiter)
        return false
      }
      if done { waiter.resume() }
    }
  }

  private func markReleased() {
    let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
      released = true
      defer { releaseWaiters = [] }
      return releaseWaiters
    }
    for waiter in waiters { waiter.resume() }
  }

  /// Moves to the terminal state once: a pending `start()` gets `failure`.
  private func end(with failure: CoreError) {
    let ended: (NWListener?, CheckedContinuation<Result<Void, CoreError>, Never>?, Bool)? =
      lock.withLock {
        switch phase {
        case .stopped:
          return nil
        case .idle:
          phase = .stopped
          return (nil, nil, false)
        case .starting(let listener, let waiter):
          phase = .stopped
          return (listener, waiter, !listenerStarted)
        case .ready(let listener):
          phase = .stopped
          return (listener, nil, false)
        }
      }
    guard let ended else { return }
    ended.1?.resume(returning: .failure(failure))
    ended.0?.cancel()
    continuation.finish()
    // A listener that was never started bound nothing and reports no state.
    if ended.2 { markReleased() }
  }

  private func accept(_ connection: NWConnection) {
    let open: Bool = lock.withLock {
      if case .ready = phase { return true }
      return false
    }
    guard open else {
      connection.cancel()
      return
    }
    switch continuation.yield(MacTLSTransport.acceptedServer(connection)) {
    case .enqueued:
      break
    case .dropped, .terminated:
      connection.cancel()
    @unknown default:
      connection.cancel()
    }
  }

  private func handle(_ state: NWListener.State) {
    switch state {
    case .ready:
      let waiter: CheckedContinuation<Result<Void, CoreError>, Never>? = lock.withLock {
        guard case .starting(let listener, let waiter) = phase else { return nil }
        phase = .ready(listener)
        return waiter
      }
      waiter?.resume(returning: .success(()))
    case .failed(let error), .waiting(let error):
      // Nothing to retry here. The owner decides from `failure`: a port in use
      // is fatal, anything else may be a lost interface (M4-NETIF-004).
      let classified = Self.failure(for: error)
      lock.withLock {
        if case .stopped = phase { return }
        recordedFailure = classified
      }
      end(with: Self.unavailableFailure)
    case .cancelled:
      stop()
      markReleased()
    case .setup:
      break
    @unknown default:
      break
    }
  }

  // MARK: Failures

  private static let unavailableFailure = CoreError(
    code: .transport(.unavailable),
    severity: .error,
    retryDisposition: .userActionRequired,
    cleanupDisposition: .completed
  )

  private static let misuseFailure = CoreError(
    code: .internalFailure(.preconditionFailed),
    severity: .error,
    retryDisposition: .never,
    cleanupDisposition: .notRequired
  )

  private static let cancellationFailure = CoreError(
    code: .cancellation(.requested),
    severity: .info,
    retryDisposition: .never,
    cleanupDisposition: .completed
  )
}
