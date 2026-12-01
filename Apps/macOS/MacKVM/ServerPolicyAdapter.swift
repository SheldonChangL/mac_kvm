import KVMCore
import MacPlatform

// M4-NETIF-004. `Tests/SystemTests/ServerPolicyAdapter.swift` is a symlink to this file:
// the root package's system tests see KVMCore and MacPlatform but not this executable, so
// `ServerPolicyDifferentialTests` compiles this very source there and checks it, over the
// real KVMCore policy, against the MacPlatform tests' `ReferenceServerPolicy`.

/// KVMCore's server interface policy (M4-NETIF-002) as the supervisor's policy. A
/// one-to-one mapping: every call and every state passes through unchanged.
struct ServerPolicyAdapter: ServerListenerPolicy {
  private var policy: ServerInterfacePolicy

  init(fallbackAllowed: Bool, now: Duration) {
    policy = ServerInterfacePolicy(fallbackAllowed: fallbackAllowed, now: now)
  }

  var fallbackAllowed: Bool { policy.fallbackAllowed }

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
