import Foundation
import Testing

@testable import MacPlatform

/// A probe whose next results a test scripts; once the script is used up it repeats the
/// last result.
private final class ScriptedProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var script: [EventTapProbeResult]
  private var runs = 0

  init(_ script: [EventTapProbeResult]) { self.script = script }

  func set(_ next: [EventTapProbeResult]) { lock.withLock { script = next } }

  func run() -> EventTapProbeResult {
    lock.withLock {
      runs += 1
      return script.count > 1 ? script.removeFirst() : script[0]
    }
  }

  var count: Int { lock.withLock { runs } }
}

private final class Lines: @unchecked Sendable {
  private let lock = NSLock()
  private var lines: [String] = []
  func append(_ line: String) { lock.withLock { lines.append(line) } }
  var all: [String] { lock.withLock { lines } }
}

/// The in-process reads of a long-running process: the first answer, forever (issue #414).
private let cachedReady: @Sendable () -> EventTapReadiness = { .ready }

// M2-001-FOLLOWUP-002 (#414). On the owner's Mac, Accessibility was turned off while
// `serve` ran: WindowServer denied post-event access at once, but the server's own
// `AXIsProcessTrusted()` and `CGPreflightPostEventAccess()` kept answering "granted" from
// an in-process cache, so the #413 watch never fired. The fresh reading must catch it.
@Suite("M2-001-FOLLOWUP-002 fresh permission readings")
struct FreshEventTapReadinessTests {
  @Test("cached in-process reads say ready, a fresh probe says revoked: the watch fires")
  func freshRevocationFiresTheWatch() {
    let probe = ScriptedProbe([.reading(.ready), .reading(.accessibilityDenied)])
    let fresh = FreshEventTapReadiness(
      inProcess: cachedReady, probe: { probe.run() }, report: { _ in })
    let revocations = Lines()
    let watch = EventTapPermissionWatch(
      readiness: { fresh.read() }, onRevoked: { revocations.append($0.rawValue) })
    #expect(watch.check() == .ready)
    #expect(watch.check() == .accessibilityDenied)
    #expect(revocations.all == ["accessibilityDenied"])
  }

  @Test("the old watch over the cached in-process reads never fires (the #414 failure)")
  func cachedReadsAloneNeverFire() {
    let revocations = Lines()
    let watch = EventTapPermissionWatch(
      readiness: cachedReady, onRevoked: { revocations.append($0.rawValue) })
    for _ in 0..<5 { #expect(watch.check() == .ready) }
    #expect(revocations.all.isEmpty)
  }

  @Test("the probe's listen-access reading counts too")
  func freshListenRevocation() {
    let fresh = FreshEventTapReadiness(
      inProcess: cachedReady, probe: { .reading(.listenAccessDenied) }, report: { _ in })
    #expect(fresh.read() == .listenAccessDenied)
  }

  @Test("an in-process reading that is not ready wins without running the probe")
  func inProcessDenialWins() {
    let probe = ScriptedProbe([.reading(.ready)])
    let fresh = FreshEventTapReadiness(
      inProcess: { .listenAccessDenied }, probe: { probe.run() }, report: { _ in })
    #expect(fresh.read() == .listenAccessDenied)
    #expect(probe.count == 0)
  }

  @Test("one failed probe never stops a healthy server; it is reported")
  func oneFailureIsInconclusive() {
    let probe = ScriptedProbe([.failed("timed out"), .reading(.ready), .failed("timed out")])
    let lines = Lines()
    let fresh = FreshEventTapReadiness(
      inProcess: cachedReady, probe: { probe.run() }, report: { lines.append($0) })
    #expect(fresh.read() == .ready)
    #expect(fresh.read() == .ready)
    #expect(fresh.read() == .ready)
    #expect(lines.all.count == 2)
    #expect(lines.all.allSatisfy { $0.contains("timed out") })
  }

  @Test("failures in a row up to the limit read as unconfirmed, not as a revocation")
  func repeatedFailuresAreConservative() {
    let probe = ScriptedProbe([.failed("exit status 1")])
    let fresh = FreshEventTapReadiness(
      inProcess: cachedReady, probe: { probe.run() }, report: { _ in })
    #expect(FreshEventTapReadiness.defaultInconclusiveLimit == 2)
    #expect(fresh.read() == .ready)
    #expect(fresh.read() == .unconfirmed)
    // The handler's re-check sees the same: still unconfirmed, so 78, not 75 or 77.
    #expect(fresh.read() == .unconfirmed)
    // A conclusive reading resets the count.
    probe.set([.reading(.ready), .failed("exit status 1")])
    #expect(fresh.read() == .ready)
    #expect(fresh.read() == .ready)
  }

  @Test("watch plus handler: tap removed first, fresh re-check, 77")
  func handlerUsesTheFreshRecheck() {
    let probe = ScriptedProbe([.reading(.ready), .reading(.accessibilityDenied)])
    let fresh = FreshEventTapReadiness(
      inProcess: cachedReady, probe: { probe.run() }, report: { _ in })
    let events = Lines()
    let handler = EventTapRevocationHandler(
      removeTap: { events.append("removeTap") },
      stopSuppression: { events.append("stopSuppression") },
      recheck: { fresh.read() },
      report: { _ in },
      stop: { events.append("stop \($0)") },
      exit: { events.append("exit \($0)") },
      after: { _, work in work() })
    let watch = EventTapPermissionWatch(readiness: { fresh.read() }, onRevoked: handler.handle)
    #expect(watch.check() == .ready)
    #expect(watch.check() == .accessibilityDenied)
    #expect(events.all == ["removeTap", "stopSuppression", "exit 77", "stop 77"])
  }

  @Test(
    "a stop the probe could not confirm has its own reason and status (PR #415 review)",
    arguments: [
      (EventTapReadiness.unconfirmed, Int32(78)),
      (EventTapReadiness.ready, Int32(75)),
      (EventTapReadiness.accessibilityDenied, Int32(77)),
    ])
  func unconfirmedStop(second: EventTapReadiness, status: Int32) {
    let events = Lines()
    let reports = Lines()
    let handler = EventTapRevocationHandler(
      removeTap: { events.append("removeTap") }, stopSuppression: {},
      recheck: { second }, report: { reports.append($0) },
      stop: { events.append("stop \($0)") }, exit: { _ in }, after: { _, work in work() })
    handler.handle(.unconfirmed)
    #expect(events.all == ["removeTap", "stop \(status)"])
    #expect(EventTapRevocationHandler.unconfirmedStatus == 78)
    #expect(reports.all.first?.contains("could not confirm input permissions") == true)
    #expect(reports.all.first?.contains("not granted") == false)
    if second == .unconfirmed {
      #expect(reports.all.last?.contains("could not confirm input permissions") == true)
      #expect(reports.all.last?.contains("revoked") == false)
    }
  }

  @Test("unconfirmed is never a TCC answer and blocks remote mode")
  func unconfirmedReading() {
    #expect(!EventTapReadiness.unconfirmed.canEnterRemote)
    #expect(EventTapReadiness.unconfirmed.failure != nil)
  }

  @Test("a fresh re-check that recovered stops with 75")
  func handlerTransientWithFreshRecheck() {
    let probe = ScriptedProbe([.reading(.accessibilityDenied), .reading(.ready)])
    let fresh = FreshEventTapReadiness(
      inProcess: cachedReady, probe: { probe.run() }, report: { _ in })
    let events = Lines()
    let handler = EventTapRevocationHandler(
      removeTap: { events.append("removeTap") }, stopSuppression: {},
      recheck: { fresh.read() }, report: { _ in },
      stop: { events.append("stop \($0)") }, exit: { _ in }, after: { _, work in work() })
    handler.handle(fresh.read())
    #expect(events.all == ["removeTap", "stop 75"])
  }
}

/// The process runner, with `/bin/sh` standing in for `MacKVM permission-probe`.
@Suite("M2-001-FOLLOWUP-002 EventTapPermissionProbe")
struct EventTapPermissionProbeTests {
  private func shell(_ script: String, timeout: DispatchTimeInterval = .seconds(5))
    -> EventTapPermissionProbe
  {
    EventTapPermissionProbe(
      executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], timeout: timeout)
  }

