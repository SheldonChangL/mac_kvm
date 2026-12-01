import Foundation
import KVMContracts
import KVMCore
import LinuxPlatform

// M4-020-FOLLOWUP-001: the command line of `mackvm-client` (plan b.16), in the shape of the Mac
// app's parser. Nothing here is persisted and nothing is logged.

/// The process exit codes (sysexits.h values; plan b.16). systemd's `RestartPreventExitStatus`
/// names 64, 69 and 78, so none of them restart-loops.
enum ClientExitCode: Int32, Equatable, Sendable {
  case success = 0
  /// Any failure no other code names, including an unreadable interface list (as the Mac's
  /// `interfaces` command).
  case failure = 1
  /// The command line is wrong (`EX_USAGE`).
  case usage = 64
  /// No X11 display, no XTest, or the display was lost; or `connect` was asked for strict
  /// interface selection, which this build cannot enforce yet (`EX_UNAVAILABLE`).
  case unavailable = 69
  /// A trust decision is needed: unknown or changed server identity, or an unusable trust
  /// store; also an interface settings file that cannot be written in the same `mackvm`
  /// directory (`EX_CONFIG`).
  case trustDecisionNeeded = 78

  /// The `mackvm` directory cannot hold the settings file: the trust store's code for the same
  /// directory.
  static let configurationUnusable = ClientExitCode.trustDecisionNeeded
}

/// A server named on the command line: `host`, `host:port`, `[ipv6]` or `[ipv6]:port`.
struct ClientServerAddress: Equatable, Sendable {
  static let defaultPort: UInt16 = 24_800

  let host: String
  let port: UInt16
  /// The trust store's key for this server.
  let peerKey: PeerKey

  /// `nil` unless the text names a host and an optional port in `1...65535`.
  init?(_ text: String) {
    let host: Substring
    var portText: Substring?
    if text.hasPrefix("[") {
      guard let close = text.firstIndex(of: "]") else { return nil }
      host = text[text.index(after: text.startIndex)..<close]
      let rest = text[text.index(after: close)...]
      if !rest.isEmpty {
        guard rest.hasPrefix(":") else { return nil }
        portText = rest.dropFirst()
      }
    } else if let colon = text.firstIndex(of: ":") {
      // A second colon means a bare IPv6 address, which must be bracketed.
      guard text[text.index(after: colon)...].firstIndex(of: ":") == nil else { return nil }
      host = text[..<colon]
      portText = text[text.index(after: colon)...]
    } else {
      host = Substring(text)
    }
    var port = Self.defaultPort
    if let portText {
      guard let value = Self.port(portText) else { return nil }
      port = value
    }
    guard !host.isEmpty, host.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }),
      !host.contains("["), !host.contains("]"), !host.contains("/"),
      let key = PeerKey(host: String(host), port: port)
    else { return nil }
    self.host = String(host)
    self.port = port
    peerKey = key
  }

  private static func port(_ text: Substring) -> UInt16? {
    guard let first = text.first, first != "0", text.utf8.count <= 5,
      text.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }),
      let value = UInt16(text), value != 0
    else { return nil }
    return value
  }
}

/// Options of `mackvm-client connect`.
struct ClientConnectOptions: Equatable, Sendable {
  var server: ClientServerAddress
  /// The Barrier screen name; must equal the Mac's `--client`.
  var screenName: String
  /// `--display`, or `nil` for `DISPLAY`.
  var displayName: String?
  /// `--non-interactive`: never prompt; print instructions and exit 78 instead.
  var nonInteractive = false
  /// `--interface=<name|auto>` with `--strict-interface` (M4-NETIF-005), or `nil` when no
  /// `--interface=` was given: the settings file then decides.
  var interface: InterfacePreference? = nil
}

/// What the command line asks for.
enum ClientCommand: Equatable, Sendable {
  case connect(ClientConnectOptions)
  /// Connect once, show the presented and the trusted fingerprint, send nothing.
  case fingerprintShow(ClientServerAddress)
  /// Trust a 32-byte SHA-256 fingerprint for the server, never replacing another.
  case fingerprintTrust(ClientServerAddress, Data)
  /// Remove the server's trusted fingerprint.
  case fingerprintForget(ClientServerAddress)
}

enum ClientConfiguration {
  static let usage = """
    usage: mackvm-client connect <host>[:port] --name <screen-name> [--display <:n>]
                                 [--non-interactive]
                                 [--interface=<name|auto> [--strict-interface]]
           mackvm-client fingerprint show <host>[:port]
           mackvm-client fingerprint trust <host>[:port] <sha256>
           mackvm-client fingerprint forget <host>[:port]
           mackvm-client interfaces
           mackvm-client settings show
           mackvm-client settings set-interface [--strict] [--] <name|auto>
    The default port is 24800. The screen name is 1 to 64 of [A-Za-z0-9_-] and must equal
    the Mac's --client. <sha256> is AA:BB:... or 64 hex digits. An interface name is 1 to 15
    of [A-Za-z0-9._-] starting with a letter or digit; auto means automatic selection and
    takes no strict flag. --interface= overrides the settings file. This build does not bind
    to the chosen interface yet: a strict choice refuses to connect (exit 69). Running as root
    is not supported.
    """

