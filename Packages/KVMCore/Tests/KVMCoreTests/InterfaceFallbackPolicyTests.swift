import KVMContracts
import KVMCore
import Testing

private let eth0 = InterfaceName("eth0")!

private let countedCodes: [CoreErrorCode] = [
  .transport(.unavailable), .transport(.refused), .timeout(.connect),
]

/// Every frozen code that is not counted, built from the contract enums so a new
/// case is covered without editing this list.
private let neverCountedCodes: [CoreErrorCode] = {
  var codes: [CoreErrorCode] = []
  codes += CancellationReason.allCases.map { .cancellation($0) }
  codes += TimeoutErrorCode.allCases.filter { $0 != .connect }.map { .timeout($0) }
  codes += TransportErrorCode.allCases
    .filter { $0 != .unavailable && $0 != .refused }.map { .transport($0) }
  codes += ProtocolErrorCode.allCases.map { .protocolViolation($0) }
  codes += SecurityErrorCode.allCases.map { .security($0) }
  codes += PermissionErrorCode.allCases.map { .permission($0) }
  codes += InputSafetyErrorCode.allCases.map { .inputSafety($0) }
  codes += ClipboardErrorCode.allCases.map { .clipboard($0) }
  codes += LifecycleErrorCode.allCases.map { .lifecycle($0) }
  codes += InternalErrorCode.allCases.map { .internalFailure($0) }
  return codes
}()

/// A deterministic generator, so the "every input sequence" tests replay exactly.
private struct SeededGenerator: RandomNumberGenerator {
  var state: UInt64
  mutating func next() -> UInt64 {
    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return state
  }
}

// MARK: - Classification

@Suite("M4-NETIF-002 failure classification")
struct InterfaceFailureClassificationTests {
  @Test("only connect-phase codes count", arguments: countedCodes)
  func countedCodesCount(_ code: CoreErrorCode) {
    #expect(InterfaceFallbackPolicy.counting(for: code) == .counted)
  }

  @Test("trust, TLS, handshake, disconnect, reset and every other code never count")
  func everyOtherCodeNeverCounts() {
    #expect(neverCountedCodes.count > 30)
    for code in neverCountedCodes {
      #expect(InterfaceFallbackPolicy.counting(for: code) == .neverCounted, "\(code)")
    }
    for code: CoreErrorCode in [
      .security(.trustRejected), .security(.identityUnknown), .security(.identityChanged),
      .timeout(.handshake), .transport(.disconnected), .transport(.reset),
      .cancellation(.requested), .protocolViolation(.malformed),
    ] {
      #expect(InterfaceFallbackPolicy.counting(for: code) == .neverCounted)
    }
  }

  @Test("the frozen timings and threshold")
  func constants() {
    #expect(InterfaceFallbackPolicy.clientFailureThreshold == 3)
    #expect(InterfaceFallbackPolicy.serverFallbackHysteresis == .seconds(10))
    #expect(InterfaceFallbackPolicy.listenerFailureGrace == .seconds(2))
  }
}

// MARK: - Client

@Suite("M4-NETIF-002 client interface policy")
struct ClientInterfacePolicyTests {
  @Test("automatic preference always connects automatically and never counts")
  func automaticPreference() {
    var policy = ClientInterfacePolicy(preference: .automatic)
    for _ in 0..<5 {
      #expect(policy.nextAttempt(chosenInterfaceAvailable: true) == .automatic)
      policy.attemptFailed(.transport(.refused))
    }
    #expect(policy.countedFailures == 0)
  }

  @Test("happy path: the chosen interface is used while it works")
  func happyPath() {
    var policy = ClientInterfacePolicy(preference: .named(eth0, fallback: true))
    #expect(policy.nextAttempt(chosenInterfaceAvailable: true) == .chosenInterface(eth0))
    policy.sessionEstablished()
    policy.sessionEnded()
    #expect(policy.nextAttempt(chosenInterfaceAvailable: true) == .chosenInterface(eth0))
  }

