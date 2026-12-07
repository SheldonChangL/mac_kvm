import Foundation
import KVMContracts
import KVMCore
import LinuxPlatform

// M4-020-FOLLOWUP-001: what `mackvm-client` prints.
//
// - Status lines use a closed vocabulary (`ClientStatus`): fixed text, plus at most a count or a
//   frozen error code. No host, port, screen name, address, key, button, position, clipboard
//   text or fingerprint ever reaches one (Frozen Decision 8).
// - The deliberate trust outputs (`ClientTrustText`) show fingerprints on purpose, as the Mac
//   app's `fingerprint` command does (plan a.7). The connect-time instructions never name the
//   host; only `fingerprint show` echoes the server the person typed.

/// One status line. Every case is fixed text; associated values are counts or frozen codes.
enum ClientStatus: Equatable, Sendable {
  case starting
  case connecting
  case connected
  case screenActive
  case screenInactive
  case connectionEnded(CoreErrorCode?)
  case waitingToReconnect(seconds: Int)
  case resumed
  case networkAvailable(Bool)
  case cleanup(CleanupDisposition)
  case injectionFailed(CoreErrorCode)
  case displayLost
  case stopping(signal: Int32)
  case stopped(CoreErrorCode)
  case trustStoreUnavailable
  case shutdownTimedOut
  /// M4-NETIF-005: the settings file has an unsafe owner, mode, type or size; automatic.
  case interfaceSettingsRefused
  /// M4-NETIF-005: the settings file is not the format or names no valid interface; automatic.
  case interfaceSettingsUnreadable
  /// M4-NETIF-007: this attempt is bound to the chosen interface.
  case interfaceChosen
  /// M4-NETIF-007: the chosen interface is missing; this attempt connects automatically.
  case interfaceMissing
  /// M4-NETIF-007: three counted failures; automatic until a session established this way ends.
  case interfaceFallback
  /// M4-NETIF-007: strict, and the chosen interface is missing; the attempt fails and waits.
  case interfaceStrictWaiting
  /// M4-NETIF-007: the kernel refused `SO_BINDTOIFINDEX` (`EPERM`, Linux before 5.7); the
  /// attempt still uses the interface and fails as a counted connect failure.
  case interfaceBindingNotPermitted

  var text: String {
    switch self {
    case .starting: "starting"
    case .connecting: "connecting to the server"
    case .connected: "connected"
    case .screenActive: "input is on this screen"
    case .screenInactive: "input left this screen"
    case .connectionEnded(let code): "connection ended" + Self.suffix(code)
    case .waitingToReconnect(let seconds): "reconnecting in \(seconds) s"
    case .resumed: "the system resumed; reconnecting"
    case .networkAvailable(let available):
      available ? "the network is available" : "the network is unavailable"
    case .cleanup(let disposition): "released held input: \(disposition.rawValue)"
    case .injectionFailed(let code): "input injection failed" + Self.suffix(code)
    case .displayLost: "the X display was lost; exiting"
    case .stopping(let signal): "stopping on signal \(signal)"
    case .stopped(let code): "stopped" + Self.suffix(code)
    case .shutdownTimedOut: "the shutdown did not finish in time; exiting"
    case .trustStoreUnavailable:
      "the trust store is unusable: its directory must be a private 0700 directory owned by you"
        + " below an existing configuration directory"
    // The texts of the ADR's client status vocabulary (M4-NETIF-001); never a name, index or
    // address. The last one is the distinct status M4-NETIF-006 handed to M4-NETIF-007.
    case .interfaceSettingsRefused: "interface settings refused: unsafe file"
    case .interfaceSettingsUnreadable: "interface settings unreadable; using automatic selection"
    case .interfaceChosen: "connecting through the chosen interface"
    case .interfaceMissing:
      "the chosen interface is missing; connecting automatically for this attempt"
    case .interfaceFallback:
      "the chosen interface failed 3 times; connecting automatically until a session established"
        + " this way ends"
    case .interfaceStrictWaiting: "strict: waiting for the chosen interface"
    case .interfaceBindingNotPermitted:
      "the chosen interface cannot be applied: the kernel refused to bind to it"
    }
  }

