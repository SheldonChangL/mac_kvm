// What the Launcher tells the user about the link to the Linux client: whether a client is
// connected, over which interface, and what to do when it is not. "The server runs" and "a
// client is connected" are different facts, and only the second one is shown as healthy.
//
// No SwiftUI here, so tests/LinkStatusChecks.swift can build it with swiftc. Interface names
// and addresses stay in this process: they are shown in the window and never logged.
import Darwin
import Foundation

enum ServerPipe {
  /// The bytes the server has written so far, or `nil` at the end. Waits only while there are
  /// none: `FileHandle.read(upToCount:)` waits for the full count, so a short status line
  /// stayed unread and the window showed an old state.
  static func nextChunk(from handle: FileHandle) throws -> Data? {
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
      let count = Darwin.read(handle.fileDescriptor, &buffer, buffer.count)
      if count > 0 { return Data(buffer[..<count]) }
      if count == 0 { return nil }
      if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
  }
}

/// The client's state, read from the server's own status lines.
struct ClientSession: Equatable, Sendable {
  /// Every "client ready" is followed by exactly one "client disconnected". A new client's
  /// "ready" can be printed before the old one's "disconnected", so the lines are counted.
  private var ready = 0
  private var gone = 0
  /// Since when no client is connected; `nil` while one is.
  private(set) var waitingSince: Date?
  private(set) var hasDisconnected = false
  /// A client reached the server but did not finish the handshake since the last session.
  private(set) var handshakeFailed = false
  private(set) var secureInput = false

  init(startedAt: Date) { waitingSince = startedAt }

  var isConnected: Bool { ready > gone }

  /// `message` is a server line without its timestamp.
  mutating func observe(_ message: String, at now: Date) {
    if message.hasPrefix("client ready (") {
      ready += 1
      handshakeFailed = false
      waitingSince = nil
    } else if message.hasPrefix("client disconnected: ") {
      gone += 1
      hasDisconnected = true
      if !isConnected { waitingSince = now }
    } else if message.hasPrefix("client handshake failed: ")
      || message.hasPrefix("connection refused before the handshake: ")
    {
      if !isConnected { handshakeFailed = true }
    } else if message == "secure keyboard entry is on in an app on this Mac; input stays here" {
      secureInput = true
    } else if message == "secure keyboard entry is off again" {
      secureInput = false
    }
  }
}

/// One reading of an interface that has a link and an IPv4 address.
struct InterfaceReading: Equatable, Sendable {
  let name: String
  let addresses: Set<String>
  let received: UInt32
  let sent: UInt32

  static func current() -> [InterfaceReading] {
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0 else { return [] }
    defer { freeifaddrs(head) }
    var addresses: [String: Set<String>] = [:]
    var counters: [String: (UInt32, UInt32)] = [:]
    var next = head
    while let entry = next?.pointee {
      next = entry.ifa_next
      let flags = Int32(bitPattern: entry.ifa_flags)
      guard flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0, let address = entry.ifa_addr
      else { continue }
      let name = String(cString: entry.ifa_name)
      switch Int32(address.pointee.sa_family) {
      case AF_LINK:
        guard let data = entry.ifa_data?.assumingMemoryBound(to: if_data.self).pointee else { continue }
        counters[name] = (data.ifi_ipackets, data.ifi_opackets)
      case AF_INET:
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(
          address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0,
          NI_NUMERICHOST) == 0
        else { continue }
        addresses[name, default: []].insert(String(cString: host))
      default: continue
      }
    }
    return addresses.compactMap { name, list in
      counters[name].map {
        InterfaceReading(name: name, addresses: list, received: $0.0, sent: $0.1)
      }
    }.sorted { $0.name < $1.name }
  }
}

/// Finds interfaces that have a link and send, but receive nothing: a USB adapter that hangs
/// still reports an active link, so neither macOS nor the server sees it as gone.
struct ReceiveWatch: Sendable {
  static let window: TimeInterval = 120
  static let minimumSent: UInt32 = 5

  private struct Mark {
    var since: Date
    var received: UInt32
    var sent: UInt32
  }
  private var marks: [String: Mark] = [:]
  private var last: Date?

  /// Adds one sample and returns the names of the interfaces that look stuck.
  mutating func observe(_ readings: [InterfaceReading], at now: Date) -> Set<String> {
    // After a sleep or a stall of this app the old marks say nothing about now.
    if let last, now.timeIntervalSince(last) > Self.window / 2 || now < last { marks = [:] }
    last = now
    marks = marks.filter { name, _ in readings.contains { $0.name == name } }
    var stuck: Set<String> = []
    for reading in readings {
      // Any received packet, or counters that went back (a replugged adapter), starts over.
      guard let mark = marks[reading.name], mark.received == reading.received,
        reading.sent >= mark.sent
      else {
        marks[reading.name] = Mark(since: now, received: reading.received, sent: reading.sent)
        continue
      }
      if now.timeIntervalSince(mark.since) >= Self.window,
        reading.sent - mark.sent >= Self.minimumSent
      {
        stuck.insert(reading.name)
      }
    }
    return stuck
  }
}

