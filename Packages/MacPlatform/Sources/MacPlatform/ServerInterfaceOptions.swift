// `MacKVM serve --interface=<name> [--allow-interface-fallback]` (M4-NETIF-004, ADR
// M4-NETIF-001 "Preference model" and "Server semantics"). Every rule that makes the
// command a usage error (exit 64) is in this pure parser. The name rule is injected; the
// app passes KVMCore's `InterfaceName.isValid` (M4-NETIF-002), so the rule exists once.
// No error carries the name.

/// What the server listens on.
package enum ServerInterfaceSelection: Equatable, Sendable {
  /// Today's behaviour: every interface, or loopback with `--loopback-only`.
  case automatic
  /// Only the named interface. `allowFallback` is the opt-in to listen on every
  /// interface after the chosen one has been gone for the hysteresis.
  case named(String, allowFallback: Bool)
}

/// Why the interface options are a usage error.
package enum ServerInterfaceOptionsError: Error, Equatable, Sendable {
  /// `--interface <name>` as two tokens, or `--interface` alone.
  case separateInterfaceValue
  /// `--interface=` given more than once.
  case repeatedInterface
  /// The value fails the name rule.
  case invalidName
  /// `--allow-interface-fallback` without a named interface (absent or `auto`).
  case fallbackWithoutInterface
  /// `--interface=` together with `--loopback-only`.
  case interfaceWithLoopbackOnly
}

/// Collects the interface options from `serve`'s arguments.
package struct ServerInterfaceOptions: Equatable, Sendable {
  package static let interfacePrefix = "--interface="
  package static let interfaceFlag = "--interface"
  package static let allowFallbackFlag = "--allow-interface-fallback"
  /// The command-line token for automatic selection.
  package static let automaticToken = "auto"

  private var interfaceValues: [String] = []
  private var allowFallback = false
  private var separateForm = false

  package init() {}

  /// Takes `token` if it is an interface option and returns true; otherwise leaves it to
  /// the caller. Never fails here: `selection` reports the usage errors.
  package mutating func consume(_ token: String) -> Bool {
    if token == Self.allowFallbackFlag {
      allowFallback = true
      return true
    }
    if token == Self.interfaceFlag {
      separateForm = true
      return true
    }
    guard token.hasPrefix(Self.interfacePrefix) else { return false }
    interfaceValues.append(String(token.dropFirst(Self.interfacePrefix.count)))
    return true
  }

  /// The selection, or the usage error, given whether `--loopback-only` was also present.
  package func selection(loopbackOnly: Bool, isValidName: (String) -> Bool)
    -> Result<ServerInterfaceSelection, ServerInterfaceOptionsError>
  {
    if separateForm { return .failure(.separateInterfaceValue) }
    if interfaceValues.count > 1 { return .failure(.repeatedInterface) }
    guard let value = interfaceValues.first else {
      return allowFallback ? .failure(.fallbackWithoutInterface) : .success(.automatic)
    }
    if loopbackOnly { return .failure(.interfaceWithLoopbackOnly) }
    if value == Self.automaticToken {
      return allowFallback ? .failure(.fallbackWithoutInterface) : .success(.automatic)
    }
    guard isValidName(value) else { return .failure(.invalidName) }
    return .success(.named(value, allowFallback: allowFallback))
  }
}