  @Test("each reading the subcommand prints is read back", arguments: EventTapReadiness.allCases)
  func roundTrip(reading: EventTapReadiness) {
    let printed = EventTapPermissionProbe.output(reading)
    #expect(EventTapPermissionProbe.parse(Data(printed.utf8)) == reading)
    #expect(shell("printf '%s' '\(printed)'").run() == .reading(reading))
  }

  @Test("bad output, a bad exit and a missing executable fail")
  func failures() {
    #expect(shell("echo granted").run() == .failed("unreadable output"))
    #expect(shell("echo ready; exit 3").run() == .failed("exit status 3"))
    #expect(
      EventTapPermissionProbe(executable: URL(fileURLWithPath: "/nonexistent/MacKVM")).run()
        == .failed("could not start"))
  }

  /// A private executable script that exits 3, which a test may replace or delete.
  private func script(in directory: URL, named name: String) throws -> URL {
    let file = directory.appendingPathComponent(name)
    try Data("#!/bin/sh\nexit 3\n".utf8).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    return file
  }

  @Test("an executable replaced or deleted after launch is named in the failure (PR #415)")
  func executableChangedOrMissing() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("probe-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = try script(in: directory, named: "MacKVM")
    let probe = EventTapPermissionProbe(executable: executable, arguments: [])
    #expect(probe.run() == .failed("exit status 3"))
    // Replaced, as a rebuild does: a new file renamed over the same path.
    let rebuilt = try script(in: directory, named: "MacKVM.new")
    #expect(rename(rebuilt.path, executable.path) == 0)
    #expect(probe.run() == .failed("executable changed or missing; exit status 3"))
    try FileManager.default.removeItem(at: executable)
    #expect(probe.run() == .failed("executable changed or missing; could not start"))
  }

  @Test("a hung probe is killed at the deadline; the caller is not held")
  func hungProbeTimesOut() {
    let started = Date()
    #expect(shell("sleep 30", timeout: .milliseconds(200)).run() == .failed("timed out"))
    #expect(Date().timeIntervalSince(started) < 2)
    let again = Date()
    #expect(shell("sleep 30").run(deadline: .milliseconds(200)) == .failed("timed out"))
    #expect(Date().timeIntervalSince(again) < 2)
  }

  @Test("the subcommand name and the deadline")
  func constants() {
    #expect(EventTapPermissionProbe.subcommand == "permission-probe")
    #expect(EventTapPermissionProbe.defaultTimeout == .milliseconds(750))
    #expect(EventTapPermissionProbe.launchTimeout == .seconds(3))
    #expect(EventTapPermissionProbe.ofCurrentExecutable() != nil)
  }
}
