import MacPlatform

// M4-NETIF-004: a line-by-line transcription of `KVMCore.ServerInterfacePolicy`
// (M4-NETIF-002) for the supervisor tests, which cannot see KVMCore from this package.
// `Tests/SystemTests/ReferenceServerPolicy.swift` is a symlink to this file, so the
// differential test there (`ServerPolicyDifferentialTests`) checks this very source against
// the app's adapter over the real KVMCore policy.

struct ReferenceServerPolicy: ServerListenerPolicy {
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
