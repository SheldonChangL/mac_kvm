import Foundation
import Glibc
import LinuxPlatform
import Testing

// M4-NETIF-005: the Linux client's settings file (docs/adr/M4-NETIF-001-interface-selection.md,
// "Persistence and precedence"). Every test uses its own temporary XDG_CONFIG_HOME.
//
// Another owner is tested two ways: the store's `adjustStatus` hook rewrites `st_uid` of every
// status it sees (or `effectiveUserID` names another user), which works without privileges;
// and, when the tests run as root (the Docker verification image), a real `chown` to an
// unused uid, since root's own files then count as foreign to a non-root effective user.

private let foreignUID: uid_t = 4242

/// A temporary configuration home, removed when the test ends.
private final class TemporarySettings {
  let base: String

  init() {
    let name = "mackvm-settings-\(UUID().uuidString)"
    base = FileManager.default.temporaryDirectory.appendingPathComponent(name).path
    precondition(mkdir(base, 0o700) == 0)
  }

  deinit {
    try? FileManager.default.removeItem(atPath: base)
  }

  var directory: String { base + "/mackvm" }
  var file: String { directory + "/client-settings.json" }

  func store(
    configHome: String? = nil,
    effectiveUserID: @escaping @Sendable () -> uid_t = { geteuid() },
    adjustStatus: @escaping @Sendable (LinuxClientSettingsObject, inout stat) -> Void = { _, _ in },
    temporaryName: (@Sendable (Int32) -> String)? = nil
  ) -> LinuxClientSettingsStore {
    var environment = LinuxClientSettingsEnvironment(
      variables: ["XDG_CONFIG_HOME": configHome ?? base, "HOME": "/nonexistent-home"],
      effectiveUserID: effectiveUserID, adjustStatus: adjustStatus)
    if let temporaryName { environment.temporaryName = temporaryName }
    return LinuxClientSettingsStore(environment: environment)
  }

  /// Creates the directory (0700) and the file with `content` and `mode`.
  func write(_ content: String, mode: mode_t = 0o600) {
    _ = mkdir(directory, 0o700)
    precondition(FileManager.default.createFile(atPath: file, contents: Data(content.utf8)))
    precondition(chmod(file, mode) == 0)
  }

  func content() -> String? {
    FileManager.default.contents(atPath: file).map { String(decoding: $0, as: UTF8.self) }
  }

  func mode(_ path: String) -> mode_t {
    var status = stat()
    precondition(lstat(path, &status) == 0)
    return status.st_mode & 0o7777
  }

  func entries() -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: directory))?.sorted() ?? []
  }
}

private let valid = #"{"interface":"eth0","interfaceKind":"wiredEthernet","strict":true}"#

@Suite("M4-NETIF-005 Linux client settings file", .serialized)
struct LinuxClientSettingsStoreTests {
  // MARK: Happy path and format

