import Darwin
import Foundation
import KVMContracts
import Network
import Testing

@testable import MacPlatform

// M4-NETIF-004: the listener's interface scope, the port-in-use classification and the
// swap rules, on real sockets. The listener runs through its internal parameters seam with
// plain TCP, so no Keychain identity is needed; scope, state handling and classification
// are the production code. Every test uses its own port in 24811...24829 and never 24800.
// No address, name or index is printed; addresses stay inside the helpers.

// MARK: - Helpers

private let loopbackAddress = in_addr(s_addr: inet_addr("127.0.0.1"))

private func plainListener(port: UInt16, scope: MacTLSServerListenerScope)
  -> MacTLSServerListener
{
  MacTLSServerListener(port: port, scope: scope, protocolParameters: { .tcp })
}

/// The path interfaces the production catalog probe offers.
private func pathInterfaces() async -> [MacPathInterface<NWInterface>] {
  await MacSystemNetworkInterfaceProbe().pathInterfaces()
}

private func loopbackInterface() async throws -> NWInterface {
  try #require(await pathInterfaces().first { $0.kind == .loopback }?.handle)
}

/// The first IPv4 address outside 127/8 and 169.254/16 on `name`.
private func ipv4Address(of name: String) -> in_addr? {
  var head: UnsafeMutablePointer<ifaddrs>?
  guard getifaddrs(&head) == 0 else { return nil }
  defer { freeifaddrs(head) }
  var cursor = head
  while let entry = cursor {
    defer { cursor = entry.pointee.ifa_next }
    guard String(cString: entry.pointee.ifa_name) == name, let address = entry.pointee.ifa_addr,
      address.pointee.sa_family == AF_INET
    else { continue }
    let ipv4 = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
      $0.pointee.sin_addr
    }
    let first = UInt8(truncatingIfNeeded: ipv4.s_addr)
    let second = UInt8(truncatingIfNeeded: ipv4.s_addr >> 8)
    if first == 127 || (first == 169 && second == 254) { continue }
    return ipv4
  }
  return nil
}

/// A non-loopback interface the path monitor offers, with one of its IPv4 addresses.
private func routedPhysicalInterface() async throws -> (NWInterface, in_addr) {
  for interface in await pathInterfaces() where interface.kind != .loopback {
    if let address = ipv4Address(of: interface.name) { return (interface.handle, address) }
  }
  throw HelperFailure.noRoutedPhysicalInterface
}

private enum HelperFailure: Error {
  case noRoutedPhysicalInterface
  case timedOut
  case bindFailed
}

private enum ConnectOutcome: Equatable {
  case connected(Int32)
  case refused
  case failed(Int32)
  case timedOut
}

/// A non-blocking IPv4 TCP connect, bounded at two seconds.
private func tcpConnect(_ address: in_addr, port: UInt16) -> ConnectOutcome {
  let socketDescriptor = socket(AF_INET, SOCK_STREAM, 0)
  guard socketDescriptor >= 0 else { return .failed(errno) }
  _ = fcntl(socketDescriptor, F_SETFL, O_NONBLOCK)
  var socketAddress = sockaddr_in()
  socketAddress.sin_family = sa_family_t(AF_INET)
  socketAddress.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
  socketAddress.sin_port = port.bigEndian
  socketAddress.sin_addr = address
  let result = withUnsafePointer(to: &socketAddress) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      connect(socketDescriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
    }
  }
  var failure: Int32 = result == 0 ? 0 : errno
  if result != 0, failure == EINPROGRESS {
    var poller = pollfd(fd: socketDescriptor, events: Int16(POLLOUT), revents: 0)
    guard poll(&poller, 1, 2_000) == 1 else {
      close(socketDescriptor)
      return .timedOut
    }
    var length = socklen_t(MemoryLayout<Int32>.size)
    failure = 0
    getsockopt(socketDescriptor, SOL_SOCKET, SO_ERROR, &failure, &length)
  }
  guard failure == 0 else {
    close(socketDescriptor)
    return failure == ECONNREFUSED ? .refused : .failed(failure)
  }
  return .connected(socketDescriptor)
}

