// M4-NETIF-014: checks for the Launcher's interface catalog reader and picker filter
// (Sources/InterfaceCatalog.swift). Built and run by test_launcher_interface_catalog.py;
// the launcher itself is a single swiftc build with no XCTest target.

import Foundation

@main
struct InterfaceCatalogChecks {
  nonisolated(unsafe) static var failures: [String] = []
  nonisolated(unsafe) static var count = 0

  static func check(_ condition: Bool, _ message: String, line: Int = #line) {
    count += 1
    if !condition { failures.append("line \(line): \(message)") }
  }

  static func decode(_ json: String) -> [InterfaceEntry]? {
    try? InterfaceDocument.decode(Data(json.utf8))
  }

  static func entry(
    _ name: String, _ kind: InterfaceEntry.Kind, _ state: InterfaceEntry.State,
    display: String? = nil, route: Bool? = nil, link: Bool? = nil
  ) -> InterfaceEntry {
    InterfaceEntry(
      name: name, kind: kind, state: state, displayName: display, defaultRoute: route,
      linkActive: link)
  }

  static func main() {
    // Schema 1 without the M4-NETIF-014 fields still decodes (an older MacKVM binary).
    let old = decode(
      #"{"interfaces":[{"kind":"wifi","name":"en0","state":"up"}],"schemaVersion":1}"#)
    check(old?.count == 1 && old?.first?.displayName == nil, "old schema 1 decodes")

    // Schema 1 with the optional fields decodes them.
    let new = decode(
      #"{"interfaces":[{"defaultRoute":false,"displayName":"USB 10/100/1000 LAN","#
        + #""kind":"wiredEthernet","linkActive":true,"name":"en8","state":"up"}],"#
        + #""schemaVersion":1}"#)
    check(new?.first?.displayName == "USB 10/100/1000 LAN", "displayName decodes")
    check(new?.first?.defaultRoute == false, "defaultRoute decodes")
    check(new?.first?.linkActive == true, "linkActive decodes")

    // Strict validation: anything odd rejects the whole document, as before.
    let rejected = [
      #"{"interfaces":[],"schemaVersion":2}"#,
      #"{"interfaces":[{"kind":"wifi","name":"auto","state":"up"}],"schemaVersion":1}"#,
      #"{"interfaces":[{"kind":"wifi","name":"en0","state":"up"},"#
        + #"{"kind":"wifi","name":"en0","state":"up"}],"schemaVersion":1}"#,
      #"{"interfaces":[{"displayName":"Wi\nFi","kind":"wifi","name":"en0","state":"up"}],"#
        + #""schemaVersion":1}"#,
      #"{"interfaces":[{"displayName":"‮iF-iW","kind":"wifi","name":"en0","state":"up"}],"#
        + #""schemaVersion":1}"#,
      #"{"interfaces":[{"displayName":"","kind":"wifi","name":"en0","state":"up"}],"#
        + #""schemaVersion":1}"#,
      #"{"interfaces":[{"displayName":" Wi-Fi","kind":"wifi","name":"en0","state":"up"}],"#
        + #""schemaVersion":1}"#,
      #"{"interfaces":[{"displayName":""# + String(repeating: "x", count: 65)
        + #"","kind":"wifi","name":"en0","state":"up"}],"schemaVersion":1}"#,
      #"{"interfaces":[{"displayName":5,"kind":"wifi","name":"en0","state":"up"}],"#
        + #""schemaVersion":1}"#,
      #"{"interfaces":[{"defaultRoute":"yes","kind":"wifi","name":"en0","state":"up"}],"#
        + #""schemaVersion":1}"#,
      #"{"interfaces":[{"kind":"wifi","linkActive":1,"name":"en0","state":"up"}],"#
        + #""schemaVersion":1}"#,
      #"{"interfaces":[{"kind":"bridge","name":"en0","state":"up"}],"schemaVersion":1}"#,
    ]
    for json in rejected { check(decode(json) == nil, "rejects \(json)") }

    // The owner's Mac: company Wi-Fi, a direct cable, and the usual virtual interfaces.
    let all = [
      entry("anpi0", .unknown, .noAddress),
      entry("awdl0", .unknown, .noAddress),
      entry("bridge0", .other, .noAddress, display: "Thunderbolt Bridge", route: false, link: false),
      entry("en0", .wifi, .up, display: "Wi-Fi", route: true, link: true),
      entry("en1", .wiredEthernet, .noAddress, display: "Thunderbolt 1", route: false, link: false),
      entry("en4", .wiredEthernet, .noAddress, display: "Ethernet Adapter (en4)", link: false),
      entry("en8", .wiredEthernet, .up, display: "USB 10/100/1000 LAN", route: false, link: true),
      entry("en9", .wiredEthernet, .down, display: "USB LAN", route: false, link: true),
      entry("en10", .wiredEthernet, .noAddress),
      entry("lo0", .loopback, .up),
      entry("llw0", .unknown, .noAddress),
      entry("pdp_ip0", .cellular, .up),
      entry("utun0", .unknown, .noAddress),
    ]
    let names = { (list: [InterfaceEntry]) in list.map(\.name) }

    check(
      names(InterfacePicker.visible(all, saved: "", showAll: false)) == ["en0", "en8", "en10"],
      "default list: usable wifi and wired only")
    check(InterfacePicker.hiddenCount(all, saved: "") == 10, "hidden count")
    check(
      names(InterfacePicker.visible(all, saved: "utun0", showAll: false))
        == ["en0", "en8", "en10", "utun0"],
      "the saved interface stays visible")
    check(InterfacePicker.hiddenCount(all, saved: "utun0") == 9, "saved is not hidden")
    check(
      names(InterfacePicker.visible(all, saved: "", showAll: true)) == names(all),
      "show all keeps every interface in catalog order")
    check(
      names(InterfacePicker.visible(all, saved: "gone0", showAll: false))
        == ["en0", "en8", "en10"],
      "a saved name missing from the catalog adds nothing here")

    // Labels: friendly name and BSD name, state, and the route hint only while usable.
    check(all[3].label == "Wi-Fi（en0） · 可用 · 預設路由", "wifi label: \(all[3].label)")
    check(
      all[6].label == "USB 10/100/1000 LAN（en8） · 可用 · 僅直連（無路由器）",
      "direct cable label: \(all[6].label)")
    check(all[7].label == "USB LAN（en9） · 未連線", "down label: \(all[7].label)")
    check(all[8].label == "有線乙太網路（en10） · 沒有 IP", "no display name: \(all[8].label)")
    check(all[0].label == "未知（anpi0） · 沒有 IP", "unknown kind: \(all[0].label)")
    check(all[9].label == "Loopback（lo0） · 可用", "loopback: \(all[9].label)")

    // No route hint without a link: media inactive, or media unknown and no address.
    check(all[4].label == "Thunderbolt 1（en1） · 沒有 IP", "inactive port: \(all[4].label)")
    let inactiveUp = entry("en12", .wiredEthernet, .up, display: "USB LAN", route: false, link: false)
    check(inactiveUp.label == "USB LAN（en12） · 可用", "inactive media, up: \(inactiveUp.label)")
    let unknownMedia = entry("en11", .wiredEthernet, .noAddress, route: false)
    check(
      unknownMedia.label == "有線乙太網路（en11） · 沒有 IP",
      "unknown media, no address: \(unknownMedia.label)")
    let unknownMediaUp = entry("en13", .wiredEthernet, .up, route: true)
    check(
      unknownMediaUp.label == "有線乙太網路（en13） · 可用 · 預設路由",
      "unknown media, up keeps the hint: \(unknownMediaUp.label)")
    let activeNoAddress = entry("en14", .wiredEthernet, .noAddress, route: false, link: true)
    check(
      activeNoAddress.label == "有線乙太網路（en14） · 沒有 IP · 僅直連（無路由器）",
      "active media, no address keeps the hint: \(activeNoAddress.label)")

    if failures.isEmpty {
      print("OK \(count) checks")
    } else {
      for failure in failures { print("FAIL \(failure)") }
      print("FAILED \(failures.count) of \(count) checks")
      exit(1)
    }
  }
}