  @Test("no file and no directory are absent; a valid file loads every field")
  func absentAndLoaded() {
    let temporary = TemporarySettings()
    #expect(temporary.store().read() == .absent)
    _ = mkdir(temporary.directory, 0o700)
    #expect(temporary.store().read() == .absent)
    temporary.write(valid)
    #expect(
      temporary.store().read()
        == .loaded(
          LinuxClientSettingsRecord(interface: "eth0", strict: true, interfaceKind: .wiredEthernet))
    )
  }

  @Test("the write is 0600, atomic through a renamed temporary file, and reads back")
  func writeRoundTrip() {
    let temporary = TemporarySettings()
    let record = LinuxClientSettingsRecord(interface: "wlan0", strict: false, interfaceKind: .wifi)
    #expect(temporary.store().write(record))
    #expect(temporary.mode(temporary.file) == 0o600)
    #expect(temporary.mode(temporary.directory) == 0o700)
    #expect(temporary.entries() == ["client-settings.json"])
    #expect(
      temporary.content() == #"{"interface":"wlan0","interfaceKind":"wifi","strict":false}"# + "\n")
    #expect(temporary.store().read() == .loaded(record))

    // A second write replaces the file (a new inode) and leaves no temporary file.
    var before = stat()
    _ = lstat(temporary.file, &before)
    #expect(temporary.store().write(LinuxClientSettingsRecord(interface: nil, strict: false)))
    var after = stat()
    _ = lstat(temporary.file, &after)
    #expect(before.st_ino != after.st_ino)
    #expect(temporary.entries() == ["client-settings.json"])
  }

  @Test("automatic is stored as an absent interface, never as auto")
  func automaticIsAbsent() {
    let temporary = TemporarySettings()
    #expect(temporary.store().write(LinuxClientSettingsRecord(interface: nil, strict: false)))
    #expect(temporary.content() == #"{"strict":false}"# + "\n")
    #expect(temporary.store().write(LinuxClientSettingsRecord(interface: "", strict: false)))
    #expect(temporary.content() == #"{"strict":false}"# + "\n")
    #expect(temporary.content()?.contains("auto") == false)
  }

  @Test("an unknown or renamed kind is read as no kind; the interface choice is kept")
  func unknownKind() {
    let temporary = TemporarySettings()
    for kind in ["ethernet", "cellular", "unknown", "modem"] {
      temporary.write(#"{"interface":"eth0","interfaceKind":""# + kind + #"","strict":true}"#)
      #expect(
        temporary.store().read()
          == .loaded(LinuxClientSettingsRecord(interface: "eth0", strict: true, interfaceKind: nil))
      )
    }
  }

  @Test("an interface the format cannot hold is never written")
  func unstorableInterface() {
    let temporary = TemporarySettings()
    for name in ["a\"b", "a\\b", "e\u{E9}", "a\nb"] {
      #expect(!temporary.store().write(LinuxClientSettingsRecord(interface: name, strict: false)))
    }
    #expect(temporary.content() == nil)
  }

  @Test("a record without strict is never written")
  func writeNeedsStrict() {
    let temporary = TemporarySettings()
    #expect(!temporary.store().write(LinuxClientSettingsRecord(interface: "eth0", strict: nil)))
    #expect(temporary.content() == nil)
  }

  @Test("a missing strict or kind still loads; the caller decides what a missing strict means")
  func optionalFields() {
    let temporary = TemporarySettings()
    temporary.write(#"{"interface":"eth0"}"#)
    #expect(
      temporary.store().read()
        == .loaded(LinuxClientSettingsRecord(interface: "eth0", strict: nil)))
    temporary.write(#"{"interface":"eth0","strict":false}"#)
    #expect(
      temporary.store().read()
        == .loaded(LinuxClientSettingsRecord(interface: "eth0", strict: false, interfaceKind: nil)))
  }

  @Test(
    "malformed content is unreadable, not refused",
    arguments: [
      "", "{", "null", "[]", "\"eth0\"", #"{"strict":"true"}"#, #"{"strict":1}"#,
      #"{"interface":5,"strict":false}"#, #"{"strict":false,"extra":1}"#,
      #"{"strict":false,"interfaceKind":7}"#, "\u{FF}\u{FE}",
      // Duplicate keys and null values (review L4/F4).
      #"{"strict":true,"interface":"eth0","interface":"lo"}"#, #"{"strict":false,"strict":true}"#,
      #"{"interface":null,"strict":false}"#, #"{"interfaceKind":null,"strict":false}"#,
      #"{"strict":null}"#,
      // Escapes, control characters, non-ASCII, nesting, trailing data.
      #"{"interface":"eth\u0030","strict":false}"#, "{\"interface\":\"e\tx\",\"strict\":false}",
      #"{"interface":"\#u{E9}","strict":false}"#, #"{"strict":false,"interface":{}}"#,
      #"{"strict":false} x"#, #"{"strict":false,}"#, #"{,"strict":false}"#,
    ])
  func unreadable(_ content: String) {
    let temporary = TemporarySettings()
    temporary.write(content)
    #expect(temporary.store().read() == .unreadable)
  }

  // MARK: Refused objects

  @Test("a symbolic link to a valid file is refused")
  func symlinkRefused() {
    let temporary = TemporarySettings()
    _ = mkdir(temporary.directory, 0o700)
    let target = temporary.base + "/elsewhere.json"
    precondition(FileManager.default.createFile(atPath: target, contents: Data(valid.utf8)))
    precondition(chmod(target, 0o600) == 0)
    precondition(symlink(target, temporary.file) == 0)
    #expect(temporary.store().read() == .refused)
  }

  @Test("a FIFO is refused without blocking")
  func fifoRefused() {
    let temporary = TemporarySettings()
    _ = mkdir(temporary.directory, 0o700)
    precondition(mkfifo(temporary.file, 0o600) == 0)
    #expect(temporary.store().read() == .refused)
  }

  @Test("a directory in the file's place is refused")
  func directoryRefused() {
    let temporary = TemporarySettings()
    _ = mkdir(temporary.directory, 0o700)
    precondition(mkdir(temporary.file, 0o700) == 0)
    #expect(temporary.store().read() == .refused)
  }

  @Test("files beyond 0600 or with special bits are refused; 0600 and 0400 are read")
  func writableRefused() {
    let temporary = TemporarySettings()
    // The trust store's mask (review F1): anything beyond 0600, and the setuid bit.
    for mode: mode_t in [0o620, 0o602, 0o666, 0o660, 0o644, 0o640, 0o604, 0o700, 0o4600] {
      temporary.write(valid, mode: mode)
      #expect(temporary.store().read() == .refused, "mode \(String(mode, radix: 8))")
    }
    for mode: mode_t in [0o600, 0o400] {
      temporary.write(valid, mode: mode)
      #expect(
        temporary.store().read() != .refused, "mode \(String(mode, radix: 8))")
    }
  }

  @Test("4096 bytes are read; 4097 bytes are refused")
  func sizeLimit() {
    let temporary = TemporarySettings()
    let object = #"{"strict":false}"#
    let padded = object + String(repeating: " ", count: 4096 - object.utf8.count)
    temporary.write(padded)
    #expect(
      temporary.store().read() == .loaded(LinuxClientSettingsRecord(interface: nil, strict: false)))
    temporary.write(padded + " ")
    #expect(temporary.store().read() == .refused)
    temporary.write(String(repeating: " ", count: 1 << 20))
    #expect(temporary.store().read() == .refused)
  }

  @Test("a file owned by another user is refused (simulated through the status hook)")
  func foreignFileSimulated() {
    let temporary = TemporarySettings()
    temporary.write(valid)
    let store = temporary.store(adjustStatus: { object, status in
      if object == .settingsFile { status.st_uid = foreignUID }
    })
    #expect(store.read() == .refused)
  }

  @Test("a directory owned by another user is refused for reads and writes (simulated)")
  func foreignDirectorySimulated() {
    let temporary = TemporarySettings()
    temporary.write(valid)
    let store = temporary.store(adjustStatus: { object, status in
      if object == .directory { status.st_uid = foreignUID }
    })
    #expect(store.read() == .refused)
    #expect(!store.write(LinuxClientSettingsRecord(interface: "eth1", strict: false)))
    #expect(temporary.content() == valid)
    // Another effective user sees both the directory and the file as foreign.
    let other = temporary.store(effectiveUserID: { foreignUID })
    #expect(other.read() == .refused)
  }

  @Test(
    "as root: files really chowned to another uid are refused (the reader is uid 0)",
    .enabled(if: geteuid() == 0, "needs root to chown; the hook-based tests cover non-root runs"))
  func foreignOwnerChowned() throws {
    let temporary = TemporarySettings()
    temporary.write(valid)
    // The reader is uid 0; the file now belongs to someone else.
    precondition(chown(temporary.file, foreignUID, foreignUID) == 0)
    #expect(temporary.store().read() == .refused)
    // The directory belongs to someone else too.
    precondition(chown(temporary.file, 0, 0) == 0)
    precondition(chown(temporary.directory, foreignUID, foreignUID) == 0)
    #expect(temporary.store().read() == .refused)
    #expect(!temporary.store().write(LinuxClientSettingsRecord(interface: nil, strict: false)))
  }

  @Test("an unsafe mackvm directory is refused and its mode is never loosened or fixed")
  func unsafeDirectory() {
    let temporary = TemporarySettings()
    temporary.write(valid)
    for mode: mode_t in [0o750, 0o705, 0o777, 0o1700] {
      precondition(chmod(temporary.directory, mode) == 0)
      #expect(temporary.store().read() == .refused, "mode \(String(mode, radix: 8))")
      #expect(!temporary.store().write(LinuxClientSettingsRecord(interface: nil, strict: false)))
      #expect(temporary.mode(temporary.directory) == mode)
      #expect(temporary.content() == valid)
    }
  }

  @Test("a symbolic link in place of the mackvm directory is refused")
  func directorySymlinkRefused() {
    let temporary = TemporarySettings()
    let real = temporary.base + "/real"
    precondition(mkdir(real, 0o700) == 0)
    precondition(
      FileManager.default.createFile(
        atPath: real + "/client-settings.json", contents: Data(valid.utf8)))
    precondition(chmod(real + "/client-settings.json", 0o600) == 0)
    precondition(symlink(real, temporary.directory) == 0)
    #expect(temporary.store().read() == .refused)
    #expect(!temporary.store().write(LinuxClientSettingsRecord(interface: nil, strict: false)))
  }

  @Test("a symbolic link as the configuration directory (~/.config) is followed")
  func configSymlinkAllowed() {
    let temporary = TemporarySettings()
    let real = temporary.base + "/dotconfig"
    let link = temporary.base + "/config-link"
    precondition(mkdir(real, 0o700) == 0)
    precondition(symlink(real, link) == 0)
    let store = temporary.store(configHome: link)
    #expect(store.write(LinuxClientSettingsRecord(interface: "eth0", strict: true)))
    #expect(
      store.read() == .loaded(LinuxClientSettingsRecord(interface: "eth0", strict: true)))
  }

  @Test("a world-writable, non-sticky configuration directory is refused")
  func unsafeParent() {
    let temporary = TemporarySettings()
    temporary.write(valid)
    precondition(chmod(temporary.base, 0o777) == 0)
    #expect(temporary.store().read() == .refused)
    precondition(chmod(temporary.base, 0o1777) == 0)
    #expect(temporary.store().read() != .refused)
    precondition(chmod(temporary.base, 0o700) == 0)
  }

  // MARK: Write safety

  @Test("missing directories are created 0700, one level each")
  func createsDirectories() {
    let temporary = TemporarySettings()
    let home = temporary.base + "/config"
    let store = temporary.store(configHome: home)
    #expect(store.write(LinuxClientSettingsRecord(interface: nil, strict: false)))
    #expect(temporary.mode(home) == 0o700)
    #expect(temporary.mode(home + "/mackvm") == 0o700)
    // An intermediate directory is never created.
    let deep = temporary.store(configHome: temporary.base + "/a/b")
    #expect(!deep.write(LinuxClientSettingsRecord(interface: nil, strict: false)))
  }

  @Test("the temporary file is created with O_EXCL|O_NOFOLLOW: a planted link or file wins")
  func temporaryFileExclusive() throws {
    let temporary = TemporarySettings()
    temporary.write(valid)
    let victim = temporary.base + "/victim"
    precondition(FileManager.default.createFile(atPath: victim, contents: Data("keep".utf8)))
    let directory = temporary.directory

    // A symbolic link planted at the temporary name after the stale-file cleanup.
    let linkName = ".client-settings.json.planted-link.tmp"
    let linked = temporary.store(temporaryName: { _ in
      precondition(symlink(victim, directory + "/" + linkName) == 0)
      return linkName
    })
    #expect(!linked.write(LinuxClientSettingsRecord(interface: "eth9", strict: false)))
    #expect(FileManager.default.contents(atPath: victim) == Data("keep".utf8))
    #expect(temporary.content() == valid)

    // A regular file planted at the temporary name is not opened or overwritten.
    let fileName = ".client-settings.json.planted-file.tmp"
    let planted = temporary.store(temporaryName: { _ in
      precondition(
        FileManager.default.createFile(
          atPath: directory + "/" + fileName, contents: Data("planted".utf8)))
      return fileName
    })
    #expect(!planted.write(LinuxClientSettingsRecord(interface: "eth9", strict: false)))
    #expect(
      FileManager.default.contents(atPath: directory + "/" + fileName) == Data("planted".utf8))
    #expect(temporary.content() == valid)
  }

  @Test("stale temporary files are removed by the next write; other files are kept")
  func staleTemporaryFiles() {
    let temporary = TemporarySettings()
    temporary.write(valid)
    let stale = temporary.directory + "/.client-settings.json.dead.tmp"
    let trust = temporary.directory + "/trusted-servers"
    precondition(FileManager.default.createFile(atPath: stale, contents: Data("x".utf8)))
    precondition(FileManager.default.createFile(atPath: trust, contents: Data()))
    #expect(temporary.store().write(LinuxClientSettingsRecord(interface: nil, strict: false)))
    #expect(temporary.entries() == ["client-settings.json", "trusted-servers"])
  }

  @Test("a symbolic link at the file's place is replaced by the write, never followed")
  func writeReplacesSymlink() {
    let temporary = TemporarySettings()
    _ = mkdir(temporary.directory, 0o700)
    let victim = temporary.base + "/victim"
    precondition(FileManager.default.createFile(atPath: victim, contents: Data("keep".utf8)))
    precondition(symlink(victim, temporary.file) == 0)
    #expect(temporary.store().write(LinuxClientSettingsRecord(interface: nil, strict: false)))
    #expect(FileManager.default.contents(atPath: victim) == Data("keep".utf8))
    #expect(temporary.mode(temporary.file) == 0o600)
    #expect(
      temporary.store().read() == .loaded(LinuxClientSettingsRecord(interface: nil, strict: false)))
  }

  @Test("no configuration home: reads are absent, writes fail")
  func noHome() {
    let store = LinuxClientSettingsStore(
      environment: LinuxClientSettingsEnvironment(variables: ["XDG_CONFIG_HOME": "relative"]))
    #expect(store.directoryPath == nil)
    #expect(store.read() == .absent)
    #expect(!store.write(LinuxClientSettingsRecord(interface: nil, strict: false)))
  }
}
