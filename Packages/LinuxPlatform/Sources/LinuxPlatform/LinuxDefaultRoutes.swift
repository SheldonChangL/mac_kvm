import Foundation

// M4-NETIF-014: which interfaces carry a default route, so the settings dialog can tell the
// network with a router from a direct cable ("link only"). Read from `/proc/net/route` and
// `/proc/net/ipv6_route`, which need no `AF_NETLINK` (ADR M4-NETIF-001, decision 9). Only the
// destination, prefix, flags and interface columns are read; the gateway and next-hop columns
// are never parsed, kept or returned. Nothing here logs.

/// Reads the kernel's routing tables for default routes.
package enum LinuxDefaultRoutes {
  package static let ipv4Table = "/proc/net/route"
  package static let ipv6Table = "/proc/net/ipv6_route"

  private static let routeUp: UInt32 = 0x0001  // RTF_UP
  private static let routeReject: UInt32 = 0x0200  // RTF_REJECT

  /// The live tables.
  package static func live() -> Set<String>? {
    interfaces(ipv4Table: ipv4Table, ipv6Table: ipv6Table)
  }

  /// The names with an IPv4 or IPv6 default route that is up and not a reject route, or `nil`
  /// when neither table can be read (unknown, which is not the same as "none").
  package static func interfaces(ipv4Table: String, ipv6Table: String) -> Set<String>? {
    let ipv4 = lines(ipv4Table)
    let ipv6 = lines(ipv6Table)
    guard ipv4 != nil || ipv6 != nil else { return nil }
    var names = Set<String>()
    for fields in ipv4 ?? [] {
      // Iface Destination Gateway Flags RefCnt Use Metric Mask ...
      guard fields.count >= 8, fields[0] != "lo", fields[1] == "00000000", fields[7] == "00000000",
        let flags = UInt32(fields[3], radix: 16), flags & routeUp != 0,
        flags & routeReject == 0
      else { continue }
      names.insert(String(fields[0]))
    }
    let zero = String(repeating: "0", count: 32)
    for fields in ipv6 ?? [] {
      // destination prefix source source-prefix next-hop metric refcnt use flags iface
      guard fields.count == 10, fields[0] == zero, fields[1] == "00", fields[9] != "lo",
        let flags = UInt32(fields[8], radix: 16), flags & routeUp != 0,
        flags & routeReject == 0
      else { continue }
      names.insert(String(fields[9]))
    }
    return names
  }

  private static func lines(_ path: String) -> [[Substring]]? {
    guard let data = FileManager.default.contents(atPath: path) else { return nil }
    return String(decoding: data, as: UTF8.self).split(separator: "\n").map {
      $0.split(whereSeparator: { $0 == " " || $0 == "\t" })
    }
  }
}
