import Foundation
import Glibc
import LinuxPlatform
import Testing

// M4-NETIF-014: which interfaces carry a default route, from `/proc/net/route` and
// `/proc/net/ipv6_route` (no netlink). Fixture tables use zero or synthetic hex values only;
// the reader never looks at the gateway column.

private final class Tables {
  let directory: String

  init() {
    directory =
      FileManager.default.temporaryDirectory
      .appendingPathComponent("mackvm-routes-\(UUID().uuidString)").path
    precondition(mkdir(directory, 0o700) == 0)
  }

  deinit { try? FileManager.default.removeItem(atPath: directory) }

  func write(_ name: String, _ content: String) -> String {
    let path = directory + "/" + name
    precondition(FileManager.default.createFile(atPath: path, contents: Data(content.utf8)))
    return path
  }

  var missing: String { directory + "/missing" }
}

private let ipv4Header =
  "Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT\n"

private func ipv4Row(_ name: String, destination: String, flags: String, mask: String) -> String {
  "\(name)\t\(destination)\t00000000\t\(flags)\t0\t0\t100\t\(mask)\t0\t0\t0\n"
}

private let zero32 = String(repeating: "0", count: 32)

private func ipv6Row(_ name: String, destination: String = zero32, prefix: String, flags: String)
  -> String
{
  "\(destination) \(prefix) \(zero32) 00 \(zero32) 00000400 00000001 00000000 \(flags) \(name)\n"
}

@Suite("M4-NETIF-014 Linux default routes")
struct LinuxDefaultRoutesTests {
  @Test("an IPv4 default route marks its interface; a link-only route does not")
  func ipv4() {
    let tables = Tables()
    let ipv4 = tables.write(
      "route",
      ipv4Header
        + ipv4Row("wlp2s0", destination: "00000000", flags: "0003", mask: "00000000")
        + ipv4Row("enp3s0", destination: "000000AA", flags: "0001", mask: "000000FF")
        + ipv4Row("down0", destination: "00000000", flags: "0002", mask: "00000000")
        + ipv4Row("masked0", destination: "00000000", flags: "0001", mask: "000000FF")
        + "short\t00000000\n")

    #expect(LinuxDefaultRoutes.interfaces(ipv4Table: ipv4, ipv6Table: tables.missing) == ["wlp2s0"])
  }

  @Test("an IPv4 default route on lo does not count")
  func ipv4Loopback() {
    let tables = Tables()
    let ipv4 = tables.write(
      "route",
      ipv4Header
        + ipv4Row("lo", destination: "00000000", flags: "0001", mask: "00000000")
        + ipv4Row("enp3s0", destination: "00000000", flags: "0001", mask: "00000000"))

    #expect(LinuxDefaultRoutes.interfaces(ipv4Table: ipv4, ipv6Table: tables.missing) == ["enp3s0"])
  }

  @Test("an IPv6 default route counts; reject routes and lo do not")
  func ipv6() {
    let tables = Tables()
    let nonDefault = "000000000000000000000000000000AA"
    // Nine fields: the name column is missing.
    let short = String(ipv6Row("short0", prefix: "00", flags: "00000001").dropLast(8)) + "\n"
    let ipv6 = tables.write(
      "ipv6_route",
      ipv6Row("enp3s0", prefix: "00", flags: "00450003")
        + ipv6Row("lo", prefix: "00", flags: "00200200")
        + ipv6Row("rej0", prefix: "00", flags: "00000201")
        + ipv6Row("wlp2s0", destination: nonDefault, prefix: "40", flags: "00000001")
        + short
        + ipv6Row("nolink0", prefix: "00", flags: "00000000"))

    #expect(LinuxDefaultRoutes.interfaces(ipv4Table: tables.missing, ipv6Table: ipv6) == ["enp3s0"])
  }

  @Test("both tables are merged; unreadable tables mean unknown, not none")
  func mergeAndUnknown() {
    let tables = Tables()
    let wifi = ipv4Row("wlp2s0", destination: "00000000", flags: "0003", mask: "00000000")
    let ipv4 = tables.write("route", ipv4Header + wifi)
    let ipv6 = tables.write("ipv6_route", ipv6Row("enp3s0", prefix: "00", flags: "00000003"))
    let empty = tables.write("empty", "")

    let missing = tables.missing

    let merged = LinuxDefaultRoutes.interfaces(ipv4Table: ipv4, ipv6Table: ipv6)
    #expect(merged == ["wlp2s0", "enp3s0"])
    #expect(LinuxDefaultRoutes.interfaces(ipv4Table: empty, ipv6Table: missing) == [])
    #expect(LinuxDefaultRoutes.interfaces(ipv4Table: missing, ipv6Table: missing) == nil)
  }

  @Test("the live tables are readable without netlink")
  func live() {
    #expect(LinuxDefaultRoutes.live() != nil)
  }
}