  @Test("the third counted failure switches to automatic; two do not", arguments: countedCodes)
  func thresholdBoundary(_ code: CoreErrorCode) {
    var policy = ClientInterfacePolicy(preference: .named(eth0, fallback: true))
    for expected in 1...2 {
      #expect(policy.nextAttempt(chosenInterfaceAvailable: true) == .chosenInterface(eth0))
      policy.attemptFailed(code)
      #expect(policy.countedFailures == expected)
    }
    #expect(policy.nextAttempt(chosenInterfaceAvailable: true) == .chosenInterface(eth0))
    policy.attemptFailed(code)
    #expect(policy.countedFailures == 3)
    #expect(policy.nextAttempt(chosenInterfaceAvailable: true) == .automaticAfterFailures)
    policy.attemptFailed(code)
    #expect(policy.nextAttempt(chosenInterfaceAvailable: true) == .automaticAfterFailures)
  }

  @Test("never-counted failures leave the counter unchanged")
  func neverCountedLeavesCounter() {
    var policy = ClientInterfacePolicy(preference: .named(eth0, fallback: true))
    _ = policy.nextAttempt(chosenInterfaceAvailable: true)
    policy.attemptFailed(.transport(.unavailable))
    #expect(policy.countedFailures == 1)
    for code in neverCountedCodes {
      #expect(policy.nextAttempt(chosenInterfaceAvailable: true) == .chosenInterface(eth0))
      policy.attemptFailed(code)
      #expect(policy.countedFailures == 1, "\(code)")
    }
    _ = policy.nextAttempt(chosenInterfaceAvailable: true)
    policy.attemptFailed(.timeout(.connect))
    _ = policy.nextAttempt(chosenInterfaceAvailable: true)
    policy.attemptFailed(.transport(.refused))
    #expect(policy.nextAttempt(chosenInterfaceAvailable: true) == .automaticAfterFailures)
  }

  @Test("a missing interface connects automatically for that attempt without counting")
  func missingInterfaceIsAutomatic() {
    var policy = ClientInterfacePolicy(preference: .named(eth0, fallback: true))
    _ = policy.nextAttempt(chosenInterfaceAvailable: true)
    policy.attemptFailed(.transport(.refused))
    for _ in 0..<5 {
      #expect(policy.nextAttempt(chosenInterfaceAvailable: false) == .automaticInterfaceMissing)
      policy.attemptFailed(.transport(.refused))
      #expect(policy.countedFailures == 1)
    }
    #expect(policy.nextAttempt(chosenInterfaceAvailable: true) == .chosenInterface(eth0))
  }

  @Test("an automatic attempt during fallback never changes the counter")
  func automaticAttemptDuringFallbackDoesNotCount() {
    var policy = failedOver()
    for _ in 0..<4 {
      #expect(policy.nextAttempt(chosenInterfaceAvailable: true) == .automaticAfterFailures)
      policy.attemptFailed(.transport(.refused))
      #expect(policy.countedFailures == 3)
    }
  }

  @Test("after a fallback session ends, the next attempt returns with a fresh counter")
  func returnsAfterSessionEnds() {
    var policy = failedOver()
    #expect(policy.nextAttempt(chosenInterfaceAvailable: true) == .automaticAfterFailures)
    policy.sessionEstablished()
    // The live session is never dropped: nothing changes while it runs.
    #expect(policy.countedFailures == 3)
    policy.sessionEnded()
    #expect(policy.countedFailures == 0)
    #expect(policy.nextAttempt(chosenInterfaceAvailable: true) == .chosenInterface(eth0))
    policy.attemptFailed(.transport(.refused))
    #expect(policy.countedFailures == 1)
    #expect(policy.nextAttempt(chosenInterfaceAvailable: true) == .chosenInterface(eth0))
  }

