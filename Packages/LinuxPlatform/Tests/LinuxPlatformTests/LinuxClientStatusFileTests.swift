import Foundation
import Glibc
import LinuxPlatform
import Synchronization
import Testing

// M4-NETIF-007: `$XDG_RUNTIME_DIR/mackvm-client/status` (docs/adr/M4-NETIF-001-interface-selection.md,
// "Status vocabulary"). `XDG_RUNTIME_DIR` must be absolute, a directory (not a link) owned by
// the effective user with mode 0700; `mackvm-client` is created 0700 and checked; the file is
// 0600, written through an `O_EXCL|O_NOFOLLOW` temporary file and `rename`. Otherwise nothing
// is written. Every test uses its own temporary runtime directory.

private let foreignUID: uid_t = 4242

private final class TemporaryRuntime {
  let base: String

  init(mode: mode_t = 0o700) {
    base =
      FileManager.default.temporaryDirectory
      .appendingPathComponent("mackvm-runtime-\(UUID().uuidString)").path
    precondition(mkdir(base, 0o700) == 0)
    precondition(chmod(base, mode) == 0)
  }

  deinit {
    _ = chmod(base, 0o700)
    try? FileManager.default.removeItem(atPath: base)
  }

  var directory: String { base + "/mackvm-client" }
  var file: String { directory + "/status" }

  func statusFile(
    runtime: String? = nil, effectiveUserID: @escaping @Sendable () -> uid_t = { geteuid() }
  ) -> LinuxClientStatusFile {
    LinuxClientStatusFile(
      variables: ["XDG_RUNTIME_DIR": runtime ?? base], effectiveUserID: effectiveUserID)
  }

  func mode(_ path: String) -> mode_t? {
    var status = stat()
    guard lstat(path, &status) == 0 else { return nil }
    return status.st_mode & 0o7777
  }

  func exists(_ path: String) -> Bool {
    var status = stat()
    return lstat(path, &status) == 0
  }

  func content() -> String? {
    FileManager.default.contents(atPath: file).map { String(decoding: $0, as: UTF8.self) }
  }

  func entries() -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: directory))?.sorted() ?? []
  }

  func put(_ content: String, mode: mode_t = 0o600) {
    _ = mkdir(directory, 0o700)
    precondition(FileManager.default.createFile(atPath: file, contents: Data(content.utf8)))
    precondition(chmod(file, mode) == 0)
  }
}

private let fallback = LinuxClientStatusRecord(
  connection: .connected, interface: .fallbackAfterFailures)

@Suite("M4-NETIF-007 Linux client status file", .serialized)
struct LinuxClientStatusFileTests {
  // MARK: Happy path

  @Test("a write creates a 0700 directory and a 0600 file with the fixed schema, and reads back")
  func writeRoundTrip() {
    let runtime = TemporaryRuntime()
    #expect(runtime.statusFile().write(fallback))
    #expect(runtime.mode(runtime.directory) == 0o700)
    #expect(runtime.mode(runtime.file) == 0o600)
    #expect(runtime.entries() == ["status"])
    #expect(
      runtime.content()
        == #"{"schemaVersion":1,"connection":"connected","interface":"fallbackAfterFailures"}"#
        + "\n")
    #expect(runtime.statusFile().read() == .loaded(fallback))

