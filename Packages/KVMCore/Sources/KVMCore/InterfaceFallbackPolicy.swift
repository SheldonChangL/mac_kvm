import KVMContracts

/// Whether a failed attempt counts toward the client's fallback threshold.
package enum InterfaceFailureCounting: Equatable, Sendable {
  case counted
  case neverCounted
}

/// The frozen numbers and the error classification of M4-NETIF-001.
package enum InterfaceFallbackPolicy {
  /// Consecutive counted failures on the chosen interface before the client connects
  /// automatically.
  package static let clientFailureThreshold = 3
  /// How long the server's chosen interface must be continuously absent before an
  /// opted-in server listens on every interface.
  package static let serverFallbackHysteresis = Duration.seconds(10)
  /// How long the server waits for path evidence after a listener failure.
  package static let listenerFailureGrace = Duration.seconds(2)

  /// Only the connect-phase codes count: `transport(.unavailable)`, `transport(.refused)`
  /// and `timeout(.connect)`. Trust and TLS (`security`), cancellation, protocol,
  /// `timeout(.handshake)` and later timeouts, `transport(.disconnected)` and
  /// `transport(.reset)` never count; neither does any code that cannot come from a
  /// connect. The switches have no `default`, so a new frozen code fails to compile.
  package static func counting(for code: CoreErrorCode) -> InterfaceFailureCounting {
    switch code {
    case .transport(let transport):
      switch transport {
      case .unavailable, .refused: .counted
      case .disconnected, .reset, .resourceExhausted: .neverCounted
      }
    case .timeout(let timeout):
      switch timeout {
      case .connect: .counted
      case .handshake, .read, .write, .keepalive, .cleanup: .neverCounted
      }
    case .cancellation(let reason):
      switch reason {
      case .requested, .superseded, .shutdown: .neverCounted
      }
    case .protocolViolation(let violation):
      switch violation {
      case .malformed, .oversized, .unsupportedVersion, .unsupportedMessage,
        .invariantViolation:
        .neverCounted
      }
    case .security(let security):
      switch security {
      case .identityUnknown, .identityChanged, .identityRevoked, .trustRejected,
        .secureStorageUnavailable:
        .neverCounted
      }
    case .permission(let permission):
      switch permission {
      case .accessibilityDenied, .capabilityUnavailable: .neverCounted
      }
    case .inputSafety(let inputSafety):
      switch inputSafety {
      case .cleanupRequired, .cleanupPartial, .cleanupFailed, .localStateRestoreFailed:
        .neverCounted
      }
    case .clipboard(let clipboard):
      switch clipboard {
      case .unsupportedType, .invalidUTF8, .oversized, .loopRejected: .neverCounted
      }
    case .lifecycle(let lifecycle):
      switch lifecycle {
      case .sleep, .wake, .termination, .subsystemUnavailable: .neverCounted
      }
    case .internalFailure(let failure):
      switch failure {
      case .unclassified, .preconditionFailed, .stateInvariantViolation: .neverCounted
      }
    }
  }
}

// MARK: - Client

/// How the client makes its next attempt. Each case maps to one fixed status line.
package enum ClientInterfaceAttempt: Equatable, Sendable {
  /// No interface is chosen: today's behaviour.
  case automatic
  /// Bind the attempt to the chosen interface.
  case chosenInterface(InterfaceName)
  /// The chosen interface is missing; this attempt connects automatically.
  case automaticInterfaceMissing
  /// The chosen interface failed the threshold; connect automatically until a session
  /// established this way ends.
  case automaticAfterFailures
  /// Strict and the chosen interface is missing: the attempt fails as an ordinary
  /// failure under the existing backoff, without connecting.
  case strictWaitingForInterface
}

