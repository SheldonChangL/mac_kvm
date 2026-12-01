import Darwin
import Foundation
import Testing

@testable import MacPlatform

// M4-NETIF-003: the Mac interface catalog behind `MacKVM interfaces [--json]` and the
// name → interface lookup the listener supervisor (M4-NETIF-004) uses. Every test drives the
// catalog through a fake probe, so no test depends on this machine's network state.
//
// The catalog does not own the name rule. The app passes KVMCore's `InterfaceName.isValid`
// (M4-NETIF-002); MacPlatform does not depend on KVMCore, so these tests pass the ADR rule
// written out by hand below, as a fixture.

// MARK: - Fixtures

/// The M4-NETIF-001 name rule, transcribed from the ADR as a fixture:
/// `[A-Za-z0-9][A-Za-z0-9._-]{0,14}` and not `auto`.
private let adrNameRule: @Sendable (String) -> Bool = { candidate in
  candidate != "auto"
    && candidate.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,14}$", options: .regularExpression)
      != nil
}

private let upRunning = UInt32(IFF_UP | IFF_RUNNING)

private struct FakeHandle: Equatable, Sendable {
  let tag: String
}

private struct FakeProbe: MacNetworkInterfaceProbe {
  var records: [MacInterfaceAddressRecord] = []
  var paths: [MacPathInterface<FakeHandle>] = []
  var listingFails = false

  func addressRecords() throws(MacNetworkInterfaceCatalogError) -> [MacInterfaceAddressRecord] {
    if listingFails { throw .listingUnavailable }
    return records
  }

  func pathInterfaces() async -> [MacPathInterface<FakeHandle>] { paths }
}

private func record(
  _ name: String, _ family: MacInterfaceAddressRecord.Family, flags: UInt32 = upRunning
) -> MacInterfaceAddressRecord {
  MacInterfaceAddressRecord(name: name, flags: flags, family: family)
}

private func path(_ name: String, _ kind: MacNetworkInterfaceKind) -> MacPathInterface<FakeHandle> {
  MacPathInterface(name: name, kind: kind, handle: FakeHandle(tag: name))
}

private func catalog(_ probe: FakeProbe) -> MacNetworkInterfaceCatalog<FakeProbe> {
  MacNetworkInterfaceCatalog(probe: probe, isValidName: adrNameRule)
}

/// getifaddrs order is not sorted and repeats a name once per address family.
private let typicalProbe = FakeProbe(
  records: [
    record("lo0", .link, flags: upRunning | UInt32(IFF_LOOPBACK)),
    record("lo0", .ipv4, flags: upRunning | UInt32(IFF_LOOPBACK)),
    record("lo0", .ipv6, flags: upRunning | UInt32(IFF_LOOPBACK)),
    record("utun0", .ipv6),
    record("en1", .link, flags: UInt32(IFF_UP)),
    record("en0", .link),
    record("en0", .ipv6),
    record("en0", .ipv4),
    record("bridge0", .link),
  ],
  paths: [path("en0", .wifi), path("en0", .wifi), path("lo0", .loopback)])

// MARK: - Listing

@Test func entriesAreSortedByNameWithKindAndState() async throws {
  let entries = try await catalog(typicalProbe).entries()

  #expect(
    entries == [
      MacNetworkInterfaceEntry(name: "bridge0", kind: .unknown, state: .noAddress),
      MacNetworkInterfaceEntry(name: "en0", kind: .wifi, state: .up),
      MacNetworkInterfaceEntry(name: "en1", kind: .unknown, state: .down),
      MacNetworkInterfaceEntry(name: "lo0", kind: .loopback, state: .up),
      MacNetworkInterfaceEntry(name: "utun0", kind: .unknown, state: .up),
    ])
}

@Test func orderIsByteOrderAndIndependentOfProbeOrder() async throws {
  let names = ["en10", "en2", "En3", "en1", "a.b", "a-b", "a_b", "0x"]
  var forward = FakeProbe()
  forward.records = names.map { record($0, .ipv4) }
  var backward = FakeProbe()
  backward.records = names.reversed().map { record($0, .ipv4) }

  let forwardNames = try await catalog(forward).entries().map(\.name)
  let backwardNames = try await catalog(backward).entries().map(\.name)

  #expect(forwardNames == ["0x", "En3", "a-b", "a.b", "a_b", "en1", "en10", "en2"])
  #expect(backwardNames == forwardNames)
}