  private static func suffix(_ code: CoreErrorCode?) -> String {
    guard let code else { return "" }
    return " (" + ClientReport.name(of: code) + ")"
  }
}

/// Where status lines and trust text go; tests record them.
protocol ClientOutput: Sendable {
  func status(_ status: ClientStatus)
  /// A deliberate, multi-line message to the person (trust prompts and `fingerprint` output).
  func message(_ text: String)
  /// A usage or startup error.
  func error(_ text: String)
}

/// Mirrors the status lines into the status file (M4-NETIF-007): each line that names a
/// connection or interface state updates that field, and the file is rewritten when the record
/// changes. Lines and the file use the same closed vocabulary; neither carries a name. When the
/// file cannot be written (an unsafe `XDG_RUNTIME_DIR`), the lines still go out.
final class ClientStatusFileOutput: ClientOutput, @unchecked Sendable {
  private let inner: any ClientOutput
  private let file: LinuxClientStatusFile
  private let lock = NSLock()
  private var record = LinuxClientStatusRecord(connection: .starting, interface: .automatic)
  private var written: LinuxClientStatusRecord?
  private var shuttingDown = false

  init(inner: any ClientOutput, file: LinuxClientStatusFile) {
    self.inner = inner
    self.file = file
  }

  func status(_ status: ClientStatus) {
    inner.status(status)
    // Under the lock, so two lines never write their records out of order.
    lock.withLock {
      // Once the process is shutting down, the lines its cleanup still prints (a session that
      // ends, a reconnect that never comes) do not move the state away from stopped.
      if !shuttingDown, let connection = Self.connection(for: status) {
        record.connection = connection
      }
      if Self.endsProcess(status) {
        shuttingDown = true
        record.connection = .stopped
      }
      if let interface = Self.interface(for: status) { record.interface = interface }
      guard record != written else { return }
      if file.write(record) { written = record }
    }
  }

  func message(_ text: String) { inner.message(text) }
  func error(_ text: String) { inner.error(text) }

  /// The lines after which the process only shuts down and exits. `stopped(code)` is not one:
  /// an interactive trust decision can still connect again after it.
  static func endsProcess(_ status: ClientStatus) -> Bool {
    switch status {
    case .stopping, .displayLost, .shutdownTimedOut: true
    default: false
    }
  }

  /// The connection state a line reports, if any.
  static func connection(for status: ClientStatus) -> LinuxClientConnectionState? {
    switch status {
    case .starting: .starting
    case .connecting: .connecting
    case .connected: .connected
    case .connectionEnded, .waitingToReconnect, .resumed: .reconnecting
    case .stopping, .stopped, .displayLost, .shutdownTimedOut: .stopped
    case .screenActive, .screenInactive, .networkAvailable, .cleanup, .injectionFailed,
      .trustStoreUnavailable, .interfaceSettingsRefused, .interfaceSettingsUnreadable,
      .interfaceChosen, .interfaceMissing, .interfaceFallback, .interfaceStrictWaiting,
      .interfaceBindingNotPermitted:
      nil
    }
  }

  /// The interface state a line reports, if any.
  static func interface(for status: ClientStatus) -> LinuxClientInterfaceState? {
    switch status {
    case .interfaceSettingsRefused: .settingsRefused
    case .interfaceSettingsUnreadable: .settingsUnreadable
    case .interfaceChosen: .chosenInterface
    case .interfaceMissing: .chosenInterfaceMissing
    case .interfaceFallback: .fallbackAfterFailures
    case .interfaceStrictWaiting: .strictWaiting
    case .interfaceBindingNotPermitted: .bindingNotPermitted
    case .starting, .connecting, .connected, .screenActive, .screenInactive, .connectionEnded,
      .waitingToReconnect, .resumed, .networkAvailable, .cleanup, .injectionFailed, .displayLost,
      .stopping, .stopped, .trustStoreUnavailable, .shutdownTimedOut:
      nil
    }
  }
}