  /// A Barrier screen name the Mac server accepts: 1...64 of `[A-Za-z0-9_-]`.
  static func isScreenName(_ name: String) -> Bool {
    (1...64).contains(name.utf8.count)
      && name.unicodeScalars.allSatisfy {
        ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0)
          || $0 == "-" || $0 == "_"
      }
  }

  /// An X11 display name of the form `[host]:n[.screen]`.
  static func isDisplayName(_ name: String) -> Bool {
    guard let colon = name.lastIndex(of: ":") else { return false }
    let host = name[..<colon]
    let rest = name[name.index(after: colon)...]
    let parts = rest.split(separator: ".", omittingEmptySubsequences: false)
    guard (1...2).contains(parts.count),
      parts.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 5 && $0.allSatisfy(\.isASCIIDigit) })
    else { return false }
    return host.unicodeScalars.allSatisfy {
      ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0)
        || $0 == "-" || $0 == "."
    }
  }

  /// A SHA-256 fingerprint as `AA:BB:…` (32 colon-separated pairs) or 64 hex digits, either
  /// case; `nil` otherwise.
  static func fingerprint(_ text: String) -> Data? {
    let hex: String
    if text.contains(":") {
      let pairs = text.split(separator: ":", omittingEmptySubsequences: false)
      guard pairs.count == LinuxFingerprintText.sha256DigestLength,
        pairs.allSatisfy({ $0.utf8.count == 2 })
      else { return nil }
      hex = pairs.joined()
    } else {
      hex = text
    }
    guard hex.utf8.count == 2 * LinuxFingerprintText.sha256DigestLength else { return nil }
    return LinuxFingerprintText.digest(fromLowercaseHex: hex.lowercased())
  }

  /// Parses `arguments` without the executable name; `nil` means a usage error.
  static func parse(_ arguments: [String]) -> ClientCommand? {
    var remaining = arguments[...]
    switch remaining.popFirst() {
    case "connect":
      return parseConnect(&remaining)
    case "fingerprint":
      return parseFingerprint(&remaining)
    default:
      return nil
    }
  }

  private static func parseConnect(_ remaining: inout ArraySlice<String>) -> ClientCommand? {
    guard let serverText = remaining.popFirst(), !serverText.hasPrefix("-"),
      let server = ClientServerAddress(serverText)
    else { return nil }
    var name: String?
    var display: String?
    var nonInteractive = false
    var interface: String?
    var strictInterface = false
    while let option = remaining.popFirst() {
      if option.hasPrefix(interfaceOption) {
        // One token only (M4-NETIF-001): `--interface <name>` is not accepted.
        guard interface == nil else { return nil }
        interface = String(option.dropFirst(interfaceOption.count))
        continue
      }
      switch option {
      case "--strict-interface":
        guard !strictInterface else { return nil }
        strictInterface = true
      case "--name":
        guard name == nil, let value = remaining.popFirst(), isScreenName(value) else {
          return nil
        }
        name = value
      case "--display":
        guard display == nil, let value = remaining.popFirst(), isDisplayName(value) else {
          return nil
        }
        display = value
      case "--non-interactive":
        guard !nonInteractive else { return nil }
        nonInteractive = true
      default:
        return nil
      }
    }
    guard let name else { return nil }
    var preference: InterfacePreference?
    if interface != nil || strictInterface {
      guard
        case .success(let value) = InterfacePreference.commandLine(
          interface: interface, modifier: strictInterface, end: .client)
      else { return nil }
      preference = value
    }
    return .connect(
      ClientConnectOptions(
        server: server, screenName: name, displayName: display, nonInteractive: nonInteractive,
        interface: preference))
  }

  /// The one-token interface option of `connect`.
  static let interfaceOption = "--interface="

  // MARK: Interface commands (M4-NETIF-005)

  /// Parses `interfaces` and `settings …`. Any other first word is `.notInterfaceCommand`,
  /// left to `parse(_:)`.
  static func parseInterfaceCommand(_ arguments: [String]) -> ClientInterfaceParse {
    var remaining = arguments[...]
    switch remaining.popFirst() {
    case "interfaces":
      return remaining.isEmpty ? .command(.interfaces) : .usage
    case "settings":
      break
    default:
      return .notInterfaceCommand
    }
    switch remaining.popFirst() {
    case "show":
      return remaining.isEmpty ? .command(.settingsShow) : .usage
    case "set-interface":
      // One positional name and an optional `--strict`, in any order; `--` ends the options
      // (the zenity script passes the name after it). The name still goes through the rule, so
      // a hostile one (`-x`, `--strict` after `--`, too long) is a usage error.
      var name: String?
      var strict = false
      var endOfOptions = false
      while let token = remaining.popFirst() {
        if !endOfOptions, token == "--" {
          endOfOptions = true
        } else if !endOfOptions, token == "--strict" {
          guard !strict else { return .usage }
          strict = true
        } else {
          guard name == nil else { return .usage }
          name = token
        }
      }
      guard let value = name,
        case .success(let preference) = InterfacePreference.commandLine(
          interface: value, modifier: strict, end: .client)
      else { return .usage }
      return .command(.settingsSetInterface(preference))
    default:
      return .usage
    }
  }

  private static func parseFingerprint(_ remaining: inout ArraySlice<String>) -> ClientCommand? {
    guard let action = remaining.popFirst(), let serverText = remaining.popFirst(),
      let server = ClientServerAddress(serverText)
    else { return nil }
    let command: ClientCommand
    switch action {
    case "show":
      command = .fingerprintShow(server)
    case "forget":
      command = .fingerprintForget(server)
    case "trust":
      guard let text = remaining.popFirst(), let digest = fingerprint(text) else { return nil }
      command = .fingerprintTrust(server, digest)
    default:
      return nil
    }
    return remaining.isEmpty ? command : nil
  }
}