/// The Linux client's interface choice per attempt (M4-NETIF-001, "Client semantics").
///
/// The owner reports each attempt's outcome. A failure counts only when the attempt
/// used the chosen interface, failed before any session was established, and its code
/// is counted. The chosen interface is preferred again, with a fresh counter, after an
/// established session ends and at every new `ReconnectManager` generation. Strict
/// never connects without the chosen interface. A live session is never dropped: this
/// type only decides the next attempt.
package struct ClientInterfacePolicy: Sendable {
  package let preference: InterfacePreference
  package private(set) var countedFailures = 0
  private var fellBack = false
  /// True between an attempt on the chosen interface and its first outcome report.
  private var attemptOnChosenInterfacePending = false

  package init(preference: InterfacePreference) {
    self.preference = preference
  }

  /// Plans the next attempt. `chosenInterfaceAvailable` is the run-time resolution of
  /// the chosen name; it is ignored for an automatic preference.
  package mutating func nextAttempt(chosenInterfaceAvailable: Bool) -> ClientInterfaceAttempt {
    attemptOnChosenInterfacePending = false
    guard case .named(let name, let fallback) = preference else { return .automatic }
    guard fallback else {
      guard chosenInterfaceAvailable else { return .strictWaitingForInterface }
      attemptOnChosenInterfacePending = true
      return .chosenInterface(name)
    }
    if fellBack { return .automaticAfterFailures }
    guard chosenInterfaceAvailable else { return .automaticInterfaceMissing }
    attemptOnChosenInterfacePending = true
    return .chosenInterface(name)
  }

  /// Reports that the last planned attempt failed with `code` before establishing a
  /// session. Later or repeated reports for the same attempt are ignored.
  package mutating func attemptFailed(_ code: CoreErrorCode) {
    guard attemptOnChosenInterfacePending else { return }
    attemptOnChosenInterfacePending = false
    switch InterfaceFallbackPolicy.counting(for: code) {
    case .neverCounted:
      return
    case .counted:
      countedFailures += 1
      if !preference.isStrict, countedFailures >= InterfaceFallbackPolicy.clientFailureThreshold {
        fellBack = true
      }
    }
  }

  /// Reports that the last planned attempt established a session.
  package mutating func sessionEstablished() {
    attemptOnChosenInterfacePending = false
  }

  /// Reports that an established session ended: the next attempt prefers the chosen
  /// interface again with a fresh counter.
  package mutating func sessionEnded() {
    attemptOnChosenInterfacePending = false
    reset()
  }

  /// Reports a new `ReconnectManager` generation (run start, trust accepted, recovery on
  /// wake or a network change).
  package mutating func beginGeneration() {
    attemptOnChosenInterfacePending = false
    reset()
  }

  private mutating func reset() {
    countedFailures = 0
    fellBack = false
  }
}

// MARK: - Server

/// Why an interface-scoped server stopped; both end it exactly as today.
package enum ServerInterfaceStop: Equatable, Sendable {
  /// `EADDRINUSE` on the scoped or the fallback listener.
  case addressInUse
  /// Any other listener failure that path evidence did not explain as an interface loss.
  case listenerFailed
}

/// Where an interface-scoped server is. Each case maps to one fixed status line.
package enum ServerInterfaceState: Equatable, Sendable {
  /// Listening on the chosen interface.
  case listening
  /// Strict, and the chosen interface is unavailable: not listening.
  case strictWaiting
  /// Opted in, and the chosen interface has been unavailable since `since`: not
  /// listening until the hysteresis ends.
  case waitingBeforeFallback(since: Duration)
  /// The scoped listener failed at `since`: not listening, waiting at most the grace
  /// period for path evidence.
  case classifyingListenerFailure(since: Duration)
  /// Opted in: listening on all interfaces.
  case fallbackListening
  /// Terminal: the server exits.
  case stopped(ServerInterfaceStop)
}

/// The single listener the supervisor must run. Two never run at the same time.
package enum ServerInterfaceListener: Equatable, Sendable {
  case none
  case chosenInterface
  case allInterfaces
}

/// Where the live session arrived. It is never torn down by this policy.
package enum ServerLiveSession: Equatable, Sendable {
  case chosenInterface
  /// Accepted while not listening on the chosen interface; stays flagged after a
  /// restore until it ends.
  case acceptedDuringFallback
}

