// Checks for the Launcher's link status (Sources/LinkStatus.swift). Built and run by
// test_launcher_interface_catalog.py; the launcher has no XCTest target.

import Foundation

@main
struct LinkStatusChecks {
  nonisolated(unsafe) static var failures: [String] = []
  nonisolated(unsafe) static var count = 0

  static func check(_ condition: Bool, _ message: String, line: Int = #line) {
    count += 1
    if !condition { failures.append("line \(line): \(message)") }
  }

  static let start = Date(timeIntervalSince1970: 1_000_000)
  static func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

  static func session(_ lines: [(TimeInterval, String)] = []) -> ClientSession {
    var session = ClientSession(startedAt: start)
    for (time, line) in lines { session.observe(line, at: at(time)) }
    return session
  }

  static func summary(
    _ session: ClientSession, _ time: TimeInterval, route: String? = nil,
    stuck: Set<String> = [], chosen: String = "", loopbackOnly: Bool = false
  ) -> LinkSummary {
    LinkSummary.make(
      session: session, now: at(time), route: route, stuck: stuck, chosen: chosen,
      loopbackOnly: loopbackOnly, label: { "<\($0)>" })
  }

  static func reading(_ received: UInt32, _ sent: UInt32, _ name: String = "en8") -> InterfaceReading {
    InterfaceReading(name: name, addresses: ["192.0.2.1"], received: received, sent: sent)
  }

  static let ready = "client ready (1920x1080)"
  static let gone = "client disconnected: failed (timeout.keepalive)"

  static func main() {
    sessions()
    summaries()
    stuckAdapters()
    routes()
    pipes()
    if failures.isEmpty {
      print("OK \(count) checks")
    } else {
      for failure in failures { print("FAIL \(failure)") }
      print("FAILED \(failures.count) of \(count) checks")
      exit(1)
    }
  }

  static func sessions() {
    check(!session().isConnected, "a running server alone is not a connection")
    check(session([(1, ready)]).isConnected, "ready connects")
    let ended = session([(1, ready), (9, gone)])
    check(!ended.isConnected && ended.waitingSince == at(9), "gone waits from then on")
    check(session([(1, ready), (9, ready), (9, gone)]).isConnected, "new ready before old gone")
    check(!session([(1, "x client ready (1x1)")]).isConnected, "only the server's own line counts")
    let failed = session([(1, "client handshake failed: timeout.handshake")])
    check(failed.handshakeFailed && !failed.isConnected, "handshake failure")
    check(
      !session([(1, "client handshake failed: timeout.handshake"), (2, ready), (3, gone)])
        .handshakeFailed, "a session clears the old handshake failure")
    let on = "secure keyboard entry is on in an app on this Mac; input stays here"
    check(session([(1, on)]).secureInput, "secure input on")
    check(!session([(1, on), (2, "secure keyboard entry is off again")]).secureInput, "and off")
  }

  static func summaries() {
    check(summary(session(), 5).level == .waiting, "a new server waits")
    check(summary(session(), 5).menuBarText == nil, "waiting is quiet")
    let missing = summary(session(), 30)
    check(missing.level == .attention && missing.menuBarText == "未連線", "then asks for attention")
    check(missing.offersClientRestart && !missing.offersAutomatic, "general advice")
    check(missing.details.count == 1, "always says what to do")

    let live = summary(session([(1, ready)]), 99, route: "en8")
    check(live.level == .connected && live.title == "Linux 已連上，走 <en8>", live.title)
    check(live.details.isEmpty, "healthy is short")
    check(summary(session([(1, ready)]), 99).title == "Linux 已連上", "an unknown route is left out")

    // 2026-12-28: the adapter hung and the server accepted only that adapter.
    let outage = summary(session(), 60, stuck: ["en8"], chosen: "en8")
    check(outage.level == .attention && outage.details.count == 2, "both causes are named")
    check(outage.details[0].contains("<en8>") && outage.details[0].contains("重插"), "replug advice")
    check(outage.offersAutomatic, "offers to accept every network")

    let backup = summary(session([(1, ready)]), 99, route: "en0", stuck: ["en8"])
    check(backup.level == .connected && backup.details.count == 1, "on Wi-Fi the dead cable is a note")
    check(
      summary(session([(1, ready)]), 99, route: "en8", stuck: ["en8"]).details.isEmpty,
      "the interface in use is never called stuck")
    let loopback = summary(session(), 60, chosen: "en8", loopbackOnly: true)
    check(loopback.details.count == 1 && !loopback.offersAutomatic, "loopback only explains itself")
  }

