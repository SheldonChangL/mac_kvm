import Foundation
import Glibc

// M4-NETIF-005: the Linux client's settings file (docs/adr/M4-NETIF-001-interface-selection.md,
// "Persistence and precedence").
//
// - `${XDG_CONFIG_HOME:-~/.config}/mackvm/client-settings.json`, in the 0700 `mackvm` directory
//   that also holds the trusted-server pins (M4-021-FOLLOWUP-001). The directory rules are the
//   trust store's: checked with `lstat`, never a link, a directory owned by the effective user
//   with no group or other bits, opened with `O_NOFOLLOW|O_DIRECTORY` and checked again with
//   `fstat`; the configuration directory itself may be a link but must not be group or world
//   writable unless sticky. Operations on the directory take `flock` on it, shared to read and
//   exclusive to write, as the trust store does.
// - Read: `openat` with `O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC`, then `fstat`: a regular
//   file owned by the effective user, with no group or world write bit, at most 4 KiB. Anything
//   else is `refused`. A file that passes but is not exactly the format below is `unreadable`.
//   No file (or no directory) is `absent`. The caller turns refused and unreadable into
//   automatic, not strict, each with its own fixed status line.
// - Write: a 0600 temporary file in the same directory, created with
//   `O_CREAT|O_EXCL|O_NOFOLLOW`, `fsync`, `renameat` over the file, then `fsync` of the
//   directory. Missing directories are created 0700 (one level each, never intermediate ones);
//   an existing directory's mode is never changed, and a directory that fails the rules fails
//   the write.
// - Format: one JSON object with exactly the keys `strict` (bool, required), `interface`
//   (string; absent or empty means automatic) and `interfaceKind` (a
//   `LinuxNetworkInterfaceKind` raw value; absent means no kind warning). Any other key or type
//   is unreadable. Automatic is written as an absent `interface`, never as `auto`.
// - The interface name is not validated here: this package does not depend on KVMCore, and the
//   app validates names with `InterfacePreference.settings(interface:strict:)` and
//   `InterfaceName` before using or writing one.
// - Nothing here logs.

/// The fields of the settings file, as stored.
package struct LinuxClientSettingsRecord: Equatable, Sendable {
  /// `nil` or empty means automatic.
  package var interface: String?
  /// `nil` only when read from a file that lacks the required field.
  package var strict: Bool?
  /// The kind the catalog reported when the name was chosen.
  package var interfaceKind: LinuxNetworkInterfaceKind?

  package init(
    interface: String?, strict: Bool?, interfaceKind: LinuxNetworkInterfaceKind? = nil
  ) {
    self.interface = interface
    self.strict = strict
    self.interfaceKind = interfaceKind
  }
}

/// What reading the settings file found.
package enum LinuxClientSettingsReadResult: Equatable, Sendable {
  /// No settings file: automatic, and no status line.
  case absent
  /// The file passed the checks and parsed; the caller still validates the name and `strict`.
  case loaded(LinuxClientSettingsRecord)
  /// The file passed the checks but is not the format (bad JSON, wrong type, unknown key,
  /// unknown kind).
  case unreadable
  /// Unsafe owner, mode, type or size, a link, or an unsafe directory.
  case refused
}

/// Which object of the settings store a status describes.
package enum LinuxClientSettingsObject: Equatable, Sendable {
  /// The `mackvm` directory.
  case directory
  /// The `client-settings.json` file.
  case settingsFile
}

/// What the settings store reads from the process, with hooks tests use to simulate another
/// owner and to observe the temporary file.
package struct LinuxClientSettingsEnvironment: Sendable {
  package var variables: [String: String]
  package var effectiveUserID: @Sendable () -> uid_t
  package var adjustStatus: @Sendable (LinuxClientSettingsObject, inout stat) -> Void
  /// Called with the directory descriptor after stale temporary files are removed; returns
  /// the temporary file's name.
  package var temporaryName: @Sendable (Int32) -> String

  package init(
    variables: [String: String],
    effectiveUserID: @escaping @Sendable () -> uid_t = { geteuid() },
    adjustStatus: @escaping @Sendable (LinuxClientSettingsObject, inout stat) -> Void = { _, _ in },
    temporaryName: @escaping @Sendable (Int32) -> String = { _ in
      LinuxClientSettingsStore.randomTemporaryName()
    }
  ) {
    self.variables = variables
    self.effectiveUserID = effectiveUserID
    self.adjustStatus = adjustStatus
    self.temporaryName = temporaryName
  }

  /// The running process: `ProcessInfo` environment, `geteuid()`, statuses unchanged.
  package static var live: Self {
    Self(variables: ProcessInfo.processInfo.environment)
  }
}