@Test func stateFollowsFlagsAndAddressFamilies() async throws {
  let probe = FakeProbe(records: [
    record("down0", .ipv4, flags: 0),
    record("notrun0", .ipv4, flags: UInt32(IFF_UP)),
    record("running0", .ipv4, flags: UInt32(IFF_RUNNING)),
    record("noaddr0", .link),
    record("noaddr0", .other),
    record("v6only0", .link),
    record("v6only0", .ipv6),
    record("v4only0", .ipv4),
  ])

  let states = Dictionary(
    uniqueKeysWithValues: try await catalog(probe).entries().map { ($0.name, $0.state) })

  #expect(states["down0"] == .down)
  #expect(states["notrun0"] == .down)
  #expect(states["running0"] == .down)
  #expect(states["noaddr0"] == .noAddress)
  #expect(states["v6only0"] == .up)
  #expect(states["v4only0"] == .up)
}

@Test func kindComesFromThePathMonitorElseLoopbackFlagElseUnknown() async throws {
  let probe = FakeProbe(
    records: [
      record("en0", .ipv4), record("en5", .ipv4), record("pdp_ip0", .ipv4),
      record("lo1", .link, flags: UInt32(IFF_LOOPBACK)), record("utun3", .ipv6),
      record("en9", .ipv4),
    ],
    paths: [
      path("en0", .wifi), path("en5", .wiredEthernet), path("pdp_ip0", .cellular),
      path("utun3", .other), path("ghost0", .wiredEthernet),
    ])

  let entries = try await catalog(probe).entries()

  #expect(
    entries.map(\.kind) == [.wifi, .wiredEthernet, .unknown, .loopback, .cellular, .other])
  // A name the path monitor reports but getifaddrs does not is not listed.
  #expect(!entries.map(\.name).contains("ghost0"))
}

@Test func emptyListingIsAnEmptyCatalog() async throws {
  let entries = try await catalog(FakeProbe()).entries()

  #expect(entries.isEmpty)
  #expect(MacNetworkInterfaceCatalogOutput.json(entries) == #"{"interfaces":[],"schemaVersion":1}"#)
  #expect(MacNetworkInterfaceCatalogOutput.text(entries) == "")
}

// MARK: - Hostile names

@Test func hostileNamesAreDropped() async throws {
  let fifteen = "abcdefghijklmno"
  let sixteen = "abcdefghijklmnop"
  let hostile = [
    "-x", "auto", sixteen, "", ".", "..", "_lead", ".hidden", "en 0", "en0/1", "en0\n",
    "en0\"", "e\u{301}n0", "en0\u{0}", "--json", "AUTO1x\u{7F}",
  ]
  var probe = FakeProbe()
  probe.records = (hostile + [fifteen, "auto0", "en0"]).map { record($0, .ipv4) }
  probe.paths = hostile.map { path($0, .wifi) }

  let entries = try await catalog(probe).entries()

  #expect(entries.map(\.name) == [fifteen, "auto0", "en0"])
  let json = MacNetworkInterfaceCatalogOutput.json(entries)
  #expect(!json.contains(sixteen))
  #expect(!json.contains(#""auto""#))
  #expect(!json.contains("-x"))
}

@Test func theNameRuleIsTheInjectedOne() async throws {
  let probe = FakeProbe(records: [record("en0", .ipv4), record("en1", .ipv4)])
  let onlyEn1 = MacNetworkInterfaceCatalog(probe: probe, isValidName: { $0 == "en1" })

  #expect(try await onlyEn1.entries().map(\.name) == ["en1"])
  #expect(await onlyEn1.interface(named: "en0") == nil)
}

// MARK: - Output schema

@Test func jsonSchemaIsFixed() async throws {
  let entries = try await catalog(typicalProbe).entries()

  #expect(
    MacNetworkInterfaceCatalogOutput.json(entries)
      == #"{"interfaces":["#
      + #"{"kind":"unknown","name":"bridge0","state":"noAddress"},"#
      + #"{"kind":"wifi","name":"en0","state":"up"},"#
      + #"{"kind":"unknown","name":"en1","state":"down"},"#
      + #"{"kind":"loopback","name":"lo0","state":"up"},"#
      + #"{"kind":"unknown","name":"utun0","state":"up"}"#
      + #"],"schemaVersion":1}"#)
}