    // A second write replaces the file through a rename (a new inode), leaving no temporary.
    var before = stat()
    _ = lstat(runtime.file, &before)
    let next = LinuxClientStatusRecord(connection: .reconnecting, interface: .chosenInterface)
    #expect(runtime.statusFile().write(next))
    var after = stat()
    _ = lstat(runtime.file, &after)
    #expect(before.st_ino != after.st_ino)
    #expect(runtime.entries() == ["status"])
    #expect(runtime.statusFile().read() == .loaded(next))
  }

  @Test("every state round-trips; the vocabulary is closed and carries no name or address")
  func vocabulary() {
    let runtime = TemporaryRuntime()
    #expect(
      LinuxClientConnectionState.allCases.map(\.rawValue) == [
        "starting", "connecting", "connected", "reconnecting", "stopped",
      ])
    #expect(
      LinuxClientInterfaceState.allCases.map(\.rawValue) == [
        "automatic", "chosenInterface", "chosenInterfaceMissing", "fallbackAfterFailures",
        "strictWaiting", "bindingNotPermitted", "settingsRefused", "settingsUnreadable",
      ])
    for connection in LinuxClientConnectionState.allCases {
      for interface in LinuxClientInterfaceState.allCases {
        let record = LinuxClientStatusRecord(connection: connection, interface: interface)
        #expect(runtime.statusFile().write(record))
        #expect(runtime.statusFile().read() == .loaded(record))
        let bytes = LinuxClientStatusFile.serialize(record)
        #expect(LinuxClientStatusFile.parse(bytes) == record)
        #expect(bytes.allSatisfy { (0x20...0x7E).contains($0) || $0 == 0x0A })
      }
    }
  }

  @Test("no file and no directory read as absent; an unset XDG_RUNTIME_DIR writes nothing")
  func absent() {
    let runtime = TemporaryRuntime()
    #expect(runtime.statusFile().read() == .absent)
    _ = mkdir(runtime.directory, 0o700)
    #expect(runtime.statusFile().read() == .absent)
    let unset = LinuxClientStatusFile(variables: [:])
    #expect(unset.write(fallback) == false)
    #expect(unset.read() == .absent)
    #expect(unset.filePath == nil)
  }

  // MARK: Refusals of the runtime directory

  @Test("a relative XDG_RUNTIME_DIR is refused: nothing written, the read is refused")
  func relativeRuntime() {
    let runtime = TemporaryRuntime()
    let relative = LinuxClientStatusFile(variables: ["XDG_RUNTIME_DIR": "run/user/1000"])
    #expect(relative.filePath == nil)
    #expect(relative.write(fallback) == false)
    #expect(relative.read() == .refused)
    #expect(!runtime.exists(runtime.directory))
  }

  @Test(
    "an XDG_RUNTIME_DIR with a mode other than 0700 is refused",
    arguments: [
      0o755, 0o750, 0o711, 0o777, 0o1777, 0o500,
    ] as [mode_t])
  func runtimeMode(_ mode: mode_t) {
    let runtime = TemporaryRuntime(mode: mode)
    #expect(runtime.statusFile().write(fallback) == false)
    #expect(!runtime.exists(runtime.directory))
    #expect(runtime.statusFile().read() == .refused)
  }

  @Test("an XDG_RUNTIME_DIR owned by another user is refused")
  func runtimeOwner() {
    let runtime = TemporaryRuntime()
    let foreign = runtime.statusFile(effectiveUserID: { foreignUID })
    #expect(foreign.write(fallback) == false)
    #expect(!runtime.exists(runtime.directory))
    #expect(foreign.read() == .refused)
    // As root (the verification image), a real foreign owner too.
    if geteuid() == 0 {
      precondition(chown(runtime.base, foreignUID, foreignUID) == 0)
      #expect(runtime.statusFile().write(fallback) == false)
      #expect(!runtime.exists(runtime.directory))
      #expect(runtime.statusFile().read() == .refused)
    }
  }

  @Test("an XDG_RUNTIME_DIR that is a link, or not a directory, is refused")
  func runtimeLinkOrFile() {
    let runtime = TemporaryRuntime()
    let link = runtime.base + "-link"
    precondition(symlink(runtime.base, link) == 0)
    defer { unlink(link) }
    #expect(runtime.statusFile(runtime: link).write(fallback) == false)
    #expect(!runtime.exists(runtime.directory))
    #expect(runtime.statusFile(runtime: link).read() == .refused)

    let plain = runtime.base + "-file"
    precondition(FileManager.default.createFile(atPath: plain, contents: Data()))
    precondition(chmod(plain, 0o700) == 0)
    defer { unlink(plain) }
    #expect(runtime.statusFile(runtime: plain).write(fallback) == false)
    #expect(runtime.statusFile(runtime: plain).read() == .refused)
    #expect(runtime.statusFile(runtime: runtime.base + "-missing").write(fallback) == false)
  }

  // MARK: Refusals of the mackvm-client directory

  @Test("an existing mackvm-client directory with another mode is refused and never loosened")
  func directoryMode() {
    let runtime = TemporaryRuntime()
    precondition(mkdir(runtime.directory, 0o700) == 0)
    precondition(chmod(runtime.directory, 0o755) == 0)
    #expect(runtime.statusFile().write(fallback) == false)
    #expect(runtime.mode(runtime.directory) == 0o755)
    #expect(!runtime.exists(runtime.file))
    #expect(runtime.statusFile().read() == .refused)
  }

  @Test("a mackvm-client link or file is refused; the link's target is untouched")
  func directoryLink() {
    let runtime = TemporaryRuntime()
    let target = TemporaryRuntime()
    precondition(symlink(target.base, runtime.directory) == 0)
    #expect(runtime.statusFile().write(fallback) == false)
    #expect(target.entries().isEmpty)
    #expect((try? FileManager.default.contentsOfDirectory(atPath: target.base))?.isEmpty == true)
    #expect(runtime.statusFile().read() == .refused)
    unlink(runtime.directory)

    precondition(FileManager.default.createFile(atPath: runtime.directory, contents: Data()))
    #expect(runtime.statusFile().write(fallback) == false)
    #expect(runtime.statusFile().read() == .refused)
  }

  @Test(
    "a mackvm-client directory owned by another user is refused (root only)",
    .enabled(if: geteuid() == 0))
  func directoryOwner() {
    let runtime = TemporaryRuntime()
    precondition(mkdir(runtime.directory, 0o700) == 0)
    precondition(chown(runtime.directory, foreignUID, foreignUID) == 0)
    #expect(runtime.statusFile().write(fallback) == false)
    #expect(!runtime.exists(runtime.file))
    #expect(runtime.statusFile().read() == .refused)
  }

  // MARK: The file

  @Test("a link at the file's name is replaced, never followed; its target is untouched")
  func fileLinkReplaced() throws {
    let runtime = TemporaryRuntime()
    let target = runtime.base + "/target"
    precondition(FileManager.default.createFile(atPath: target, contents: Data("keep".utf8)))
    precondition(mkdir(runtime.directory, 0o700) == 0)
    precondition(symlink(target, runtime.file) == 0)
    #expect(runtime.statusFile().read() == .refused)
    #expect(runtime.statusFile().write(fallback))
    #expect(
      FileManager.default.contents(atPath: target).map { String(decoding: $0, as: UTF8.self) }
        == "keep")
    #expect(runtime.mode(runtime.file) == 0o600)
    #expect(runtime.statusFile().read() == .loaded(fallback))
  }

  @Test("a file with group or other bits, another owner, or too large is refused")
  func fileRefused() {
    let good = String(
      decoding: LinuxClientStatusFile.serialize(fallback), as: UTF8.self)
    for mode: mode_t in [0o644, 0o640, 0o604, 0o4600, 0o700] {
      let runtime = TemporaryRuntime()
      runtime.put(good, mode: mode)
      #expect(runtime.statusFile().read() == .refused)
    }
    let large = TemporaryRuntime()
    large.put(good + String(repeating: " ", count: 4096))
    #expect(large.statusFile().read() == .refused)
    if geteuid() == 0 {
      let foreign = TemporaryRuntime()
      foreign.put(good)
      precondition(chown(foreign.file, foreignUID, foreignUID) == 0)
      #expect(foreign.statusFile().read() == .refused)
    }
  }

  @Test(
    "a safe file that is not exactly the format is unreadable",
    arguments: [
      "", "{", "{}", #"{"schemaVersion":1,"connection":"connected"}"#,
      #"{"schemaVersion":2,"connection":"connected","interface":"automatic"}"#,
      #"{"schemaVersion":1,"connection":"online","interface":"automatic"}"#,
      #"{"schemaVersion":1,"connection":"connected","interface":"eth0"}"#,
      #"{"schemaVersion":1,"connection":"connected","interface":"automatic","name":"eth0"}"#,
      #"{"schemaVersion":1,"connection":"connected","interface":"automatic"}"#,
      #"{"connection":"connected","interface":"automatic","schemaVersion":1}"# + "\n",
    ])
  func unreadable(_ content: String) {
    let runtime = TemporaryRuntime()
    runtime.put(content)
    #expect(runtime.statusFile().read() == .unreadable)
  }

  @Test("a stale temporary file left by a crashed writer is removed by the next write")
  func staleTemporary() {
    let runtime = TemporaryRuntime()
    runtime.put("old")
    let stale = runtime.directory + "/.status.0123abcd.tmp"
    precondition(FileManager.default.createFile(atPath: stale, contents: Data("x".utf8)))
    #expect(runtime.statusFile().write(fallback))
    #expect(runtime.entries() == ["status"])
  }

  @Test("concurrent writers leave one complete file and no temporary file")
  func concurrentWrites() async {
    let runtime = TemporaryRuntime()
    let file = runtime.statusFile()
    let records = LinuxClientInterfaceState.allCases.map {
      LinuxClientStatusRecord(connection: .connecting, interface: $0)
    }
    // A writer that finds the lock held skips its write (L-2); at least one gets through.
    let written = await withTaskGroup(of: Bool.self) { group in
      for round in 0..<8 {
        for record in records {
          group.addTask { file.write(record) || round < 0 }
        }
      }
      var count = 0
      for await success in group where success { count += 1 }
      return count
    }
    #expect(written >= 1)
    guard case .loaded(let record) = file.read() else {
      Issue.record("not loaded")
      return
    }
    #expect(records.contains(record))
    #expect(runtime.entries() == ["status"])
  }

  @Test("M4-NETIF-013: a write that overlaps a read is never skipped")
  func writeDuringReadLands() {
    let runtime = TemporaryRuntime()
    let connecting = LinuxClientStatusRecord(connection: .connecting, interface: .automatic)
    let connected = LinuxClientStatusRecord(connection: .connected, interface: .automatic)
    #expect(runtime.statusFile().write(connecting))
    let writer = runtime.statusFile()
    let landed = Mutex(false)
    let reader = LinuxClientStatusFile(
      variables: ["XDG_RUNTIME_DIR": runtime.base],
      whileReading: { landed.withLock { $0 = writer.write(connected) } })
    #expect(reader.read() == .loaded(connected))
    #expect(landed.withLock { $0 })
    #expect(runtime.statusFile().read() == .loaded(connected))
    #expect(runtime.entries() == ["status"])
  }

  @Test("L-2: a lock held elsewhere never blocks: the write is skipped, the read takes no lock")
  func heldLockNeverBlocks() throws {
    let runtime = TemporaryRuntime()
    #expect(runtime.statusFile().write(fallback))
    let holder = open(runtime.directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    try #require(holder >= 0)
    defer { close(holder) }
    try #require(flock(holder, LOCK_EX) == 0)

    let next = LinuxClientStatusRecord(connection: .stopped, interface: .automatic)
    var started = ContinuousClock.now
    #expect(runtime.statusFile().write(next) == false)
    #expect(ContinuousClock.now - started < .milliseconds(100))
    // M4-NETIF-013: the read takes no lock, so it loads the file at once.
    started = ContinuousClock.now
    #expect(runtime.statusFile().read() == .loaded(fallback))
    #expect(ContinuousClock.now - started < .milliseconds(100))
    #expect(runtime.entries() == ["status"])

    // Any other holder, shared or exclusive, still makes a writer skip (I-5).
    try #require(flock(holder, LOCK_SH) == 0)
    #expect(runtime.statusFile().write(next) == false)
    #expect(runtime.statusFile().read() == .loaded(fallback))

    try #require(flock(holder, LOCK_UN) == 0)
    #expect(runtime.statusFile().write(next))
    #expect(runtime.statusFile().read() == .loaded(next))
  }
}