/// Standard output and standard error, written on one serial queue so a slow terminal never
/// stalls a caller holding a lock.
final class ClientStandardOutput: ClientOutput, @unchecked Sendable {
  private let queue = DispatchQueue(label: "mackvm.report")

  func status(_ status: ClientStatus) {
    let text = status.text
    let stamp = Date().formatted(.iso8601.time(includingFractionalSeconds: true))
    queue.async {
      FileHandle.standardOutput.write(Data("[\(stamp)] \(text)\n".utf8))
    }
  }

  func message(_ text: String) {
    queue.async {
      FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }
  }

  func error(_ text: String) {
    queue.async {
      FileHandle.standardError.write(Data((text + "\n").utf8))
    }
  }

  /// Waits until every queued line is written.
  func flush() {
    queue.sync {}
  }
}

enum ClientReport {
  /// The frozen name of an error code, for example `security.identityUnknown`.
  static func name(of code: CoreErrorCode) -> String {
    switch code {
    case .cancellation(let value): "cancellation." + value.rawValue
    case .timeout(let value): "timeout." + value.rawValue
    case .transport(let value): "transport." + value.rawValue
    case .protocolViolation(let value): "protocol." + value.rawValue
    case .security(let value): "security." + value.rawValue
    case .permission(let value): "permission." + value.rawValue
    case .inputSafety(let value): "inputSafety." + value.rawValue
    case .clipboard(let value): "clipboard." + value.rawValue
    case .lifecycle(let value): "lifecycle." + value.rawValue
    case .internalFailure(let value): "internal." + value.rawValue
    }
  }
}

/// The output of `interfaces` and `settings` (M4-NETIF-005). Interface names appear here on
/// purpose, as the ADR allows for the catalog and the settings commands; status lines and logs
/// never carry them.
enum ClientInterfaceText {
  /// One `name<TAB>kind<TAB>state` line per interface, in catalog order. A stable contract for
  /// the zenity GUI (M4-NETIF-009); there is no `--json` form.
  static func list(_ interfaces: [LinuxNetworkInterface]) -> String {
    interfaces.map { "\($0.name)\t\($0.kind.rawValue)\t\($0.state.rawValue)" }
      .joined(separator: "\n")
  }

  /// `interfaces --details` (M4-NETIF-014): `list` plus a fourth column, `default` when the
  /// interface has a default route, `none` when it has not, `unknown` when the routing tables
  /// could not be read. No address or gateway appears.
  static func details(_ interfaces: [LinuxNetworkInterface], routes: Set<String>?) -> String {
    interfaces.map { interface in
      let route = routes.map { $0.contains(interface.name) ? "default" : "none" } ?? "unknown"
      return "\(interface.name)\t\(interface.kind.rawValue)\t\(interface.state.rawValue)\t\(route)"
    }
    .joined(separator: "\n")
  }

  /// The state of the settings file for `settings show`'s `file=` field.
  enum FileState: String {
    case ok
    case missing
    case refused
    case unreadable
  }

  /// Four fixed fields: `interface=` (empty for automatic), `kind=` (empty when none is
  /// stored), `strict=true|false` and `file=ok|missing|refused|unreadable`. With a refused or
  /// unreadable file the first three are the automatic values in effect, not the stored ones.
  static func show(
    _ preference: InterfacePreference, kind: LinuxNetworkInterfaceKind?, file: FileState
  ) -> String {
    """
    interface=\(preference.name?.rawValue ?? "")
    kind=\(preference.name == nil ? "" : kind?.rawValue ?? "")
    strict=\(preference.isStrict)
    file=\(file.rawValue)
    """
  }

  /// `mackvm-client status` (M4-NETIF-007): two fixed lines, `connection: <text>` and
  /// `interface: <text>`, for the zenity GUI (M4-NETIF-009), which matches them exactly.
  static func status(_ record: LinuxClientStatusRecord) -> String {
    "connection: " + connectionText(record.connection) + "\ninterface: "
      + interfaceText(record.interface)
  }

  static func connectionText(_ state: LinuxClientConnectionState) -> String {
    switch state {
    case .starting: ClientStatus.starting.text
    case .connecting: ClientStatus.connecting.text
    case .connected: ClientStatus.connected.text
    case .reconnecting: "reconnecting"
    case .stopped: "stopped"
    }
  }

