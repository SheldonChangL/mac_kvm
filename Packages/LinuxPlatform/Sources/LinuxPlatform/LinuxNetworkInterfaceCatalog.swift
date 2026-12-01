import Foundation
import Glibc

// M4-NETIF-005: the Linux client's interface catalog (docs/adr/M4-NETIF-001-interface-selection.md).
//
// - No `AF_NETLINK`: the client's systemd unit restricts address families to
//   `AF_UNIX AF_INET AF_INET6`, and glibc's `getifaddrs` and `if_nameindex` need a netlink
//   socket. Names come from the `/sys/class/net` directory, the index from `if_nametoindex`
//   and the state from the `SIOCGIFFLAGS` ioctl on an `AF_INET` socket, which all work inside
//   the unit.
// - A name is listed only when the caller's name rule accepts it (the app passes KVMCore's
//   `InterfaceName.isValid`, which also rejects `auto`); anything else is dropped, never
//   repaired. This package does not depend on KVMCore, so the rule is injected, not copied.
// - Output: name, kind and state only, sorted by name bytes. No index, no address. Whether
//   an interface has an address is read (IPv4 through `SIOCGIFCONF`, IPv6 from
//   `/proc/net/if_inet6`) only to tell `up` from `noAddress`; the address itself never leaves
//   this file.
// - Nothing here logs.

/// What kind of link an interface is, from sysfs. The settings file stores one of these raw
/// values; a value this build does not know is read as no kind. `wifi`, `wiredEthernet`,
/// `loopback` and `other` match the Mac catalog (M4-NETIF-003); `virtual` is Linux-only.
package enum LinuxNetworkInterfaceKind: String, CaseIterable, Equatable, Sendable {
  /// `type` is `ARPHRD_LOOPBACK` (772).
  case loopback
  /// A `wireless` or `phy80211` entry exists.
  case wifi
  /// The device lives below `/sys/devices/virtual` (bridges, veth, tunnels, …).
  case virtual
  /// `type` is `ARPHRD_ETHER` (1) on a physical device. The Mac catalog's raw value.
  case wiredEthernet
  /// Anything else.
  case other
}

/// Whether an interface is usable, from `SIOCGIFFLAGS` and its addresses. `up`, `noAddress`
/// and `down` match the Mac catalog (M4-NETIF-003); `unknown` is Linux-only.
package enum LinuxNetworkInterfaceState: String, Equatable, Sendable {
  /// `IFF_UP` and `IFF_RUNNING`, with a usable address (see `hasAddress`).
  case up
  /// `IFF_UP` and `IFF_RUNNING`, but no address, or only link-local, tentative or DAD-failed ones.
  case noAddress
  /// Either flag is clear.
  case down
  /// The ioctl failed (for example, the interface vanished while listing).
  case unknown
}

/// One catalog entry: a name that passed the name rule, its kind and its state.
package struct LinuxNetworkInterface: Equatable, Sendable {
  package let name: String
  package let kind: LinuxNetworkInterfaceKind
  package let state: LinuxNetworkInterfaceState

  package init(name: String, kind: LinuxNetworkInterfaceKind, state: LinuxNetworkInterfaceState) {
    self.name = name
    self.kind = kind
    self.state = state
  }
}

