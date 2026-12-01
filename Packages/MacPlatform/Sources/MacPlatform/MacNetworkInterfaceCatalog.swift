// Mac interface catalog (M4-NETIF-003, ADR M4-NETIF-001). Lists the interfaces for
// `MacKVM interfaces [--json]` and resolves a chosen name to the interface the listener
// supervisor (M4-NETIF-004) scopes to. The platform calls (`getifaddrs`, `NWPathMonitor`)
// sit behind `MacNetworkInterfaceProbe`, so tests use a fake probe.
//
// Output carries name, kind and state only. The probe never reads an address: a record
// keeps the address family and the flags, nothing else. Nothing here logs, and no error
// carries a name, an index, an address or an errno.

import Darwin
import Foundation
import Network

/// One `getifaddrs` entry without its address. A name appears once per address family.
package struct MacInterfaceAddressRecord: Equatable, Sendable {
  package enum Family: Equatable, Sendable {
    case link
    case ipv4
    case ipv6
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
  /// `IFF_UP` and `IFF_RUNNING`, with at least one IPv4 or IPv6 address.
  case up
  /// `IFF_UP` and `IFF_RUNNING`, without an IPv4 or IPv6 address.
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

/// The platform calls behind the catalog.
package protocol MacNetworkInterfaceProbe: Sendable {
  associatedtype Handle: Sendable

  /// Every `getifaddrs` entry, in the order the system returns them.
  func addressRecords() throws(MacNetworkInterfaceCatalogError) -> [MacInterfaceAddressRecord]

  /// The interfaces the path monitor offers now. A name may repeat.
  func pathInterfaces() async -> [MacPathInterface<Handle>]
}

/// One catalog line: name, kind and state, never an address.
package struct MacNetworkInterfaceEntry: Equatable, Sendable, Encodable {
  package let name: String
  package let kind: MacNetworkInterfaceKind
  package let state: MacNetworkInterfaceState

  package init(name: String, kind: MacNetworkInterfaceKind, state: MacNetworkInterfaceState) {
    self.name = name
    self.kind = kind
    self.state = state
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
      if record.family == .ipv4 || record.family == .ipv6 { hasAddress.insert(record.name) }
    }

    let running = UInt32(IFF_UP | IFF_RUNNING)
    return flags.map { name, flags in
      let kind =
        kinds[name] ?? (flags & UInt32(IFF_LOOPBACK) != 0 ? .loopback : .unknown)
      let state: MacNetworkInterfaceState =
        flags & running != running ? .down : hasAddress.contains(name) ? .up : .noAddress
      return MacNetworkInterfaceEntry(name: name, kind: kind, state: state)
    }
    .sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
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
  /// Bumped only by an incompatible schema change; the launcher (M4-NETIF-008) checks it.
  package static let schemaVersion = 1

  private struct Document: Encodable {
    let schemaVersion: Int
    let interfaces: [MacNetworkInterfaceEntry]
  }

  /// `{"interfaces":[{"kind":…,"name":…,"state":…}],"schemaVersion":1}` with sorted keys,
  /// on one line, entries in catalog order.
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
        case AF_INET: .ipv4
        case AF_INET6: .ipv6
        default: .other
        }
      records.append(
        MacInterfaceAddressRecord(
          name: String(cString: rawName), flags: entry.pointee.ifa_flags, family: family))
    }
    return records
  }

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

  /// Waits for the monitor's first update, which `NWPathMonitor` delivers after `start`.
  private static func firstAvailableInterfaces(requiredType: NWInterface.InterfaceType) async
    -> [NWInterface]
  {
    let monitor = NWPathMonitor(requiredInterfaceType: requiredType)
    let queue = DispatchQueue(label: "MacPlatform.MacNetworkInterfaceCatalog")
    return await withCheckedContinuation { continuation in
      // The handler runs on `queue` only, so `resumed` needs no lock.
      nonisolated(unsafe) var resumed = false
      monitor.pathUpdateHandler = { path in
        guard !resumed else { return }
        resumed = true
        monitor.cancel()
        continuation.resume(returning: path.availableInterfaces)
      }
      monitor.start(queue: queue)
    }
  }
}