  static func interfaceText(_ state: LinuxClientInterfaceState) -> String {
    switch state {
    case .automatic: "automatic selection"
    case .chosenInterface: ClientStatus.interfaceChosen.text
    case .chosenInterfaceMissing: ClientStatus.interfaceMissing.text
    case .fallbackAfterFailures: ClientStatus.interfaceFallback.text
    case .strictWaiting: ClientStatus.interfaceStrictWaiting.text
    case .bindingNotPermitted: ClientStatus.interfaceBindingNotPermitted.text
    case .settingsRefused: ClientStatus.interfaceSettingsRefused.text
    case .settingsUnreadable: ClientStatus.interfaceSettingsUnreadable.text
    }
  }

  static let statusAbsent = "no status: the client has not written one"
  static let statusRefused =
    "status refused: the runtime directory or the status file is not private to you"
  static let statusUnreadable = "status unreadable"
  static let statusBusy = "status busy: try again"

  static let saved = "saved; the client uses it from its next start"
  static let saveFailed =
    "the interface settings were not saved: the mackvm directory must be a private 0700"
    + " directory owned by you below an existing configuration directory"
  static let catalogUnavailable = "the interface list is unavailable"
}

/// The deliberate trust texts (plan a.7). Fingerprints appear here on purpose; hosts do not,
/// except in `fingerprintShow`, which echoes what the person typed.
enum ClientTrustText {
  /// The command a person runs to trust a server; the server stays a placeholder.
  static func trustCommand(hex: String) -> String {
    "mackvm-client fingerprint trust <host>[:port] \(hex)"
  }

  /// Non-interactive first use: what to compare and what to run. No host.
  static func unknownInstructions(presented: Data) -> String {
    let display = LinuxFingerprintText.canonicalDisplay(of: presented) ?? "(unavailable)"
    let hex = LinuxFingerprintText.lowercaseHex(of: presented) ?? ""
    return """
      The server presented a certificate this client does not trust yet.
      SHA-256: \(display)
      Compare it with the output of `MacKVM fingerprint` on the Mac. If they match, trust it
      with the same server you passed to connect, then start the client again:
        \(trustCommand(hex: hex))
      """
  }

  /// Interactive first use: the question. No host.
  static func unknownPrompt(presented: Data) -> String {
    let display = LinuxFingerprintText.canonicalDisplay(of: presented) ?? "(unavailable)"
    return """
      The server presented a certificate this client does not trust yet.
      SHA-256: \(display)
      Compare it with the output of `MacKVM fingerprint` on the Mac.
      Type trust and press Return to trust it; anything else stops.
      """
  }

  /// A trusted server presented a different certificate: both shown, nothing stored. No host.
  static func changedWarning(_ warning: LinuxFingerprintChangeWarning) -> String {
    """
    WARNING: the server presented a different certificate than the one this client trusts.
    The connection was refused and nothing was changed.
    Trusted SHA-256:   \(warning.trustedFingerprintDisplay)
    Presented SHA-256: \(warning.presentedFingerprintDisplay)
    If the Mac's identity was renewed on purpose (`MacKVM fingerprint` shows the new value),
    run `mackvm-client fingerprint forget <host>[:port]` and trust the new value.
    """
  }

  static let rejected = "The server's certificate was rejected; nothing was stored."
  static let notTrusted = "Not trusted; nothing was stored."
  static let rootUnsupported =
    "mackvm-client does not run as root: the trust store accepts only the running user's files."

  /// `fingerprint show`.
  static func show(server: ClientServerAddress, presented: Data?, trusted: Data?) -> String {
    let presentedText = presented.flatMap(LinuxFingerprintText.canonicalDisplay(of:)) ?? "none"
    let trustedText = trusted.flatMap(LinuxFingerprintText.canonicalDisplay(of:)) ?? "none"
    return """
      server: \(server.peerKey.rawValue)
      presented SHA-256: \(presentedText)
      trusted SHA-256:   \(trustedText)
      """
  }
}