/// The Linux client's settings file.
package struct LinuxClientSettingsStore: Sendable {
  /// The directory below the configuration directory, shared with the trust store.
  package static let directoryName = "mackvm"
  /// The settings file's name inside the directory.
  package static let fileName = "client-settings.json"
  /// A larger file is refused.
  package static let maximumByteCount = 4096

  private static let directoryForbiddenBits: mode_t = 0o7077
  private static let fileForbiddenBits: mode_t = 0o022

  /// The directory, or `nil` when neither `configDirectory`, an absolute `XDG_CONFIG_HOME`,
  /// nor an absolute `HOME` names one: reads are then `absent` and writes fail.
  package let directoryPath: String?
  private let configurationPath: String?
  private let environment: LinuxClientSettingsEnvironment

  /// `configDirectory` replaces `$XDG_CONFIG_HOME` (default `~/.config`). A relative
  /// `XDG_CONFIG_HOME` is ignored, as the XDG base directory specification requires.
  package init(
    configDirectory: URL? = nil,
    environment: LinuxClientSettingsEnvironment = .live
  ) {
    let base: String?
    if let configDirectory {
      base = configDirectory.path
    } else if let xdg = environment.variables["XDG_CONFIG_HOME"], xdg.hasPrefix("/") {
      base = xdg
    } else if let home = environment.variables["HOME"], home.hasPrefix("/") {
      base = home + "/.config"
    } else {
      base = nil
    }
    configurationPath = base
    directoryPath = base.map { $0 + "/" + Self.directoryName }
    self.environment = environment
  }

  /// The settings file's path, or `nil` as for `directoryPath`.
  package var filePath: String? {
    directoryPath.map { $0 + "/" + Self.fileName }
  }

  // MARK: Read

  package func read() -> LinuxClientSettingsReadResult {
    switch withDirectory(create: false, exclusive: false, readFile) {
    case .missing: .absent
    case .unsafe: .refused
    case .opened(let result): result
    }
  }

  private func readFile(in directory: Int32) -> LinuxClientSettingsReadResult {
    let descriptor = openat(
      directory, Self.fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else { return errno == ENOENT ? .absent : .refused }
    defer { close(descriptor) }
    var opened = stat()
    guard fstat(descriptor, &opened) == 0 else { return .refused }
    opened = adjusted(opened, as: .settingsFile)
    guard isProtected(opened, as: .settingsFile), opened.st_size <= Self.maximumByteCount,
      let bytes = readAtMost(Self.maximumByteCount, from: descriptor)
    else { return .refused }
    guard let record = Self.parse(bytes) else { return .unreadable }
    return .loaded(record)
  }

  // MARK: Write

  /// Replaces the file with `record`. `false` when the directory is unsafe or any step fails;
  /// the old file is then unchanged.
  package func write(_ record: LinuxClientSettingsRecord) -> Bool {
    guard let strict = record.strict else { return false }
    let bytes = Self.serialize(
      interface: record.interface, strict: strict, interfaceKind: record.interfaceKind)
    switch withDirectory(create: true, exclusive: true, { replace(with: bytes, in: $0) }) {
    case .opened(let written): return written
    case .missing, .unsafe: return false
    }
  }

  private func replace(with bytes: [UInt8], in directory: Int32) -> Bool {
    removeStaleTemporaryFiles(in: directory)
    let temporary = environment.temporaryName(directory)
    let descriptor = openat(
      directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { return false }
    let written =
      fchmod(descriptor, 0o600) == 0 && writeAll(bytes, to: descriptor) && fsync(descriptor) == 0
    let closed = close(descriptor) == 0
    guard written, closed, renameat(directory, temporary, directory, Self.fileName) == 0 else {
      unlinkat(directory, temporary, 0)
      return false
    }
    // The rename is durable once the directory is synced; a failure here leaves the new file
    // in place, so it is not reported as a failed write.
    _ = fsync(directory)
    return true
  }

  package static func randomTemporaryName() -> String {
    ".\(fileName).\(String(UInt64.random(in: .min ... .max), radix: 16)).tmp"
  }

  static func isTemporaryName(_ name: String) -> Bool {
    name.hasPrefix("." + fileName + ".") && name.hasSuffix(".tmp")
  }

  /// Removes temporary files a crashed writer left behind; every writer holds the exclusive
  /// lock while its temporary file exists, so under that lock any such file is stale.
  private func removeStaleTemporaryFiles(in directory: Int32) {
    guard let directoryPath,
      let names = try? FileManager.default.contentsOfDirectory(atPath: directoryPath)
    else { return }
    for name in names where Self.isTemporaryName(name) {
      unlinkat(directory, name, 0)
    }
  }

  // MARK: Format

  private struct DynamicKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
  }

  private struct FileContent: Decodable {
    static let keys: Set<String> = ["interface", "strict", "interfaceKind"]
    var interface: String?
    var strict: Bool?
    var interfaceKind: String?

    init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: DynamicKey.self)
      guard container.allKeys.allSatisfy({ Self.keys.contains($0.stringValue) }) else {
        throw DecodingError.dataCorrupted(
          .init(codingPath: [], debugDescription: "unknown key"))
      }
      interface = try container.decodeIfPresent(
        String.self, forKey: DynamicKey(stringValue: "interface"))
      strict = try container.decodeIfPresent(Bool.self, forKey: DynamicKey(stringValue: "strict"))
      interfaceKind = try container.decodeIfPresent(
        String.self, forKey: DynamicKey(stringValue: "interfaceKind"))
    }
  }

  /// The record in `bytes`, or `nil` unless they are exactly the format.
  package static func parse(_ bytes: [UInt8]) -> LinuxClientSettingsRecord? {
    guard bytes.count <= maximumByteCount,
      let content = try? JSONDecoder().decode(FileContent.self, from: Data(bytes))
    else { return nil }
    var kind: LinuxNetworkInterfaceKind?
    if let text = content.interfaceKind {
      guard let value = LinuxNetworkInterfaceKind(rawValue: text) else { return nil }
      kind = value
    }
    return LinuxClientSettingsRecord(
      interface: content.interface, strict: content.strict, interfaceKind: kind)
  }

  /// The file content: sorted keys, automatic as an absent `interface`, a final newline.
  package static func serialize(
    interface: String?, strict: Bool, interfaceKind: LinuxNetworkInterfaceKind?
  ) -> [UInt8] {
    var fields: [String] = []
    if let interface, !interface.isEmpty {
      fields.append("\"interface\":" + jsonString(interface))
    }
    if let interfaceKind {
      fields.append("\"interfaceKind\":" + jsonString(interfaceKind.rawValue))
    }
    fields.append("\"strict\":" + (strict ? "true" : "false"))
    return Array(("{" + fields.joined(separator: ",") + "}\n").utf8)
  }

  private static func jsonString(_ value: String) -> String {
    // JSONEncoder escapes every character JSON requires; a bare string is a valid fragment.
    let encoded = (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self) }
    return encoded ?? "\"\""
  }

  // MARK: File system

  private enum DirectoryOutcome<T> {
    /// The directory does not exist and was not to be created.
    case missing
    /// The directory or its parent failed a check, or could not be opened, created or locked.
    case unsafe
    case opened(T)
  }

  /// Opens, checks and locks the directory and runs `body` with its descriptor.
  private func withDirectory<T>(
    create: Bool, exclusive: Bool, _ body: (Int32) -> T
  ) -> DirectoryOutcome<T> {
    guard let configurationPath, let directoryPath else { return create ? .unsafe : .missing }
    var seen = stat()
    if lstat(directoryPath, &seen) != 0 {
      guard errno == ENOENT else { return .unsafe }
      guard create else { return .missing }
      guard makeDirectory(configurationPath), makeDirectory(directoryPath),
        lstat(directoryPath, &seen) == 0
      else { return .unsafe }
    }
    guard isParentProtected(configurationPath) else { return .unsafe }
    seen = adjusted(seen, as: .directory)
    guard isProtected(seen, as: .directory) else { return .unsafe }

    let descriptor = open(directoryPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { return .unsafe }
    defer { close(descriptor) }
    var opened = stat()
    guard fstat(descriptor, &opened) == 0 else { return .unsafe }
    opened = adjusted(opened, as: .directory)
    guard isProtected(opened, as: .directory), Self.isSameObject(seen, opened),
      lock(descriptor, exclusive: exclusive)
    else { return .unsafe }
    return .opened(body(descriptor))
  }

  /// Creates one 0700 directory level; an existing one is left for the checks that follow.
  private func makeDirectory(_ path: String) -> Bool {
    mkdir(path, 0o700) == 0 || errno == EEXIST
  }

  /// The configuration directory (followed if it is a link, as `~/.config` often is) must be a
  /// directory that group and other cannot write, unless it is sticky.
  private func isParentProtected(_ path: String) -> Bool {
    var status = stat()
    guard stat(path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else { return false }
    return status.st_mode & 0o022 == 0 || status.st_mode & S_ISVTX != 0
  }

  private func adjusted(_ status: stat, as object: LinuxClientSettingsObject) -> stat {
    var status = status
    environment.adjustStatus(object, &status)
    return status
  }

  private func isProtected(_ status: stat, as object: LinuxClientSettingsObject) -> Bool {
    let type: mode_t
    let forbidden: mode_t
    switch object {
    case .directory:
      type = S_IFDIR
      forbidden = Self.directoryForbiddenBits
    case .settingsFile:
      type = S_IFREG
      forbidden = Self.fileForbiddenBits
    }
    return status.st_mode & S_IFMT == type && status.st_mode & forbidden == 0
      && status.st_uid == environment.effectiveUserID()
  }

  private static func isSameObject(_ first: stat, _ second: stat) -> Bool {
    first.st_dev == second.st_dev && first.st_ino == second.st_ino
  }

  private func lock(_ descriptor: Int32, exclusive: Bool) -> Bool {
    while flock(descriptor, exclusive ? LOCK_EX : LOCK_SH) != 0 {
      guard errno == EINTR else { return false }
    }
    return true
  }

  /// Up to `limit` bytes; `nil` on an error or a longer file.
  private func readAtMost(_ limit: Int, from descriptor: Int32) -> [UInt8]? {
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

  private func writeAll(_ bytes: [UInt8], to descriptor: Int32) -> Bool {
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