/// Binds (and optionally listens on) the IPv6 wildcard, dual-stack, with the given options.
/// Returns the descriptor or the `bind` errno.
private func bindWildcard(
  port: UInt16, reuseAddress: Bool = false, reusePort: Bool = false, listen doListen: Bool = true
) -> BindOutcome {
  let socketDescriptor = socket(AF_INET6, SOCK_STREAM, 0)
  guard socketDescriptor >= 0 else { return .failed(EIO) }
  var on: Int32 = 1
  var off: Int32 = 0
  let size = socklen_t(MemoryLayout<Int32>.size)
  if reuseAddress { setsockopt(socketDescriptor, SOL_SOCKET, SO_REUSEADDR, &on, size) }
  if reusePort { setsockopt(socketDescriptor, SOL_SOCKET, SO_REUSEPORT, &on, size) }
  setsockopt(socketDescriptor, IPPROTO_IPV6, IPV6_V6ONLY, &off, size)
  var socketAddress = sockaddr_in6()
  socketAddress.sin6_family = sa_family_t(AF_INET6)
  socketAddress.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
  socketAddress.sin6_port = port.bigEndian
  let result = withUnsafePointer(to: &socketAddress) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      bind(socketDescriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
    }
  }
  guard result == 0 else {
    let code = errno
    close(socketDescriptor)
    return .failed(code)
  }
  if doListen { _ = listen(socketDescriptor, 4) }
  return .bound(socketDescriptor)
}

private enum BindOutcome: Equatable {
  case bound(Int32)
  case failed(Int32)

  func get() throws -> Int32 {
    guard case .bound(let descriptor) = self else { throw HelperFailure.bindFailed }
    return descriptor
  }
}

/// The next accepted transport, or `timedOut` after five seconds.
private func nextConnection(of listener: MacTLSServerListener) async throws -> MacTLSTransport {
  try await withThrowingTaskGroup(of: MacTLSTransport?.self) { group in
    group.addTask {
      var iterator = listener.connections.makeAsyncIterator()
      return await iterator.next()
    }
    group.addTask {
      try await Task.sleep(for: .seconds(5))
      return nil
    }
    let first = try await group.next() ?? nil
    group.cancelAll()
    guard let first else { throw HelperFailure.timedOut }
    return first
  }
}

/// Writes `bytes` on a client socket and reads them back on the accepted transport.
private func roundTrip(client: Int32, server: MacTLSTransport, _ text: String) async throws
  -> String
{
  let bytes = Array(text.utf8)
  #expect(write(client, bytes, bytes.count) == bytes.count)
  var iterator = server.incomingBytes.makeAsyncIterator()
  let received = try await iterator.next() ?? Data()
  try await server.send(Data("ack:".utf8) + received)
  var poller = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
  _ = poll(&poller, 1, 5_000)
  var buffer = [UInt8](repeating: 0, count: 64)
  let count = read(client, &buffer, buffer.count)
  return count > 0 ? String(decoding: buffer[0..<count], as: UTF8.self) : ""
}

private func bindSucceeds(port: UInt16) -> Bool {
  switch bindWildcard(port: port, listen: false) {
  case .bound(let descriptor):
    close(descriptor)
    return true
  case .failed:
    return false
  }
}

// MARK: - Tests

@Suite("M4-NETIF-004 listener scope and port classification", .serialized, .timeLimit(.minutes(1)))
struct MacTLSServerListenerTests {
  @Test("the interface scope is Equatable and Sendable, and distinct from the other scopes")
  func scopeIsEquatableAndSendable() async throws {
    let loopback = try await loopbackInterface()
    let scope: any Sendable & Equatable = MacTLSServerListenerScope.interface(loopback)
    #expect(scope as? MacTLSServerListenerScope == .interface(loopback))
    #expect(MacTLSServerListenerScope.interface(loopback) != .anyInterface)
    #expect(MacTLSServerListenerScope.interface(loopback) != .loopback)
  }

