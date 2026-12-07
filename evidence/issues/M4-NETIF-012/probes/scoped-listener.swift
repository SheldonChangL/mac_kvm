// #399 diagnostic 2: does a listener scoped to an NWInterface built from
// IPv4Address("<addr>%<name>") accept on that interface and refuse others?
// Prints booleans and names only.
import Darwin
import Foundation
import Network

let target = CommandLine.arguments[1]   // e.g. en8
let other = CommandLine.arguments[2]    // e.g. en0
let q = DispatchQueue(label: "l")

func ipv4(_ name: String) -> String? {
  var head: UnsafeMutablePointer<ifaddrs>?
  guard getifaddrs(&head) == 0 else { return nil }
  defer { freeifaddrs(head) }
  var c = head
  while let e = c {
    if String(cString: e.pointee.ifa_name) == name, let a = e.pointee.ifa_addr,
      Int32(a.pointee.sa_family) == AF_INET
    {
      var addr = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
      var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
      inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN))
      return String(cString: buf)
    }
    c = e.pointee.ifa_next
  }
  return nil
}

guard let tAddr = ipv4(target), let oAddr = ipv4(other) else { print("no addr"); exit(1) }
guard let iface = IPv4Address(tAddr + "%" + target)?.interface else { print("no iface"); exit(1) }
let iface2 = IPv4Address(tAddr + "%" + target)!.interface!
print("synth iface name=\(iface.name) type=\(iface.type) index=\(iface.index) equalAcrossBuilds=\(iface == iface2)")

let params = NWParameters.tcp
params.requiredInterface = iface
params.includePeerToPeer = false
let listener = try! NWListener(using: params, on: 0)
let ready = DispatchSemaphore(value: 0)
var accepted = 0
listener.stateUpdateHandler = { s in
  print("listener state=\(s)")
  if case .ready = s { ready.signal() }
  if case .failed = s { ready.signal() }
}
listener.newConnectionHandler = { c in
  accepted += 1
  c.start(queue: q)
}
listener.start(queue: q)
_ = ready.wait(timeout: .now() + 5)
guard let port = listener.port else { print("no port"); exit(1) }

func tryConnect(_ label: String, _ host: String) {
  // BSD socket connect so the result is unambiguous.
  let fd = socket(AF_INET, SOCK_STREAM, 0)
  var sa = sockaddr_in()
  sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
  sa.sin_family = sa_family_t(AF_INET)
  sa.sin_port = port.rawValue.bigEndian
  inet_pton(AF_INET, host, &sa.sin_addr)
  var tv = timeval(tv_sec: 3, tv_usec: 0)
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
  let r = withUnsafePointer(to: &sa) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
    }
  }
  let err = r == 0 ? 0 : errno
  close(fd)
  Thread.sleep(forTimeInterval: 0.3)
  print("connect[\(label)] ok=\(r == 0) errno=\(err) acceptedSoFar=\(accepted)")
}
tryConnect("target-address", tAddr)
tryConnect("other-interface-address", oAddr)
tryConnect("loopback", "127.0.0.1")
listener.cancel()
