// #399 diagnostic: what each source reports for one interface. Prints names, kinds, flags
// and booleans only; never an address.
import Darwin
import Foundation
import Network
import SystemConfiguration

let target = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "en8"
let q = DispatchQueue(label: "diag")

func monitor(_ label: String, _ m: NWPathMonitor) {
  let sem = DispatchSemaphore(value: 0)
  m.pathUpdateHandler = { p in
    let names = p.availableInterfaces.map { "\($0.name)(\($0.type))" }
    print("NWPathMonitor[\(label)] status=\(p.status) targetListed=\(p.availableInterfaces.contains { $0.name == target }) all=\(names)")
    sem.signal()
  }
  m.start(queue: q)
  _ = sem.wait(timeout: .now() + 3)
  m.cancel()
}

monitor("any", NWPathMonitor())
monitor("wiredEthernet", NWPathMonitor(requiredInterfaceType: .wiredEthernet))
monitor("other", NWPathMonitor(requiredInterfaceType: .other))

// getifaddrs: flags and families for target (no address values)
var head: UnsafeMutablePointer<ifaddrs>?
var ipv4: in_addr?
if getifaddrs(&head) == 0 {
  var c = head
  while let e = c {
    if String(cString: e.pointee.ifa_name) == target, let a = e.pointee.ifa_addr {
      let fam = Int32(a.pointee.sa_family)
      print("getifaddrs family=\(fam) flags=0x\(String(e.pointee.ifa_flags, radix: 16)) up=\(e.pointee.ifa_flags & UInt32(IFF_UP) != 0) running=\(e.pointee.ifa_flags & UInt32(IFF_RUNNING) != 0)")
      if fam == AF_INET {
        ipv4 = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
      }
    }
    c = e.pointee.ifa_next
  }
  freeifaddrs(head)
}
print("if_nametoindex=\(if_nametoindex(target))")

// SystemConfiguration
for i in SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? [] where (SCNetworkInterfaceGetBSDName(i) as String?) == target {
  print("SCNetworkInterface type=\(SCNetworkInterfaceGetInterfaceType(i) as String? ?? "nil") display=\(SCNetworkInterfaceGetLocalizedDisplayName(i) as String? ?? "nil")")
}
if let store = SCDynamicStoreCreate(nil, "diag" as CFString, nil, nil) {
  for key in ["State:/Network/Interface/\(target)/Link", "State:/Network/Interface/\(target)/IPv4"] {
    let v = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any]
    print("dynstore \(key) present=\(v != nil) keys=\(v.map { Array($0.keys).sorted() } ?? []) active=\(v?["Active"] ?? "n/a")")
  }
  let svcKeys = SCDynamicStoreCopyKeyList(store, "State:/Network/Service/[^/]+/IPv4" as CFString) as? [String] ?? []
  for k in svcKeys {
    if let v = SCDynamicStoreCopyValue(store, k as CFString) as? [String: Any], (v["InterfaceName"] as? String) == target {
      print("dynstore service IPv4 for target: keys=\(Array(v.keys).sorted()) router=\(v["Router"] != nil)")
    }
  }
}

// Ways to get an NWInterface for target
if let a = ipv4 {
  var b = a
  var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
  inet_ntop(AF_INET, &b, &buf, socklen_t(INET_ADDRSTRLEN))
  let s = String(cString: buf)
  print("IPv4Address(addr%if).interface=\(IPv4Address(s + "%" + target)?.interface?.name ?? "nil")")

  // NWConnection toward a peer on the same /24 (host .254 of the subnet), UDP, read path
  let parts = s.split(separator: ".")
  let peer = parts.dropLast().joined(separator: ".") + ".254"
  for (label, params) in [("udp", NWParameters.udp), ("tcp", NWParameters.tcp)] {
    let conn = NWConnection(host: NWEndpoint.Host(peer), port: 9, using: params)
    let sem = DispatchSemaphore(value: 0)
    conn.pathUpdateHandler = { p in
      print("NWConnection[\(label)->subnet peer] status=\(p.status) ifs=\(p.availableInterfaces.map { "\($0.name)(\($0.type))" })")
      sem.signal()
    }
    conn.start(queue: q)
    _ = sem.wait(timeout: .now() + 3)
    conn.cancel()
  }

  // NWConnection with requiredLocalEndpoint = target address
  let p = NWParameters.tcp
  p.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(s), port: 0)
  let conn = NWConnection(host: NWEndpoint.Host(peer), port: 9, using: p)
  let sem = DispatchSemaphore(value: 0)
  conn.pathUpdateHandler = { p in
    print("NWConnection[localEndpoint] status=\(p.status) ifs=\(p.availableInterfaces.map { "\($0.name)(\($0.type))" })")
    sem.signal()
  }
  conn.start(queue: q)
  _ = sem.wait(timeout: .now() + 3)
  conn.cancel()
}
