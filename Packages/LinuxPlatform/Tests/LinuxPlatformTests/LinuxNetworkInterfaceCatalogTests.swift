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
  }

  func add(_ name: String, type: Int?, wireless: Bool = false) {
    let path = root + "/" + name
    precondition(mkdir(path, 0o700) == 0)
    if let type {
      precondition(
        FileManager.default.createFile(atPath: path + "/type", contents: Data("\(type)\n".utf8)))
    }
    if wireless { precondition(mkdir(path + "/wireless", 0o700) == 0) }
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

  @Test("kinds: loopback by type 772, wifi by a wireless entry, ethernet by type 1, else other")
  func kinds() throws {
    let sysfs = FakeSysfs()
    sysfs.add("lo", type: 772)
    sysfs.add("wlan0", type: 1, wireless: true)
    sysfs.add("eth1", type: 1)
    sysfs.add("tun0", type: 65534)
    sysfs.add("odd0", type: nil)
    let catalog = LinuxNetworkInterfaceCatalog(
      root: sysfs.root, isValidName: alphanumericOnly, index: { _ in 7 }, flags: { _ in 0x41 })
    let interfaces = try #require(catalog.interfaces())
    #expect(
      interfaces == [
        LinuxNetworkInterface(name: "eth1", kind: .ethernet, state: .up),
        LinuxNetworkInterface(name: "lo", kind: .loopback, state: .up),
        LinuxNetworkInterface(name: "odd0", kind: .other, state: .up),
        LinuxNetworkInterface(name: "tun0", kind: .other, state: .up),
        LinuxNetworkInterface(name: "wlan0", kind: .wifi, state: .up),
      ])
  }

  @Test("state: up needs IFF_UP and IFF_RUNNING; a failed ioctl is unknown")
  func states() throws {
    let sysfs = FakeSysfs()
    sysfs.add("a0", type: 1)
    sysfs.add("b0", type: 1)
    sysfs.add("c0", type: 1)
    sysfs.add("d0", type: 1)
    let flags: @Sendable (String) -> Int32? = { name in
      switch name {
      case "a0": 0x41
      case "b0": 0x1
      case "c0": 0x40
      default: nil
      }
    }
    let catalog = LinuxNetworkInterfaceCatalog(
      root: sysfs.root, isValidName: alphanumericOnly, index: { _ in 1 }, flags: flags)
    #expect(catalog.interfaces()?.map(\.state) == [.up, .down, .down, .unknown])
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
      flags: { _ in 0x41 })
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
