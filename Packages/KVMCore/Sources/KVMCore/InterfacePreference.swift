/// A validated network interface name (M4-NETIF-001, "Preference model").
///
/// A name is 1–15 bytes of `[A-Za-z0-9._-]` whose first byte is a letter or digit, so it
/// can never be `.`, `..` or read as an option. `auto` is reserved for automatic
/// selection and is never a valid name. The name is kept out of `description` so it
/// cannot reach a log or status line by interpolation; use `rawValue` where the ADR
/// allows the name (catalog output, settings file, command line, GUIs).
package struct InterfaceName: Hashable, Sendable, CustomStringConvertible,
  CustomDebugStringConvertible, CustomReflectable
{
  /// `IFNAMSIZ − 1` on macOS and Linux.
  package static let maximumByteCount = 15
  /// The command-line token for automatic selection.
  package static let reservedAutomaticToken = "auto"

  package let rawValue: String

  /// `nil` unless `rawValue` satisfies the name rule and is not `auto`.
  package init?(_ rawValue: String) {
    guard Self.isValid(rawValue) else { return nil }
    self.rawValue = rawValue
  }

  package static func isValid(_ candidate: String) -> Bool {
    let bytes = Array(candidate.utf8)
    guard let first = bytes.first, bytes.count <= maximumByteCount,
      candidate != reservedAutomaticToken, isAlphanumeric(first)
    else { return false }
    let punctuation: Set<UInt8> = [UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "-")]
    return bytes.allSatisfy { isAlphanumeric($0) || punctuation.contains($0) }
  }

  private static func isAlphanumeric(_ byte: UInt8) -> Bool {
    (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
      || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
      || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
  }

  package var description: String { "InterfaceName(<redacted>)" }
  package var debugDescription: String { description }
  package var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// Which end a command-line interface preference belongs to; the defaults differ.
package enum InterfaceEnd: Sendable {
  /// `MacKVM serve`: a named interface is strict unless `--allow-interface-fallback`.
  case server
  /// `mackvm-client connect`: a named interface falls back unless `--strict-interface`.
  case client
}

/// Why a command-line interface preference is a usage error (exit 64).
package enum InterfacePreferenceError: Error, Equatable, Sendable {
  /// The `--interface=` value fails the name rule.
  case invalidName
  /// The end's modifier flag was given without a named interface (or with `auto`).
  case modifierWithoutInterface
}

/// The interface a server listens on or a client connects out from (M4-NETIF-001).
///
/// `fallback` is the inverse of strict.
package enum InterfacePreference: Hashable, Sendable, CustomStringConvertible {
  /// Today's behaviour: every interface on the server, the routing table on the client.
  case automatic
  case named(InterfaceName, fallback: Bool)

  /// What a corrupt, refused or invalid Linux settings file means: automatic, not strict.
  package static let unusableSettingsFile = InterfacePreference.automatic

  package var name: InterfaceName? {
    switch self {
    case .automatic: nil
    case .named(let name, _): name
    }
  }

  /// True only for a named interface that never falls back.
  package var isStrict: Bool {
    switch self {
    case .automatic: false
    case .named(_, let fallback): !fallback
    }
  }

  /// Builds the preference from `--interface=<value>` (`nil` when absent) and the end's
  /// modifier flag: `--allow-interface-fallback` on the server, `--strict-interface` on
  /// the client. `auto` means automatic.
  package static func commandLine(interface: String?, modifier: Bool, end: InterfaceEnd)
    -> Result<InterfacePreference, InterfacePreferenceError>
  {
    guard let interface, interface != InterfaceName.reservedAutomaticToken else {
      return modifier ? .failure(.modifierWithoutInterface) : .success(.automatic)
    }
    guard let name = InterfaceName(interface) else { return .failure(.invalidName) }
    switch end {
    case .server: return .success(.named(name, fallback: modifier))
    case .client: return .success(.named(name, fallback: !modifier))
    }
  }

  /// Builds the preference from the Linux settings file fields. An empty or absent
  /// `interface` is automatic; `strict` is a required field. Returns `nil` when the file
  /// is unreadable in the ADR's sense (a missing `strict`, a bad name, the string `auto`,
  /// or strict without a name); the caller then uses `unusableSettingsFile` and the
  /// "unreadable" status line.
  package static func settings(interface: String?, strict: Bool?) -> InterfacePreference? {
    guard let strict else { return nil }
    guard let interface, !interface.isEmpty else { return strict ? nil : .automatic }
    guard let name = InterfaceName(interface) else { return nil }
    return .named(name, fallback: !strict)
  }

  package var description: String {
    switch self {
    case .automatic: "automatic"
    case .named(_, let fallback): fallback ? "named(fallback)" : "named(strict)"
    }
  }
}