@Test func jsonCarriesOnlyNameKindAndStateAndNoAddress() async throws {
  let entries = try await catalog(typicalProbe).entries()
  let data = Data(MacNetworkInterfaceCatalogOutput.json(entries).utf8)

  let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
  #expect(Set(object.keys) == ["schemaVersion", "interfaces"])
  #expect(object["schemaVersion"] as? Int == MacNetworkInterfaceCatalogOutput.schemaVersion)
  let interfaces = try #require(object["interfaces"] as? [[String: Any]])
  #expect(interfaces.count == 5)
  for interface in interfaces {
    #expect(Set(interface.keys) == ["name", "kind", "state"])
    #expect(interface.values.allSatisfy { $0 is String })
  }
}

@Test func everyKindAndStateHasAFixedSpelling() {
  #expect(
    MacNetworkInterfaceKind.allCases.map(\.rawValue)
      == ["wifi", "wiredEthernet", "cellular", "loopback", "other", "unknown"])
  #expect(MacNetworkInterfaceState.allCases.map(\.rawValue) == ["up", "noAddress", "down"])
}

@Test func textOutputIsOneAlignedLinePerInterface() async throws {
  let entries = try await catalog(typicalProbe).entries()

  #expect(
    MacNetworkInterfaceCatalogOutput.text(entries)
      == """
      bridge0  unknown   noAddress
      en0      wifi      up
      en1      unknown   down
      lo0      loopback  up
      utun0    unknown   up

      """)
}

@Test func repeatedListingsAreIdentical() async throws {
  let subject = catalog(typicalProbe)

  let first = MacNetworkInterfaceCatalogOutput.json(try await subject.entries())
  let second = MacNetworkInterfaceCatalogOutput.json(try await subject.entries())

  #expect(first == second)
}

// MARK: - Failure

@Test func aFailedListingIsAnErrorNotAnEmptyCatalog() async {
  var probe = typicalProbe
  probe.listingFails = true

  await #expect(throws: MacNetworkInterfaceCatalogError.listingUnavailable) {
    try await catalog(probe).entries()
  }
}

@Test func catalogErrorsCarryNoDetail() {
  let error = MacNetworkInterfaceCatalogError.listingUnavailable
  #expect(String(describing: error) == "listingUnavailable")
}

// MARK: - Lookup

@Test func lookupResolvesANameThePathMonitorReports() async {
  let subject = catalog(typicalProbe)

  #expect(await subject.interface(named: "en0") == FakeHandle(tag: "en0"))
  #expect(await subject.interface(named: "lo0") == FakeHandle(tag: "lo0"))
}

@Test func lookupIsNilForAMissingOrDownInterface() async {
  let subject = catalog(typicalProbe)

  // en1 is listed by getifaddrs but the path monitor does not offer it.
  #expect(await subject.interface(named: "en1") == nil)
  #expect(await subject.interface(named: "en7") == nil)
}

@Test func lookupRejectsInvalidNamesEvenWhenThePathReportsThem() async {
  var probe = FakeProbe()
  probe.paths = [path("auto", .wifi), path("-x", .wifi), path("abcdefghijklmnop", .wifi)]
  let subject = catalog(probe)

  #expect(await subject.interface(named: "auto") == nil)
  #expect(await subject.interface(named: "-x") == nil)
  #expect(await subject.interface(named: "abcdefghijklmnop") == nil)
}

@Test func lookupFollowsTheCurrentPathEachTime() async {
  var present = typicalProbe
  var gone = typicalProbe
  gone.paths = []
  present.paths = [path("en0", .wifi)]

  #expect(await catalog(present).interface(named: "en0") != nil)
  #expect(await catalog(gone).interface(named: "en0") == nil)
}

// MARK: - System probe

@Test func systemProbeListsLoopback() throws {
  // getifaddrs on any Mac reports lo0 with IFF_LOOPBACK. Only the loopback entry is read, so
  // the test does not depend on this machine's other interfaces.
  let records = try MacSystemNetworkInterfaceProbe().addressRecords()

  #expect(
    records.contains { $0.name == "lo0" && $0.flags & UInt32(IFF_LOOPBACK) != 0 })
}

