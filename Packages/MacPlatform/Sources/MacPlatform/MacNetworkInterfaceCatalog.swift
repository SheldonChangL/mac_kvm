// Mac interface catalog (M4-NETIF-003, ADR M4-NETIF-001). Lists the interfaces for
// `MacKVM interfaces [--json]` and resolves a chosen name to the interface the listener
// supervisor (M4-NETIF-004) scopes to. The platform calls (`getifaddrs`, `NWPathMonitor`)
// sit behind `MacNetworkInterfaceProbe`, so tests use a fake probe.
//
// Output carries name, kind and state, plus (M4-NETIF-014) the hardware port name, whether a
// router is configured and the media status, so the Launcher can label and filter its picker.
// The probe reads only the address prefix, to classify link-local; it never stores or outputs
// an address. A record keeps the address family and the flags, nothing else. Router presence
// is read as "the key exists", never its value. Nothing here logs, and no error carries a
// name, an index, an address or an errno.

import Darwin
import Foundation
import Network
import SystemConfiguration

/// One `getifaddrs` entry without its address. A name appears once per address family.
package struct MacInterfaceAddressRecord: Equatable, Sendable {
  package enum Family: Equatable, Sendable {
    case link
    /// An IPv4 address outside `169.254.0.0/16`.
    case ipv4
    /// An IPv4 link-local address (`169.254.0.0/16`). It does not make an interface `up`.
    case ipv4LinkLocal
    /// An IPv6 address outside `fe80::/10`.
    case ipv6
    /// An IPv6 link-local address (`fe80::/10`). It does not make an interface `up`.
    case ipv6LinkLocal
    case other
  }

  package let name: String
  /// `ifa_flags` (`IFF_UP`, `IFF_RUNNING`, `IFF_LOOPBACK`, ...).
  package let flags: UInt32
  package let family: Family

  package init(name: String, flags: UInt32, family: Family) {
    self.name = name
    self.flags = flags
    self.family = family
  }
}

/// The kind of an interface. The raw values are the frozen `--json` spelling.
package enum MacNetworkInterfaceKind: String, CaseIterable, Equatable, Sendable, Encodable {
  case wifi
  case wiredEthernet
  case cellular
  case loopback
  case other
  /// The path monitor does not offer the interface (it is down or has no usable path) and
  /// it is not a loopback interface.
  case unknown
}

/// Whether an interface can carry a connection now. The raw values are the frozen `--json`
/// spelling.
package enum MacNetworkInterfaceState: String, CaseIterable, Equatable, Sendable, Encodable {
  /// `IFF_UP` and `IFF_RUNNING`, with at least one IPv4 address outside `169.254.0.0/16`
  /// or one IPv6 address outside `fe80::/10`.
  case up
  /// `IFF_UP` and `IFF_RUNNING`, with no address outside the link-local ranges (none at
  /// all, or only `169.254.0.0/16` and `fe80::/10` addresses).
  case noAddress
  /// Not both `IFF_UP` and `IFF_RUNNING`.
  case down
}

/// An interface the path monitor currently offers, with the platform handle a listener
/// can be scoped to (`NWInterface` in production).
package struct MacPathInterface<Handle: Sendable>: Sendable {
  package let name: String
  package let kind: MacNetworkInterfaceKind
  package let handle: Handle

  package init(name: String, kind: MacNetworkInterfaceKind, handle: Handle) {
    self.name = name
    self.kind = kind
    self.handle = handle
  }
}

/// Why the catalog could not be listed. Carries no platform detail.
package enum MacNetworkInterfaceCatalogError: Error, Equatable, Sendable {
  /// `getifaddrs` failed.
  case listingUnavailable
}

/// What SystemConfiguration and the media ioctl say about one interface (M4-NETIF-014).
/// Every field is optional: `nil` means the system did not say.
package struct MacInterfaceSystemDetails: Equatable, Sendable {
  /// The hardware kind from `SCNetworkInterfaceGetInterfaceType`.
  package var hardwareKind: MacNetworkInterfaceKind?
  /// The hardware port name from `SCNetworkInterfaceGetLocalizedDisplayName`, such as
  /// "Wi-Fi" or "USB 10/100/1000 LAN". Not the user-editable service name.
  package var displayName: String?
  /// `IFM_ACTIVE` from `SIOCGIFMEDIA`: a cable or an association is present.
  package var linkActive: Bool?
  /// A service on the interface has a router configured (IPv4 or IPv6).
  package var defaultRoute: Bool?

  package init(
    hardwareKind: MacNetworkInterfaceKind? = nil, displayName: String? = nil,
    linkActive: Bool? = nil, defaultRoute: Bool? = nil
  ) {
    self.hardwareKind = hardwareKind
    self.displayName = displayName
    self.linkActive = linkActive
    self.defaultRoute = defaultRoute
  }
}

