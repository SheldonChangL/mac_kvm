import MacPlatform
import Testing

// M4-NETIF-004 (Tier C F4 / security F5 of PR #397): the supervisor's tests run on
// `ReferenceServerPolicy`, a transcription of KVMCore's `ServerInterfacePolicy`; production
// runs the app's `ServerPolicyAdapter` over the real policy. Both files are symlinked into
// this target, which sees KVMCore and MacPlatform, so these tests compare the two sources
// that are actually compiled elsewhere. Any drift in KVMCore's semantics fails here.

/// SplitMix64: a small deterministic generator, so a failing seed reproduces.
private struct SeededGenerator: RandomNumberGenerator {
  var state: UInt64
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}

private enum Step: CustomStringConvertible {
  case path(available: Bool)
  case listenerFailed(addressInUse: Bool)
  case advance
  case live(ServerListenerRole)
  case ended
  /// What the supervisor does on unconfirmed absence: a fresh policy.
  case reset

  var description: String {
    switch self {
    case .path(let available): "path(\(available))"
    case .listenerFailed(let addressInUse): "listenerFailed(\(addressInUse))"
    case .advance: "advance"
    case .live(let role): "live(\(role))"
    case .ended: "ended"
    case .reset: "reset"
    }
  }
}

private func apply<P: ServerListenerPolicy>(_ step: Step, to policy: inout P, at now: Duration) {
  switch step {
  case .path(let available): policy.pathChanged(chosenInterfaceAvailable: available, now: now)
  case .listenerFailed(let addressInUse):
    policy.listenerFailed(addressInUse: addressInUse, now: now)
  case .advance: policy.advance(to: now)
  case .live(let role): policy.sessionBecameLive(acceptedBy: role)
  case .ended: policy.sessionEnded()
  case .reset: policy = P(fallbackAllowed: policy.fallbackAllowed, now: now)
  }
}

@Suite("M4-NETIF-004 adapter over KVMCore matches the supervisor tests' reference policy")
struct ServerPolicyDifferentialTests {
  @Test(
    "identical phase, listener and deadline over seeded random event sequences",
    arguments: [false, true])
  func randomSequences(fallbackAllowed: Bool) {
    var phasesSeen: Set<String> = []
    for seed in UInt64(1)...300 {
      var random = SeededGenerator(state: seed &* 0x2545_F491_4F6C_DD1D)
      var now = Duration.milliseconds(Int64.random(in: 0...5_000, using: &random))
      var real = ServerPolicyAdapter(fallbackAllowed: fallbackAllowed, now: now)
      var reference = ReferenceServerPolicy(fallbackAllowed: fallbackAllowed, now: now)
      var trace: [String] = []
      for _ in 0..<150 {
        // Mostly forward, sometimes far (past both deadlines), sometimes backwards.
        switch Int.random(in: 0..<10, using: &random) {
        case 0: now -= .milliseconds(Int64.random(in: 0...3_000, using: &random))
        case 1: now += .milliseconds(Int64.random(in: 9_000...11_000, using: &random))
        default: now += .milliseconds(Int64.random(in: 0...2_500, using: &random))
        }
        let step: Step =
          switch Int.random(in: 0..<12, using: &random) {
          case 0...3: .path(available: Bool.random(using: &random))
          case 4...5: .listenerFailed(addressInUse: Int.random(in: 0..<6, using: &random) == 0)
          case 6...8: .advance
          case 9: .live(Bool.random(using: &random) ? .chosenInterface : .allInterfaces)
          case 10: .ended
          default: .reset
          }
        trace.append("\(step)@\(now)")
        apply(step, to: &real, at: now)
        apply(step, to: &reference, at: now)
        phasesSeen.insert("\(real.phase)")
        guard real.phase == reference.phase, real.nextDeadline == reference.nextDeadline,
          real.phase.listener == reference.phase.listener,
          real.fallbackAllowed == reference.fallbackAllowed
        else {
          Issue.record(
            "seed \(seed): real \(real.phase) \(String(describing: real.nextDeadline)) vs reference \(reference.phase) \(String(describing: reference.nextDeadline)) after \(trace.suffix(6))"
          )
          return
        }
        // A stopped policy is terminal; start a new run as the server would.
        if case .stopped = real.phase { break }
      }
    }
    // The sequences reach every state that this preference allows.
    let expected: Set<String> =
      fallbackAllowed
      ? [
        "awaitingPath", "listening", "waitingBeforeFallback", "classifyingListenerFailure",
        "fallbackListening", "stopped(MacPlatform.ServerListenerStop.addressInUse)",
        "stopped(MacPlatform.ServerListenerStop.listenerFailed)",
      ]
      : [
        "awaitingPath", "listening", "strictWaiting", "classifyingListenerFailure",
        "stopped(MacPlatform.ServerListenerStop.addressInUse)",
        "stopped(MacPlatform.ServerListenerStop.listenerFailed)",
      ]
    #expect(phasesSeen == expected)
  }

  @Test("strict never names the all-interfaces listener, in either implementation")
  func strictNeverWidens() {
    for seed in UInt64(1)...300 {
      var random = SeededGenerator(state: seed)
      var now = Duration.zero
      var real = ServerPolicyAdapter(fallbackAllowed: false, now: now)
      var reference = ReferenceServerPolicy(fallbackAllowed: false, now: now)
      for _ in 0..<100 {
        now += .milliseconds(Int64.random(in: 0...12_000, using: &random))
        let step: Step =
          Bool.random(using: &random)
          ? .path(available: Bool.random(using: &random))
          : (Bool.random(using: &random) ? .advance : .listenerFailed(addressInUse: false))
        apply(step, to: &real, at: now)
        apply(step, to: &reference, at: now)
        #expect(real.phase.listener != .allInterfaces)
        #expect(reference.phase.listener != .allInterfaces)
      }
    }
  }
}