  static func stuckAdapters() {
    func run(_ samples: [(TimeInterval, InterfaceReading)]) -> Set<String> {
      var watch = ReceiveWatch()
      var last: Set<String> = []
      for (time, sample) in samples { last = watch.observe([sample], at: at(time)) }
      return last
    }
    let steps = stride(from: 0.0, through: 120, by: 5)
    check(run(steps.map { ($0, reading(0, 100 + UInt32($0))) }) == ["en8"], "sends, receives nothing")
    check(run(steps.map { ($0, reading(7, 100 + UInt32($0))) }) == ["en8"], "stops receiving later")
    check(run(steps.dropLast().map { ($0, reading(0, UInt32($0))) }).isEmpty, "not before the window")
    check(run(steps.map { ($0, reading(UInt32($0), UInt32($0))) }).isEmpty, "a working adapter")
    check(run(steps.map { ($0, reading(0, 100)) }).isEmpty, "an idle adapter is not stuck")
    check(
      run(steps.map { ($0, reading(0, $0 == 120 ? 3 : 100 + UInt32($0))) }).isEmpty,
      "counters that go back start over")
    check(run([(0, reading(0, 0)), (500, reading(0, 90))]).isEmpty, "a gap such as sleep starts over")
  }

  static func pipes() {
    let pipe = Pipe()
    let line = Data("[t] client ready (1x1)\n".utf8)
    pipe.fileHandleForWriting.write(line)
    // The writer stays open, as a running server does. A reader that waits for a full
    // buffer never returns, so the wait is bounded.
    let done = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var chunk: Data?
    Thread.detachNewThread {
      chunk = try? ServerPipe.nextChunk(from: pipe.fileHandleForReading)
      done.signal()
    }
    let arrived = done.wait(timeout: .now() + 5) == .success
    check(arrived && chunk == line, "a short line arrives while the server keeps running")
    guard arrived else { return }
    try? pipe.fileHandleForWriting.close()
    check((try? ServerPipe.nextChunk(from: pipe.fileHandleForReading)) == .some(nil), "then the end")
  }

  static func routes() {
    let table = """
      Active Internet connections (including servers)
      Proto Recv-Q Send-Q  Local Address          Foreign Address        (state)
      tcp46      0      0  *.24800                *.*                    LISTEN
      tcp4       0      0  192.0.2.1.24800        192.0.2.2.47374        ESTABLISHED
      tcp4       0      0  198.51.100.5.50000     198.51.100.9.24800     ESTABLISHED
      tcp4       0      0  198.51.100.5.24800     198.51.100.9.41000     FIN_WAIT_1
      """
    check(LinkRoute.localAddresses(netstat: table, port: 24800) == ["192.0.2.1"], "local side, live only")
    check(LinkRoute.localAddresses(netstat: "", port: 24800).isEmpty, "empty table")
    let readings = [
      InterfaceReading(name: "en0", addresses: ["198.51.100.5"], received: 1, sent: 1),
      InterfaceReading(name: "en8", addresses: ["192.0.2.1"], received: 1, sent: 1),
    ]
    check(LinkRoute.interface(for: ["192.0.2.1"], in: readings) == "en8", "address to interface")
    check(
      LinkRoute.interface(for: ["192.0.2.1", "198.51.100.5"], in: readings) == nil,
      "two candidates are not guessed")
    check(LinkRoute.interface(for: [], in: readings) == nil, "no connection, no route")
  }
}