/// Which interface the live connection uses, from the kernel's TCP table.
enum LinkRoute {
  /// The local addresses of the established connections to `port` in `netstat -anp tcp`.
  static func localAddresses(netstat: String, port: Int) -> Set<String> {
    var found: Set<String> = []
    for line in netstat.split(separator: "\n") {
      let fields = line.split(separator: " ", omittingEmptySubsequences: true)
      guard fields.count >= 6, fields[0].hasPrefix("tcp"), fields[5] == "ESTABLISHED",
        let dot = fields[3].lastIndex(of: "."), fields[3][fields[3].index(after: dot)...] == "\(port)"
      else { continue }
      found.insert(String(fields[3][..<dot]))
    }
    return found
  }

  /// `nil` unless exactly one interface fits: after a cable is pulled the dead connection
  /// stays in the table next to the new one, and a guess would name the wrong one.
  static func interface(for local: Set<String>, in readings: [InterfaceReading]) -> String? {
    let names = readings.filter { !$0.addresses.isDisjoint(with: local) }.map(\.name)
    return names.count == 1 ? names[0] : nil
  }

  static func current(port: Int, readings: [InterfaceReading]) -> String? {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/netstat")
    process.arguments = ["-anp", "tcp"]
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let table = String(decoding: data, as: UTF8.self)
    return interface(for: localAddresses(netstat: table, port: port), in: readings)
  }
}

/// The one answer the window, the menu bar and the menu show.
struct LinkSummary: Equatable, Sendable {
  enum Level: Equatable, Sendable { case idle, waiting, connected, attention, failed }

  /// How long a missing client counts as "still connecting". The client retries at most
  /// 15 seconds apart, so a healthy one is back before this.
  static let patience: TimeInterval = 30

  var level: Level
  var title: String
  var details: [String] = []
  /// The server accepts only the chosen interface, and that may be why nobody is connected.
  var offersAutomatic = false
  var offersClientRestart = false

  var menuBarText: String? { level == .attention ? "未連線" : nil }

  static func make(
    session: ClientSession, now: Date, route: String?, stuck: Set<String>, chosen: String,
    loopbackOnly: Bool = false, label: (String) -> String
  ) -> LinkSummary {
    let stuckNames = stuck.sorted().map(label).joined(separator: "、")
    let secure = "有 App 正在使用安全鍵盤輸入（例如密碼欄），滑鼠暫時過不去 Linux。"

    guard let since = session.waitingSince, !session.isConnected else {
      var summary = LinkSummary(level: .connected, title: "Linux 已連上")
      if let route { summary.title += "，走 \(label(route))" }
      if session.secureInput { summary.details.append(secure) }
      // Only a note: the link in use works.
      if !stuck.isEmpty, let route, !stuck.contains(route) {
        summary.details.append("\(stuckNames) 有接上但收不到資料，可能卡住了。要走這條線請重插那張網卡。")
      }
      return summary
    }

    if now.timeIntervalSince(since) < patience {
      return LinkSummary(
        level: .waiting, title: session.hasDisconnected ? "連線中斷，等 Linux 重新連上…" : "等待 Linux 連線…")
    }

    var summary = LinkSummary(level: .attention, title: "Linux 沒有連上")
    if session.hasDisconnected {
      summary.title += "（\(since.formatted(date: .omitted, time: .shortened)) 中斷）"
    }
    if loopbackOnly {
      summary.details.append("目前設定為只接受本機連線，Linux 連不進來。請到「進階」關閉。")
      return summary
    }
    if !stuck.isEmpty {
      summary.details.append("\(stuckNames) 有接上但收不到資料，可能卡住了。請重插 Mac 上的那張網卡；只重插網路線沒有用。")
    }
    if !chosen.isEmpty {
      summary.details.append("目前只接受從 \(label(chosen)) 進來的連線，Linux 改走其他網路會被拒絕。")
      summary.offersAutomatic = true
    }
    if session.handshakeFailed {
      summary.details.append("有裝置連過來但沒有完成連線。請確認螢幕名稱相同，且 Linux 信任這台 Mac 的憑證。")
    }
    if summary.details.isEmpty {
      summary.details.append("請確認 Linux 已開機並連上網路，再試著重啟 Linux client。")
    }
    summary.offersClientRestart = true
    return summary
  }
}
