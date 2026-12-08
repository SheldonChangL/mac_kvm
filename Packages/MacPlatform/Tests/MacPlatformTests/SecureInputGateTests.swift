import Testing

@testable import MacPlatform

// M2-035-FOLLOWUP-001 (#419): secure input that flaps must not hand input back on every
// tick, and must not print a line per tick. Blocking stays immediate.

@Suite("M2-035-FOLLOWUP-001 secure input gate")
struct SecureInputGateTests {
  private static let delay = Duration.milliseconds(500)

  private static func ms(_ value: Int) -> Duration { .milliseconds(value) }

  @Test("off from the start: capture allowed, nothing reported")
  func offFromStart() {
    var gate = SecureInputGate(releaseDelay: Self.delay)
    let first = gate.observe(secure: false, at: Self.ms(0))
    #expect(first.allowsCapture)
    #expect(first.report == nil)
    let later = gate.observe(secure: false, at: Self.ms(20))
    #expect(later.allowsCapture)
    #expect(later.report == nil)
  }

  @Test("RED: on blocks at once and reports once")
  func onBlocksAtOnce() {
    var gate = SecureInputGate(releaseDelay: Self.delay)
    _ = gate.observe(secure: false, at: Self.ms(0))
    let on = gate.observe(secure: true, at: Self.ms(20))
    #expect(!on.allowsCapture)
    #expect(on.report == .blocked)
    let stillOn = gate.observe(secure: true, at: Self.ms(40))
    #expect(!stillOn.allowsCapture)
    #expect(stillOn.report == nil)
  }

  @Test("on at the first reading blocks and reports")
  func onAtFirstReading() {
    var gate = SecureInputGate(releaseDelay: Self.delay)
    let first = gate.observe(secure: true, at: Self.ms(0))
    #expect(!first.allowsCapture)
    #expect(first.report == .blocked)
  }

  @Test("RED: off is released only after the delay, then reported once")
  func releaseAfterDelay() {
    var gate = SecureInputGate(releaseDelay: Self.delay)
    _ = gate.observe(secure: true, at: Self.ms(0))
    let offStart = gate.observe(secure: false, at: Self.ms(20))
    #expect(!offStart.allowsCapture)
    #expect(offStart.report == nil)
    let almost = gate.observe(secure: false, at: Self.ms(519))
    #expect(!almost.allowsCapture)
    #expect(almost.report == nil)
    let released = gate.observe(secure: false, at: Self.ms(520))
    #expect(released.allowsCapture)
    #expect(released.report == .released)
    let after = gate.observe(secure: false, at: Self.ms(540))
    #expect(after.allowsCapture)
    #expect(after.report == nil)
  }

  @Test("RED: a flap every tick stays blocked with one report, then releases once")
  func flappingIsOneEpisode() {
    var gate = SecureInputGate(releaseDelay: Self.delay)
    _ = gate.observe(secure: false, at: Self.ms(0))
    var reports: [SecureInputGate.Report] = []
    var allowed: [Bool] = []
    // The owner's log: a switch about every 22 ms; the tick runs every 20 ms.
    for tick in 1...50 {
      let reading = gate.observe(secure: tick % 2 == 1, at: Self.ms(tick * 20))
      allowed.append(reading.allowsCapture)
      if let report = reading.report { reports.append(report) }
    }
    #expect(reports == [.blocked])
    #expect(!allowed.contains(true))
    // Then off for good: released once, 500 ms after the last on reading.
    let lastOn = 49 * 20
    for time in stride(from: 51 * 20, through: lastOn + 600, by: 20) {
      let reading = gate.observe(secure: false, at: Self.ms(time))
      if let report = reading.report { reports.append(report) }
      #expect(reading.allowsCapture == (time >= 50 * 20 + 500))
    }
    #expect(reports == [.blocked, .released])
  }

  @Test("a new on reading during the wait restarts it")
  func onDuringWaitRestarts() {
    var gate = SecureInputGate(releaseDelay: Self.delay)
    _ = gate.observe(secure: true, at: Self.ms(0))
    _ = gate.observe(secure: false, at: Self.ms(100))
    _ = gate.observe(secure: true, at: Self.ms(400))
    let tooEarly = gate.observe(secure: false, at: Self.ms(700))
    #expect(!tooEarly.allowsCapture)
    let stillEarly = gate.observe(secure: false, at: Self.ms(1_199))
    #expect(!stillEarly.allowsCapture)
    let released = gate.observe(secure: false, at: Self.ms(1_200))
    #expect(released.allowsCapture)
    #expect(released.report == .released)
  }

  @Test("a clock reading that goes backwards never releases early")
  func backwardsClockDoesNotRelease() {
    var gate = SecureInputGate(releaseDelay: Self.delay)
    _ = gate.observe(secure: true, at: Self.ms(1_000))
    _ = gate.observe(secure: false, at: Self.ms(1_020))
    let backwards = gate.observe(secure: false, at: Self.ms(10))
    #expect(!backwards.allowsCapture)
    #expect(backwards.report == nil)
  }
}
