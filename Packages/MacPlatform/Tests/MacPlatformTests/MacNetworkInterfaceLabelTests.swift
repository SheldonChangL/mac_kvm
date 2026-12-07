import Darwin
import Foundation
import Testing

@testable import MacPlatform

// M4-NETIF-014: the catalog labels each interface so the Launcher can show the usable
// physical ones first. A fake probe supplies the SystemConfiguration details (hardware kind,
// hardware port name, router presence, media status); no test reads this machine's network.

private let nameRule: @Sendable (String) -> Bool = { candidate in
  candidate != "auto"
    && candidate.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,14}$", options: .regularExpression)
      != nil
}

private let upRunning = UInt32(IFF_UP | IFF_RUNNING)

private final class DetailsProbe: MacNetworkInterfaceProbe, @unchecked Sendable {
  let records: [MacInterfaceAddressRecord]
  let paths: [MacPathInterface<String>]
  let details: [String: MacInterfaceSystemDetails]
  private let lock = NSLock()
  private var askedNames: [[String]] = []

  init(
    records: [MacInterfaceAddressRecord], paths: [MacPathInterface<String>] = [],
    details: [String: MacInterfaceSystemDetails] = [:]
  ) {
    self.records = records
    self.paths = paths
    self.details = details
  }

  var asked: [[String]] { lock.withLock { askedNames } }

  func addressRecords() throws(MacNetworkInterfaceCatalogError) -> [MacInterfaceAddressRecord] {
    records
  }

  func pathInterfaces() async -> [MacPathInterface<String>] { paths }

  func systemDetails(names: [String]) -> [String: MacInterfaceSystemDetails] {
    lock.withLock { askedNames.append(names) }
    return details
  }
}

private func record(
  _ name: String, _ family: MacInterfaceAddressRecord.Family, flags: UInt32 = upRunning
) -> MacInterfaceAddressRecord {
  MacInterfaceAddressRecord(name: name, flags: flags, family: family)
}

private func entries(_ probe: DetailsProbe) async throws -> [MacNetworkInterfaceEntry] {
  try await MacNetworkInterfaceCatalog(probe: probe, isValidName: nameRule).entries()
}

/// The owner's setup: the company network on Wi-Fi and a direct cable on a USB adapter that
/// the path monitor does not offer (no router), plus an idle Thunderbolt port.
private let ownerSetup = DetailsProbe(
  records: [
    record("en0", .ipv4), record("en8", .ipv4), record("en1", .link),
    record("lo0", .ipv4, flags: upRunning | UInt32(IFF_LOOPBACK)),
  ],
  paths: [MacPathInterface(name: "en0", kind: .wifi, handle: "en0")],
  details: [
    "en0": MacInterfaceSystemDetails(
      hardwareKind: .wifi, displayName: "Wi-Fi", linkActive: true, defaultRoute: true),
    "en8": MacInterfaceSystemDetails(
      hardwareKind: .wiredEthernet, displayName: "USB 10/100/1000 LAN", linkActive: true,
      defaultRoute: false),
    "en1": MacInterfaceSystemDetails(
      hardwareKind: .wiredEthernet, displayName: "Thunderbolt 1", linkActive: false,
      defaultRoute: false),
  ])

@Test func detailsLabelTheCompanyNetworkAndTheDirectCable() async throws {
  #expect(
    try await entries(ownerSetup) == [
      MacNetworkInterfaceEntry(
        name: "en0", kind: .wifi, state: .up, displayName: "Wi-Fi", defaultRoute: true,
        linkActive: true),
      MacNetworkInterfaceEntry(
        name: "en1", kind: .wiredEthernet, state: .noAddress, displayName: "Thunderbolt 1",
        defaultRoute: false, linkActive: false),
      MacNetworkInterfaceEntry(
        name: "en8", kind: .wiredEthernet, state: .up, displayName: "USB 10/100/1000 LAN",
        defaultRoute: false, linkActive: true),
      MacNetworkInterfaceEntry(name: "lo0", kind: .loopback, state: .up),
    ])
}

@Test func pathMonitorKindAndLoopbackFlagWinOverTheHardwareKind() async throws {
  let probe = DetailsProbe(
    records: [
      record("en0", .ipv4), record("lo0", .ipv4, flags: upRunning | UInt32(IFF_LOOPBACK)),
      record("bridge0", .link), record("utun0", .ipv6),
    ],
    paths: [MacPathInterface(name: "en0", kind: .other, handle: "en0")],
    details: [
      "en0": MacInterfaceSystemDetails(hardwareKind: .wiredEthernet),
      "lo0": MacInterfaceSystemDetails(hardwareKind: .wifi),
      "bridge0": MacInterfaceSystemDetails(hardwareKind: .other),
    ])

  let kinds = Dictionary(uniqueKeysWithValues: try await entries(probe).map { ($0.name, $0.kind) })

  #expect(kinds == ["en0": .other, "lo0": .loopback, "bridge0": .other, "utun0": .unknown])
}