/// The platform calls behind the catalog.
package protocol MacNetworkInterfaceProbe: Sendable {
  associatedtype Handle: Sendable

  /// Every `getifaddrs` entry, in the order the system returns them.
  func addressRecords() throws(MacNetworkInterfaceCatalogError) -> [MacInterfaceAddressRecord]

  /// The interfaces the path monitor offers now. A name may repeat.
  func pathInterfaces() async -> [MacPathInterface<Handle>]

  /// Details for the listed `names` (sorted, valid). A name may be missing from the result.
  func systemDetails(names: [String]) -> [String: MacInterfaceSystemDetails]
}

extension MacNetworkInterfaceProbe {
  /// A probe without SystemConfiguration reports no details.
  package func systemDetails(names: [String]) -> [String: MacInterfaceSystemDetails] { [:] }
}

/// One catalog line: name, kind and state, and the optional labels of M4-NETIF-014. Never an
/// address. A `nil` field is left out of the JSON, so schema version 1 readers are unaffected.
package struct MacNetworkInterfaceEntry: Equatable, Sendable, Encodable {
  package let name: String
  package let kind: MacNetworkInterfaceKind
  package let state: MacNetworkInterfaceState
  package let displayName: String?
  package let defaultRoute: Bool?
  package let linkActive: Bool?

  package init(
    name: String, kind: MacNetworkInterfaceKind, state: MacNetworkInterfaceState,
    displayName: String? = nil, defaultRoute: Bool? = nil, linkActive: Bool? = nil
  ) {
    self.name = name
    self.kind = kind
    self.state = state
    self.displayName = displayName
    self.defaultRoute = defaultRoute
    self.linkActive = linkActive
  }

  /// A label that is safe to show: 1–64 characters, no leading or trailing space, and no
  /// control, format (bidirectional overrides, zero-width), separator-line, private-use or
  /// unassigned scalars. The Launcher applies the same rule to what it reads.
  package static func isValidDisplayName(_ text: String) -> Bool {
    guard (1...64).contains(text.count), text.utf8.count <= 256,
      text.first?.isWhitespace == false, text.last?.isWhitespace == false
    else { return false }
    return text.unicodeScalars.allSatisfy { scalar in
      switch scalar.properties.generalCategory {
      case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse,
        .unassigned:
        false
      default:
        scalar == " " || !scalar.properties.isWhitespace
      }
    }
  }
}

/// Lists interfaces and resolves names. The name rule is injected: the app passes KVMCore's
/// `InterfaceName.isValid` (M4-NETIF-002), so the rule exists once. A name that fails it,
/// including the reserved `auto`, is never listed and never resolved.
package struct MacNetworkInterfaceCatalog<Probe: MacNetworkInterfaceProbe>: Sendable {
  private let probe: Probe
  private let isValidName: @Sendable (String) -> Bool

  package init(probe: Probe, isValidName: @escaping @Sendable (String) -> Bool) {
    self.probe = probe
    self.isValidName = isValidName
  }

  /// Every interface with a valid name, sorted by the bytes of its name.
  package func entries() async throws(MacNetworkInterfaceCatalogError)
    -> [MacNetworkInterfaceEntry]
  {
    let records = try probe.addressRecords()
    var kinds: [String: MacNetworkInterfaceKind] = [:]
    for interface in await probe.pathInterfaces() where kinds[interface.name] == nil {
      kinds[interface.name] = interface.kind
    }

    var flags: [String: UInt32] = [:]
    var hasAddress: Set<String> = []
    for record in records where isValidName(record.name) {
      flags[record.name, default: 0] |= record.flags
      // Link-local addresses alone are not reachable by a client (owner decision O1).
      if record.family == .ipv4 || record.family == .ipv6 { hasAddress.insert(record.name) }
    }

    let running = UInt32(IFF_UP | IFF_RUNNING)
    let names = flags.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    let details = probe.systemDetails(names: names)
    return names.map { name in
      let flags = flags[name] ?? 0
      let detail = details[name] ?? MacInterfaceSystemDetails()
      // The path monitor offers only interfaces with a usable path; a direct cable without a
      // router is not offered (#399), so the hardware kind fills in.
      let kind =
        kinds[name]
        ?? (flags & UInt32(IFF_LOOPBACK) != 0 ? .loopback : detail.hardwareKind ?? .unknown)
      let state: MacNetworkInterfaceState =
        flags & running != running ? .down : hasAddress.contains(name) ? .up : .noAddress
      return MacNetworkInterfaceEntry(
        name: name, kind: kind, state: state,
        displayName: detail.displayName.flatMap {
          MacNetworkInterfaceEntry.isValidDisplayName($0) ? $0 : nil
        },
        defaultRoute: detail.defaultRoute, linkActive: detail.linkActive)
    }
  }

  /// The interface the path monitor offers under `name` now, or `nil` when the name is
  /// invalid, missing, down or has no usable path.
  package func interface(named name: String) async -> Probe.Handle? {
    guard isValidName(name) else { return nil }
    return await probe.pathInterfaces().first { $0.name == name }?.handle
  }
}