  @Test("a new ReconnectManager generation returns to the chosen interface with a fresh counter")
  func newGenerationResets() {
    var policy = failedOver()
    policy.beginGeneration()
    #expect(policy.countedFailures == 0)
    #expect(policy.nextAttempt(chosenInterfaceAvailable: true) == .chosenInterface(eth0))

    var partial = ClientInterfacePolicy(preference: .named(eth0, fallback: true))
    _ = partial.nextAttempt(chosenInterfaceAvailable: true)
    partial.attemptFailed(.transport(.refused))
    _ = partial.nextAttempt(chosenInterfaceAvailable: true)
    partial.attemptFailed(.transport(.refused))
    partial.beginGeneration()
    #expect(partial.countedFailures == 0)
    _ = partial.nextAttempt(chosenInterfaceAvailable: true)
    partial.attemptFailed(.transport(.refused))
    #expect(partial.nextAttempt(chosenInterfaceAvailable: true) == .chosenInterface(eth0))
  }

  @Test("a failure is recorded once per attempt; duplicates and stray reports are ignored")
  func failureIdempotency() {
    var policy = ClientInterfacePolicy(preference: .named(eth0, fallback: true))
    policy.attemptFailed(.transport(.refused))
    #expect(policy.countedFailures == 0)
    _ = policy.nextAttempt(chosenInterfaceAvailable: true)
    policy.attemptFailed(.transport(.refused))
    policy.attemptFailed(.transport(.refused))
    policy.attemptFailed(.timeout(.connect))
    #expect(policy.countedFailures == 1)
  }

  @Test("a failure after the attempt established a session is not a connect-phase failure")
  func failureAfterEstablishedIsIgnored() {
    var policy = ClientInterfacePolicy(preference: .named(eth0, fallback: true))
    _ = policy.nextAttempt(chosenInterfaceAvailable: true)
    policy.sessionEstablished()
    policy.attemptFailed(.transport(.unavailable))
    policy.sessionEnded()
    #expect(policy.countedFailures == 0)
  }

  @Test("strict never connects without the chosen interface")
  func strictWaits() {
    var policy = ClientInterfacePolicy(preference: .named(eth0, fallback: false))
    #expect(policy.nextAttempt(chosenInterfaceAvailable: false) == .strictWaitingForInterface)
    for _ in 0..<10 {
      #expect(policy.nextAttempt(chosenInterfaceAvailable: true) == .chosenInterface(eth0))
      policy.attemptFailed(.transport(.refused))
    }
    #expect(policy.nextAttempt(chosenInterfaceAvailable: true) == .chosenInterface(eth0))
  }

  @Test("strict never falls back under any input sequence")
  func strictNeverFallsBackFuzz() {
    var rng = SeededGenerator(state: 0x4E45_5449_4630_3032)
    let allCodes = countedCodes + neverCountedCodes
    for _ in 0..<200 {
      var policy = ClientInterfacePolicy(preference: .named(eth0, fallback: false))
      for _ in 0..<60 {
        switch Int.random(in: 0..<6, using: &rng) {
        case 0, 1:
          let attempt = policy.nextAttempt(chosenInterfaceAvailable: Bool.random(using: &rng))
          #expect(attempt == .chosenInterface(eth0) || attempt == .strictWaitingForInterface)
        case 2, 3: policy.attemptFailed(allCodes.randomElement(using: &rng)!)
        case 4: policy.sessionEstablished()
        default:
          if Bool.random(using: &rng) { policy.sessionEnded() } else { policy.beginGeneration() }
        }
      }
    }
  }

  private func failedOver() -> ClientInterfacePolicy {
    var policy = ClientInterfacePolicy(preference: .named(eth0, fallback: true))
    for _ in 0..<3 {
      _ = policy.nextAttempt(chosenInterfaceAvailable: true)
      policy.attemptFailed(.transport(.unavailable))
    }
    return policy
  }
}

// MARK: - Server

@Suite("M4-NETIF-002 server interface policy")
struct ServerInterfacePolicyTests {
  private func at(_ seconds: Double) -> Duration { .milliseconds(Int64(seconds * 1000)) }

