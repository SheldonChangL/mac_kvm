import Foundation
import Glibc
import LinuxPlatform
import Testing

// M4-NETIF-005: the Linux interface catalog without netlink. The live catalog lists the
// container's `lo` and `eth0`; a fake sysfs tree pins the kind rules, the order and the name
// filter. The real name rule (KVMCore's `InterfaceName`) is applied by the app and tested in
// Tests/Integration/LinuxClientRuntimeTests.swift; this package does not depend on KVMCore.

/// A stand-in for the app's rule in this package's tests: ASCII letters and digits only.
private let alphanumericOnly: @Sendable (String) -> Bool = { name in
  !name.isEmpty
    && name.utf8.allSatisfy { byte in
      (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
        || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }
}

/// A fake `/sys/class/net`, removed when the test ends.
private final class FakeSysfs {
  let root: String

  init() {
    root =
      FileManager.default.temporaryDirectory
      .appendingPathComponent("mackvm-sysfs-\(UUID().uuidString)").path
    precondition(mkdir(root, 0o700) == 0)
  }

  deinit {
    try? FileManager.default.removeItem(atPath: root)
    try? FileManager.default.removeItem(atPath: root + "-dev")
  }

  func add(_ name: String, type: Int?, wireless: Bool = false, phy80211: Bool = false) {
    let path = root + "/" + name
    precondition(mkdir(path, 0o700) == 0)
    fill(path, type: type, wireless: wireless, phy80211: phy80211)
  }

  /// A link `name` to a device directory below `devices/virtual/net/`, as sysfs has for
  /// bridges, veth and tunnels.
  func addVirtual(_ name: String, type: Int?) {
    // Outside the listed directory, so only the link appears as an entry.
    let devices = root + "-dev/devices"
    let device = devices + "/virtual/net/" + name
    for path in [root + "-dev", devices, devices + "/virtual", devices + "/virtual/net"] {
      _ = mkdir(path, 0o700)
    }
    precondition(mkdir(device, 0o700) == 0)
    fill(device, type: type, wireless: false, phy80211: false)
    precondition(symlink(device, root + "/" + name) == 0)
  }

  private func fill(_ path: String, type: Int?, wireless: Bool, phy80211: Bool) {
    if let type {
      precondition(
        FileManager.default.createFile(atPath: path + "/type", contents: Data("\(type)\n".utf8)))
    }
    if wireless { precondition(mkdir(path + "/wireless", 0o700) == 0) }
    if phy80211 { precondition(mkdir(path + "/phy80211", 0o700) == 0) }
  }
}

@Suite("M4-NETIF-005 Linux interface catalog", .serialized)
struct LinuxNetworkInterfaceCatalogTests {
  @Test("the live catalog lists lo as an up loopback and eth0, sorted, with no addresses")
  func liveCatalog() throws {
    let catalog = LinuxNetworkInterfaceCatalog(isValidName: { _ in true })
    let interfaces = try #require(catalog.interfaces())
    let names = interfaces.map(\.name)
    #expect(names.contains("lo"))
    #expect(names.contains("eth0"))
    #expect(names == names.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) })
    let loopback = try #require(interfaces.first { $0.name == "lo" })
    #expect(loopback.kind == .loopback)
    #expect(loopback.state == .up)
    #expect(catalog.kind(forListed: "lo") == .loopback)
    #expect(catalog.kind(forListed: "missing0") == nil)
    #expect(LinuxNetworkInterfaceCatalog.liveFlags("lo").map { $0 & 0x1 } == 0x1)
    #expect(LinuxNetworkInterfaceCatalog.liveFlags("missing0") == nil)
  }

  /// Loopback by type 772, wifi by `wireless` or `phy80211`, virtual below
  /// `devices/virtual`, wiredEthernet by type 1, else other.
  @Test("kinds: loopback, wifi, virtual, wiredEthernet, other")
  func kinds() throws {
    let sysfs = FakeSysfs()
    sysfs.add("lo", type: 772)
    sysfs.add("wlan0", type: 1, wireless: true)
    sysfs.add("wlan1", type: 1, phy80211: true)
    sysfs.add("eth1", type: 1)
    sysfs.add("tun0", type: 65534)
    sysfs.add("odd0", type: nil)
    sysfs.addVirtual("veth0", type: 1)
    sysfs.addVirtual("br0", type: 1)
    let catalog = LinuxNetworkInterfaceCatalog(
      root: sysfs.root, isValidName: alphanumericOnly, index: { _ in 7 }, flags: { _ in 0x41 },
      hasAddress: { _ in true })
    let interfaces = try #require(catalog.interfaces())
    #expect(
      interfaces == [
        LinuxNetworkInterface(name: "br0", kind: .virtual, state: .up),
        LinuxNetworkInterface(name: "eth1", kind: .wiredEthernet, state: .up),
        LinuxNetworkInterface(name: "lo", kind: .loopback, state: .up),
        LinuxNetworkInterface(name: "odd0", kind: .other, state: .up),
        LinuxNetworkInterface(name: "tun0", kind: .other, state: .up),
        LinuxNetworkInterface(name: "veth0", kind: .virtual, state: .up),
        LinuxNetworkInterface(name: "wlan0", kind: .wifi, state: .up),
        LinuxNetworkInterface(name: "wlan1", kind: .wifi, state: .up),
      ])
    #expect(LinuxNetworkInterfaceKind.wiredEthernet.rawValue == "wiredEthernet")
  }

  @Test("state: up needs IFF_UP, IFF_RUNNING and an address; else noAddress, down or unknown")
  func states() throws {
    let sysfs = FakeSysfs()
    sysfs.add("a0", type: 1)
    sysfs.add("b0", type: 1)
    sysfs.add("c0", type: 1)
    sysfs.add("d0", type: 1)
    sysfs.add("e0", type: 1)
    let flags: @Sendable (String) -> Int32? = { name in
      switch name {
      case "a0": 0x41
      case "b0": 0x1
      case "c0": 0x40
      case "e0": 0x41
      default: nil
      }
    }
    let catalog = LinuxNetworkInterfaceCatalog(
      root: sysfs.root, isValidName: alphanumericOnly, index: { _ in 1 }, flags: flags,
      hasAddress: { $0 != "e0" })
    #expect(catalog.interfaces()?.map(\.state) == [.up, .down, .down, .unknown, .noAddress])
  }

  @Test("IPv6: only a non-link-local, non-tentative, non-DAD-failed address counts")
  func ipv6Table() throws {
    let table =
      FileManager.default.temporaryDirectory
      .appendingPathComponent("mackvm-inet6-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: table) }
    // Columns: address, index, prefix, scope, flags (hex), name. 0x80 is IFA_F_PERMANENT,
    // 0x40 IFA_F_TENTATIVE, 0x08 IFA_F_DADFAILED, 0x20 IFA_F_DEPRECATED.
    let content = """
      fe800000000000000000000000000001 00000002 40 20 80     eth0
      20010db8000000000000000000000001 00000003 40 00 80     eth1
      fe800000000000000000000000000002 00000003 40 20 80     eth1
      00000000000000000000000000000001 00000001 80 10 80       lo
      20010db8000000000000000000000002 00000004 40 00 40     ten0
      fe800000000000000000000000000003 00000004 40 20 80     ten0
      20010db8000000000000000000000003 00000005 40 00 08     dad0
      20010db8000000000000000000000004 00000006 40 00 c8     both0
      20010db8000000000000000000000005 00000007 40 00 20     dep0
      fe800000000000000000000000000004 00000008 40 00 80     ll0

      """
    precondition(FileManager.default.createFile(atPath: table, contents: Data(content.utf8)))
    func usable(_ name: String, _ path: String = table) -> Bool {
      LinuxNetworkInterfaceCatalog.hasUsableIPv6Address(name, table: path)
    }
    #expect(!usable("eth0"))
    #expect(usable("eth1"))
    #expect(usable("lo"))
    #expect(!usable("eth"))
    #expect(!usable("lo", table + "x"))
    // Review R2: a tentative or DAD-failed address is not usable; deprecated still is.
    #expect(!usable("ten0"))
    #expect(!usable("dad0"))
    #expect(!usable("both0"))
    #expect(usable("dep0"))
    // fe80::/10 is link-local even when the scope column says otherwise.
    #expect(!usable("ll0"))
    // A tentative-only IPv6 interface without IPv4 is noAddress.
    #expect(!LinuxNetworkInterfaceCatalog.hasAddress("ten0", ipv4: [], ipv6Table: table))
    #expect(LinuxNetworkInterfaceCatalog.hasAddress("eth1", ipv4: [], ipv6Table: table))
  }

  @Test("IPv4: 169.254/16 alone is noAddress; its neighbours and a routable alias count")
  func ipv4LinkLocal() throws {
    func ip(_ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32) -> UInt32 {
      a << 24 | b << 16 | c << 8 | d
    }
    let none = "/nonexistent-\(UUID().uuidString)"
    func has(_ name: String, _ entries: [(name: String, address: UInt32)]) -> Bool {
      LinuxNetworkInterfaceCatalog.hasAddress(name, ipv4: entries, ipv6Table: none)
    }
    #expect(!has("eth0", [("eth0", ip(169, 254, 0, 1))]))
    #expect(!has("eth0", [("eth0", ip(169, 254, 255, 254)), ("eth0:1", ip(169, 254, 7, 7))]))
    #expect(has("eth0", [("eth0", ip(169, 254, 0, 1)), ("eth0", ip(192, 168, 1, 5))]))
    #expect(has("eth0", [("eth0", ip(169, 254, 0, 1)), ("eth0:1", ip(10, 0, 0, 2))]))
    #expect(has("eth0", [("eth0", ip(169, 253, 255, 255))]))
    #expect(has("eth0", [("eth0", ip(169, 255, 0, 0))]))
    #expect(has("eth0", [("eth0", ip(168, 254, 0, 1))]))
    #expect(!has("eth0", [("eth01", ip(10, 0, 0, 1)), ("eth1", ip(10, 0, 0, 1))]))
    #expect(!has("eth0", []))
    #expect(LinuxNetworkInterfaceCatalog.isRoutableIPv4(ip(127, 0, 0, 1)))
    #expect(!LinuxNetworkInterfaceCatalog.isRoutableIPv4(ip(169, 254, 0, 0)))

    // The catalog maps it to the state: up with flags and only 169.254 is noAddress.
    let sysfs = FakeSysfs()
    sysfs.add("ll0", type: 1)
    sysfs.add("mix0", type: 1)
    let addresses: [(name: String, address: UInt32)] = [
      ("ll0", ip(169, 254, 1, 1)), ("mix0", ip(169, 254, 1, 2)), ("mix0", ip(192, 0, 2, 1)),
    ]
    let catalog = LinuxNetworkInterfaceCatalog(
      root: sysfs.root, isValidName: alphanumericOnly, index: { _ in 1 }, flags: { _ in 0x41 },
      hasAddress: { LinuxNetworkInterfaceCatalog.hasAddress($0, ipv4: addresses, ipv6Table: none) })
    #expect(catalog.interfaces()?.map(\.state) == [.noAddress, .up])
  }

  @Test("live: lo has 127.0.0.1 through SIOCGIFCONF; an absent interface has nothing")
  func liveAddresses() {
    let loopback: UInt32 = 0x7F00_0001
    #expect(
      LinuxNetworkInterfaceCatalog.liveIPv4Addresses().contains {
        $0.name == "lo" && $0.address == loopback
      })
    #expect(LinuxNetworkInterfaceCatalog.liveHasAddress("lo"))
    #expect(!LinuxNetworkInterfaceCatalog.liveHasAddress("missing0"))
  }

  @Test("names the rule rejects are never looked up or listed; vanished names are dropped")
  func filtered() throws {
    let sysfs = FakeSysfs()
    for name in ["eth0", "-x", "a b", "Upper", "gone0", "x.y", "a\nb"] {
      sysfs.add(name, type: 1)
    }
    let looked = LookupRecorder()
    let catalog = LinuxNetworkInterfaceCatalog(
      root: sysfs.root, isValidName: alphanumericOnly,
      index: { name in
        looked.append(name)
        return name == "gone0" ? 0 : 3
      },
      flags: { _ in 0x41 }, hasAddress: { _ in true })
    #expect(catalog.interfaces()?.map(\.name) == ["eth0"])
    #expect(looked.names.sorted() == ["eth0", "gone0"])
  }

  @Test("an unreadable directory is nil, not an empty list")
  func unreadableRoot() {
    let catalog = LinuxNetworkInterfaceCatalog(
      root: "/nonexistent-\(UUID().uuidString)", isValidName: { _ in true })
    #expect(catalog.interfaces() == nil)
  }

  @Test("an empty directory is an empty list")
  func emptyRoot() {
    let sysfs = FakeSysfs()
    let catalog = LinuxNetworkInterfaceCatalog(root: sysfs.root, isValidName: { _ in true })
    #expect(catalog.interfaces() == [])
  }
}

private final class LookupRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var recorded: [String] = []
  func append(_ name: String) { lock.withLock { recorded.append(name) } }
  var names: [String] { lock.withLock { recorded } }
}
