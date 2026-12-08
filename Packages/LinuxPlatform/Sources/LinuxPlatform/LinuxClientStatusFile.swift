import Foundation
import Glibc

// M4-NETIF-007: the Linux client's status file, `$XDG_RUNTIME_DIR/mackvm-client/status`
// (docs/adr/M4-NETIF-001-interface-selection.md, "Status vocabulary").
//
// - `XDG_RUNTIME_DIR` must be absolute and name a directory, not a link (`lstat`), owned by the
//   effective user, with mode exactly 0700. It is opened with `O_DIRECTORY|O_NOFOLLOW` and
//   checked again with `fstat` (same object). Unset means no status file; anything else that
//   fails means no status file and a refused read. The client then keeps its status lines.
// - `mackvm-client` below it is created 0700 with `mkdirat` (a directory this code created is
//   set to 0700 with `fchmod`, whatever the umask), checked with `fstatat(AT_SYMLINK_NOFOLLOW)`:
//   a directory owned by the effective user with mode exactly 0700. An existing directory's
//   mode is never changed. It is opened `O_DIRECTORY|O_NOFOLLOW` and checked with `fstat`. A
//   writer locks it with a non-blocking exclusive `flock`, so writers exclude one another and
//   stale temporary files can be removed. The client never waits for the lock (security
//   review L-2 of PR #398): a write that finds it held is skipped and the caller writes again
//   at its next status line.
// - A read takes no lock (M4-NETIF-013): `renameat` replaces `status` atomically, so a read
//   opens either the old or the new complete file. A shared lock here made the writer skip a
//   record that overlapped a read (`mackvm-client status` from the settings dialog), and the
//   file could keep `connecting` for a whole session.
// - Write: a 0600 temporary file created with `O_CREAT|O_EXCL|O_NOFOLLOW`, written, `fsync`ed
//   and `renameat`ed over `status`, then the directory is `fsync`ed. A link at `status` is
//   replaced, never followed. Stale temporary files are removed under the lock.
// - Read: `openat` with `O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC`, then `fstat`: a regular
//   file owned by the effective user, at most 0600 with no setuid, setgid or sticky bit, at
//   most 4 KiB. Anything else is refused. A file that passes but is not exactly the format is
//   unreadable.
// - Format: exactly `{"schemaVersion":1,"connection":"<state>","interface":"<state>"}` and a
//   newline, with the states below. A closed vocabulary: no interface name, index or address
//   can be stored. The app maps each state to its fixed text; the GUI reads that text through
//   `mackvm-client status`, never the JSON.
// - Nothing here logs.

/// Where the client's connection is.
package enum LinuxClientConnectionState: String, CaseIterable, Equatable, Sendable {
  case starting
  case connecting
  case connected
  case reconnecting
  case stopped
}

/// The client's interface state, one case per fixed status line of the ADR.
package enum LinuxClientInterfaceState: String, CaseIterable, Equatable, Sendable {
  /// No interface is chosen.
  case automatic
  /// Connecting through the chosen interface.
  case chosenInterface
  /// The chosen interface is missing; this attempt connects automatically.
  case chosenInterfaceMissing
  /// The chosen interface failed the threshold; automatic until a session established this
  /// way ends.
  case fallbackAfterFailures
  /// Strict, and the chosen interface is missing: waiting for it.
  case strictWaiting
  /// The kernel refused to bind to the chosen interface (`EPERM`, Linux before 5.7).
  case bindingNotPermitted
  /// The settings file was refused (unsafe); automatic.
  case settingsRefused
  /// The settings file was unreadable; automatic.
  case settingsUnreadable
}

/// The content of the status file.
package struct LinuxClientStatusRecord: Equatable, Sendable {
  package var connection: LinuxClientConnectionState
  package var interface: LinuxClientInterfaceState

  package init(connection: LinuxClientConnectionState, interface: LinuxClientInterfaceState) {
    self.connection = connection
    self.interface = interface
  }
}

/// What reading the status file found.
package enum LinuxClientStatusReadResult: Equatable, Sendable {
  /// No `XDG_RUNTIME_DIR`, no directory or no file.
  case absent
  case loaded(LinuxClientStatusRecord)
  /// The file passed the checks but is not exactly the format.
  case unreadable
  /// A relative or unsafe `XDG_RUNTIME_DIR`, an unsafe directory, or an unsafe file.
  case refused
}