/// Lists the local network interfaces without netlink.
package struct LinuxNetworkInterfaceCatalog: Sendable {
  /// The kernel's directory of network interfaces.
  package static let systemRoot = "/sys/class/net"

  private static let loopbackType = 772  // ARPHRD_LOOPBACK
  private static let etherType = 1  // ARPHRD_ETHER
  private static let flagUp: Int32 = 0x1  // IFF_UP
  private static let flagRunning: Int32 = 0x40  // IFF_RUNNING

  private let root: String
  private let isValidName: @Sendable (String) -> Bool
  private let index: @Sendable (String) -> UInt32
  private let flags: @Sendable (String) -> Int32?
  private let hasAddress: @Sendable (String) -> Bool

  /// `isValidName` is the caller's name rule; a name it rejects is never looked up or listed.
  /// `root`, `index`, `flags` and `hasAddress` replace sysfs, `if_nametoindex`,
  /// `SIOCGIFFLAGS` and the address check in tests.
  package init(
    root: String = systemRoot,
    isValidName: @escaping @Sendable (String) -> Bool,
    index: @escaping @Sendable (String) -> UInt32 = { if_nametoindex($0) },
    flags: @escaping @Sendable (String) -> Int32? = { LinuxNetworkInterfaceCatalog.liveFlags($0) },
    hasAddress: @escaping @Sendable (String) -> Bool = {
      LinuxNetworkInterfaceCatalog.liveHasAddress($0)
    }
  ) {
    self.root = root
    self.isValidName = isValidName
    self.index = index
    self.flags = flags
    self.hasAddress = hasAddress
  }

  /// The interfaces sorted by name bytes, or `nil` when the directory cannot be read.
  /// A name that fails the rule, is not UTF-8, or has no index (it vanished) is dropped.
  package func interfaces() -> [LinuxNetworkInterface]? {
    guard let names = directoryNames() else { return nil }
    var seen = Set<String>()
    var result: [LinuxNetworkInterface] = []
    for name in names where isValidName(name) && !seen.contains(name) {
      seen.insert(name)
      guard index(name) > 0 else { continue }
      result.append(LinuxNetworkInterface(name: name, kind: kind(of: name), state: state(of: name)))
    }
    return result.sorted { Array($0.name.utf8).lexicographicallyPrecedes(Array($1.name.utf8)) }
  }

  /// The kind the catalog reports for `name` now, or `nil` when it is not listed.
  package func kind(forListed name: String) -> LinuxNetworkInterfaceKind? {
    interfaces()?.first { $0.name == name }?.kind
  }

  // MARK: sysfs

  private func directoryNames() -> [String]? {
    guard let stream = opendir(root) else { return nil }
    defer { closedir(stream) }
    var names: [String] = []
    while let entry = readdir(stream) {
      let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
        pointer.withMemoryRebound(
          to: CChar.self, capacity: MemoryLayout.size(ofValue: entry.pointee.d_name)
        ) { String(validatingCString: $0) }
      }
      guard let name, name != ".", name != ".." else { continue }
      names.append(name)
    }
    return names
  }

  private func kind(of name: String) -> LinuxNetworkInterfaceKind {
    let path = root + "/" + name
    let type = Self.readInteger(path + "/type")
    if type == Self.loopbackType { return .loopback }
    if Self.exists(path + "/wireless") || Self.exists(path + "/phy80211") { return .wifi }
    if let resolved = Self.resolvedPath(path), resolved.contains("/devices/virtual/") {
      return .virtual
    }
    if type == Self.etherType { return .wiredEthernet }
    return .other
  }

  private func state(of name: String) -> LinuxNetworkInterfaceState {
    guard let value = flags(name) else { return .unknown }
    let required = Self.flagUp | Self.flagRunning
    guard value & required == required else { return .down }
    return hasAddress(name) ? .up : .noAddress
  }

  private static func exists(_ path: String) -> Bool {
    var status = stat()
    return lstat(path, &status) == 0
  }

  private static func resolvedPath(_ path: String) -> String? {
    guard let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(validatingCString: resolved)
  }

  /// A small decimal sysfs attribute, or `nil`.
  private static func readInteger(_ path: String) -> Int? {
    let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else { return nil }
    defer { close(descriptor) }
    var buffer = [UInt8](repeating: 0, count: 32)
    let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
    guard count > 0 else { return nil }
    let text = String(decoding: buffer[0..<count], as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return Int(text)
  }

  // MARK: ioctl

  /// `SIOCGIFFLAGS` for `name` on an `AF_INET` datagram socket, or `nil`.
  package static func liveFlags(_ name: String) -> Int32? {
    let bytes = Array(name.utf8)
    var request = ifreq()
    guard bytes.count < MemoryLayout.size(ofValue: request.ifr_ifrn.ifrn_name) else { return nil }
    let socketDescriptor = socket(
      AF_INET, Int32(SOCK_DGRAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
    guard socketDescriptor >= 0 else { return nil }
    defer { close(socketDescriptor) }
    withUnsafeMutableBytes(of: &request.ifr_ifrn.ifrn_name) { buffer in
      buffer.initializeMemory(as: UInt8.self, repeating: 0)
      buffer.copyBytes(from: bytes)
    }
    guard ioctl(socketDescriptor, UInt(SIOCGIFFLAGS), &request) == 0 else { return nil }
    return Int32(truncatingIfNeeded: request.ifr_ifru.ifru_flags)
  }

  /// The live address check: `hasAddress(_:ipv4:ipv6Table:)` over `SIOCGIFCONF` and
  /// `/proc/net/if_inet6`. No netlink; addresses are not kept or returned to callers.
  package static func liveHasAddress(_ name: String) -> Bool {
    hasAddress(name, ipv4: liveIPv4Addresses(), ipv6Table: "/proc/net/if_inet6")
  }

  /// Whether `name` has a usable address, as the Mac catalog (M4-NETIF-003) decides: an IPv4
  /// address outside 169.254/16, or an IPv6 address that is not link-local (scope `20` or
  /// fe80::/10), not tentative (`IFA_F_TENTATIVE` 0x40) and not failed duplicate detection
  /// (`IFA_F_DADFAILED` 0x08). Deprecated addresses still count. Only link-local addresses
  /// means `noAddress`.
  package static func hasAddress(
    _ name: String, ipv4: [(name: String, address: UInt32)], ipv6Table: String
  ) -> Bool {
    hasRoutableIPv4Address(name, in: ipv4) || hasUsableIPv6Address(name, table: ipv6Table)
  }

  /// `address` in host byte order; 169.254/16 is link-local.
  package static func isRoutableIPv4(_ address: UInt32) -> Bool {
    address & 0xFFFF_0000 != 0xA9FE_0000
  }

  /// `entries` are `SIOCGIFCONF` results: a label such as `eth0:1` belongs to `eth0`.
  package static func hasRoutableIPv4Address(
    _ name: String, in entries: [(name: String, address: UInt32)]
  ) -> Bool {
    entries.contains { entry in
      (entry.name == name || entry.name.hasPrefix(name + ":")) && isRoutableIPv4(entry.address)
    }
  }

  private static let ipv6UnusableFlags: UInt32 = 0x40 | 0x08  // IFA_F_TENTATIVE | IFA_F_DADFAILED

  /// `table` has lines `address index prefix scope flags name`, all hex but the name.
  package static func hasUsableIPv6Address(_ name: String, table: String) -> Bool {
    guard let data = FileManager.default.contents(atPath: table) else { return false }
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
      let fields = line.split(separator: " ", omittingEmptySubsequences: true)
      guard fields.count == 6, fields[5] == name, fields[0].utf8.count == 32,
        let prefix = UInt16(fields[0].prefix(4), radix: 16),
        let flags = UInt32(fields[4], radix: 16)
      else { continue }
      let linkLocal = fields[3] == "20" || prefix & 0xFFC0 == 0xFE80
      if !linkLocal && flags & ipv6UnusableFlags == 0 { return true }
    }
    return false
  }

  /// Every IPv4 address and label from `SIOCGIFCONF` on an `AF_INET` socket, in host byte order.
  package static func liveIPv4Addresses() -> [(name: String, address: UInt32)] {
    let socketDescriptor = socket(
      AF_INET, Int32(SOCK_DGRAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
    guard socketDescriptor >= 0 else { return [] }
    defer { close(socketDescriptor) }
    var requests = [ifreq](repeating: ifreq(), count: 256)
    return requests.withUnsafeMutableBufferPointer { buffer in
      var configuration = ifconf()
      configuration.ifc_len = Int32(buffer.count * MemoryLayout<ifreq>.stride)
      configuration.ifc_ifcu.ifcu_req = buffer.baseAddress
      guard ioctl(socketDescriptor, UInt(SIOCGIFCONF), &configuration) == 0 else { return [] }
      let count = min(Int(configuration.ifc_len) / MemoryLayout<ifreq>.stride, buffer.count)
      var result: [(name: String, address: UInt32)] = []
      for position in 0..<count {
        var request = buffer[position]
        let name = withUnsafeBytes(of: &request.ifr_ifrn.ifrn_name) { raw in
          String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        let address = withUnsafeBytes(of: &request.ifr_ifru.ifru_addr) { raw -> UInt32? in
          guard raw.load(as: sockaddr.self).sa_family == sa_family_t(AF_INET) else { return nil }
          return UInt32(bigEndian: raw.load(as: sockaddr_in.self).sin_addr.s_addr)
        }
        if let address { result.append((name, address)) }
      }
      return result
    }
  }
}