  @Test("happy path: an available interface is listened on, scoped")
  func happyPath() {
    for fallback in [false, true] {
      let policy = ServerInterfacePolicy(
        fallbackAllowed: fallback, chosenInterfaceAvailable: true, now: .zero)
      #expect(policy.state == .listening)
      #expect(policy.listener == .chosenInterface)
      #expect(policy.nextDeadline == nil)
    }
  }

  @Test("strict with a missing interface does not listen and waits for it")
  func strictStartsWaiting() {
    var policy = ServerInterfacePolicy(
      fallbackAllowed: false, chosenInterfaceAvailable: false, now: .zero)
    #expect(policy.state == .strictWaiting)
    #expect(policy.listener == .none)
    policy.advance(to: at(3600))
    #expect(policy.listener == .none)
    policy.pathChanged(chosenInterfaceAvailable: true, now: at(3601))
    #expect(policy.state == .listening)
    #expect(policy.listener == .chosenInterface)
  }

  @Test("path absence of 9.9 s does not fall back; 10 s does")
  func hysteresisBoundary() {
    var policy = ServerInterfacePolicy(
      fallbackAllowed: true, chosenInterfaceAvailable: true, now: .zero)
    policy.pathChanged(chosenInterfaceAvailable: false, now: at(5))
    #expect(policy.state == .waitingBeforeFallback(since: at(5)))
    #expect(policy.listener == .none)
    #expect(policy.nextDeadline == at(15))
    policy.advance(to: at(14.9))
    #expect(policy.listener == .none)
    // A repeated "absent" report does not restart the hysteresis.
    policy.pathChanged(chosenInterfaceAvailable: false, now: at(14.9))
    #expect(policy.nextDeadline == at(15))
    policy.advance(to: at(15))
    #expect(policy.state == .fallbackListening)
    #expect(policy.listener == .allInterfaces)
    #expect(policy.nextDeadline == nil)
  }

  @Test("a flap shorter than 10 s restarts the hysteresis from the next absence")
  func flapRestartsHysteresis() {
    var policy = ServerInterfacePolicy(
      fallbackAllowed: true, chosenInterfaceAvailable: true, now: .zero)
    policy.pathChanged(chosenInterfaceAvailable: false, now: at(0))
    policy.pathChanged(chosenInterfaceAvailable: true, now: at(9.9))
    #expect(policy.listener == .chosenInterface)
    policy.pathChanged(chosenInterfaceAvailable: false, now: at(10))
    policy.advance(to: at(19.9))
    #expect(policy.listener == .none)
    policy.advance(to: at(20))
    #expect(policy.listener == .allInterfaces)
  }

  @Test("the path returning restores the scoped listener immediately")
  func restoreIsImmediate() {
    var policy = inFallback()
    policy.pathChanged(chosenInterfaceAvailable: true, now: at(10.001))
    #expect(policy.state == .listening)
    #expect(policy.listener == .chosenInterface)
    #expect(policy.liveSession == nil)
  }

  @Test("a live session from fallback survives the restore, flagged")
  func liveSessionFlaggedAcrossRestore() {
    var policy = inFallback()
    policy.liveSessionStarted()
    #expect(policy.liveSession == .acceptedDuringFallback)
    policy.pathChanged(chosenInterfaceAvailable: true, now: at(30))
    #expect(policy.listener == .chosenInterface)
    #expect(policy.liveSession == .acceptedDuringFallback)
    // Still flagged while it lasts, even across further path changes.
    policy.pathChanged(chosenInterfaceAvailable: false, now: at(31))
    policy.pathChanged(chosenInterfaceAvailable: true, now: at(32))
    #expect(policy.liveSession == .acceptedDuringFallback)
    policy.liveSessionEnded()
    #expect(policy.liveSession == nil)
    policy.liveSessionStarted()
    #expect(policy.liveSession == .chosenInterface)
  }

