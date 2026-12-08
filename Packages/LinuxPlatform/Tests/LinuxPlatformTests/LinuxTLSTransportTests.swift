#if os(Linux)
  import Crypto
  import Foundation
  import KVMContracts
  import LinuxPlatform
  import NIOCore
  import NIOPosix
  import NIOSSL
  import NIOTLS
  import Synchronization
  import Testing

  // M1-055-FOLLOWUP-001 tests. Each test runs an in-process NIOSSL server on 127.0.0.1 with an
  // ephemeral certificate that `openssl` creates in a temporary directory (a P-256 self-signed
  // certificate, or a P-256 leaf signed by an ephemeral CA, sent with its CA as a two-certificate
  // chain). No real host's certificate or fingerprint appears here. The optional loopback suite
  // runs only when `MACKVM_TLS_LOOPBACK_ENDPOINT` and `MACKVM_TLS_LOOPBACK_PIN` are set; it pins
  // a running Mac server identity whose fingerprint is passed at run time and never recorded.

  // MARK: - Ephemeral certificates

  struct TestIdentity {
    let chain: [NIOSSLCertificate]
    let key: NIOSSLPrivateKey

    /// SHA-256 of the leaf certificate's DER: the pin the transport must compute.
    var leafPin: Data {
      Data(SHA256.hash(data: try! chain[0].toDERBytes()))
    }

    /// SHA-256 over every presented certificate's DER, concatenated in order.
    var wholeChainDigest: Data {
      var hasher = SHA256()
      for certificate in chain { hasher.update(data: try! certificate.toDERBytes()) }
      return Data(hasher.finalize())
    }
  }

  enum Openssl {
    static func run(_ arguments: [String], in directory: URL) throws {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
      process.arguments = arguments
      process.currentDirectoryURL = directory
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      try process.run()
      process.waitUntilExit()
      guard process.terminationStatus == 0 else {
        throw CocoaError(.fileWriteUnknown)
      }
    }

    static func temporaryDirectory() throws -> URL {
      let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("m1-055-followup-001-\(UUID().uuidString)")
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      return directory
    }

    /// A P-256 self-signed certificate, the shape of the Mac server identity.
    static func selfSigned() throws -> TestIdentity {
      let directory = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: directory) }
      try run(
        [
          "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes",
          "-keyout", "key.pem", "-out", "cert.pem", "-days", "1", "-subj", "/CN=m1-055-test",
        ], in: directory)
      return try load(directory, certificates: ["cert.pem"])
    }

    /// A P-256 leaf signed by an ephemeral P-256 CA; the server presents `[leaf, ca]`.
    static func chained() throws -> TestIdentity {
      let directory = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: directory) }
      try run(
        [
          "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes",
          "-keyout", "ca.key", "-out", "ca.pem", "-days", "1", "-subj", "/CN=m1-055-test-ca",
        ], in: directory)
      try run(
        [
          "req", "-new", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes",
          "-keyout", "key.pem", "-out", "leaf.csr", "-subj", "/CN=m1-055-test-leaf",
        ], in: directory)
      try run(
        [
          "x509", "-req", "-in", "leaf.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
          "-CAcreateserial", "-out", "leaf.pem", "-days", "1",
        ], in: directory)
      return try load(directory, certificates: ["leaf.pem", "ca.pem"])
    }

    private static func load(_ directory: URL, certificates: [String]) throws -> TestIdentity {
      let chain = try certificates.flatMap {
        try NIOSSLCertificate.fromPEMFile(directory.appendingPathComponent($0).path)
      }
      let key = try NIOSSLPrivateKey(
        file: directory.appendingPathComponent("key.pem").path, format: .pem)
      return TestIdentity(chain: chain, key: key)
    }
  }

  // MARK: - In-process server

  /// What the in-process server does once a TLS session is up.
  enum ServerScript: Sendable {
    /// Echo every received byte back.
    case echo
    /// Write `count` records of `size` bytes, each flushed on its own, then stay open.
    case flood(count: Int, size: Int)
    /// Write the bytes, then close the connection.
    case sendThenClose(Data)
    /// Write one large buffer, which NIOSSL sends as several TLS records.
    case bulk(Int)
    /// Write `count` bytes of the pattern `index % 251` in one buffer, then stay open.
    case pattern(Int)
    /// Write bytes that are not a TLS record straight to the socket.
    case garbageAfterHandshake
  }

  /// Sits in front of the TLS handler, so its writes reach the socket unencrypted.
  final class RawInjector: ChannelOutboundHandler, @unchecked Sendable {
    typealias OutboundIn = ByteBuffer
    private var context: ChannelHandlerContext?
    func handlerAdded(context: ChannelHandlerContext) { self.context = context }
    func inject(_ bytes: [UInt8]) {
      guard let context else { return }
      context.writeAndFlush(NIOAny(context.channel.allocator.buffer(bytes: bytes)), promise: nil)
    }
  }

  final class ServerRecord: @unchecked Sendable {
    private let lock = NSLock()
    private var received = Data()
    private var accepted = 0
    private var closed = 0
    private var handshakes = 0

    func add(_ data: Data) { lock.withLock { received.append(data) } }
    func didAccept() { lock.withLock { accepted += 1 } }
    func didClose() { lock.withLock { closed += 1 } }
    func didHandshake() { lock.withLock { handshakes += 1 } }
    var bytes: Data { lock.withLock { received } }
    var acceptedCount: Int { lock.withLock { accepted } }
    var closedCount: Int { lock.withLock { closed } }
    var handshakeCount: Int { lock.withLock { handshakes } }
  }

  final class ServerHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    let script: ServerScript
    let record: ServerRecord
    let injector: RawInjector

    init(script: ServerScript, record: ServerRecord, injector: RawInjector) {
      self.script = script
      self.record = record
      self.injector = injector
    }

    func channelActive(context: ChannelHandlerContext) {
      record.didAccept()
      context.fireChannelActive()
    }

    func channelInactive(context: ChannelHandlerContext) {
      record.didClose()
      context.fireChannelInactive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
      if case .handshakeCompleted = event as? TLSUserEvent {
        record.didHandshake()
        switch script {
        case .echo:
          break
        case .flood(let count, let size):
          for _ in 0..<count {
            let buffer = context.channel.allocator.buffer(repeating: 0x5A, count: size)
            context.writeAndFlush(wrapOutboundOut(buffer), promise: nil)
          }
        case .sendThenClose(let data):
          let buffer = context.channel.allocator.buffer(bytes: data)
          context.writeAndFlush(wrapOutboundOut(buffer), promise: nil)
          context.close(promise: nil)
        case .bulk(let size):
          let buffer = context.channel.allocator.buffer(repeating: 0x33, count: size)
          context.writeAndFlush(wrapOutboundOut(buffer), promise: nil)
        case .pattern(let size):
          let buffer = context.channel.allocator.buffer(bytes: patternBytes(size))
          context.writeAndFlush(wrapOutboundOut(buffer), promise: nil)
        case .garbageAfterHandshake:
          injector.inject(Array(repeating: 0xEE, count: 64))
        }
      }
      context.fireUserInboundEventTriggered(event)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
      let buffer = unwrapInboundIn(data)
      record.add(Data(buffer.readableBytesView))
      if case .echo = script {
        context.writeAndFlush(wrapOutboundOut(buffer), promise: nil)
      }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
      context.close(promise: nil)
    }
  }

  /// Counts raw TCP connections and never speaks TLS: a peer that stalls the handshake, or
  /// (`closeOnAccept`) one that closes each connection as soon as it is accepted.
  final class SilentHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    let record: ServerRecord
    let closeOnAccept: Bool
    let resetOnAccept: Bool
    init(record: ServerRecord, closeOnAccept: Bool = false, resetOnAccept: Bool = false) {
      self.record = record
      self.closeOnAccept = closeOnAccept
      self.resetOnAccept = resetOnAccept
    }
    func channelActive(context: ChannelHandlerContext) {
      record.didAccept()
      if closeOnAccept { context.close(promise: nil) }
    }
    func channelInactive(context: ChannelHandlerContext) { record.didClose() }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
      let first = record.bytes.isEmpty
      record.add(Data(unwrapInboundIn(data).readableBytesView))
      // Reset only once the client's ClientHello arrived: the client has then seen its TCP
      // connect complete. A reset right at accept can beat NIO's own connect completion, and
      // NIO then reports a failed connect (a connect-phase code), which is correct but racy.
      if resetOnAccept, first, let provider = context.channel as? SocketOptionProvider {
        // SO_LINGER with a zero timeout: close sends RST instead of FIN.
        let channel = context.channel
        provider.setSoLinger(linger(l_onoff: 1, l_linger: 0)).whenComplete { _ in
          channel.close(promise: nil)
        }
      }
    }
  }

  struct TestServer {
    let channel: any Channel
    let record: ServerRecord
    var port: UInt16 { UInt16(channel.localAddress!.port!) }

    static func start(
      group: any EventLoopGroup,
      identity: TestIdentity?,
      script: ServerScript = .echo,
      maximumTLSVersion: TLSVersion? = nil,
      closeOnAccept: Bool = false,
      resetOnAccept: Bool = false
    ) async throws -> TestServer {
      let record = ServerRecord()
      var context: NIOSSLContext?
      if let identity {
        var configuration = TLSConfiguration.makeServerConfiguration(
          certificateChain: identity.chain.map { .certificate($0) },
          privateKey: .privateKey(identity.key))
        if let maximumTLSVersion {
          configuration.minimumTLSVersion = .tlsv1
          configuration.maximumTLSVersion = maximumTLSVersion
        }
        context = try NIOSSLContext(configuration: configuration)
      }
      let sslContext = context
      let channel = try await ServerBootstrap(group: group)
        .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
        .childChannelInitializer { channel in
          channel.eventLoop.makeCompletedFuture {
            if let sslContext {
              let injector = RawInjector()
              try channel.pipeline.syncOperations.addHandler(injector)
              try channel.pipeline.syncOperations.addHandler(
                NIOSSLServerHandler(context: sslContext))
              try channel.pipeline.syncOperations.addHandler(
                ServerHandler(script: script, record: record, injector: injector))
            } else {
              try channel.pipeline.syncOperations.addHandler(
                SilentHandler(
                  record: record, closeOnAccept: closeOnAccept, resetOnAccept: resetOnAccept))
            }
          }
        }
        .bind(host: "127.0.0.1", port: 0).get()
      return TestServer(channel: channel, record: record)
    }

    func stop() async { try? await channel.close() }
  }

  // MARK: - Helpers

  /// `count` bytes whose value is the index modulo 251, so a drop or reorder shows.
  func patternBytes(_ count: Int) -> [UInt8] {
    (0..<count).map { UInt8($0 % 251) }
  }

  /// Records every digest the transport hands to the evaluator and answers with `decision`.
  final class EvaluatorProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var digests: [Data] = []
    private let decide: @Sendable (Data) -> LinuxTLSTrustDecision

    init(_ decide: @escaping @Sendable (Data) -> LinuxTLSTrustDecision) { self.decide = decide }

    var seen: [Data] { lock.withLock { digests } }

    var evaluator: @Sendable (Data) -> LinuxTLSTrustDecision {
      { [self] digest in
        lock.withLock { digests.append(digest) }
        return decide(digest)
      }
    }
  }

  func makeTransport(
    port: UInt16,
    group: any EventLoopGroup,
    timeout: Duration = .seconds(5),
    evaluator: @escaping @Sendable (Data) -> LinuxTLSTrustDecision
  ) -> LinuxTLSTransport {
    LinuxTLSTransport(
      request: LinuxTLSConnectionRequest(host: "127.0.0.1", port: port, connectTimeout: timeout),
      group: group,
      trustEvaluator: evaluator)
  }

  func pinning(_ pin: Data) -> @Sendable (Data) -> LinuxTLSTrustDecision {
    { digest in
      guard digest.count == 32 else { return .reject(.trustRejected) }
      return digest == pin ? .accept : .reject(.identityChanged)
    }
  }

  func connectError(_ transport: LinuxTLSTransport) async -> CoreError? {
    do throws(CoreError) {
      try await transport.connect()
      return nil
    } catch {
      return error
    }
  }

  func waitUntil(_ condition: @Sendable () -> Bool) async {
    for _ in 0..<200 where !condition() {
      try? await Task.sleep(for: .milliseconds(25))
    }
  }

  /// Reads `count` bytes from the stream.
  func read(_ count: Int, from stream: AsyncThrowingStream<Data, any Error>) async throws -> Data {
    var collected = Data()
    for try await chunk in stream {
      collected.append(chunk)
      if collected.count >= count { break }
    }
    return collected
  }

  /// Reads up to `count` bytes from the transport, giving up after `limit`: a stalled stream returns
  /// what arrived so far instead of holding the test until its time limit. Giving up cancels the
  /// consumer, which ends the transport's lifecycle.
  func readBounded(
    _ count: Int,
    from transport: LinuxTLSTransport,
    within limit: Duration
  ) async -> Data {
    await withTaskGroup(of: Data?.self) { group in
      group.addTask {
        // Cancelling the consumer ends the loop with the bytes read so far.
        var collected = Data()
        do {
          for try await chunk in transport.incomingBytes {
            collected.append(chunk)
            if collected.count >= count { break }
          }
        } catch {}
        return collected
      }
      group.addTask {
        try? await Task.sleep(for: limit)
        return nil
      }
      var received = Data()
      while let result = await group.next() {
        group.cancelAll()
        if let data = result { received = data }
      }
      return received
    }
  }

  // MARK: - Suite

  @Suite("LinuxTLSTransport", .serialized, .timeLimit(.minutes(1)))
  struct LinuxTLSTransportTests {
    let group = MultiThreadedEventLoopGroup.singleton

    @Test("a matching pin connects and carries bytes both ways in order")
    func matchingPin() async throws {
      let identity = try Openssl.selfSigned()
      let server = try await TestServer.start(group: group, identity: identity)
      let probe = EvaluatorProbe(pinning(identity.leafPin))
      let transport = makeTransport(port: server.port, group: group, evaluator: probe.evaluator)

      try await transport.connect()
      #expect(await transport.isNoDelayEnabled())
      let message = Data((0..<4096).map { UInt8($0 % 251) })
      try await transport.send(message.prefix(1000))
      try await transport.send(Data())
      try await transport.send(message.dropFirst(1000))
      let echoed = try await read(message.count, from: transport.incomingBytes)
      #expect(echoed == message)
      #expect(server.record.bytes == message)
      #expect(probe.seen == [identity.leafPin])
      #expect(transport.presentedFingerprint == nil)
      await transport.disconnect()
      await server.stop()
    }

    @Test("the evaluator receives the SHA-256 of the leaf DER, not of the chain")
    func pinsTheLeaf() async throws {
      let identity = try Openssl.chained()
      #expect(identity.chain.count == 2)
      #expect(identity.leafPin != identity.wholeChainDigest)
      let server = try await TestServer.start(group: group, identity: identity)
      let probe = EvaluatorProbe(pinning(identity.leafPin))
      let transport = makeTransport(port: server.port, group: group, evaluator: probe.evaluator)

      try await transport.connect()
      #expect(probe.seen == [identity.leafPin])
      await transport.disconnect()
      await server.stop()
    }

    @Test("an unknown identity fails closed with identityUnknown and no application byte")
    func unknownIdentity() async throws {
      let identity = try Openssl.selfSigned()
      let server = try await TestServer.start(group: group, identity: identity)
      let probe = EvaluatorProbe { _ in .reject(.identityUnknown) }
      let transport = makeTransport(port: server.port, group: group, evaluator: probe.evaluator)

      let error = await connectError(transport)
      #expect(error?.code == .security(.identityUnknown))
      #expect(error?.retryDisposition == .userActionRequired)
      #expect(probe.seen.count == 1)
      #expect(transport.presentedFingerprint == identity.leafPin)
      #expect(server.record.handshakeCount == 0)
      #expect(server.record.bytes.isEmpty)
      await #expect(throws: CoreError.self) {
        for try await _ in transport.incomingBytes {}
      }
      do throws(CoreError) {
        try await transport.send(Data([1]))
        Issue.record("send after a rejected connect succeeded")
      } catch {
        #expect(error.code == .transport(.disconnected))
      }
      await waitUntil { server.record.closedCount == 1 }
      #expect(server.record.bytes.isEmpty)
      await server.stop()
    }

    @Test("a changed identity fails closed with identityChanged")
    func changedIdentity() async throws {
      let identity = try Openssl.selfSigned()
      let other = try Openssl.selfSigned()
      let server = try await TestServer.start(group: group, identity: identity)
      let probe = EvaluatorProbe(pinning(other.leafPin))
      let transport = makeTransport(port: server.port, group: group, evaluator: probe.evaluator)

      let error = await connectError(transport)
      #expect(error?.code == .security(.identityChanged))
      #expect(transport.presentedFingerprint == identity.leafPin)
      #expect(server.record.handshakeCount == 0)
      #expect(server.record.bytes.isEmpty)
      await server.stop()
    }

    @Test("a wrong digest length from the evaluator fails closed with trustRejected")
    func wrongDigestLength() async throws {
      let identity = try Openssl.selfSigned()
      let server = try await TestServer.start(group: group, identity: identity)
      // An evaluator that requires a 31-byte digest: the 32-byte digest is a wrong length for it.
      let probe = EvaluatorProbe { digest in
        digest.count == 31 ? .accept : .reject(.trustRejected)
      }
      let transport = makeTransport(port: server.port, group: group, evaluator: probe.evaluator)

      let error = await connectError(transport)
      #expect(error?.code == .security(.trustRejected))
      #expect(probe.seen.map(\.count) == [32])
      #expect(server.record.handshakeCount == 0)
      #expect(server.record.bytes.isEmpty)
      await server.stop()
    }

    @Test("a server limited to TLS 1.1 is refused and the evaluator is never asked")
    func tls11Refused() async throws {
      let identity = try Openssl.selfSigned()
      let server = try await TestServer.start(
        group: group, identity: identity, maximumTLSVersion: .tlsv11)
      let probe = EvaluatorProbe { _ in .accept }
      let transport = makeTransport(port: server.port, group: group, evaluator: probe.evaluator)

      let error = await connectError(transport)
      #expect(error?.code == .security(.trustRejected))
      #expect(probe.seen.isEmpty)
      #expect(server.record.handshakeCount == 0)
      await server.stop()
    }

    @Test("the end of the server's stream finishes the incoming bytes once, after the data")
    func endOfStream() async throws {
      let identity = try Openssl.selfSigned()
      let payload = Data("last words".utf8)
      let server = try await TestServer.start(
        group: group, identity: identity, script: .sendThenClose(payload))
      let transport = makeTransport(
        port: server.port, group: group, evaluator: pinning(identity.leafPin))

      try await transport.connect()
      var received = Data()
      for try await chunk in transport.incomingBytes { received.append(chunk) }
      #expect(received == payload)
      var iterator = transport.incomingBytes.makeAsyncIterator()
      #expect(try await iterator.next() == nil)
      do throws(CoreError) {
        try await transport.send(Data([1]))
        Issue.record("send after the end of the stream succeeded")
      } catch {
        #expect(error.code == .transport(.disconnected))
      }
      await transport.disconnect()
      await server.stop()
    }

    @Test("M1-055-FOLLOWUP-002: a slow consumer receives a 1 MiB payload in order, unended")
    func slowConsumerLargePayload() async throws {
      let identity = try Openssl.selfSigned()
      let size = 1 << 20
      let server = try await TestServer.start(
        group: group, identity: identity, script: .pattern(size))
      let transport = makeTransport(
        port: server.port, group: group, evaluator: pinning(identity.leafPin))

      try await transport.connect()
      // The consumer is stalled while the server writes everything it can.
      try await Task.sleep(for: .milliseconds(500))
      var received = Data()
      for try await chunk in transport.incomingBytes {
        received.append(chunk)
        if received.count >= size { break }
        try await Task.sleep(for: .microseconds(200))
      }
      #expect(received.count == size)
      #expect(received == Data(patternBytes(size)))
      // The connection is still usable after the payload.
      try await transport.send(Data([7]))
      await waitUntil { server.record.bytes == Data([7]) }
      #expect(server.record.bytes == Data([7]))
      await transport.disconnect()
      await server.stop()
    }

    @Test("M1-055-FOLLOWUP-002: a stalled consumer holds socket reads; queued bytes stay bounded")
    func stalledConsumerIsBounded() async throws {
      let identity = try Openssl.selfSigned()
      let size = 4 << 20
      let server = try await TestServer.start(
        group: group, identity: identity, script: .pattern(size))
      let transport = makeTransport(
        port: server.port, group: group, evaluator: pinning(identity.leafPin))

      try await transport.connect()
      await waitUntil { transport.bufferedByteCount >= LinuxTLSTransport.inboundHighWaterBytes }
      try await Task.sleep(for: .milliseconds(500))
      // Paused: far less than the 4 MiB on the wire is queued, and the session is alive.
      #expect(transport.bufferedByteCount >= LinuxTLSTransport.inboundHighWaterBytes)
      #expect(transport.peakBufferedByteCount < LinuxTLSTransport.maximumBufferedBytes)
      #expect(transport.peakBufferedByteCount < size / 4)
      #expect(
        transport.peakBufferedByteCount <= LinuxTLSTransport.inboundHighWaterBytes + 512 * 1024)

      var received = Data()
      for try await chunk in transport.incomingBytes {
        received.append(chunk)
        if received.count >= size { break }
      }
      #expect(received == Data(patternBytes(size)))
      #expect(transport.peakBufferedByteCount < LinuxTLSTransport.maximumBufferedBytes)
      await transport.disconnect()
      await server.stop()
    }

    @Test(
      "M1-055-FOLLOWUP-003: a happy-eyeballs attempt that loses later cannot take over the read gate"
    )
    func losingAttemptKeepsWinnerReadGate() async throws {
      // NIO runs the channel initializer for every address it tries. A losing attempt set up
      // after the winner must not become the handler that resumes paused reads; if it did, the
      // first resume after backpressure would reach a removed handler and the stream would stall.
      // A loopback peer connects too fast to order the attempts, so the losing attempt is a real
      // socket on the transport's own event loop that runs the transport's initializer after the
      // winner connected, then is refused and closed, as a happy-eyeballs loser is.
      let loopGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
      let identity = try Openssl.selfSigned()
      let size = 4 << 20
      let server = try await TestServer.start(
        group: group, identity: identity, script: .pattern(size))
      let closedServer = try await TestServer.start(group: group, identity: nil)
      let refusedPort = closedServer.port
      await closedServer.stop()
      let transport = makeTransport(
        port: server.port, group: loopGroup, evaluator: pinning(identity.leafPin))

      try await transport.connect()
      // The winner's reads are paused before the losing attempt appears.
      await waitUntil { transport.bufferedByteCount >= LinuxTLSTransport.inboundHighWaterBytes }
      #expect(transport.bufferedByteCount >= LinuxTLSTransport.inboundHighWaterBytes)

      let loser = ClientBootstrap(group: loopGroup)
        .channelInitializer { channel in
          channel.eventLoop.makeCompletedFuture {
            try transport.runChannelInitializerForTesting(on: channel)
          }
        }
        .connect(host: "127.0.0.1", port: Int(refusedPort))
      await #expect(throws: (any Error).self) { _ = try await loser.get() }

      let received = await readBounded(size, from: transport, within: .seconds(15))
      #expect(received.count == size)
      // A plain Bool, so a failure does not print a multi-megabyte collection.
      let intact = received.elementsEqual(patternBytes(size))
      #expect(intact)
      // The winner's connection is still the session.
      try await transport.send(Data([9]))
      await waitUntil { server.record.bytes == Data([9]) }
      #expect(server.record.bytes == Data([9]))
      await transport.disconnect()
      await server.stop()
      try await loopGroup.shutdownGracefully()
    }

    @Test(
      "M1-055-FOLLOWUP-003: a dual-stack name with one address listening carries a paused payload")
    func dualStackNameLargePayload() async throws {
      // The issue's acceptance setup: `localhost` resolves to ::1 and 127.0.0.1 and only
      // 127.0.0.1 listens, so the IPv6 attempt loses and the IPv4 one wins; the payload is
      // large enough to pause and resume reads several times.
      try #require(resolvedFamilies("localhost") == [AF_INET, AF_INET6])
      let identity = try Openssl.selfSigned()
      let size = 4 << 20
      let server = try await TestServer.start(
        group: group, identity: identity, script: .pattern(size))
      let transport = LinuxTLSTransport(
        request: LinuxTLSConnectionRequest(
          host: "localhost", port: server.port, connectTimeout: .seconds(5)),
        group: group,
        trustEvaluator: pinning(identity.leafPin))

      try await transport.connect()
      await waitUntil { transport.bufferedByteCount >= LinuxTLSTransport.inboundHighWaterBytes }
      let received = await readBounded(size, from: transport, within: .seconds(15))
      #expect(received.count == size)
      // A plain Bool, so a failure does not print a multi-megabyte collection.
      let intact = received.elementsEqual(patternBytes(size))
      #expect(intact)
      await transport.disconnect()
      await server.stop()
    }

    @Test("M1-055-FOLLOWUP-002: the flow-control limits keep their values")
    func flowControlLimits() {
      #expect(LinuxTLSTransport.inboundHighWaterBytes == 256 * 1024)
      #expect(LinuxTLSTransport.inboundLowWaterBytes == 64 * 1024)
      #expect(LinuxTLSTransport.maximumBufferedBytes == 1024 * 1024)
    }

    @Test("a large read is yielded in chunks of at most 16 KiB, in order")
    func chunkBound() async throws {
      let identity = try Openssl.selfSigned()
      let size = 200_000
      let server = try await TestServer.start(group: group, identity: identity, script: .bulk(size))
      let transport = makeTransport(
        port: server.port, group: group, evaluator: pinning(identity.leafPin))

      try await transport.connect()
      var total = 0
      var largest = 0
      for try await chunk in transport.incomingBytes {
        #expect(chunk.allSatisfy { $0 == 0x33 })
        largest = max(largest, chunk.count)
        total += chunk.count
        if total >= size { break }
      }
      #expect(total == size)
      #expect(largest <= LinuxTLSTransport.maximumChunkLength)
      #expect(LinuxTLSTransport.maximumChunkLength == 16_384)
      await transport.disconnect()
      await server.stop()
    }

    @Test("a TLS error after the handshake ends the stream with reset and back-off")
    func tlsErrorAfterHandshake() async throws {
      let identity = try Openssl.selfSigned()
      let server = try await TestServer.start(
        group: group, identity: identity, script: .garbageAfterHandshake)
      let transport = makeTransport(
        port: server.port, group: group, evaluator: pinning(identity.leafPin))

      try await transport.connect()
      do {
        for try await _ in transport.incomingBytes {}
        Issue.record("the stream finished without an error")
      } catch let error as CoreError {
        #expect(error.code == .transport(.reset))
        #expect(error.retryDisposition == .backoff)
      }
      await transport.disconnect()
      await server.stop()
    }

    @Test("send before connect is a precondition failure and sends nothing")
    func sendBeforeConnect() async throws {
      let identity = try Openssl.selfSigned()
      let server = try await TestServer.start(group: group, identity: identity)
      let transport = makeTransport(
        port: server.port, group: group, evaluator: pinning(identity.leafPin))

      do throws(CoreError) {
        try await transport.send(Data([1, 2, 3]))
        Issue.record("send before connect succeeded")
      } catch {
        #expect(error.code == .internalFailure(.preconditionFailed))
      }
      #expect(server.record.acceptedCount == 0)
      await transport.disconnect()
      await server.stop()
    }

    @Test("a second connect is refused: the instance is single-use")
    func singleUse() async throws {
      let identity = try Openssl.selfSigned()
      let server = try await TestServer.start(group: group, identity: identity)
      let probe = EvaluatorProbe(pinning(identity.leafPin))
      let transport = makeTransport(port: server.port, group: group, evaluator: probe.evaluator)

      try await transport.connect()
      let second = await connectError(transport)
      #expect(second?.code == .internalFailure(.preconditionFailed))
      await transport.disconnect()
      let third = await connectError(transport)
      #expect(third?.code == .internalFailure(.preconditionFailed))
      #expect(probe.seen.count == 1)
      #expect(server.record.acceptedCount == 1)
      await server.stop()
    }

    @Test("cancelling the task during connect fails with cancellation and closes the socket")
    func cancelDuringConnect() async throws {
      let server = try await TestServer.start(group: group, identity: nil)
      let probe = EvaluatorProbe { _ in .accept }
      let transport = makeTransport(
        port: server.port, group: group, timeout: .seconds(30), evaluator: probe.evaluator)

      let task = Task { await connectError(transport) }
      await waitUntil { server.record.acceptedCount == 1 }
      #expect(server.record.acceptedCount == 1)
      let started = ContinuousClock.now
      task.cancel()
      let error = await task.value
      #expect(error?.code == .cancellation(.requested))
      #expect(ContinuousClock.now - started < .seconds(5))
      await waitUntil { server.record.closedCount == 1 }
      #expect(server.record.closedCount == 1)
      #expect(probe.seen.isEmpty)
      await #expect(throws: CoreError.self) {
        for try await _ in transport.incomingBytes {}
      }
      await server.stop()
    }

    @Test("disconnect during connect ends the connect and is bounded")
    func disconnectDuringConnect() async throws {
      let server = try await TestServer.start(group: group, identity: nil)
      let transport = makeTransport(
        port: server.port, group: group, timeout: .seconds(30), evaluator: { _ in .accept })

      let task = Task { await connectError(transport) }
      await waitUntil { server.record.acceptedCount == 1 }
      await transport.disconnect()
      let error = await task.value
      #expect(error?.code == .cancellation(.requested))
      await waitUntil { server.record.closedCount == 1 }
      #expect(server.record.closedCount == 1)
      await server.stop()
    }

    @Test("M4-NETIF-006: TCP accepted but TLS silent times out as handshake, not connect")
    func handshakeTimeout() async throws {
      let server = try await TestServer.start(group: group, identity: nil)
      let transport = makeTransport(
        port: server.port, group: group, timeout: .milliseconds(300), evaluator: { _ in .accept })

      let started = ContinuousClock.now
      let error = await connectError(transport)
      #expect(error?.code == .timeout(.handshake))
      #expect(error?.retryDisposition == .backoff)
      #expect(server.record.acceptedCount == 1)
      #expect(ContinuousClock.now - started < .seconds(5))
      await waitUntil { server.record.closedCount == 1 }
      #expect(server.record.closedCount == 1)
      await server.stop()
    }

    @Test("a refused TCP connection maps to transport refused")
    func refused() async throws {
      let server = try await TestServer.start(group: group, identity: nil)
      let port = server.port
      await server.stop()
      let transport = makeTransport(port: port, group: group, evaluator: { _ in .accept })
      let error = await connectError(transport)
      #expect(error?.code == .transport(.refused))
    }

    @Test("disconnect twice is idempotent and finishes the stream once, normally")
    func disconnectTwice() async throws {
      let identity = try Openssl.selfSigned()
      let server = try await TestServer.start(group: group, identity: identity)
      let transport = makeTransport(
        port: server.port, group: group, evaluator: pinning(identity.leafPin))

      try await transport.connect()
      await transport.disconnect()
      await transport.disconnect()
      var chunks = 0
      for try await _ in transport.incomingBytes { chunks += 1 }
      #expect(chunks == 0)
      await waitUntil { server.record.closedCount == 1 }
      #expect(server.record.closedCount == 1)

      // Bounded even when the calling task is already cancelled.
      let other = makeTransport(
        port: server.port, group: group, evaluator: pinning(identity.leafPin))
      try await other.connect()
      let cancelled = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        await other.disconnect()
      }
      await cancelled.value
      for try await _ in other.incomingBytes {}
      await waitUntil { server.record.closedCount == 2 }
      #expect(server.record.closedCount == 2)
      await server.stop()
    }

    @Test("the connection request keeps its fields")
    func requestFields() {
      let request = LinuxTLSConnectionRequest(host: "h", port: 24800, connectTimeout: .seconds(3))
      #expect(request.host == "h")
      #expect(request.port == 24800)
      #expect(request.connectTimeout == .seconds(3))
      #expect(request.interfaceIndex == nil)
      #expect(request.strictInterface == false)
      let bound = LinuxTLSConnectionRequest(
        host: "h", port: 1, connectTimeout: .seconds(1), interfaceIndex: 7, strictInterface: true)
      #expect(bound.interfaceIndex == 7)
      #expect(bound.strictInterface)
    }
  }

  // MARK: - M4-NETIF-006: interface binding and the TCP/TLS phase split

  /// The kernel's interfaces as (index, name), from `if_nameindex`.
  func interfaceIndexes() -> [(index: UInt32, name: String)] {
    guard let list = if_nameindex() else { return [] }
    defer { if_freenameindex(list) }
    var result: [(index: UInt32, name: String)] = []
    var entry = list
    while entry.pointee.if_index != 0 {
      if let name = entry.pointee.if_name {
        result.append((entry.pointee.if_index, String(cString: name)))
      }
      entry += 1
    }
    return result
  }

  /// The first interface other than `lo` whose sysfs `operstate` is (`up`) or is not
  /// (`!up`) "up". In the test container `eth0` is up and tunnels such as `tunl0` are down.
  func nonLoopbackInterface(up: Bool) -> (index: UInt32, name: String)? {
    interfaceIndexes().first { entry in
      guard entry.name != "lo" else { return false }
      let state = try? String(
        contentsOfFile: "/sys/class/net/\(entry.name)/operstate", encoding: .utf8)
      return (state?.trimmingCharacters(in: .whitespacesAndNewlines) == "up") == up
    }
  }

  /// The address families `getaddrinfo` returns for a TCP lookup of `host`.
  func resolvedFamilies(_ host: String) -> Set<Int32> {
    var hints = addrinfo()
    hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
    var list: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, "1", &hints, &list) == 0, let first = list else { return [] }
    defer { freeaddrinfo(first) }
    var families: Set<Int32> = []
    var entry: UnsafeMutablePointer<addrinfo>? = first
    while let current = entry {
      families.insert(current.pointee.ai_family)
      entry = current.pointee.ai_next
    }
    return families
  }

  func makeBoundTransport(
    host: String = "127.0.0.1",
    port: UInt16,
    group: any EventLoopGroup,
    timeout: Duration = .seconds(5),
    interfaceIndex: UInt32,
    strict: Bool,
    forceMismatch: Bool = false,
    evaluator: @escaping @Sendable (Data) -> LinuxTLSTrustDecision
  ) -> LinuxTLSTransport {
    LinuxTLSTransport(
      request: LinuxTLSConnectionRequest(
        host: host, port: port, connectTimeout: timeout, interfaceIndex: interfaceIndex,
        strictInterface: strict),
      group: group,
      trustEvaluator: evaluator,
      forceInterfaceVerificationFailureForTesting: forceMismatch)
  }

  /// Waits until every socket the transport created is closed, so none leaks.
  func expectAllSocketsClosed(_ transport: LinuxTLSTransport) async throws {
    for attempt in transport.interfaceBindingAttempts {
      try await attempt.closed.get()
    }
  }

  @Suite("LinuxTLSTransport interface binding (M4-NETIF-006)", .serialized, .timeLimit(.minutes(1)))
  struct LinuxTLSTransportInterfaceBindingTests {
    let group = MultiThreadedEventLoopGroup.singleton

    /// The codes the ADR counts toward the client fallback: failures before the TCP connection.
    static let connectPhaseCodes: [CoreErrorCode] = [
      .transport(.unavailable), .transport(.refused), .timeout(.connect),
    ]

    var loopbackIndex: UInt32 { if_nametoindex("lo") }

    @Test("SO_BINDTOIFINDEX is option 62 at SOL_SOCKET")
    func optionConstant() {
      #expect(LinuxTLSTransport.bindToInterfaceIndexOption == 62)
      #expect(SO_BINDTOIFINDEX == 62)
    }

    @Test("bound to lo in strict mode, a loopback server connects; the option reads back")
    func loopbackStrictConnects() async throws {
      let index = loopbackIndex
      try #require(index > 0)
      let identity = try Openssl.selfSigned()
      let server = try await TestServer.start(group: group, identity: identity)
      let transport = makeBoundTransport(
        port: server.port, group: group, interfaceIndex: index, strict: true,
        evaluator: pinning(identity.leafPin))

      try await transport.connect()
      try await transport.send(Data([1, 2, 3]))
      let echoed = try await read(3, from: transport.incomingBytes)
      #expect(echoed == Data([1, 2, 3]))
      let attempts = transport.interfaceBindingAttempts
      #expect(!attempts.isEmpty)
      #expect(attempts.allSatisfy { $0.applied && $0.readBack == Int32(index) })
      #expect(attempts.allSatisfy { $0.family == AF_INET })
      await transport.disconnect()
      await server.stop()
    }

    @Test("bound to lo without strict, a loopback server connects and nothing is read back")
    func loopbackNonStrictConnects() async throws {
      let index = loopbackIndex
      try #require(index > 0)
      let identity = try Openssl.selfSigned()
      let server = try await TestServer.start(group: group, identity: identity)
      let transport = makeBoundTransport(
        port: server.port, group: group, interfaceIndex: index, strict: false,
        evaluator: pinning(identity.leafPin))

      try await transport.connect()
      let attempts = transport.interfaceBindingAttempts
      #expect(!attempts.isEmpty)
      #expect(attempts.allSatisfy { $0.applied && $0.readBack == nil })
      await transport.disconnect()
      await server.stop()
    }

    @Test("bound to an up non-loopback interface, a loopback server fails with a counted code")
    func nonLoopbackUpFails() async throws {
      // An up interface (eth0) gives no route to 127.0.0.1 through it, so the SYN goes nowhere
      // and the deadline ends the attempt. Not assumed fast.
      let other = try #require(nonLoopbackInterface(up: true))
      try await expectBoundLoopbackFailure(through: other)
    }

    // Only where a down non-loopback interface exists. Docker Desktop's LinuxKit kernel has
    // tunnel modules loaded, so its containers carry down devices such as tunl0; a GitHub
    // runner's container has only lo and eth0. Creating one needs CAP_NET_ADMIN, which the
    // suite does not ask for (no --cap-add). The up case above runs everywhere.
    @Test(
      "bound to a down non-loopback interface, a loopback server fails with a counted code",
      .enabled(if: nonLoopbackInterface(up: false) != nil))
    func nonLoopbackDownFails() async throws {
      let other = try #require(nonLoopbackInterface(up: false))
      try await expectBoundLoopbackFailure(through: other)
    }

    private func expectBoundLoopbackFailure(through other: (index: UInt32, name: String))
      async throws
    {
      let identity = try Openssl.selfSigned()
      let server = try await TestServer.start(group: group, identity: identity)
      let probe = EvaluatorProbe { _ in .accept }
      let transport = makeBoundTransport(
        port: server.port, group: group, timeout: .seconds(2), interfaceIndex: other.index,
        strict: true, evaluator: probe.evaluator)

      let started = ContinuousClock.now
      let error = await connectError(transport)
      let elapsed = ContinuousClock.now - started
      let code = try #require(error?.code)
      #expect(Self.connectPhaseCodes.contains(code))
      #expect(error?.retryDisposition == .backoff)
      #expect(elapsed < .seconds(4))
      #expect(server.record.acceptedCount == 0)
      #expect(probe.seen.isEmpty)
      let attempts = transport.interfaceBindingAttempts
      #expect(!attempts.isEmpty)
      #expect(attempts.allSatisfy { $0.applied && $0.readBack == Int32(other.index) })
      try await expectAllSocketsClosed(transport)
      await #expect(throws: CoreError.self) {
        for try await _ in transport.incomingBytes {}
      }
      await server.stop()
    }

    @Test("index 0 is refused before any socket is created")
    func indexZeroRejected() async throws {
      let server = try await TestServer.start(group: group, identity: nil)
      let transport = makeBoundTransport(
        port: server.port, group: group, interfaceIndex: 0, strict: false,
        evaluator: { _ in .accept })

      let error = await connectError(transport)
      #expect(error?.code == .transport(.unavailable))
      #expect(error?.retryDisposition == .backoff)
      #expect(transport.interfaceBindingAttempts.isEmpty)
      // A socket connected unbound would reach the server.
      try await Task.sleep(for: .milliseconds(200))
      #expect(server.record.acceptedCount == 0)
      await server.stop()
    }

    @Test("an index beyond Int32 is refused before any socket is created")
    func indexOutOfRangeRejected() async throws {
      let server = try await TestServer.start(group: group, identity: nil)
      let transport = makeBoundTransport(
        port: server.port, group: group, interfaceIndex: UInt32(Int32.max) + 1, strict: true,
        evaluator: { _ in .accept })

      let error = await connectError(transport)
      #expect(error?.code == .transport(.unavailable))
      #expect(transport.interfaceBindingAttempts.isEmpty)
      try await Task.sleep(for: .milliseconds(200))
      #expect(server.record.acceptedCount == 0)
      await server.stop()
    }

    @Test("an index no interface has fails fast with unavailable and leaks no socket")
    func missingIndexFailsFast() async throws {
      let missing = (interfaceIndexes().map(\.index).max() ?? 0) + 1000
      let server = try await TestServer.start(group: group, identity: nil)
      let transport = makeBoundTransport(
        port: server.port, group: group, timeout: .seconds(10), interfaceIndex: missing,
        strict: false, evaluator: { _ in .accept })

      let started = ContinuousClock.now
      let error = await connectError(transport)
      #expect(error?.code == .transport(.unavailable))
      #expect(error?.retryDisposition == .backoff)
      #expect(ContinuousClock.now - started < .seconds(2))
      // Linux accepts any positive index in `setsockopt(SO_BINDTOIFINDEX)`; the missing device
      // is reported by `connect` as `ENODEV`, before any packet leaves.
      let attempts = transport.interfaceBindingAttempts
      #expect(!attempts.isEmpty)
      #expect(attempts.allSatisfy { $0.applied })
      try await expectAllSocketsClosed(transport)
      try await Task.sleep(for: .milliseconds(200))
      #expect(server.record.acceptedCount == 0)
      await server.stop()
    }

    @Test("strict: a read-back that does not match fails the attempt before connect")
    func strictMismatchFails() async throws {
      let index = loopbackIndex
      try #require(index > 0)
      let server = try await TestServer.start(group: group, identity: nil)
      let transport = makeBoundTransport(
        port: server.port, group: group, interfaceIndex: index, strict: true,
        forceMismatch: true, evaluator: { _ in .accept })

      let error = await connectError(transport)
      #expect(error?.code == .transport(.unavailable))
      let attempts = transport.interfaceBindingAttempts
      #expect(!attempts.isEmpty)
      // The real getsockopt value is recorded; the hook can only force the check to fail.
      #expect(attempts.allSatisfy { $0.applied && $0.readBack == Int32(index) })
      try await expectAllSocketsClosed(transport)
      try await Task.sleep(for: .milliseconds(200))
      #expect(server.record.acceptedCount == 0)
      await server.stop()
    }

    @Test("without strict, the read-back is not consulted")
    func nonStrictIgnoresReadBack() async throws {
      let index = loopbackIndex
      try #require(index > 0)
      let identity = try Openssl.selfSigned()
      let server = try await TestServer.start(group: group, identity: identity)
      let transport = makeBoundTransport(
        port: server.port, group: group, interfaceIndex: index, strict: false,
        forceMismatch: true, evaluator: pinning(identity.leafPin))

      try await transport.connect()
      await transport.disconnect()
      await server.stop()
    }

    @Test("strict without an interface index is refused before any socket is created")
    func strictWithoutIndexRejected() async throws {
      let server = try await TestServer.start(group: group, identity: nil)
      let transport = LinuxTLSTransport(
        request: LinuxTLSConnectionRequest(
          host: "127.0.0.1", port: server.port, connectTimeout: .seconds(5),
          interfaceIndex: nil, strictInterface: true),
        group: group,
        trustEvaluator: { _ in .accept })

      let error = await connectError(transport)
      #expect(error?.code == .transport(.unavailable))
      #expect(error?.retryDisposition == .backoff)
      #expect(transport.interfaceBindingAttempts.isEmpty)
      try await Task.sleep(for: .milliseconds(200))
      #expect(server.record.acceptedCount == 0)
      await server.stop()
    }

    /// Connects to a silent server, waits for the TCP connection, then delivers `error` to
    /// the client's pipeline as the socket would, and returns what `connect()` threw.
    private func postTCPFailure(_ error: any Error) async throws -> CoreError? {
      let server = try await TestServer.start(group: group, identity: nil)
      defer { Task { await server.stop() } }
      let transport = makeTransport(
        port: server.port, group: group, timeout: .seconds(30), evaluator: { _ in .accept })
      let task = Task { await connectError(transport) }
      await waitUntil { server.record.acceptedCount == 1 }
      var injected = false
      for _ in 0..<200 where !injected {
        injected = transport.injectChannelErrorForTesting(error)
        if !injected { try await Task.sleep(for: .milliseconds(10)) }
      }
      try #require(injected)
      return await task.value
    }

    @Test(
      "after TCP, errors that map to connect-phase codes are remapped",
      arguments: [
        (EHOSTUNREACH, CoreErrorCode.transport(.disconnected)),
        (ENETUNREACH, .transport(.disconnected)),
        (ECONNREFUSED, .transport(.disconnected)),
        (ETIMEDOUT, .timeout(.handshake)),
        (ECONNRESET, .transport(.reset)),
      ])
    func postTCPErrorsRemapped(errno: Int32, expected: CoreErrorCode) async throws {
      let error = try await postTCPFailure(IOError(errnoCode: errno, reason: "test"))
      let code = try #require(error?.code)
      #expect(code == expected)
      #expect(!Self.connectPhaseCodes.contains(code))
      #expect(error?.retryDisposition == .backoff)
    }

    /// An error that is neither a NIO, TLS nor errno error.
    private struct OpaqueError: Error {}

    /// M4-NETIF-007 (security review L-1 of PR #398): after the TLS handshake, before or during
    /// the Barrier hello, a read error must never surface as a connect-phase code, or the
    /// client would count it toward the fallback.
    @Test(
      "after the TLS handshake, read errors never map to a connect-phase code",
      arguments: [EHOSTUNREACH, ENETUNREACH, ECONNREFUSED, EIO, 0] as [Int32])
    func connectedReadErrorsRemapped(errno: Int32) async throws {
      let identity = try Openssl.selfSigned()
      let server = try await TestServer.start(group: group, identity: identity)
      let transport = makeTransport(
        port: server.port, group: group, evaluator: pinning(identity.leafPin))
      try await transport.connect()
      let error: any Error =
        errno == 0 ? OpaqueError() : IOError(errnoCode: errno, reason: "test")
      #expect(transport.injectChannelErrorForTesting(error))
      var failure: CoreError?
      do {
        for try await _ in transport.incomingBytes {}
      } catch {
        failure = error as? CoreError
      }
      let code = try #require(failure?.code)
      #expect(code == .transport(.disconnected))
      #expect(!Self.connectPhaseCodes.contains(code))
      #expect(failure?.retryDisposition == .backoff)
      await transport.disconnect()
      await server.stop()
    }

    @Test("after TCP, a channel connect timeout is a handshake timeout")
    func postTCPChannelTimeoutRemapped() async throws {
      let error = try await postTCPFailure(ChannelError.connectTimeout(.seconds(1)))
      #expect(error?.code == .timeout(.handshake))
      #expect(error?.retryDisposition == .backoff)
    }

    @Test("a peer that resets (SO_LINGER 0) during the handshake never yields a connect-phase code")
    func resetAfterAccept() async throws {
      let server = try await TestServer.start(group: group, identity: nil, resetOnAccept: true)
      let transport = makeTransport(
        port: server.port, group: group, timeout: .seconds(5), evaluator: { _ in .accept })

      let error = await connectError(transport)
      let code = try #require(error?.code)
      #expect(!Self.connectPhaseCodes.contains(code))
      switch code {
      case .security:
        #expect(error?.retryDisposition == .userActionRequired)
      case .timeout(.handshake), .transport(.disconnected), .transport(.reset):
        #expect(error?.retryDisposition == .backoff)
      default:
        Issue.record("a post-TCP failure surfaced as \(code)")
      }
      #expect(server.record.acceptedCount == 1)
      await server.stop()
    }

    @Test("a dual-stack name: every socket, IPv6 and IPv4, gets the option")
    func dualStackEverySocketBound() async throws {
      let index = loopbackIndex
      try #require(index > 0)
      try #require(resolvedFamilies("localhost") == [AF_INET, AF_INET6])
      let identity = try Openssl.selfSigned()
      // The server listens on IPv4 only, so the IPv6 attempt fails and IPv4 is tried too.
      let server = try await TestServer.start(group: group, identity: identity)
      let transport = makeBoundTransport(
        host: "localhost", port: server.port, group: group, interfaceIndex: index, strict: true,
        evaluator: pinning(identity.leafPin))

      try await transport.connect()
      let attempts = transport.interfaceBindingAttempts
      #expect(Set(attempts.map(\.family)) == [AF_INET, AF_INET6])
      #expect(attempts.allSatisfy { $0.applied && $0.readBack == Int32(index) })
      await transport.disconnect()
      await server.stop()
    }

    @Test("a dual-stack name bound to a non-loopback interface: every socket bound, all fail")
    func dualStackNonLoopbackFails() async throws {
      let other = try #require(nonLoopbackInterface(up: true))
      try #require(resolvedFamilies("localhost") == [AF_INET, AF_INET6])
      let server = try await TestServer.start(group: group, identity: nil)
      let transport = makeBoundTransport(
        host: "localhost", port: server.port, group: group, timeout: .seconds(2),
        interfaceIndex: other.index, strict: true, evaluator: { _ in .accept })

      let error = await connectError(transport)
      let code = try #require(error?.code)
      #expect(Self.connectPhaseCodes.contains(code))
      let attempts = transport.interfaceBindingAttempts
      #expect(attempts.allSatisfy { $0.applied && $0.readBack == Int32(other.index) })
      #expect(attempts.contains { $0.family == AF_INET6 })
      try await expectAllSocketsClosed(transport)
      #expect(server.record.acceptedCount == 0)
      await server.stop()
    }

    @Test("bound to lo, TCP accepted but TLS silent times out as handshake")
    func boundStalledHandshake() async throws {
      let index = loopbackIndex
      try #require(index > 0)
      let server = try await TestServer.start(group: group, identity: nil)
      let transport = makeBoundTransport(
        port: server.port, group: group, timeout: .milliseconds(300), interfaceIndex: index,
        strict: true, evaluator: { _ in .accept })

      let error = await connectError(transport)
      #expect(error?.code == .timeout(.handshake))
      #expect(error?.retryDisposition == .backoff)
      #expect(server.record.acceptedCount == 1)
      await waitUntil { server.record.closedCount == 1 }
      #expect(server.record.closedCount == 1)
      await server.stop()
    }

    @Test("a peer that closes right after the TCP accept fails with a post-TCP code")
    func closedAfterAccept() async throws {
      let server = try await TestServer.start(group: group, identity: nil, closeOnAccept: true)
      let transport = makeTransport(
        port: server.port, group: group, timeout: .seconds(5), evaluator: { _ in .accept })

      let error = await connectError(transport)
      let code = try #require(error?.code)
      #expect(!Self.connectPhaseCodes.contains(code))
      // NIOSSL reports the close inside the handshake as a TLS error, which keeps its existing
      // mapping and disposition (the ADR's pre-existing exit-78 known issue, unchanged here).
      switch code {
      case .security:
        #expect(error?.retryDisposition == .userActionRequired)
      case .timeout(.handshake), .transport(.disconnected), .transport(.reset):
        #expect(error?.retryDisposition == .backoff)
      default:
        Issue.record("a post-TCP failure surfaced as \(code)")
      }
      #expect(server.record.acceptedCount == 1)
      await server.stop()
    }

    @Test("cancelling a bound connect during a stalled handshake closes its socket")
    func boundCancelDuringHandshake() async throws {
      let index = loopbackIndex
      try #require(index > 0)
      let server = try await TestServer.start(group: group, identity: nil)
      let transport = makeBoundTransport(
        port: server.port, group: group, timeout: .seconds(30), interfaceIndex: index,
        strict: true, evaluator: { _ in .accept })

      let task = Task { await connectError(transport) }
      await waitUntil { server.record.acceptedCount == 1 }
      task.cancel()
      let error = await task.value
      #expect(error?.code == .cancellation(.requested))
      try await expectAllSocketsClosed(transport)
      await waitUntil { server.record.closedCount == 1 }
      #expect(server.record.closedCount == 1)
      await server.stop()
    }
  }

  // MARK: - Optional loopback run against a running Mac server identity

  @Suite(
    "LinuxTLSTransport against a Mac server identity",
    .enabled(if: ProcessInfo.processInfo.environment["MACKVM_TLS_LOOPBACK_ENDPOINT"] != nil),
    .timeLimit(.minutes(1)))
  struct LinuxTLSTransportLoopbackTests {
    let group = MultiThreadedEventLoopGroup.singleton

    private var endpoint: (host: String, port: UInt16, pin: Data)? {
      let environment = ProcessInfo.processInfo.environment
      guard let value = environment["MACKVM_TLS_LOOPBACK_ENDPOINT"],
        let hex = environment["MACKVM_TLS_LOOPBACK_PIN"], hex.count == 64,
        let separator = value.lastIndex(of: ":"),
        let port = UInt16(value[value.index(after: separator)...])
      else { return nil }
      var pin = Data()
      var index = hex.startIndex
      while index < hex.endIndex {
        let next = hex.index(index, offsetBy: 2)
        guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
        pin.append(byte)
        index = next
      }
      return (String(value[..<separator]), port, pin)
    }

    @Test("the pinned Mac server identity is accepted and a different pin is rejected")
    func macIdentity() async throws {
      let endpoint = try #require(endpoint)
      let request = LinuxTLSConnectionRequest(
        host: endpoint.host, port: endpoint.port, connectTimeout: .seconds(5))
      let probe = EvaluatorProbe(pinning(endpoint.pin))
      let accepted = LinuxTLSTransport(
        request: request, group: group, trustEvaluator: probe.evaluator)
      try await accepted.connect()
      #expect(probe.seen == [endpoint.pin])
      await accepted.disconnect()

      var wrong = endpoint.pin
      wrong[0] ^= 0xFF
      let rejected = LinuxTLSTransport(
        request: request, group: group, trustEvaluator: pinning(wrong))
      let error = await connectError(rejected)
      #expect(error?.code == .security(.identityChanged))
      #expect(rejected.presentedFingerprint == endpoint.pin)
    }
  }
#endif