/// The two renderings of `MacKVM interfaces`.
package enum MacNetworkInterfaceCatalogOutput {
  /// The only line a failed listing writes, to standard error. It carries no detail.
  package static let failureLine = "could not list the network interfaces\n"

  /// Runs `MacKVM interfaces [--json]`: on success the rendering goes to `standardOutput`
  /// and the exit status is 0; on failure only `failureLine` goes to `standardError`,
  /// nothing to `standardOutput`, and the exit status is 1.
  package static func run<Probe>(
    _ catalog: MacNetworkInterfaceCatalog<Probe>, json: Bool,
    standardOutput: (String) -> Void, standardError: (String) -> Void
  ) async -> Int32 {
    do throws(MacNetworkInterfaceCatalogError) {
      let entries = try await catalog.entries()
      standardOutput(json ? self.json(entries) + "\n" : text(entries))
      return 0
    } catch {
      standardError(failureLine)
      return 1
    }
  }

  /// Bumped only by an incompatible schema change; the launcher (M4-NETIF-008) checks it.
  package static let schemaVersion = 1

  private struct Document: Encodable {
    let schemaVersion: Int
    let interfaces: [MacNetworkInterfaceEntry]
  }

  /// `{"interfaces":[{"kind":…,"name":…,"state":…}],"schemaVersion":1}` with sorted keys,
  /// on one line, entries in catalog order. `displayName`, `defaultRoute` and `linkActive`
  /// (M4-NETIF-014) appear only when known; they are additive, so the version stays 1.
  package static func json(_ entries: [MacNetworkInterfaceEntry]) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    // Encoding strings and integers cannot fail.
    let data = try! encoder.encode(Document(schemaVersion: schemaVersion, interfaces: entries))
    return String(decoding: data, as: UTF8.self)
  }

  /// One line per interface: name, kind and state in aligned columns.
  package static func text(_ entries: [MacNetworkInterfaceEntry]) -> String {
    let nameWidth = entries.map(\.name.utf8.count).max() ?? 0
    let kindWidth = entries.map(\.kind.rawValue.utf8.count).max() ?? 0
    return entries.map { entry in
      pad(entry.name, nameWidth) + "  " + pad(entry.kind.rawValue, kindWidth) + "  "
        + entry.state.rawValue + "\n"
    }
    .joined()
  }

  private static func pad(_ text: String, _ width: Int) -> String {
    text + String(repeating: " ", count: max(0, width - text.utf8.count))
  }
}