/// The macOS server's listener choice for a named interface (M4-NETIF-001, "Server
/// semantics").
///
/// Times are readings of one monotonic clock, as durations since an arbitrary origin;
/// the owner supplies them, so tests need no real time. A reading earlier than one
/// already seen counts as no time passing. The owner calls `advance(to:)` at
/// `nextDeadline`, and every event first advances to its own time.
///
/// Fallback (opt-in only) is triggered only by path evidence of continuous absence for
/// at least `serverFallbackHysteresis`. A listener failure is never a trigger by
/// itself: unless it is `EADDRINUSE` (fatal at once), it waits at most
/// `listenerFailureGrace` for the path to show the interface gone, and is fatal
/// otherwise. A failure of the fallback listener is fatal. Restore is immediate.
package struct ServerInterfacePolicy: Sendable {
  package let fallbackAllowed: Bool
  package private(set) var state: ServerInterfaceState
  package private(set) var liveSession: ServerLiveSession?
  private var latest: Duration

  package init(fallbackAllowed: Bool, chosenInterfaceAvailable: Bool, now: Duration) {
    self.fallbackAllowed = fallbackAllowed
    self.latest = now
    if chosenInterfaceAvailable {
      state = .listening
    } else {
      state = fallbackAllowed ? .waitingBeforeFallback(since: now) : .strictWaiting
    }
  }

  package var listener: ServerInterfaceListener {
    switch state {
    case .listening: .chosenInterface
    case .fallbackListening: .allInterfaces
    case .strictWaiting, .waitingBeforeFallback, .classifyingListenerFailure, .stopped: .none
    }
  }

  /// When the owner must call `advance(to:)` next, if a wait is running.
  package var nextDeadline: Duration? {
    switch state {
    case .waitingBeforeFallback(let since):
      since + InterfaceFallbackPolicy.serverFallbackHysteresis
    case .classifyingListenerFailure(let since):
      since + InterfaceFallbackPolicy.listenerFailureGrace
    case .listening, .strictWaiting, .fallbackListening, .stopped:
      nil
    }
  }

  /// Applies every deadline reached by `now`.
  package mutating func advance(to now: Duration) {
    latest = max(latest, now)
    switch state {
    case .waitingBeforeFallback(let since)
    where latest - since >= InterfaceFallbackPolicy.serverFallbackHysteresis:
      state = .fallbackListening
    case .classifyingListenerFailure(let since)
    where latest - since >= InterfaceFallbackPolicy.listenerFailureGrace:
      state = .stopped(.listenerFailed)
    default:
      break
    }
  }

  /// The path monitor reports the chosen interface available, or absent, down or
  /// unsatisfied.
  package mutating func pathChanged(chosenInterfaceAvailable: Bool, now: Duration) {
    advance(to: now)
    switch (state, chosenInterfaceAvailable) {
    case (.stopped, _), (.listening, true):
      return
    case (.classifyingListenerFailure, true):
      // The path still shows the interface: the grace runs out to a fatal stop.
      return
    case (.strictWaiting, true), (.waitingBeforeFallback, true), (.fallbackListening, true):
      // Restore without delay; a live session is kept and keeps its flag.
      state = .listening
    case (.strictWaiting, false), (.waitingBeforeFallback, false), (.fallbackListening, false):
      // Already waiting or in fallback; a repeated absence never restarts the hysteresis.
      return
    case (.listening, false):
      state = fallbackAllowed ? .waitingBeforeFallback(since: latest) : .strictWaiting
    case (.classifyingListenerFailure(let since), false):
      // The failure was an interface loss; the hysteresis counts from the failure.
      state = fallbackAllowed ? .waitingBeforeFallback(since: since) : .strictWaiting
    }
  }

  /// The running listener failed. `addressInUse` is `EADDRINUSE`. A report while no
  /// listener runs is stale and ignored.
  package mutating func listenerFailed(addressInUse: Bool, now: Duration) {
    advance(to: now)
    switch state {
    case .listening:
      state = addressInUse ? .stopped(.addressInUse) : .classifyingListenerFailure(since: latest)
    case .fallbackListening:
      state = .stopped(addressInUse ? .addressInUse : .listenerFailed)
    case .strictWaiting, .waitingBeforeFallback, .classifyingListenerFailure, .stopped:
      return
    }
  }

  /// A session completed its handshake, passed the `--client` allowlist and claimed the
  /// client slot. Unless the server was listening on the chosen interface, it is
  /// flagged as accepted during fallback.
  package mutating func liveSessionStarted() {
    liveSession = state == .listening ? .chosenInterface : .acceptedDuringFallback
  }

  /// The live session ended. Idempotent.
  package mutating func liveSessionEnded() {
    liveSession = nil
  }
}
