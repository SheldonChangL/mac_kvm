import KVMContracts
import KVMCore
import MacPlatform

/// Command-line configuration of the server role. Nothing here is persisted.
struct ServerConfiguration: Equatable {
  enum Command: Equatable {
    /// Run the Barrier server with the event tap.
    case serve
    /// Print the server certificate fingerprint, creating the identity first.
    case fingerprint
    /// Delete the server identity; clients must trust the next one again.
    case forgetIdentity
    /// List the network interfaces (M4-NETIF-003); `json` selects the launcher's schema.
    case interfaces(json: Bool)
    /// Print one fresh, non-prompting permission reading and exit (M2-001-FOLLOWUP-002).
    /// Hidden: `serve` runs it as a child to read TCC without the in-process cache.
    case permissionProbe
    #if DEBUG
      /// Run the server without an event tap, driven by stdin commands.
      case smoke
    #endif
  }

  static let defaultPort: UInt16 = 24_800
  static let usage = """
    usage: MacKVM serve --client <screen-name> [--edge right|left|top|bottom]
                        [--port <port>]
                        [--loopback-only | --interface=<name> [--allow-interface-fallback]]
           MacKVM fingerprint
           MacKVM forget-identity
           MacKVM interfaces [--json]
    """

  var command: Command
  var clientName = ""
  var edge = ScreenEdge.right
  var port = defaultPort
  var scope = MacTLSServerListenerScope.anyInterface
  /// `--interface=<name>` (M4-NETIF-004): strict unless `--allow-interface-fallback`.
  /// With a name, `scope` is unused; the supervisor picks the scope.
  var interface = ServerInterfaceSelection.automatic
  var identityLabel = MacServerIdentityStore.productionLabel

  /// A Barrier screen name the server accepts: 1...64 of `[A-Za-z0-9_-]`.
  static func isScreenName(_ name: String) -> Bool {
    (1...64).contains(name.utf8.count)
      && name.unicodeScalars.allSatisfy {
        ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0)
          || $0 == "-" || $0 == "_"
      }
  }

  /// Parses `arguments` without the executable name; `nil` means usage error.
  static func parse(_ arguments: [String]) -> ServerConfiguration? {
    guard let first = arguments.first else { return nil }
    if first == "interfaces" {
      switch arguments.dropFirst() {
      case []: return ServerConfiguration(command: .interfaces(json: false))
      case ["--json"]: return ServerConfiguration(command: .interfaces(json: true))
      default: return nil
      }
    }
    if first == EventTapPermissionProbe.subcommand {
      return arguments.count == 1 ? ServerConfiguration(command: .permissionProbe) : nil
    }
    var configuration: ServerConfiguration
    switch first {
    case "serve": configuration = ServerConfiguration(command: .serve)
    case "fingerprint": configuration = ServerConfiguration(command: .fingerprint)
    case "forget-identity": configuration = ServerConfiguration(command: .forgetIdentity)
    #if DEBUG
      case "smoke": configuration = ServerConfiguration(command: .smoke)
    #endif
    default: return nil
    }
    var remaining = arguments.dropFirst()
    var interfaceOptions = ServerInterfaceOptions()
    var sawInterfaceOption = false
    while let option = remaining.popFirst() {
      if interfaceOptions.consume(option) {
        sawInterfaceOption = true
        continue
      }
      switch option {
      case "--client":
        guard let value = remaining.popFirst() else { return nil }
        configuration.clientName = value
      case "--edge":
        guard let value = remaining.popFirst(), let edge = ScreenEdge(rawValue: value) else {
          return nil
        }
        configuration.edge = edge
      case "--port":
        guard let value = remaining.popFirst(), let port = UInt16(value), port != 0 else {
          return nil
        }
        configuration.port = port
      case "--loopback-only":
        configuration.scope = .loopback
      #if DEBUG
        case "--identity-label":
          guard let value = remaining.popFirst(), !value.isEmpty else { return nil }
          configuration.identityLabel = value
      #endif
      default:
        return nil
      }
    }
    switch configuration.command {
    case .serve:
      break
    #if DEBUG
      case .smoke:
        break
    #endif
    case .fingerprint, .forgetIdentity, .interfaces, .permissionProbe:
      return sawInterfaceOption ? nil : configuration
    }
    // Every exit-64 rule of the interface options is in `ServerInterfaceOptions`; the name
    // rule is KVMCore's, so it exists once.
    guard
      case .success(let selection) = interfaceOptions.selection(
        loopbackOnly: configuration.scope == .loopback,
        isValidName: { InterfaceName.isValid($0) })
    else { return nil }
    configuration.interface = selection
    return isScreenName(configuration.clientName) ? configuration : nil
  }
}