/// The production probe: `getifaddrs` for the listing, one `NWPathMonitor` per interface
/// type for the kinds and the handles. Each monitor is cancelled after its first update.
package struct MacSystemNetworkInterfaceProbe: MacNetworkInterfaceProbe {
  private static let monitoredTypes: [NWInterface.InterfaceType] = [
    .wifi, .wiredEthernet, .cellular, .loopback, .other,
  ]

  package init() {}

  package func systemDetails(names: [String]) -> [String: MacInterfaceSystemDetails] {
    var ports: [String: (kind: MacNetworkInterfaceKind, displayName: String?)] = [:]
    for interface in SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? [] {
      guard let name = SCNetworkInterfaceGetBSDName(interface) as String?,
        let type = SCNetworkInterfaceGetInterfaceType(interface) as String?
      else { continue }
      ports[name] = (
        Self.hardwareKind(interfaceType: type),
        SCNetworkInterfaceGetLocalizedDisplayName(interface) as String?
      )
    }
    let routers = Self.liveRouterInterfaces()
    var result: [String: MacInterfaceSystemDetails] = [:]
    for name in names {
      result[name] = MacInterfaceSystemDetails(
        hardwareKind: ports[name]?.kind, displayName: ports[name]?.displayName,
        linkActive: Self.liveLinkActive(name), defaultRoute: routers.map { $0.contains(name) })
    }
    return result
  }

  /// The catalog kind for a `SCNetworkInterfaceGetInterfaceType` value.
  static func hardwareKind(interfaceType: String) -> MacNetworkInterfaceKind {
    switch interfaceType {
    case String(kSCNetworkInterfaceTypeIEEE80211): .wifi
    case String(kSCNetworkInterfaceTypeEthernet): .wiredEthernet
    case String(kSCNetworkInterfaceTypeWWAN): .cellular
    default: .other
    }
  }

  /// The interfaces whose `State:/Network/Service/*/IPv4` or `IPv6` entry has a `Router`
  /// key, or `nil` when the dynamic store cannot be read.
  static func liveRouterInterfaces() -> Set<String>? {
    guard let store = SCDynamicStoreCreate(nil, "MacKVM.interfaces" as CFString, nil, nil),
      let keys = SCDynamicStoreCopyKeyList(
        store, "State:/Network/Service/[^/]+/IPv[46]" as CFString) as? [String]
    else { return nil }
    let services = keys.compactMap {
      SCDynamicStoreCopyValue(store, $0 as CFString) as? [String: Any]
    }
    return routerInterfaces(services: services)
  }

  /// The `InterfaceName` of every service that has a `Router` key. The router value is never
  /// read.
  static func routerInterfaces(services: [[String: Any]]) -> Set<String> {
    Set(
      services.compactMap { service in
        service["Router"] != nil ? service["InterfaceName"] as? String : nil
      })
  }

  /// `IFM_ACTIVE` from `SIOCGIFMEDIA`, or `nil` when the interface reports no media status.
  static func liveLinkActive(_ name: String) -> Bool? {
    var request = ifmediareq()
    let bytes = Array(name.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: request.ifm_name) else { return nil }
    withUnsafeMutableBytes(of: &request.ifm_name) { buffer in
      buffer.initializeMemory(as: UInt8.self, repeating: 0)
      buffer.copyBytes(from: bytes)
    }
    let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
    guard descriptor >= 0 else { return nil }
    defer { close(descriptor) }
    // _IOWR('i', 56, struct ifmediareq); the macro is not imported into Swift.
    let inOut = UInt(0xC000_0000)  // IOC_INOUT
    let length = UInt(MemoryLayout<ifmediareq>.size & 0x1FFF) << 16  // IOCPARM_MASK
    let group = UInt(UInt8(ascii: "i")) << 8
    let mediaRequest = inOut | length | group | 56
    guard ioctl(descriptor, mediaRequest, &request) == 0 else { return nil }
    let available: Int32 = 0x1  // IFM_AVALID
    let active: Int32 = 0x2  // IFM_ACTIVE
    guard request.ifm_status & available != 0 else { return nil }
    return request.ifm_status & active != 0
  }

  package func addressRecords() throws(MacNetworkInterfaceCatalogError)
    -> [MacInterfaceAddressRecord]
  {
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0 else { throw .listingUnavailable }
    defer { freeifaddrs(head) }
    var records: [MacInterfaceAddressRecord] = []
    var cursor = head
    while let entry = cursor {
      defer { cursor = entry.pointee.ifa_next }
      guard let rawName = entry.pointee.ifa_name else { continue }
      let family: MacInterfaceAddressRecord.Family =
        switch entry.pointee.ifa_addr.map({ Int32($0.pointee.sa_family) }) {
        case AF_LINK: .link
        case AF_INET:
          entry.pointee.ifa_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
            Self.ipv4Family($0.pointee)
          }
        case AF_INET6:
          entry.pointee.ifa_addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
            Self.ipv6Family($0.pointee)
          }
        default: .other
        }
      records.append(
        MacInterfaceAddressRecord(
          name: String(cString: rawName), flags: entry.pointee.ifa_flags, family: family))
    }
    return records
  }

  /// `.ipv4LinkLocal` for `169.254.0.0/16`, else `.ipv4`. Only the first two bytes are
  /// read; the address itself never leaves this function.
  static func ipv4Family(_ address: sockaddr_in) -> MacInterfaceAddressRecord.Family {
    withUnsafeBytes(of: address.sin_addr) { bytes in
      bytes[0] == 169 && bytes[1] == 254 ? .ipv4LinkLocal : .ipv4
    }
  }

  /// `.ipv6LinkLocal` for `fe80::/10`, else `.ipv6`. Only the scope is read; the address
  /// itself never leaves this function.
  static func ipv6Family(_ address: sockaddr_in6) -> MacInterfaceAddressRecord.Family {
    let bytes = address.sin6_addr.__u6_addr.__u6_addr8
    return bytes.0 == 0xFE && bytes.1 & 0xC0 == 0x80 ? .ipv6LinkLocal : .ipv6
  }

  /// How long one monitor may take to deliver its first update before it counts as no
  /// report (its interfaces then list as `unknown` and do not resolve).
  static let firstUpdateTimeout: Duration = .seconds(2)

  package func pathInterfaces() async -> [MacPathInterface<NWInterface>] {
    await withTaskGroup(of: [NWInterface].self) { group in
      for type in Self.monitoredTypes {
        group.addTask { await Self.firstAvailableInterfaces(requiredType: type) }
      }
      var interfaces: [NWInterface] = []
      for await batch in group { interfaces += batch }
      return interfaces.map {
        MacPathInterface(name: $0.name, kind: Self.kind($0.type), handle: $0)
      }
    }
  }

  private static func kind(_ type: NWInterface.InterfaceType) -> MacNetworkInterfaceKind {
    switch type {
    case .wifi: .wifi
    case .wiredEthernet: .wiredEthernet
    case .cellular: .cellular
    case .loopback: .loopback
    case .other: .other
    @unknown default: .other
    }
  }

  /// The monitor's first update, or nothing after `firstUpdateTimeout` or cancellation.
  private static func firstAvailableInterfaces(requiredType: NWInterface.InterfaceType) async
    -> [NWInterface]
  {
    let monitor = NWPathMonitor(requiredInterfaceType: requiredType)
    let queue = DispatchQueue(label: "MacPlatform.MacNetworkInterfaceCatalog")
    let interfaces = await MacFirstUpdate.wait(
      timeout: firstUpdateTimeout,
      start: { deliver in
        monitor.pathUpdateHandler = { deliver($0.availableInterfaces) }
        monitor.start(queue: queue)
      },
      stop: { monitor.cancel() })
    return interfaces ?? []
  }
}