/// `$XDG_RUNTIME_DIR/mackvm-client/status`.
package struct LinuxClientStatusFile: Sendable {
  package static let directoryName = "mackvm-client"
  package static let fileName = "status"
  package static let schemaVersion = 1
  package static let maximumByteCount = 4096

  private static let directoryMode: mode_t = 0o700
  private static let fileForbiddenBits: mode_t = 0o7177

  /// The runtime directory, or `nil` when `XDG_RUNTIME_DIR` is unset, empty or relative.
  private let runtimePath: String?
  private let runtimeRelative: Bool
  private let effectiveUserID: @Sendable () -> uid_t
  private let whileReading: @Sendable () -> Void

  /// `effectiveUserID` replaces `geteuid()` in tests. `whileReading` runs in `read()` once the
  /// directory is open and checked, just before the file is opened: tests use it to force a
  /// write to overlap a read (M4-NETIF-013).
  package init(
    variables: [String: String],
    effectiveUserID: @escaping @Sendable () -> uid_t = { geteuid() },
    whileReading: @escaping @Sendable () -> Void = {}
  ) {
    let value = variables["XDG_RUNTIME_DIR"] ?? ""
    runtimePath = value.hasPrefix("/") ? value : nil
    runtimeRelative = !value.isEmpty && !value.hasPrefix("/")
    self.effectiveUserID = effectiveUserID
    self.whileReading = whileReading
  }

  /// The status file's path, or `nil` without an absolute `XDG_RUNTIME_DIR`.
  package var filePath: String? {
    runtimePath.map { $0 + "/" + Self.directoryName + "/" + Self.fileName }
  }

  // MARK: Write

  /// Replaces the file with `record`. `false` when any check or step fails; nothing is then
  /// written outside a checked directory.
  package func write(_ record: LinuxClientStatusRecord) -> Bool {
    let bytes = Self.serialize(record)
    switch withDirectory(create: true, locked: true, { replace(with: bytes, in: $0) }) {
    case .opened(let written): return written
    case .missing, .unsafe, .busy: return false
    }
  }

  private func replace(with bytes: [UInt8], in directory: Int32) -> Bool {
    removeStaleTemporaryFiles(in: directory)
    let temporary = ".\(Self.fileName).\(String(UInt64.random(in: .min ... .max), radix: 16)).tmp"
    let descriptor = openat(
      directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { return false }
    let written =
      fchmod(descriptor, 0o600) == 0 && Self.writeAll(bytes, to: descriptor)
      && fsync(descriptor) == 0
    let closed = close(descriptor) == 0
    guard written, closed, renameat(directory, temporary, directory, Self.fileName) == 0 else {
      unlinkat(directory, temporary, 0)
      return false
    }
    _ = fsync(directory)
    return true
  }

  private static func isTemporaryName(_ name: String) -> Bool {
    name.hasPrefix("." + fileName + ".") && name.hasSuffix(".tmp")
  }

  /// Every writer holds the exclusive lock while its temporary file exists, so under that
  /// lock any temporary file is stale.
  private func removeStaleTemporaryFiles(in directory: Int32) {
    let duplicate = dup(directory)
    guard duplicate >= 0, let stream = fdopendir(duplicate) else {
      if duplicate >= 0 { close(duplicate) }
      return
    }
    defer { closedir(stream) }
    var stale: [String] = []
    while let entry = readdir(stream) {
      let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
        pointer.withMemoryRebound(
          to: CChar.self, capacity: MemoryLayout.size(ofValue: entry.pointee.d_name)
        ) { String(validatingCString: $0) }
      }
      if let name, Self.isTemporaryName(name) { stale.append(name) }
    }
    for name in stale { unlinkat(directory, name, 0) }
  }

  // MARK: Read

  /// Takes no lock, so it never delays or skips a write (M4-NETIF-013).
  package func read() -> LinuxClientStatusReadResult {
    switch withDirectory(create: false, locked: false, readFile) {
    case .missing: .absent
    // `.busy` is not reached: an unlocked open never finds the lock held.
    case .unsafe, .busy: .refused
    case .opened(let result): result
    }
  }

  private func readFile(in directory: Int32) -> LinuxClientStatusReadResult {
    whileReading()
    let descriptor = openat(
      directory, Self.fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else { return errno == ENOENT ? .absent : .refused }
    defer { close(descriptor) }
    var opened = stat()
    guard fstat(descriptor, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG,
      opened.st_mode & Self.fileForbiddenBits == 0, opened.st_uid == effectiveUserID(),
      opened.st_size <= Self.maximumByteCount,
      let bytes = Self.readAtMost(Self.maximumByteCount, from: descriptor)
    else { return .refused }
    guard let record = Self.parse(bytes) else { return .unreadable }
    return .loaded(record)
  }

  // MARK: Format

  /// The exact bytes of the file for `record`.
  package static func serialize(_ record: LinuxClientStatusRecord) -> [UInt8] {
    Array(
      (#"{"schemaVersion":\#(schemaVersion),"connection":""#
        + record.connection.rawValue + #"","interface":""# + record.interface.rawValue
        + "\"}\n").utf8)
  }

  /// The record whose serialization is exactly `bytes`, or `nil`.
  package static func parse(_ bytes: [UInt8]) -> LinuxClientStatusRecord? {
    guard bytes.count <= maximumByteCount else { return nil }
    for connection in LinuxClientConnectionState.allCases {
      for interface in LinuxClientInterfaceState.allCases {
        let record = LinuxClientStatusRecord(connection: connection, interface: interface)
        if serialize(record) == bytes { return record }
      }
    }
    return nil
  }

  // MARK: File system

  private enum DirectoryOutcome<T> {
    case missing
    case unsafe
    /// The lock is held elsewhere.
    case busy
    case opened(T)
  }

  /// Opens and checks the runtime directory and `mackvm-client`, takes the latter's exclusive
  /// lock when `locked` (writes only), and runs `body` with its descriptor.
  private func withDirectory<T>(
    create: Bool, locked: Bool, _ body: (Int32) -> T
  ) -> DirectoryOutcome<T> {
    guard let runtimePath else { return runtimeRelative ? .unsafe : .missing }
    var seen = stat()
    guard lstat(runtimePath, &seen) == 0 else { return errno == ENOENT ? .missing : .unsafe }
    guard isPrivateDirectory(seen) else { return .unsafe }
    let runtime = open(runtimePath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard runtime >= 0 else { return .unsafe }
    defer { close(runtime) }
    var opened = stat()
    guard fstat(runtime, &opened) == 0, isPrivateDirectory(opened), Self.isSame(seen, opened)
    else { return .unsafe }

    var created = false
    if create {
      if mkdirat(runtime, Self.directoryName, Self.directoryMode) == 0 {
        created = true
      } else if errno != EEXIST {
        return .unsafe
      }
    }
    var entry = stat()
    guard fstatat(runtime, Self.directoryName, &entry, AT_SYMLINK_NOFOLLOW) == 0 else {
      return errno == ENOENT ? .missing : .unsafe
    }
    // Only a directory just created here, still this process's own, may get its mode set.
    guard entry.st_mode & S_IFMT == S_IFDIR, entry.st_uid == effectiveUserID() else {
      return .unsafe
    }
    let directory = openat(
      runtime, Self.directoryName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard directory >= 0 else { return .unsafe }
    defer { close(directory) }
    var current = stat()
    guard fstat(directory, &current) == 0, Self.isSame(entry, current) else { return .unsafe }
    if created, current.st_mode & 0o7777 != Self.directoryMode {
      guard fchmod(directory, Self.directoryMode) == 0, fstat(directory, &current) == 0 else {
        return .unsafe
      }
    }
    guard isPrivateDirectory(current) else { return .unsafe }
    guard locked else { return .opened(body(directory)) }
    switch lockExclusive(directory) {
    case .locked:
      // Unlock explicitly before the close: a child forked meanwhile shares the open file
      // description until it execs, and would otherwise keep the lock held after the close.
      defer { flock(directory, LOCK_UN) }
      return .opened(body(directory))
    case .busy: return .busy
    case .failed: return .unsafe
    }
  }

  private func isPrivateDirectory(_ status: stat) -> Bool {
    status.st_mode & S_IFMT == S_IFDIR && status.st_mode & 0o7777 == Self.directoryMode
      && status.st_uid == effectiveUserID()
  }

  private static func isSame(_ first: stat, _ second: stat) -> Bool {
    first.st_dev == second.st_dev && first.st_ino == second.st_ino
  }

  private enum LockOutcome {
    case locked
    case busy
    case failed
  }

  /// Never blocks: one try (L-2).
  private func lockExclusive(_ descriptor: Int32) -> LockOutcome {
    while true {
      if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return .locked }
      switch errno {
      case EINTR: continue
      case EWOULDBLOCK: return .busy
      default: return .failed
      }
    }
  }

  private static func readAtMost(_ limit: Int, from descriptor: Int32) -> [UInt8]? {
    var bytes: [UInt8] = []
    var chunk = [UInt8](repeating: 0, count: limit + 1)
    while true {
      let count = chunk.withUnsafeMutableBytes { Glibc.read(descriptor, $0.baseAddress, $0.count) }
      if count < 0 {
        guard errno == EINTR else { return nil }
        continue
      }
      if count == 0 { return bytes }
      bytes += chunk[0..<count]
      guard bytes.count <= limit else { return nil }
    }
  }

  private static func writeAll(_ bytes: [UInt8], to descriptor: Int32) -> Bool {
    var offset = 0
    while offset < bytes.count {
      let count = bytes[offset...].withUnsafeBytes {
        Glibc.write(descriptor, $0.baseAddress, $0.count)
      }
      if count < 0 {
        guard errno == EINTR else { return false }
        continue
      }
      offset += count
    }
    return true
  }
}