/// `mackvm-client interfaces` and `settings …` (M4-NETIF-005).
enum ClientInterfaceCommand: Equatable, Sendable {
  /// List the interfaces: name, kind and state.
  case interfaces
  /// Print the stored interface, kind and strict flag.
  case settingsShow
  /// Store the preference, with the kind the catalog reports for the name now.
  case settingsSetInterface(InterfacePreference)
}

enum ClientInterfaceParse: Equatable, Sendable {
  case notInterfaceCommand
  case usage
  case command(ClientInterfaceCommand)
}

/// What the interface commands and `connect`'s preference read from the process.
struct ClientInterfaceEnvironment: Sendable {
  var readSettings: @Sendable () -> LinuxClientSettingsReadResult
  var writeSettings: @Sendable (LinuxClientSettingsRecord) -> Bool
  var catalog: @Sendable () -> [LinuxNetworkInterface]?

  init(
    readSettings: @escaping @Sendable () -> LinuxClientSettingsReadResult,
    writeSettings: @escaping @Sendable (LinuxClientSettingsRecord) -> Bool,
    catalog: @escaping @Sendable () -> [LinuxNetworkInterface]?
  ) {
    self.readSettings = readSettings
    self.writeSettings = writeSettings
    self.catalog = catalog
  }

  /// Over a settings store and a catalog.
  init(store: LinuxClientSettingsStore, catalog: LinuxNetworkInterfaceCatalog) {
    self.init(
      readSettings: { store.read() }, writeSettings: { store.write($0) },
      catalog: { catalog.interfaces() })
  }

  /// The catalog lists only names KVMCore's rule accepts (`auto` included in the rejects).
  /// `root` and `index` replace sysfs and `if_nametoindex` in tests.
  static func catalog(
    root: String = LinuxNetworkInterfaceCatalog.systemRoot,
    index: @escaping @Sendable (String) -> UInt32 = { if_nametoindex($0) }
  ) -> LinuxNetworkInterfaceCatalog {
    LinuxNetworkInterfaceCatalog(
      root: root, isValidName: { InterfaceName.isValid($0) }, index: index)
  }

  /// The running process's settings file and `/sys/class/net`.
  static func live(variables: [String: String]) -> Self {
    Self(
      store: LinuxClientSettingsStore(
        environment: LinuxClientSettingsEnvironment(variables: variables)),
      catalog: catalog())
  }
}

/// The interface preference `connect` uses, and the fixed status line that explains it.
struct ClientInterfaceResolution: Equatable, Sendable {
  var preference: InterfacePreference
  var status: ClientStatus?

  /// What the settings file means once KVMCore has validated its name and `strict`.
  enum Stored: Equatable, Sendable {
    /// No file: automatic, no status line.
    case noFile
    /// A valid file; the kind only accompanies a named interface.
    case stored(InterfacePreference, LinuxNetworkInterfaceKind?)
    /// Unsafe owner, mode, type or size.
    case refused
    /// Bad JSON, missing `strict`, a bad name, `auto`, strict without a name.
    case unreadable
  }