  @Test("a session on the chosen interface is not flagged; ending it is idempotent")
  func liveSessionOnChosenInterface() {
    var policy = ServerInterfacePolicy(
      fallbackAllowed: true, chosenInterfaceAvailable: true, now: .zero)
    policy.liveSessionStarted()
    #expect(policy.liveSession == .chosenInterface)
    policy.liveSessionEnded()
    policy.liveSessionEnded()
    #expect(policy.liveSession == nil)
  }

  @Test("a listener failure while the path stays available is fatal after the grace, no fallback")
  func listenerFailureWithPathAvailableIsFatal() {
    for fallback in [false, true] {
      var policy = ServerInterfacePolicy(
        fallbackAllowed: fallback, chosenInterfaceAvailable: true, now: .zero)
      policy.listenerFailed(addressInUse: false, now: at(1))
      #expect(policy.state == .classifyingListenerFailure(since: at(1)))
      #expect(policy.listener == .none)
      #expect(policy.nextDeadline == at(3))
      policy.pathChanged(chosenInterfaceAvailable: true, now: at(2))
      policy.advance(to: at(2.999))
      #expect(policy.state == .classifyingListenerFailure(since: at(1)))
      policy.advance(to: at(3))
      #expect(policy.state == .stopped(.listenerFailed))
      #expect(policy.listener == .none)
      policy.advance(to: at(100))
      #expect(policy.listener == .none)
    }
  }

  @Test("a listener failure before the path update: strict waits instead of exiting")
  func listenerFailureThenPathLossStrict() {
    var policy = ServerInterfacePolicy(
      fallbackAllowed: false, chosenInterfaceAvailable: true, now: .zero)
    policy.listenerFailed(addressInUse: false, now: at(1))
    policy.pathChanged(chosenInterfaceAvailable: false, now: at(2.5))
    #expect(policy.state == .strictWaiting)
    #expect(policy.listener == .none)
    policy.pathChanged(chosenInterfaceAvailable: true, now: at(40))
    #expect(policy.listener == .chosenInterface)
  }

  @Test("a listener failure before the path update: fallback hysteresis counts from the failure")
  func listenerFailureThenPathLossFallback() {
    var policy = ServerInterfacePolicy(
      fallbackAllowed: true, chosenInterfaceAvailable: true, now: .zero)
    policy.listenerFailed(addressInUse: false, now: at(1))
    policy.pathChanged(chosenInterfaceAvailable: false, now: at(2.5))
    #expect(policy.state == .waitingBeforeFallback(since: at(1)))
    policy.advance(to: at(10.999))
    #expect(policy.listener == .none)
    policy.advance(to: at(11))
    #expect(policy.listener == .allInterfaces)
  }

  @Test("path evidence arriving when the grace has ended is too late: fatal")
  func pathLossAfterGraceIsFatal() {
    var policy = ServerInterfacePolicy(
      fallbackAllowed: true, chosenInterfaceAvailable: true, now: .zero)
    policy.listenerFailed(addressInUse: false, now: at(1))
    policy.pathChanged(chosenInterfaceAvailable: false, now: at(3))
    #expect(policy.state == .stopped(.listenerFailed))
    #expect(policy.listener == .none)
  }

  @Test("port in use is fatal on the scoped and the fallback listener, never a fallback")
  func addressInUseIsFatal() {
    var scoped = ServerInterfacePolicy(
      fallbackAllowed: true, chosenInterfaceAvailable: true, now: .zero)
    scoped.listenerFailed(addressInUse: true, now: at(1))
    #expect(scoped.state == .stopped(.addressInUse))
    scoped.pathChanged(chosenInterfaceAvailable: false, now: at(2))
    scoped.advance(to: at(60))
    #expect(scoped.listener == .none)

    var fallback = inFallback()
    fallback.listenerFailed(addressInUse: true, now: at(20))
    #expect(fallback.state == .stopped(.addressInUse))
    #expect(fallback.listener == .none)
  }