  @Test("each scope sets only its own restriction and never peer-to-peer")
  func scopeParameters() async throws {
    let loopback = try await loopbackInterface()
    for scope in [MacTLSServerListenerScope.anyInterface, .loopback, .interface(loopback)] {
      let parameters = NWParameters.tcp
      MacTLSServerListener.applyScope(scope, to: parameters)
      #expect(parameters.includePeerToPeer == false)
      switch scope {
      case .anyInterface:
        #expect(parameters.requiredInterface == nil)
        #expect(parameters.requiredInterfaceType == .other)
      case .loopback:
        #expect(parameters.requiredInterface == nil)
        #expect(parameters.requiredInterfaceType == .loopback)
      case .interface(let interface):
        #expect(parameters.requiredInterface == interface)
        #expect(parameters.requiredInterfaceType == .other)
      }
      #expect(parameters.allowLocalEndpointReuse == false)
    }
  }

  @Test("only EADDRINUSE classifies as port in use")
  func classification() {
    #expect(MacTLSServerListener.failure(for: .posix(.EADDRINUSE)) == .addressInUse)
    for code in [POSIXErrorCode.ECONNABORTED, .ENETDOWN, .EADDRNOTAVAIL, .EACCES, .ENXIO] {
      #expect(MacTLSServerListener.failure(for: .posix(code)) == .other)
    }
    #expect(MacTLSServerListener.failure(for: .dns(0)) == .other)
    #expect(MacTLSServerListener.failure(for: .tls(errSecInternalError)) == .other)
  }

  @Test("RED: a port another socket holds fails as port in use, scoped or not")
  func portTakenFirstIsAddressInUse() async throws {
    let port: UInt16 = 24811
    let holder = try bindWildcard(port: port).get()
    defer { close(holder) }
    let loopback = try await loopbackInterface()
    for scope in [MacTLSServerListenerScope.anyInterface, .interface(loopback)] {
      let listener = plainListener(port: port, scope: scope)
      await #expect(throws: CoreError.self) { try await listener.start() }
      #expect(listener.failure == .addressInUse)
      await listener.stopped()
    }
  }

  @Test("RED: a port this server already listens on fails as port in use")
  func secondListenerOnSamePort() async throws {
    let port: UInt16 = 24812
    let first = plainListener(port: port, scope: .anyInterface)
    try await first.start()
    let second = plainListener(port: port, scope: .anyInterface)
    await #expect(throws: CoreError.self) { try await second.start() }
    #expect(second.failure == .addressInUse)
    #expect(first.failure == nil)
    first.stop()
    await first.stopped()
    await second.stopped()
  }

  @Test("another socket cannot bind the port while the listener runs, whatever its options")
  func noOtherBindWhileRunning() async throws {
    let port: UInt16 = 24813
    let listener = plainListener(port: port, scope: .anyInterface)
    try await listener.start()
    defer { listener.stop() }
    for (reuseAddress, reusePort) in [(false, false), (true, false), (false, true), (true, true)] {
      let result = bindWildcard(port: port, reuseAddress: reuseAddress, reusePort: reusePort)
      if case .bound(let descriptor) = result { close(descriptor) }
      #expect(result == .failed(EADDRINUSE))
    }
  }

  @Test("negative inbound: scoped to lo0, a connection through a physical interface is refused")
  func scopedToLoopbackRefusesPhysical() async throws {
    let port: UInt16 = 24814
    let loopback = try await loopbackInterface()
    let (_, physicalAddress) = try await routedPhysicalInterface()
    let listener = plainListener(port: port, scope: .interface(loopback))
    try await listener.start()
    defer { listener.stop() }

    #expect(tcpConnect(physicalAddress, port: port) == .refused)

    // Positive control on the same listener.
    guard case .connected(let client) = tcpConnect(loopbackAddress, port: port) else {
      Issue.record("the loopback connection did not connect")
      return
    }
    defer { close(client) }
    let server = try await nextConnection(of: listener)
    try await server.connect()
    #expect(try await roundTrip(client: client, server: server, "lo") == "ack:lo")
    await server.disconnect()
  }