@Test func detailsAreAskedOnlyForListedNames() async throws {
  let probe = DetailsProbe(records: [
    record("en1", .ipv4), record("-x", .ipv4), record("auto", .ipv4), record("en0", .ipv4),
  ])

  _ = try await entries(probe)

  #expect(probe.asked == [["en0", "en1"]])
}

@Test func unsafeDisplayNamesAreOmitted() async throws {
  let hostile = [
    "", " Wi-Fi", "Wi-Fi ", "Wi\u{0}Fi", "Wi\nFi", "Wi\tFi", "\u{202E}iF-iW", "Wi\u{200B}Fi",
    "Wi\u{7F}Fi", "Wi\u{2028}Fi", String(repeating: "x", count: 65),
  ]
  var details: [String: MacInterfaceSystemDetails] = [:]
  var records: [MacInterfaceAddressRecord] = []
  for (index, name) in hostile.enumerated() {
    details["en\(index)"] = MacInterfaceSystemDetails(displayName: name)
    records.append(record("en\(index)", .ipv4))
  }
  details["ok0"] = MacInterfaceSystemDetails(displayName: String(repeating: "x", count: 64))
  details["ok1"] = MacInterfaceSystemDetails(displayName: "Ethernet Adapter (en4) <b>")
  records += [record("ok0", .ipv4), record("ok1", .ipv4)]

  let listed = try await entries(DetailsProbe(records: records, details: details))

  #expect(listed.filter { $0.name.hasPrefix("en") }.allSatisfy { $0.displayName == nil })
  #expect(listed.first { $0.name == "ok0" }?.displayName == String(repeating: "x", count: 64))
  #expect(listed.first { $0.name == "ok1" }?.displayName == "Ethernet Adapter (en4) <b>")
}

@Test func jsonAddsOptionalFieldsAndKeepsSchemaVersionOne() async throws {
  let json = MacNetworkInterfaceCatalogOutput.json(try await entries(ownerSetup))

  #expect(
    json
      == #"{"interfaces":["#
      + #"{"defaultRoute":true,"displayName":"Wi-Fi","kind":"wifi","linkActive":true,"#
      + #""name":"en0","state":"up"},"#
      + #"{"defaultRoute":false,"displayName":"Thunderbolt 1","kind":"wiredEthernet","#
      + #""linkActive":false,"name":"en1","state":"noAddress"},"#
      + #"{"defaultRoute":false,"displayName":"USB 10/100/1000 LAN","kind":"wiredEthernet","#
      + #""linkActive":true,"name":"en8","state":"up"},"#
      + #"{"kind":"loopback","name":"lo0","state":"up"}"#
      + #"],"schemaVersion":1}"#)
  #expect(MacNetworkInterfaceCatalogOutput.schemaVersion == 1)
}

@Test func textOutputIsUnchangedByDetails() async throws {
  #expect(
    MacNetworkInterfaceCatalogOutput.text(try await entries(ownerSetup))
      == """
      en0  wifi           up
      en1  wiredEthernet  noAddress
      en8  wiredEthernet  up
      lo0  loopback       up

      """)
}

@Test func systemConfigurationTypesMapToKinds() {
  #expect(MacSystemNetworkInterfaceProbe.hardwareKind(interfaceType: "IEEE80211") == .wifi)
  #expect(MacSystemNetworkInterfaceProbe.hardwareKind(interfaceType: "Ethernet") == .wiredEthernet)
  #expect(MacSystemNetworkInterfaceProbe.hardwareKind(interfaceType: "WWAN") == .cellular)
  for other in ["Bridge", "Bond", "VLAN", "Bluetooth", "FireWire", "PPP", ""] {
    #expect(MacSystemNetworkInterfaceProbe.hardwareKind(interfaceType: other) == .other)
  }
}

@Test func routerPresenceIsReadWithoutTheRouterValue() {
  let services: [[String: Any]] = [
    ["InterfaceName": "en0", "Router": "router-placeholder"],
    ["InterfaceName": "en8"],
    ["Router": "router-placeholder"],
    ["InterfaceName": 5, "Router": "router-placeholder"],
    ["InterfaceName": "utun0", "Router": "router-placeholder"],
  ]

  #expect(MacSystemNetworkInterfaceProbe.routerInterfaces(services: services) == ["en0", "utun0"])
}
