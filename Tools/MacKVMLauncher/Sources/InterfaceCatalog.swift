// The Launcher's view of `MacKVM interfaces --json` (M4-NETIF-008) and the picker filter and
// labels of M4-NETIF-014. No SwiftUI here, so tests/InterfaceCatalogChecks.swift can build it
// alone with swiftc.
import Foundation

struct InterfaceEntry: Decodable, Identifiable, Sendable {
  enum Kind: String, Codable, Sendable {
    case wifi, wiredEthernet, cellular, loopback, other, unknown

    var known: Self? { self == .unknown ? nil : self }

    var label: String {
      switch self {
      case .wifi: "Wi-Fi"
      case .wiredEthernet: "有線乙太網路"
      case .cellular: "行動網路"
      case .loopback: "Loopback"
      case .other: "其他"
      case .unknown: "未知"
      }
    }
  }

  enum State: String, Decodable, Sendable {
    case up, noAddress, down

    var label: String {
      switch self {
      case .up: "可用"
      case .noAddress: "沒有 IP"
      case .down: "未連線"
      }
    }
  }

  let name: String
  let kind: Kind
  let state: State
  // Optional in schema version 1 (M4-NETIF-014); an older MacKVM binary leaves them out.
  let displayName: String?
  let defaultRoute: Bool?
  let linkActive: Bool?
  var id: String { name }

  init(
    name: String, kind: Kind, state: State, displayName: String? = nil,
    defaultRoute: Bool? = nil, linkActive: Bool? = nil
  ) {
    self.name = name
    self.kind = kind
    self.state = state
    self.displayName = displayName
    self.defaultRoute = defaultRoute
    self.linkActive = linkActive
  }

  // The standalone launcher follows KVMCore.InterfaceName's contract.
  static func isValidName(_ name: String) -> Bool {
    name != "auto" && name.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._-]{0,14}\z"#,
      options: .regularExpression) != nil
  }

  // The same rule as MacPlatform's MacNetworkInterfaceEntry.isValidDisplayName.
  static func isValidDisplayName(_ text: String) -> Bool {
    guard (1...64).contains(text.count), text.utf8.count <= 256,
      text.first?.isWhitespace == false, text.last?.isWhitespace == false
    else { return false }
    return text.unicodeScalars.allSatisfy { scalar in
      switch scalar.properties.generalCategory {
      case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse,
        .unassigned:
        false
      default:
        scalar == " " || !scalar.properties.isWhitespace
      }
    }
  }

  /// Shown by default: Wi-Fi or wired Ethernet that is up (with or without an address) and
  /// whose media is not reported inactive. Everything else waits behind "Show all".
  var isPreferred: Bool {
    (kind == .wifi || kind == .wiredEthernet) && state != .down && linkActive != false
  }

  /// Whether the interface has a link, so a route hint means something: not down, media
  /// not inactive, and with unknown media only when it has an address.
  var hasLink: Bool {
    switch (state, linkActive) {
    case (.down, _), (_, false?): false
    case (.noAddress, nil): false
    default: true
    }
  }

  /// "Wi-Fi（en0） · 可用 · 預設路由". The route hint appears only while there is a link.
  var label: String {
    var parts = ["\(displayName ?? kind.label)（\(name)）", state.label]
    if hasLink, let defaultRoute {
      parts.append(defaultRoute ? "預設路由" : "僅直連（無路由器）")
    }
    return parts.joined(separator: " · ")
  }
}

struct InterfaceDocument: Decodable, Sendable {
  let schemaVersion: Int
  let interfaces: [InterfaceEntry]

  static func read(from binary: URL) throws -> [InterfaceEntry] {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = binary
    process.arguments = ["interfaces", "--json"]
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
      throw CocoaError(.fileReadUnknown)
    }
    return try decode(data)
  }

  /// Schema version 1, with or without the M4-NETIF-014 fields. A duplicate or invalid name,
  /// or an unsafe display name, rejects the whole document.
  static func decode(_ data: Data) throws -> [InterfaceEntry] {
    let document = try JSONDecoder().decode(Self.self, from: data)
    guard document.schemaVersion == 1,
      Set(document.interfaces.map(\.name)).count == document.interfaces.count,
      document.interfaces.allSatisfy({ InterfaceEntry.isValidName($0.name) }),
      document.interfaces.allSatisfy({
        $0.displayName.map(InterfaceEntry.isValidDisplayName) ?? true
      })
    else { throw CocoaError(.fileReadCorruptFile) }
    return document.interfaces
  }
}

/// Which catalog entries the picker lists (M4-NETIF-014).
enum InterfacePicker {
  /// The preferred entries plus the saved one, or every entry with `showAll`; catalog order.
  static func visible(_ entries: [InterfaceEntry], saved: String, showAll: Bool)
    -> [InterfaceEntry]
  {
    showAll ? entries : entries.filter { $0.isPreferred || $0.name == saved }
  }

  /// How many entries the default list leaves out.
  static func hiddenCount(_ entries: [InterfaceEntry], saved: String) -> Int {
    entries.count - visible(entries, saved: saved, showAll: false).count
  }
}
