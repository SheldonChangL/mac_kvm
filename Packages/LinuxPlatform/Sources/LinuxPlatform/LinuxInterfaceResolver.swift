import Glibc

// M4-NETIF-007: the chosen interface, resolved again on every attempt
// (docs/adr/M4-NETIF-001-interface-selection.md, "Client semantics (Linux)").
//
// - Inside the systemd user unit, whose `RestrictAddressFamilies` is `AF_UNIX AF_INET AF_INET6`
//   (no `AF_NETLINK`, ADR decision 9): `if_nametoindex` for the index and the `SIOCGIFFLAGS`
//   ioctl on an `AF_INET` socket for up/down, and the catalog's address check (`SIOCGIFCONF` on
//   an `AF_INET` socket and `/proc/net/if_inet6`). None needs netlink; `getifaddrs` is never
//   used here.
// - Available is the catalog's `up` (owner decision O2 on PR #398): an index in `1...Int32.max`
//   (index 0 would unbind the socket and connect automatically), both `IFF_UP` and
//   `IFF_RUNNING`, and a usable address (an IPv4 address outside 169.254/16, or an IPv6 address
//   that is not link-local, tentative or DAD-failed). Anything else, including a failed ioctl,
//   is missing, so a link with no usable address connects automatically at once.
// - A binding probe: `SO_BINDTOIFINDEX` on a fresh, unconnected `AF_INET` socket that is closed
//   at once, so no packet is sent. `EPERM` means the kernel refuses the binding (Linux before
//   5.7 without `CAP_NET_RAW`); it is reported as `bindingNotPermitted` so the client can show a
//   distinct status instead of a silent fallback. `ENODEV` means the interface vanished:
//   missing. Any other result is left to the transport, which applies the option again to every
//   socket and fails closed itself.
// - Nothing here logs; the index never leaves this value and the transport request.

/// The run-time state of the chosen interface for one attempt.
package enum LinuxInterfaceResolution: Equatable, Sendable {
  /// Up and running; the transport binds to `index`.
  case available(index: UInt32)
  /// Up and running, but the kernel refused the binding probe with `EPERM`. The attempt still
  /// uses the interface (the transport then fails with `transport(.unavailable)`, a counted
  /// code), and the client shows that the choice cannot be applied.
  case bindingNotPermitted(index: UInt32)
  /// No such interface, index 0 or out of range, down, not running, its flags unreadable, or
  /// no usable address.
  case missing
}

/// Resolves a chosen interface name without netlink.
package struct LinuxInterfaceResolver: Sendable {
  private static let requiredFlags: Int32 = 0x1 | 0x40  // IFF_UP | IFF_RUNNING

  private let index: @Sendable (String) -> UInt32
  private let flags: @Sendable (String) -> Int32?
  private let hasAddress: @Sendable (String) -> Bool
  private let bindProbe: @Sendable (UInt32) -> Int32

  /// `index`, `flags`, `hasAddress` and `bindProbe` replace `if_nametoindex`, `SIOCGIFFLAGS`,
  /// the catalog's address check and the `SO_BINDTOIFINDEX` probe (which returns 0 or an
  /// errno) in tests.
  package init(
    index: @escaping @Sendable (String) -> UInt32 = { if_nametoindex($0) },
    flags: @escaping @Sendable (String) -> Int32? = { LinuxNetworkInterfaceCatalog.liveFlags($0) },
    hasAddress: @escaping @Sendable (String) -> Bool = {
      LinuxNetworkInterfaceCatalog.liveHasAddress($0)
    },
    bindProbe: @escaping @Sendable (UInt32) -> Int32 = { LinuxInterfaceResolver.liveBindProbe($0) }
  ) {
    self.index = index
    self.flags = flags
    self.hasAddress = hasAddress
    self.bindProbe = bindProbe
  }

  /// The state of `name` now. The caller has validated the name with KVMCore's rule.
  package func resolve(_ name: String) -> LinuxInterfaceResolution {
    let resolved = index(name)
    guard resolved > 0, resolved <= UInt32(Int32.max) else { return .missing }
    guard let value = flags(name), value & Self.requiredFlags == Self.requiredFlags else {
      return .missing
    }
    guard hasAddress(name) else { return .missing }
    switch bindProbe(resolved) {
    case EPERM: return .bindingNotPermitted(index: resolved)
    case ENODEV: return .missing
    default: return .available(index: resolved)
    }
  }

  /// Sets `SO_BINDTOIFINDEX` to `index` on a fresh `AF_INET` stream socket and closes it.
  /// Returns 0 when accepted, the errno otherwise, and 0 when no probe socket can be made (the
  /// transport then decides).
  package static func liveBindProbe(_ index: UInt32) -> Int32 {
    guard let value = Int32(exactly: index) else { return EINVAL }
    let descriptor = socket(
      AF_INET, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
    guard descriptor >= 0 else { return 0 }
    defer { close(descriptor) }
    var option = value
    let result = setsockopt(
      descriptor, SOL_SOCKET, LinuxTLSTransport.bindToInterfaceIndexOption, &option,
      socklen_t(MemoryLayout<Int32>.size))
    return result == 0 ? 0 : errno
  }
}
