import Foundation
import Glibc
import LinuxPlatform
import Testing

// M4-NETIF-007: per-attempt resolution of the chosen interface name inside the systemd unit
// (docs/adr/M4-NETIF-001-interface-selection.md, "Client semantics (Linux)"): `if_nametoindex`
// for the index, `SIOCGIFFLAGS` for up/down, and a `SO_BINDTOIFINDEX` probe on a fresh
// `AF_INET` socket that tells a kernel refusing the binding (`EPERM`, Linux before 5.7) apart.
// No netlink: the unit's address families stay `AF_UNIX AF_INET AF_INET6`.

private let up: Int32 = 0x1  // IFF_UP
private let running: Int32 = 0x40  // IFF_RUNNING

private func resolver(
  index: UInt32 = 7, flags: Int32? = 0x1 | 0x40, probe: Int32 = 0
) -> LinuxInterfaceResolver {
  LinuxInterfaceResolver(index: { _ in index }, flags: { _ in flags }, bindProbe: { _ in probe })
}

@Suite("M4-NETIF-007 Linux interface resolver", .serialized)
struct LinuxInterfaceResolverTests {
  @Test("live: lo resolves to its kernel index; a name the kernel lacks is missing")
  func liveLoopback() throws {
    let index = if_nametoindex("lo")
    try #require(index > 0)
    #expect(LinuxInterfaceResolver().resolve("lo") == .available(index: index))
    #expect(LinuxInterfaceResolver().resolve("mackvmnone0") == .missing)
  }

  @Test(
    "live: an up non-loopback interface resolves too",
    .enabled(if: if_nametoindex("eth0") > 0))
  func liveEthernet() {
    #expect(LinuxInterfaceResolver().resolve("eth0") == .available(index: if_nametoindex("eth0")))
  }

  @Test("live: the binding probe on lo is accepted (Linux 5.7 or later needs no capability)")
  func liveProbe() throws {
    let index = if_nametoindex("lo")
    try #require(index > 0)
    #expect(LinuxInterfaceResolver.liveBindProbe(index) == 0)
  }

  @Test("up and running with an index is available; any other flag state is missing")
  func flagMatrix() {
    #expect(resolver().resolve("eth0") == .available(index: 7))
    #expect(resolver(flags: up | running | 0x2).resolve("eth0") == .available(index: 7))
    #expect(resolver(flags: up).resolve("eth0") == .missing)
    #expect(resolver(flags: running).resolve("eth0") == .missing)
    #expect(resolver(flags: 0).resolve("eth0") == .missing)
    // The ioctl failed (the interface vanished between the two calls): missing.
    #expect(resolver(flags: nil).resolve("eth0") == .missing)
  }

  @Test("index 0 or above Int32.max is missing, never an unbound socket")
  func indexBounds() {
    #expect(resolver(index: 0).resolve("eth0") == .missing)
    #expect(resolver(index: UInt32(Int32.max) + 1).resolve("eth0") == .missing)
    #expect(
      resolver(index: UInt32(Int32.max)).resolve("eth0") == .available(index: UInt32(Int32.max)))
  }

  @Test("EPERM from the probe is binding-not-permitted; ENODEV is missing; others leave it")
  func probeMatrix() {
    #expect(resolver(probe: EPERM).resolve("eth0") == .bindingNotPermitted(index: 7))
    #expect(resolver(probe: ENODEV).resolve("eth0") == .missing)
    // Any other probe result is left to the transport, which fails closed on its own.
    #expect(resolver(probe: EINVAL).resolve("eth0") == .available(index: 7))
    #expect(resolver(probe: ENOPROTOOPT).resolve("eth0") == .available(index: 7))
  }

  @Test("the probe is skipped when the name or the flags already say missing")
  func probeOnlyWhenUp() {
    final class Count: @unchecked Sendable {
      var value = 0
    }
    let count = Count()
    let probing = LinuxInterfaceResolver(
      index: { _ in 3 }, flags: { _ in 0 },
      bindProbe: { _ in
        count.value += 1
        return 0
      })
    #expect(probing.resolve("eth0") == .missing)
    #expect(count.value == 0)
  }

  @Test("the probe receives the resolved index")
  func probeIndex() {
    final class Seen: @unchecked Sendable {
      var indexes: [UInt32] = []
    }
    let seen = Seen()
    let probing = LinuxInterfaceResolver(
      index: { _ in 11 }, flags: { _ in up | running },
      bindProbe: {
        seen.indexes.append($0)
        return 0
      })
    #expect(probing.resolve("eth1") == .available(index: 11))
    #expect(seen.indexes == [11])
  }
}