  @Test("any other failure of the fallback listener is fatal; unknown failures never widen")
  func fallbackListenerFailureIsFatal() {
    var policy = inFallback()
    policy.listenerFailed(addressInUse: false, now: at(20))
    #expect(policy.state == .stopped(.listenerFailed))
    policy.pathChanged(chosenInterfaceAvailable: true, now: at(21))
    #expect(policy.listener == .none)
  }

  @Test("a stale listener failure while not listening is ignored")
  func staleListenerFailureIgnored() {
    var policy = ServerInterfacePolicy(
      fallbackAllowed: true, chosenInterfaceAvailable: false, now: .zero)
    policy.listenerFailed(addressInUse: false, now: at(1))
    #expect(policy.state == .waitingBeforeFallback(since: .zero))
    var strict = ServerInterfacePolicy(
      fallbackAllowed: false, chosenInterfaceAvailable: false, now: .zero)
    strict.listenerFailed(addressInUse: false, now: at(1))
    #expect(strict.state == .strictWaiting)
  }

  @Test("a clock reading that goes backwards never shortens or ends a wait")
  func clockGoingBackwards() {
    var policy = ServerInterfacePolicy(
      fallbackAllowed: true, chosenInterfaceAvailable: false, now: at(100))
    policy.advance(to: at(50))
    policy.advance(to: at(109.9))
    #expect(policy.listener == .none)
    policy.advance(to: at(110))
    #expect(policy.listener == .allInterfaces)
  }

  @Test("an opted-in server with a missing interface at start counts the hysteresis from start")
  func fallbackStartsWaiting() {
    var policy = ServerInterfacePolicy(
      fallbackAllowed: true, chosenInterfaceAvailable: false, now: at(2))
    #expect(policy.state == .waitingBeforeFallback(since: at(2)))
    policy.advance(to: at(12))
    #expect(policy.listener == .allInterfaces)
  }

  @Test("strict never listens on all interfaces under any input sequence")
  func strictNeverFallsBackFuzz() {
    var rng = SeededGenerator(state: 0x5345_5256_4552_0002)
    for _ in 0..<200 {
      var now = Duration.zero
      var policy = ServerInterfacePolicy(
        fallbackAllowed: false, chosenInterfaceAvailable: Bool.random(using: &rng), now: now)
      for _ in 0..<60 {
        now += .milliseconds(Int64.random(in: 0...15_000, using: &rng))
        switch Int.random(in: 0..<6, using: &rng) {
        case 0, 1:
          policy.pathChanged(chosenInterfaceAvailable: Bool.random(using: &rng), now: now)
        case 2: policy.listenerFailed(addressInUse: Bool.random(using: &rng), now: now)
        case 3: policy.advance(to: now)
        case 4: policy.liveSessionStarted()
        default: policy.liveSessionEnded()
        }
        #expect(policy.listener != .allInterfaces)
        if case .waitingBeforeFallback = policy.state { Issue.record("strict entered hysteresis") }
        if policy.state == .fallbackListening { Issue.record("strict fell back") }
      }
    }
  }

  @Test("opted-in fallback is reached only through path evidence")
  func fallbackOnlyFromPathEvidence() {
    var rng = SeededGenerator(state: 0x5041_5448_0000_0010)
    for _ in 0..<200 {
      var now = Duration.zero
      var policy = ServerInterfacePolicy(
        fallbackAllowed: true, chosenInterfaceAvailable: true, now: now)
      // Only listener failures and time: the path never reports the interface gone.
      for _ in 0..<40 {
        now += .milliseconds(Int64.random(in: 0...15_000, using: &rng))
        if Bool.random(using: &rng) {
          policy.listenerFailed(addressInUse: Bool.random(using: &rng), now: now)
        } else {
          policy.advance(to: now)
        }
        #expect(policy.listener != .allInterfaces)
      }
    }
  }

  private func inFallback() -> ServerInterfacePolicy {
    var policy = ServerInterfacePolicy(
      fallbackAllowed: true, chosenInterfaceAvailable: false, now: .zero)
    policy.advance(to: .seconds(10))
    return policy
  }
}
