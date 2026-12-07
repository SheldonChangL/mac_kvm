// Fresh permission readings for the revocation watch (M2-001-FOLLOWUP-002, issue #414).
//
// The owner's hardware run of PR #413 showed that a long-running process asks tccd for
// Accessibility and post-event access only on its first reads: `AXIsProcessTrusted()` and a
// granted `CGPreflightPostEventAccess()` are answered from an in-process cache afterwards,
// so the watch kept reading `ready` after Accessibility was turned off. Listen-event access
// is re-read every time. A new process has no cache, and TCC attributes it to the same
// responsible app as its parent (evidence/issues/M2-001-FOLLOWUP-002/). So each reading
// runs a short-lived probe process (`MacKVM permission-probe`) and believes its answer.

import Darwin
import Foundation

/// The outcome of one probe process.
package enum EventTapProbeResult: Equatable, Sendable {
  /// The probe printed a reading and exited 0.
  case reading(EventTapReadiness)
  /// The probe could not be started, timed out, exited badly or printed nothing usable.
  case failed(String)
}

/// Reads the permissions through a fresh process, falling back on the in-process reading.
///
/// - An in-process reading that is not `ready` wins: listen-event access is re-read in
///   process, and a cached "denied" is never stale in the safe direction.
/// - Otherwise the probe's reading wins.
/// - A failed probe is inconclusive. One failure keeps the in-process reading, so one bad
///   spawn never stops a healthy server; `inconclusiveLimit` failures in a row read as
///   `unconfirmed`: post-event access can no longer be confirmed and an unconfirmed tap may
///   be holding the owner's input back, so the server still stops, but not as a revocation
///   (PR #415 review).
///
/// State lives behind one `NSLock`, hence `@unchecked Sendable`.
package final class FreshEventTapReadiness: @unchecked Sendable {
  package static let defaultInconclusiveLimit = 2

  private let inProcess: @Sendable () -> EventTapReadiness
  private let probe: @Sendable () -> EventTapProbeResult
  private let report: @Sendable (String) -> Void
  private let inconclusiveLimit: Int
  private let lock = NSLock()
  private var failures = 0

  package init(
    inProcess: @escaping @Sendable () -> EventTapReadiness,
    probe: @escaping @Sendable () -> EventTapProbeResult,
    report: @escaping @Sendable (String) -> Void,
    inconclusiveLimit: Int = defaultInconclusiveLimit
  ) {
    self.inProcess = inProcess
    self.probe = probe
    self.report = report
    self.inconclusiveLimit = max(1, inconclusiveLimit)
  }

  /// One reading. Safe to call from any thread.
  package func read() -> EventTapReadiness {
    let local = inProcess()
    guard local == .ready else { return local }
    switch probe() {
    case .reading(let reading):
      lock.withLock { failures = 0 }
      return reading
    case .failed(let reason):
      let count = lock.withLock {
        failures += 1
        return failures
      }
      report("the permission probe failed (\(reason)); \(count) in a row")
      return count >= inconclusiveLimit ? .unconfirmed : local
    }
  }
}

/// Runs `MacKVM permission-probe` (or any executable that prints one reading) and waits for
/// it with a deadline. A probe that outlives the deadline is killed and the run fails; the
/// caller's queue is never held longer than `timeout` plus the spawn.
package struct EventTapPermissionProbe: Sendable {
  /// The hidden `MacKVM` subcommand that prints one reading and exits 0.
  package static let subcommand = "permission-probe"
  /// A probe took about 0.1 s on the owner's class of Mac; the deadline leaves room for a
  /// busy system without letting a hung probe delay the watch for long.
  package static let defaultTimeout = DispatchTimeInterval.milliseconds(750)
  /// The first run after a build took 0.55 s here (cold launch). The launch-time probe runs
  /// before any tap exists, so it can wait longer.
  package static let launchTimeout = DispatchTimeInterval.seconds(3)

  private let executable: URL
  private let arguments: [String]
  private let timeout: DispatchTimeInterval
  /// The executable as it was when the probe was made; a rebuild or a delete changes it.
  private let identity: ExecutableIdentity?

  package init(
    executable: URL, arguments: [String] = [subcommand],
    timeout: DispatchTimeInterval = defaultTimeout
  ) {
    self.executable = executable
    self.arguments = arguments
    self.timeout = timeout
    self.identity = ExecutableIdentity(of: executable)
  }

  /// A probe of the running executable, or `nil` if its path cannot be read.
  package static func ofCurrentExecutable() -> EventTapPermissionProbe? {
    var size = UInt32(0)
    _ = _NSGetExecutablePath(nil, &size)
    var buffer = [CChar](repeating: 0, count: Int(size) + 1)
    guard _NSGetExecutablePath(&buffer, &size) == 0 else { return nil }
    let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    let path = String(decoding: bytes, as: UTF8.self)
    return EventTapPermissionProbe(
      executable: URL(fileURLWithPath: path).resolvingSymlinksInPath())
  }

  /// What the probe subcommand prints for `reading`.
  package static func output(_ reading: EventTapReadiness) -> String { reading.rawValue + "\n" }

  /// The reading in a probe's output, or `nil` if it is not exactly one known reading.
  package static func parse(_ data: Data) -> EventTapReadiness? {
    guard data.count <= 64, let text = String(data: data, encoding: .utf8) else { return nil }
    return EventTapReadiness(rawValue: text.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  /// Runs the probe once. Never throws and never waits past the deadline, which is
  /// `timeout` unless `deadline` is given.
  package func run(deadline: DispatchTimeInterval? = nil) -> EventTapProbeResult {
    let result = spawn(deadline: deadline)
    // A failure from an executable that was rebuilt, replaced or deleted since launch says
    // so (PR #415 review): the fix is to start sharing again, not to look at permissions.
    if case .failed(let reason) = result, ExecutableIdentity(of: executable) != identity {
      return .failed("executable changed or missing; \(reason)")
    }
    return result
  }

  private func spawn(deadline: DispatchTimeInterval?) -> EventTapProbeResult {
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    do {
      try process.run()
    } catch {
      return .failed("could not start")
    }
    guard exited.wait(timeout: .now() + (deadline ?? timeout)) == .success else {
      // Only while Foundation has not reaped it, so the pid cannot belong to another
      // process yet (PR #415 review).
      if process.isRunning { kill(process.processIdentifier, SIGKILL) }
      return .failed("timed out")
    }
    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
      return .failed("exit status \(process.terminationStatus)")
    }
    // The probe has exited, so its end of the pipe is closed and this read ends.
    guard let reading = Self.parse(output.fileHandleForReading.readDataToEndOfFile()) else {
      return .failed("unreadable output")
    }
    return .reading(reading)
  }
}

/// Device, inode, size and modification time of a file; `nil` when it cannot be read.
struct ExecutableIdentity: Equatable, Sendable {
  let device: Int64
  let inode: UInt64
  let size: Int64
  let modifiedSeconds: Int
  let modifiedNanoseconds: Int

  init?(of url: URL) {
    var info = stat()
    guard stat(url.path, &info) == 0 else { return nil }
    device = Int64(info.st_dev)
    inode = UInt64(info.st_ino)
    size = Int64(info.st_size)
    modifiedSeconds = info.st_mtimespec.tv_sec
    modifiedNanoseconds = info.st_mtimespec.tv_nsec
  }
}