  static func stored(_ result: LinuxClientSettingsReadResult) -> Stored {
    switch result {
    case .absent:
      return .noFile
    case .refused:
      return .refused
    case .unreadable:
      return .unreadable
    case .loaded(let record):
      guard
        let preference = InterfacePreference.settings(
          interface: record.interface, strict: record.strict)
      else { return .unreadable }
      return .stored(preference, preference.name == nil ? nil : record.interfaceKind)
    }
  }

  /// Flag > settings file > automatic, taken as one unit. With a flag the file is not read at
  /// all; a refused or unreadable file is automatic and not strict, with its own status line.
  static func resolve(
    flag: InterfacePreference?, readSettings: () -> LinuxClientSettingsReadResult
  ) -> Self {
    if let flag { return Self(preference: flag, status: nil) }
    switch stored(readSettings()) {
    case .noFile:
      return Self(preference: .automatic, status: nil)
    case .stored(let preference, _):
      return Self(preference: preference, status: nil)
    case .refused:
      return Self(
        preference: InterfacePreference.unusableSettingsFile, status: .interfaceSettingsRefused)
    case .unreadable:
      return Self(
        preference: InterfacePreference.unusableSettingsFile, status: .interfaceSettingsUnreadable)
    }
  }
}

/// The entry point `main.swift` calls (M4-NETIF-005): the interface commands here, everything
/// else through `ClientMain`. `connect` first resolves its interface preference and prints the
/// settings file's status line; binding to the interface belongs to M4-NETIF-006/007.
enum ClientCommandLine {
  static func run(
    _ arguments: [String], process: ClientProcess, interfaces: ClientInterfaceEnvironment
  ) async -> ClientExitCode {
    let command: ClientInterfaceCommand
    switch ClientConfiguration.parseInterfaceCommand(arguments) {
    case .usage:
      process.output.error(ClientConfiguration.usage)
      return .usage
    case .notInterfaceCommand:
      // Root is refused by `ClientMain` before anything is read; the settings file is not read
      // for root either.
      if case .connect(let options)? = ClientConfiguration.parse(arguments),
        process.effectiveUserID != 0
      {
        let resolution = ClientInterfaceResolution.resolve(
          flag: options.interface, readSettings: interfaces.readSettings)
        if let status = resolution.status { process.output.status(status) }
        // Until M4-NETIF-007 hands the preference to the runtime, this build cannot bind to an
        // interface. Strict never falls back, so it refuses to start (fail closed); a named
        // preference that may fall back connects automatically and says so. 007 removes this.
        switch resolution.preference {
        case .automatic:
          break
        case .named(_, fallback: false):
          process.output.status(.strictInterfaceUnavailable)
          return .unavailable
        case .named(_, fallback: true):
          process.output.status(.chosenInterfaceNotApplied)
        }
      }
      return await ClientMain.run(arguments, process: process)
    case .command(let value):
      command = value
    }
    // The settings file accepts only the effective user's files; as root that is root's.
    guard process.effectiveUserID != 0 else {
      process.output.error(ClientTrustText.rootUnsupported)
      return .failure
    }
    switch command {
    case .interfaces:
      guard let list = interfaces.catalog() else {
        process.output.error(ClientInterfaceText.catalogUnavailable)
        return .failure
      }
      if !list.isEmpty { process.output.message(ClientInterfaceText.list(list)) }
      return .success
    case .settingsShow:
      // `file=` tells the GUI that a refused or unreadable file is not the same as automatic,
      // so it never overwrites the stored choice by mistake.
      switch ClientInterfaceResolution.stored(interfaces.readSettings()) {
      case .noFile:
        process.output.message(ClientInterfaceText.show(.automatic, kind: nil, file: .missing))
      case .stored(let preference, let kind):
        process.output.message(ClientInterfaceText.show(preference, kind: kind, file: .ok))
      case .refused:
        process.output.error(ClientStatus.interfaceSettingsRefused.text)
        process.output.message(
          ClientInterfaceText.show(.unusableSettingsFile, kind: nil, file: .refused))
      case .unreadable:
        process.output.error(ClientStatus.interfaceSettingsUnreadable.text)
        process.output.message(
          ClientInterfaceText.show(.unusableSettingsFile, kind: nil, file: .unreadable))
      }
      return .success
    case .settingsSetInterface(let preference):
      var kind: LinuxNetworkInterfaceKind?
      if let name = preference.name {
        kind = interfaces.catalog()?.first { $0.name == name.rawValue }?.kind
      }
      let record = LinuxClientSettingsRecord(
        interface: preference.name?.rawValue, strict: preference.isStrict, interfaceKind: kind)
      guard interfaces.writeSettings(record) else {
        process.output.error(ClientInterfaceText.saveFailed)
        return .configurationUnusable
      }
      process.output.message(ClientInterfaceText.saved)
      return .success
    }
  }
}

extension Character {
  fileprivate var isASCIIDigit: Bool { isASCII && isNumber }
}