  @Test("negative inbound: scoped to a physical interface, a loopback connection is refused")
  func scopedToPhysicalRefusesLoopback() async throws {
    let port: UInt16 = 24815
    let (physical, physicalAddress) = try await routedPhysicalInterface()
    let listener = plainListener(port: port, scope: .interface(physical))
    try await listener.start()
    defer { listener.stop() }

    #expect(tcpConnect(loopbackAddress, port: port) == .refused)

    guard case .connected(let client) = tcpConnect(physicalAddress, port: port) else {
      Issue.record("the physical-interface connection did not connect")
      return
    }
    defer { close(client) }
    let server = try await nextConnection(of: listener)
    try await server.connect()
    #expect(try await roundTrip(client: client, server: server, "en") == "ack:en")
    await server.disconnect()
  }

  @Test("stopped() returns only once the port is free again")
  func stoppedReleasesThePort() async throws {
    let port: UInt16 = 24816
    let listener = plainListener(port: port, scope: .anyInterface)
    try await listener.start()
    #expect(!bindSucceeds(port: port))
    listener.stop()
    await listener.stopped()
    #expect(bindSucceeds(port: port))
    #expect(listener.failure == nil)
    // Idempotent, and immediate for a listener that never started.
    listener.stop()
    await listener.stopped()
    await plainListener(port: port, scope: .anyInterface).stopped()
  }

  @Test("RED: a swap with a live accepted connection hits no EADDRINUSE and keeps it working")
  func swapWithLiveAcceptedConnection() async throws {
    let port: UInt16 = 24817
    let loopback = try await loopbackInterface()
    let scoped = plainListener(port: port, scope: .interface(loopback))
    try await scoped.start()
    guard case .connected(let client) = tcpConnect(loopbackAddress, port: port) else {
      Issue.record("the client did not connect")
      return
    }
    defer { close(client) }
    let live = try await nextConnection(of: scoped)
    try await live.connect()
    #expect(try await roundTrip(client: client, server: live, "one") == "ack:one")

    // To all interfaces and back, each time with the live accepted connection open.
    scoped.stop()
    await scoped.stopped()
    let fallback = plainListener(port: port, scope: .anyInterface)
    try await fallback.start()
    #expect(fallback.failure == nil)
    #expect(try await roundTrip(client: client, server: live, "two") == "ack:two")
    fallback.stop()
    await fallback.stopped()
    let restored = plainListener(port: port, scope: .interface(loopback))
    try await restored.start()
    #expect(restored.failure == nil)
    #expect(try await roundTrip(client: client, server: live, "three") == "ack:three")
    restored.stop()
    await restored.stopped()
    await live.disconnect()
  }

  @Test("RED: a swap right after a session the server closed hits no EADDRINUSE")
  func swapRightAfterSessionEnded() async throws {
    let port: UInt16 = 24818
    let loopback = try await loopbackInterface()
    let fallback = plainListener(port: port, scope: .anyInterface)
    try await fallback.start()
    guard case .connected(let client) = tcpConnect(loopbackAddress, port: port) else {
      Issue.record("the client did not connect")
      return
    }
    let session = try await nextConnection(of: fallback)
    try await session.connect()
    #expect(try await roundTrip(client: client, server: session, "bye") == "ack:bye")
    // The server closes first, so its side of the port enters TIME_WAIT.
    await session.disconnect()
    var poller = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
    _ = poll(&poller, 1, 5_000)
    close(client)

    fallback.stop()
    await fallback.stopped()
    let restored = plainListener(port: port, scope: .interface(loopback))
    try await restored.start()
    #expect(restored.failure == nil)
    restored.stop()
    await restored.stopped()
  }

  @Test("a stop by the owner is not a failure and finishes the connections")
  func ownerStopIsNotAFailure() async throws {
    let port: UInt16 = 24819
    let listener = plainListener(port: port, scope: .loopback)
    try await listener.start()
    listener.stop()
    var iterator = listener.connections.makeAsyncIterator()
    #expect(await iterator.next() == nil)
    #expect(listener.failure == nil)
    await listener.stopped()
  }
}