/// Waits for the first value a callback source delivers, with a deadline and cancellation.
/// `stop` runs exactly once, whichever of the value, the deadline or cancellation comes
/// first; later deliveries are ignored.
enum MacFirstUpdate {
  static func wait<Value: Sendable>(
    timeout: Duration,
    start: (@escaping @Sendable (Value) -> Void) -> Void,
    stop: @escaping @Sendable () -> Void
  ) async -> Value? {
    let once = Once<Value>(stop: stop)
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard once.install(continuation) else { return }
        let (seconds, attoseconds) = timeout.components
        let nanoseconds = seconds * 1_000_000_000 + attoseconds / 1_000_000_000
        DispatchQueue.global().asyncAfter(
          deadline: .now() + .nanoseconds(Int(clamping: nanoseconds))
        ) { once.finish(nil) }
        start { once.finish($0) }
      }
    } onCancel: {
      once.finish(nil)
    }
  }

  /// State behind one `NSLock`, hence `@unchecked Sendable`. Nothing runs under the lock.
  private final class Once<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value?, Never>?
    private var finished = false
    private let stop: @Sendable () -> Void

    init(stop: @escaping @Sendable () -> Void) { self.stop = stop }

    /// False when cancellation already finished the wait; the continuation is then
    /// resumed with `nil` here.
    func install(_ continuation: CheckedContinuation<Value?, Never>) -> Bool {
      let alreadyFinished = lock.withLock {
        if !finished { self.continuation = continuation }
        return finished
      }
      if alreadyFinished { continuation.resume(returning: nil) }
      return !alreadyFinished
    }

    func finish(_ value: Value?) {
      let (continuation, first) = lock.withLock {
        defer {
          finished = true
          self.continuation = nil
        }
        return (self.continuation, !finished)
      }
      guard first else { return }
      stop()
      continuation?.resume(returning: value)
    }
  }
}