// MARK: - IPv6 link-local (owner decision O1)

@Test func linkLocalIPv6AloneIsNoAddress() async throws {
  let probe = FakeProbe(records: [
    record("utun0", .ipv6LinkLocal),
    record("en0", .link), record("en0", .ipv6LinkLocal), record("en0", .ipv6LinkLocal),
  ])

  let states = try await catalog(probe).entries().map(\.state)

  #expect(states == [.noAddress, .noAddress])
}

@Test func linkLocalWithARoutableAddressIsUp() async throws {
  let probe = FakeProbe(records: [
    record("en0", .ipv6LinkLocal), record("en0", .ipv6),
    record("en1", .ipv6LinkLocal), record("en1", .ipv4),
    record("en2", .ipv6), record("en2", .ipv6LinkLocal),
  ])

  let states = try await catalog(probe).entries().map(\.state)

  #expect(states == [.up, .up, .up])
}

private func ipv6(_ text: String) -> sockaddr_in6 {
  var address = sockaddr_in6()
  address.sin6_family = sa_family_t(AF_INET6)
  #expect(inet_pton(AF_INET6, text, &address.sin6_addr) == 1)
  return address
}

@Test func ipv6ScopeIsClassifiedByThePrefixOnly() {
  let family = MacSystemNetworkInterfaceProbe.ipv6Family
  // fe80::/10 spans fe80:: to febf:ffff:...
  #expect(family(ipv6("fe80::1")) == .ipv6LinkLocal)
  #expect(family(ipv6("febf:ffff::1")) == .ipv6LinkLocal)
  // Just outside the prefix, ULA, global and loopback are not link-local.
  #expect(family(ipv6("fec0::1")) == .ipv6)
  #expect(family(ipv6("fe7f::1")) == .ipv6)
  #expect(family(ipv6("fd12:3456::1")) == .ipv6)
  #expect(family(ipv6("2001:db8::1")) == .ipv6)
  #expect(family(ipv6("::1")) == .ipv6)
}

// MARK: - Command output (review F1)

private final class Streams: @unchecked Sendable {
  private let lock = NSLock()
  private var out = ""
  private var err = ""

  var standardOutput: String { lock.withLock { out } }
  var standardError: String { lock.withLock { err } }

  func writeOutput(_ text: String) { lock.withLock { out += text } }
  func writeError(_ text: String) { lock.withLock { err += text } }
}

@Test func aSuccessfulRunWritesOnlyTheListingToStandardOutput() async throws {
  let streams = Streams()

  let status = await MacNetworkInterfaceCatalogOutput.run(
    catalog(typicalProbe), json: true,
    standardOutput: { streams.writeOutput($0) },
    standardError: { streams.writeError($0) })

  let expected = MacNetworkInterfaceCatalogOutput.json(try await catalog(typicalProbe).entries())
  #expect(status == 0)
  #expect(streams.standardError == "")
  #expect(streams.standardOutput == expected + "\n")
}

@Test func aFailedRunWritesOnlyTheFixedLineToStandardError() async {
  var probe = typicalProbe
  probe.listingFails = true
  for json in [true, false] {
    let streams = Streams()

    let status = await MacNetworkInterfaceCatalogOutput.run(
      catalog(probe), json: json,
      standardOutput: { streams.writeOutput($0) },
      standardError: { streams.writeError($0) })

    #expect(status == 1)
    #expect(streams.standardOutput == "")
    #expect(streams.standardError == "could not list the network interfaces\n")
  }
}

// MARK: - First path update (review F4)

private final class FakeMonitor: @unchecked Sendable {
  private let lock = NSLock()
  private var deliverValue: (@Sendable (Int) -> Void)?
  private var starts = 0
  private var stops = 0

  var startCount: Int { lock.withLock { starts } }
  var stopCount: Int { lock.withLock { stops } }

  func start(_ deliver: @escaping @Sendable (Int) -> Void) {
    lock.withLock {
      starts += 1
      deliverValue = deliver
    }
  }

  func stop() { lock.withLock { stops += 1 } }

  func deliver(_ value: Int) {
    lock.withLock { deliverValue }?(value)
  }
}

@Test func firstUpdateReturnsTheFirstValueAndStopsOnce() async {
  let monitor = FakeMonitor()

  let value = await MacFirstUpdate.wait(
    timeout: .seconds(60),
    start: { deliver in
      monitor.start(deliver)
      monitor.deliver(7)
      monitor.deliver(8)
    },
    stop: { monitor.stop() })

  #expect(value == 7)
  #expect(monitor.stopCount == 1)
}

@Test func aMonitorThatNeverReportsTimesOutAsNoReport() async {
  let monitor = FakeMonitor()
  let started = ContinuousClock.now

  let value = await MacFirstUpdate.wait(
    timeout: .milliseconds(50), start: { monitor.start($0) }, stop: { monitor.stop() })

  #expect(value == nil)
  #expect(ContinuousClock.now - started >= .milliseconds(50))
  #expect(monitor.stopCount == 1)
  // A report after the deadline is ignored and does not stop the monitor again.
  monitor.deliver(1)
  #expect(monitor.stopCount == 1)
}

@Test func theProductionDeadlineIsTwoSeconds() {
  #expect(MacSystemNetworkInterfaceProbe.firstUpdateTimeout == .seconds(2))
}

@Test func cancellingTheWaitStopsTheMonitorAndReturnsNoReport() async {
  let monitor = FakeMonitor()
  let (started, startedContinuation) = AsyncStream.makeStream(of: Void.self)

  let task = Task {
    await MacFirstUpdate.wait(
      timeout: .seconds(60),
      start: { deliver in
        monitor.start(deliver)
        startedContinuation.yield()
      },
      stop: { monitor.stop() })
  }
  for await _ in started { break }
  task.cancel()

  #expect(await task.value == nil)
  #expect(monitor.stopCount == 1)
  monitor.deliver(1)
  #expect(monitor.stopCount == 1)
}

@Test func aWaitCancelledBeforeItStartsNeverStartsTheMonitor() async {
  let monitor = FakeMonitor()

  let task = Task {
    withUnsafeCurrentTask { $0?.cancel() }
    return await MacFirstUpdate.wait(
      timeout: .seconds(60), start: { monitor.start($0) }, stop: { monitor.stop() })
  }

  #expect(await task.value == nil)
  #expect(monitor.startCount == 0)
  #expect(monitor.stopCount == 1)
}

// MARK: - IPv4 link-local (owner decision O1, extended)

@Test func linkLocalIPv4AloneIsNoAddress() async throws {
  let probe = FakeProbe(records: [
    record("en0", .link), record("en0", .ipv4LinkLocal),
    record("en1", .ipv4LinkLocal), record("en1", .ipv6LinkLocal),
  ])

  let states = try await catalog(probe).entries().map(\.state)

  #expect(states == [.noAddress, .noAddress])
}

@Test func linkLocalIPv4WithARoutableAddressIsUp() async throws {
  let probe = FakeProbe(records: [
    record("en0", .ipv4LinkLocal), record("en0", .ipv4),
    record("en1", .ipv4LinkLocal), record("en1", .ipv6),
  ])

  let states = try await catalog(probe).entries().map(\.state)

  #expect(states == [.up, .up])
}

private func ipv4(_ text: String) -> sockaddr_in {
  var address = sockaddr_in()
  address.sin_family = sa_family_t(AF_INET)
  #expect(inet_pton(AF_INET, text, &address.sin_addr) == 1)
  return address
}

@Test func ipv4ScopeIsClassifiedByThePrefixOnly() {
  let family = MacSystemNetworkInterfaceProbe.ipv4Family
  #expect(family(ipv4("169.254.0.0")) == .ipv4LinkLocal)
  #expect(family(ipv4("169.254.255.255")) == .ipv4LinkLocal)
  // Either side of 169.254.0.0/16 is routable.
  #expect(family(ipv4("169.253.255.255")) == .ipv4)
  #expect(family(ipv4("169.255.0.0")) == .ipv4)
  #expect(family(ipv4("254.169.0.1")) == .ipv4)
  #expect(family(ipv4("10.0.0.1")) == .ipv4)
  #expect(family(ipv4("127.0.0.1")) == .ipv4)
}
