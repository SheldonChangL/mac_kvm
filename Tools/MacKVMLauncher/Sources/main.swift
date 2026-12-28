// MacKVM Launcher: a small SwiftUI app that keeps the server settings, starts and
// stops the bundled `MacKVM serve` process, shows its log, and restarts the Linux
// client over ssh. The server itself is unchanged; this app only builds its
// command line.
import AppKit
import ApplicationServices
import SwiftUI

// MARK: - Settings

struct LauncherSettings: Codable, Equatable {
  var role = "server"
  var clientName = "user-HP-ProBook"
  var edge = "right"
  var port = 24800
  private(set) var interfaceName = ""
  private(set) var interfaceKind: InterfaceEntry.Kind?
  var allowInterfaceFallback = false
  var loopbackOnly = false
  var identityLabel = "MacKVM E2E dev BA52FA10-ED49-48E9-B3C8-B63240AC44FD"
  /// Empty = the MacKVM binary inside this app bundle.
  var serverBinary = ""
  var clientSSHHost = "jetubuntu"
  var clientRestartCommand = "pkill -x barrierc"
  var autoStartServer = false

  private enum CodingKeys: String, CodingKey {
    case role, clientName, edge, port, interfaceKind, allowInterfaceFallback, loopbackOnly
    case identityLabel, serverBinary, clientSSHHost, clientRestartCommand, autoStartServer
    case interfaceName = "interface"
  }

  private enum LegacyCodingKeys: String, CodingKey { case interfaceName }

  init() {}

  // Missing keys keep their defaults, so older or partial files still load.
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let d = LauncherSettings()
    let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
    interfaceName = try c.decodeIfPresent(String.self, forKey: .interfaceName)
      ?? legacy.decodeIfPresent(String.self, forKey: .interfaceName) ?? ""
    if let kind = try c.decodeIfPresent(String.self, forKey: .interfaceKind) {
      interfaceKind = InterfaceEntry.Kind(rawValue: kind)?.known
    }
    allowInterfaceFallback = try c.decodeIfPresent(Bool.self, forKey: .allowInterfaceFallback) ?? false
    role = try c.decodeIfPresent(String.self, forKey: .role) ?? d.role
    clientName = try c.decodeIfPresent(String.self, forKey: .clientName) ?? d.clientName
    edge = try c.decodeIfPresent(String.self, forKey: .edge) ?? d.edge
    port = try c.decodeIfPresent(Int.self, forKey: .port) ?? d.port
    loopbackOnly = try c.decodeIfPresent(Bool.self, forKey: .loopbackOnly) ?? d.loopbackOnly
    identityLabel = try c.decodeIfPresent(String.self, forKey: .identityLabel) ?? d.identityLabel
    serverBinary = try c.decodeIfPresent(String.self, forKey: .serverBinary) ?? d.serverBinary
    clientSSHHost = try c.decodeIfPresent(String.self, forKey: .clientSSHHost) ?? d.clientSSHHost
    clientRestartCommand =
      try c.decodeIfPresent(String.self, forKey: .clientRestartCommand) ?? d.clientRestartCommand
    autoStartServer = try c.decodeIfPresent(Bool.self, forKey: .autoStartServer) ?? d.autoStartServer
  }

  var arguments: [String] {
    var a = ["serve", "--client", clientName, "--edge", edge, "--port", String(port)]
    if !interfaceName.isEmpty {
      a.append("--interface=\(interfaceName)")
      if allowInterfaceFallback { a.append("--allow-interface-fallback") }
    }
    if loopbackOnly { a.append("--loopback-only") }
    if !identityLabel.isEmpty { a += ["--identity-label", identityLabel] }
    return a
  }

  mutating func selectInterface(_ entry: InterfaceEntry?) {
    let name = entry?.name ?? ""
    if name != interfaceName { interfaceKind = nil }
    interfaceName = name
    interfaceKind = entry?.kind.known ?? interfaceKind
    if name.isEmpty { allowInterfaceFallback = false }
  }

  func interfaceKindChanged(_ entry: InterfaceEntry?) -> Bool {
    guard let original = interfaceKind, let current = entry?.kind.known else {
      return false
    }
    return current != original
  }

  func validationError() -> String? {
    let ok = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
    if clientName.isEmpty || clientName.count > 64
      || clientName.unicodeScalars.contains(where: { !ok.contains($0) })
    {
      return "Client 名稱只能用英數字、- 和 _（1–64 字）"
    }
    if !interfaceName.isEmpty {
      if !InterfaceEntry.isValidName(interfaceName) {
        return "網路介面名稱無效"
      }
      if loopbackOnly { return "指定網路介面與只接受本機連線不能同時使用" }
    }
    if !(1...65535).contains(port) { return "連接埠要在 1–65535" }
    return nil
  }
}

enum ConfigFiles {
  static let home = FileManager.default.homeDirectoryForCurrentUser
  /// Where the app saves its own settings.
  static let saved = home.appendingPathComponent("Library/Application Support/MacKVM/config.json")
  /// A hand-written settings file the app offers to apply when it differs.
  static let external = home.appendingPathComponent(".config/mackvm/config.json")

  static func load(_ url: URL) throws -> LauncherSettings? {
    do {
      return try JSONDecoder().decode(LauncherSettings.self, from: Data(contentsOf: url))
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return nil
    }
  }

  static func save(_ s: LauncherSettings, to url: URL) throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let e = JSONEncoder()
    e.outputFormatting = [.prettyPrinted, .sortedKeys]
    try e.encode(s).write(to: url, options: .atomic)
  }
}

enum LauncherInterfaceStatus: String {
  case unknown = "status unknown"
  case listening = "listening on the chosen interface"
  case strictNotListening = "strict: the chosen interface is unavailable; not listening"
  case waitingBeforeFallback = "the chosen interface is unavailable; waiting before fallback"
  case fallbackListening = "fallback: listening on all interfaces"
  case clientConnectedDuringFallback = "a client connected during fallback"
  case restored = "the chosen interface is back; listening on it again"
  case liveOnOtherInterface = "the live session did not arrive on the chosen interface"
  case unconfirmedNotListening = "the chosen interface is unavailable; not listening"

  var warning: Bool {
    switch self {
    case .unknown, .listening, .restored: false
    default: true
    }
  }

  /// What the user reads. The raw values stay the server's exact lines.
  var displayText: String {
    switch self {
    case .unknown: "介面狀態未知（status unknown）"
    case .listening: "正在指定的介面等待連線"
    case .strictNotListening, .unconfirmedNotListening: "指定的介面無法使用，目前不接受連線"
    case .waitingBeforeFallback: "指定的介面無法使用，即將退回所有介面"
    case .fallbackListening: "指定的介面無法使用，暫時接受所有介面的連線"
    case .clientConnectedDuringFallback, .liveOnOtherInterface: "目前的連線不是從指定的介面進來"
    case .restored: "指定的介面已恢復"
    }
  }

  /// The server accepts connections on every interface, although one is chosen.
  var acceptsAnyInterface: Bool {
    switch self {
    case .fallbackListening, .clientConnectedDuringFallback: true
    default: false
    }
  }
}

struct ServerOutput {
  private var fragment = Data()
  private(set) var interfaceStatus = LauncherInterfaceStatus.unknown
  private(set) var session = ClientSession(startedAt: Date())

  mutating func append(_ data: Data) -> [String] {
    fragment.append(data)
    guard let end = fragment.lastIndex(of: 0x0A) else { return [] }
    let lines = fragment[..<end].split(separator: 0x0A).map { String(decoding: $0, as: UTF8.self) }
    fragment.removeSubrange(...end)
    for line in lines {
      let message = Self.message(from: line)
      if let status = LauncherInterfaceStatus(rawValue: message) { interfaceStatus = status }
      session.observe(message, at: Date())
    }
    return lines
  }

  static func message(from line: String) -> String {
    guard line.hasPrefix("["), let separator = line.range(of: "] ") else { return line }
    return String(line[separator.upperBound...])
  }
}

enum LauncherServerExit {
  static func failure(status: Int32, reason: Process.TerminationReason) -> String? {
    if reason == .exit, status == 0 { return nil }
    if reason == .exit, status == 77 {
      return "分享失敗（代碼 77）：權限缺少或在分享中被撤銷。請在系統設定開啟「輔助使用」和「輸入監控」，再按開始分享。"
    }
    if reason == .exit, status == 75 {
      return "分享已停止（代碼 75）：讀取輸入權限時暫時失敗，輸入已回到這台 Mac。請再按開始分享。"
    }
    if reason == .exit, status == 78 {
      return "分享已停止（代碼 78）：無法確認輸入權限（權限檢查程式失敗），已停止分享，輸入已回到這台 Mac。若剛重新建置過 MacKVM，請再按開始分享。"
    }
    if reason == .uncaughtSignal { return "分享異常中止（訊號 \(status)）" }
    return "分享失敗（代碼 \(status)）"
  }
}

// MARK: - Process control

@MainActor
final class ServerController: ObservableObject {
  @Published var settings: LauncherSettings
  @Published var log: [String] = []
  @Published var pendingExternal: LauncherSettings?
  @Published var notice: String?
  @Published private(set) var savedConfigUnreadable = false
  @Published private(set) var serverFailure: String?
  @Published private(set) var isStopping = false

  @Published private(set) var interfaces: [InterfaceEntry]?
  @Published private(set) var interfaceError: String?
  @Published private(set) var interfaceStatus = LauncherInterfaceStatus.unknown
  @Published private var activeSettings: LauncherSettings?
  /// The link to the client; refreshed by server lines and by `watchLink`.
  @Published private(set) var link = LinkSummary(level: .idle, title: "未分享")
  private var route: String?
  private var stuckInterfaces: Set<String> = []
  private var linkWatch: Task<Void, Never>?
  private var catalogRequest: UUID?
  private var serverOutput = ServerOutput()
  private var process: Process?
  private var restartSettings: LauncherSettings?

  func refreshInterfaces() async {
    let request = UUID()
    catalogRequest = request
    let url = binaryURL
    let result = await Task.detached { try InterfaceDocument.read(from: url) }.result
    guard !Task.isCancelled, request == catalogRequest, url == binaryURL else { return }
    switch result {
    case .success(let entries):
      interfaces = entries
      interfaceError = nil
      updateLink()
    case .failure:
      interfaces = nil
      interfaceError = "無法讀取網路介面。請確認 Server 程式後重新整理。"
    }
  }

  func invalidateInterfaces() {
    catalogRequest = nil
    interfaces = nil
    interfaceError = nil
  }

  var running: Bool { activeSettings != nil }
  var usesNamedInterface: Bool { activeSettings?.interfaceName.isEmpty == false }
  var interfaceWarning: Bool { usesNamedInterface && interfaceStatus.warning }
  var canReturnToChosen: Bool { usesNamedInterface && interfaceStatus == .liveOnOtherInterface }
  var shareStatus: String { link.title }

  private func updateLink() {
    var next: LinkSummary
    if isStopping {
      next = LinkSummary(level: .idle, title: "正在停止分享…")
    } else if let activeSettings {
      next = LinkSummary.make(
        session: serverOutput.session, now: Date(), route: route, stuck: stuckInterfaces,
        chosen: interfaceStatus.acceptsAnyInterface ? "" : activeSettings.interfaceName,
        loopbackOnly: activeSettings.loopbackOnly,
        label: { name in
          let entry = self.interfaces?.first { $0.name == name }
          return entry.map { "\($0.displayName ?? $0.kind.label)（\(name)）" } ?? name
        })
    } else {
      next = serverFailure == nil
        ? LinkSummary(level: .idle, title: "未分享")
        : LinkSummary(level: .failed, title: "分享失敗")
    }
    if next != link { link = next }
  }

  /// Samples the interfaces while the server runs. Nothing here is logged.
  private func watchLink(port: Int) {
    linkWatch?.cancel()
    route = nil
    stuckInterfaces = []
    linkWatch = Task { [weak self] in
      var watch = ReceiveWatch()
      while !Task.isCancelled {
        let (readings, route) = await Task.detached {
          let readings = InterfaceReading.current()
          return (readings, LinkRoute.current(port: port, readings: readings))
        }.value
        guard !Task.isCancelled, let self else { return }
        self.stuckInterfaces = watch.observe(readings, at: Date())
        self.route = route
        self.updateLink()
        try? await Task.sleep(for: .seconds(5))
      }
    }
  }

  /// Drops the interface restriction and restarts the server. The user asks for this: the
  /// server then accepts connections on every network.
  func acceptAnyInterface() {
    settings.selectInterface(nil)
    restartToApply()
  }

  var hasPendingServerChanges: Bool {
    guard let activeSettings else { return false }
    return activeSettings.arguments != settings.arguments || activeSettings.serverBinary != settings.serverBinary
  }

  var selectedInterface: InterfaceEntry? {
    interfaces?.first { $0.name == settings.interfaceName }
  }

  func selectInterface(named name: String) {
    let selected = interfaces?.first { $0.name == name }
    guard name.isEmpty || selected != nil else { return }
    settings.selectInterface(selected)
    save()
  }

  init() {
    settings = LauncherSettings()
    do {
      if let saved = try ConfigFiles.load(ConfigFiles.saved) { settings = saved }
    } catch {
      savedConfigUnreadable = true
    }
    do {
      if let external = try ConfigFiles.load(ConfigFiles.external), external != settings {
        pendingExternal = external
      }
    } catch {
      notice = "無法讀取外部設定檔。"
    }
    if settings.autoStartServer, pendingExternal == nil, !savedConfigUnreadable { start() }
  }

  var binaryURL: URL {
    Self.binaryURL(for: settings)
  }

  private static func binaryURL(for settings: LauncherSettings) -> URL {
    if settings.serverBinary.isEmpty {
      return Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/MacKVM")
    }
    return URL(fileURLWithPath: settings.serverBinary)
  }

  func save(replacingUnreadable: Bool = false) {
    guard !savedConfigUnreadable || replacingUnreadable else { return }
    do {
      try ConfigFiles.save(settings, to: ConfigFiles.saved)
      savedConfigUnreadable = false
      notice = "已儲存到 \(ConfigFiles.saved.path)"
    } catch { notice = "儲存失敗：\(error.localizedDescription)" }
  }

  func applyExternal() {
    guard let ext = pendingExternal else { return }
    settings = ext
    pendingExternal = nil
    save(replacingUnreadable: true)
  }

  func importFile() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    guard panel.runModal() == .OK, let url = panel.url else { return }
    if let s = try? ConfigFiles.load(url) {
      settings = s
      save(replacingUnreadable: true)
    } else {
      notice = "這個檔案不是有效的設定檔"
    }
  }

  func exportFile() {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = "mackvm-config.json"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      try ConfigFiles.save(settings, to: url)
      notice = "已匯出到 \(url.path)"
    } catch { notice = "匯出失敗：\(error.localizedDescription)" }
  }

  func start() {
    guard !running, !savedConfigUnreadable else { return }
    launch(settings, saveSettings: true)
  }

  private func launch(_ requestedSettings: LauncherSettings, saveSettings: Bool) {
    if let err = requestedSettings.validationError() {
      notice = err
      return
    }
    let executable = Self.binaryURL(for: requestedSettings)
    guard FileManager.default.isExecutableFile(atPath: executable.path) else {
      notice = "找不到 server 執行檔：\(executable.path)"
      return
    }
    // The server runs as a child of this app, so macOS checks this app's
    // permissions. Ask here, where the system can show its own prompts.
    let ax = AXIsProcessTrustedWithOptions(
      [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    let listen = CGPreflightListenEventAccess() || CGRequestListenEventAccess()
    if !ax || !listen {
      notice = "請在「系統設定 → 隱私權與安全性」的「輔助使用」和「輸入監控」打開 MacKVM，再按開始分享。"
      openPrivacyPane(ax ? "Privacy_ListenEvent" : "Privacy_Accessibility")
      return
    }
    if saveSettings { save() }
    interfaceStatus = .unknown
    serverOutput = ServerOutput()
    serverFailure = nil
    let p = Process()
    p.executableURL = executable
    p.arguments = requestedSettings.arguments
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do {
      try p.run()
    } catch {
      serverFailure = "啟動失敗：\(error.localizedDescription)"
      updateLink()
      return
    }
    process = p
    activeSettings = requestedSettings
    append("— 啟動：MacKVM serve\n")
    updateLink()
    watchLink(port: requestedSettings.port)
    Task { await refreshInterfaces() }
    let reader = pipe.fileHandleForReading
    // One reader delivers complete lines in order, including the last state before exit.
    Task.detached { [weak self] in
      do {
        while let data = try reader.read(upToCount: 4096), !data.isEmpty {
          await self?.appendServerOutput(data)
        }
      } catch {
        await self?.append("— 無法讀取伺服器輸出\n")
      }
      p.waitUntilExit()
      await self?.serverDidExit(p)
    }
  }

  private func serverDidExit(_ finished: Process) {
    guard process === finished else { return }
    let restart = restartSettings
    restartSettings = nil
    process = nil
    activeSettings = nil
    isStopping = false
    interfaceStatus = .unknown
    linkWatch?.cancel()
    defer { updateLink() }
    let failure = LauncherServerExit.failure(status: finished.terminationStatus,
      reason: finished.terminationReason)
    serverFailure = failure
    if let failure {
      append("— \(failure)\n")
      return
    }
    append("— 已停止分享\n")
    if let restart { launch(restart, saveSettings: false) }
  }

  func openPrivacyPane(_ anchor: String) {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
      NSWorkspace.shared.open(url)
    }
  }

  func returnToChosenInterface() {
    guard canReturnToChosen, let activeSettings else { return }
    requestStop(restartWith: activeSettings)
  }

  func restartToApply() {
    guard hasPendingServerChanges else { return }
    if let error = settings.validationError() {
      notice = error
      return
    }
    save()
    requestStop(restartWith: settings)
  }

  func stop() {
    requestStop()
  }

  private func requestStop(restartWith settings: LauncherSettings? = nil) {
    if settings == nil { restartSettings = nil }
    guard !isStopping, let p = process, p.isRunning else { return }
    restartSettings = settings
    isStopping = true
    updateLink()
    p.interrupt()  // SIGINT, same as Ctrl-C: the server releases keys and restores the cursor.
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if p.isRunning { p.terminate() } }
  }

  func restartClient() {
    let host = settings.clientSSHHost
    let cmd = settings.clientRestartCommand
    append("— 重啟 client：ssh \(host) '\(cmd)'\n")
    Task.detached {
      let p = Process()
      p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
      p.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", host, cmd]
      let pipe = Pipe()
      p.standardOutput = pipe
      p.standardError = pipe
      var out = ""
      do {
        try p.run()
        p.waitUntilExit()
        out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        out += "— ssh 結束（代碼 \(p.terminationStatus)）；連上後狀態會變成「Linux 已連上」\n"
      } catch { out = "— ssh 失敗：\(error.localizedDescription)\n" }
      let text = out
      await MainActor.run { self.append(text) }
    }
  }

  private func append(_ text: String) {
    appendLines(text.split(separator: "\n").map(String.init))
  }

  private func appendServerOutput(_ data: Data) {
    appendLines(serverOutput.append(data))
    if interfaceStatus != serverOutput.interfaceStatus { interfaceStatus = serverOutput.interfaceStatus }
    // The route was sampled for the previous connection; the next sample names the new one.
    if !serverOutput.session.isConnected { route = nil }
    updateLink()
  }

  private func appendLines(_ lines: [String]) {
    guard !lines.isEmpty else { return }
    log.append(contentsOf: lines)
    if log.count > 2000 { log.removeFirst(log.count - 2000) }
  }
}

// MARK: - UI
//
// Design: the window is a plan view of the desk. The hero draws this Mac and the
// Linux screen as two slabs; the seam between them is the link the pointer
// crosses, and it lights cobalt while the client is connected. Clicking another side of
// the Mac slab moves the client there. Everything below the hero stays quiet.

enum Palette {
  static func dyn(_ light: UInt32, _ dark: UInt32) -> Color {
    Color(nsColor: NSColor(name: nil) { a in
      let v = a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
      return NSColor(
        srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
        blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    })
  }
  static let canvas = dyn(0xE9EDF1, 0x14181D)
  static let sheet = dyn(0xFFFFFF, 0x1D232A)
  static let ink = dyn(0x17212B, 0xE6ECF2)
  static let graphite = dyn(0x5E6B77, 0x93A1AE)
  static let hairline = dyn(0xD3DAE1, 0x2C343D)
  static let cobalt = dyn(0x2D5BE3, 0x6E93FF)
  static let live = dyn(0x12A06E, 0x3CCB93)
  static let warn = dyn(0xB45309, 0xF5A524)

  static func level(_ level: LinkSummary.Level) -> Color {
    switch level {
    case .idle: graphite.opacity(0.5)
    case .waiting: graphite
    case .connected: live
    case .attention: warn
    case .failed: .red
    }
  }
}

struct ContentView: View {
  @EnvironmentObject var c: ServerController
  @State private var showLog = false

  var body: some View {
    VStack(spacing: 0) {
      if let ext = c.pendingExternal { ExternalBanner(ext: ext) }
      if c.savedConfigUnreadable {
        Label("無法讀取已儲存的設定。請匯入有效的設定檔後再開始分享。", systemImage: "exclamationmark.triangle")
          .font(.callout)
          .foregroundStyle(.orange)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(12)
      }
      DeskPlan()
        .padding(.horizontal, 28).padding(.top, 22).padding(.bottom, 18)
      ControlStrip(showLog: $showLog)
        .padding(.horizontal, 28)
      if showLog {
        LogPane().padding(.horizontal, 28).padding(.top, 14)
      } else {
        // Scrolls, so a long status never pushes the window's content out of view.
        ScrollView {
          HStack(alignment: .top, spacing: 14) {
            ConnectionSheet()
            ClientSheet()
          }
          .padding(.horizontal, 28).padding(.top, 14)
        }
      }
      Spacer(minLength: 0)
      Footer().padding(.horizontal, 28).padding(.vertical, 14)
    }
    .frame(minWidth: 720, idealWidth: 760, minHeight: 640, idealHeight: 680)
    .background(Palette.canvas)
    .foregroundStyle(Palette.ink)
  }
}

// The hero: a plan view of the two screens and the link between them.
struct DeskPlan: View {
  @EnvironmentObject var c: ServerController
  @State private var pulse = false

  var body: some View {
    let edge = c.settings.edge
    let horizontal = edge == "left" || edge == "right"
    let connected = c.link.level == .connected
    let seamColor = connected ? Palette.cobalt : c.link.level == .attention ? Palette.warn : Palette.hairline
    GeometryReader { geo in
      let mac = CGSize(width: 220, height: 138)
      let linux = CGSize(width: 200, height: 124)
      let gap: CGFloat = 26
      let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
      let total = horizontal ? mac.width + gap + linux.width : mac.height + gap + linux.height
      let macCenter: CGPoint = {
        switch edge {
        case "left": CGPoint(x: center.x + total / 2 - mac.width / 2, y: center.y)
        case "top": CGPoint(x: center.x, y: center.y + total / 2 - mac.height / 2)
        case "bottom": CGPoint(x: center.x, y: center.y - total / 2 + mac.height / 2)
        default: CGPoint(x: center.x - total / 2 + mac.width / 2, y: center.y)
        }
      }()
      let offset: CGPoint = {
        let dx = mac.width / 2 + gap + linux.width / 2
        let dy = mac.height / 2 + gap + linux.height / 2
        switch edge {
        case "left": return CGPoint(x: -dx, y: 0)
        case "top": return CGPoint(x: 0, y: -dy)
        case "bottom": return CGPoint(x: 0, y: dy)
        default: return CGPoint(x: dx, y: 0)
        }
      }()
      let linuxCenter = CGPoint(x: macCenter.x + offset.x, y: macCenter.y + offset.y)
      let seam = CGPoint(
        x: macCenter.x + offset.x * (horizontal ? (mac.width / 2 + gap / 2) / offset.x : 0),
        y: macCenter.y + (horizontal ? 0 : offset.y * (mac.height / 2 + gap / 2) / offset.y))

      ZStack {
        // Seam: the edge the pointer crosses.
        Capsule()
          .fill(seamColor)
          .frame(width: horizontal ? 4 : 120, height: horizontal ? 90 : 4)
          .shadow(color: connected ? Palette.cobalt.opacity(pulse ? 0.55 : 0.15) : .clear, radius: 10)
          .position(seam)
          .animation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true), value: pulse)

        Slab(
          title: "這台 Mac", subtitle: Host.current().localizedName ?? "MacKVM server",
          symbol: "laptopcomputer", size: mac, emphasized: true
        )
        .position(macCenter)

        Slab(
          title: c.settings.clientName.isEmpty ? "Linux" : c.settings.clientName,
          subtitle: c.settings.clientSSHHost, symbol: "desktopcomputer", size: linux,
          emphasized: false
        )
        .position(linuxCenter)
        .animation(.spring(response: 0.45, dampingFraction: 0.8), value: edge)

        ForEach(["left", "right", "top", "bottom"].filter { $0 != edge }, id: \.self) { side in
          EdgeHandle(side: side)
            .position(handlePosition(side, macCenter: macCenter, mac: mac))
        }
      }
      .animation(.spring(response: 0.45, dampingFraction: 0.8), value: edge)
    }
    .frame(height: 250)
    .background(
      RoundedRectangle(cornerRadius: 14).fill(Palette.sheet)
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Palette.hairline))
    )
    .overlay(alignment: .topLeading) {
      Text(connected || !c.running
        ? "滑鼠從兩個螢幕相接的那條邊移出去，就會到 Linux。停止分享後可以換位置。"
        : "Linux 連上之前，滑鼠過不去。")
        .font(.callout).foregroundStyle(Palette.graphite)
        .padding(14)
    }
    .onAppear { pulse = true }
    .disabled(c.running)
  }

  private func handlePosition(_ side: String, macCenter: CGPoint, mac: CGSize) -> CGPoint {
    switch side {
    case "left": CGPoint(x: macCenter.x - mac.width / 2 - 14, y: macCenter.y)
    case "right": CGPoint(x: macCenter.x + mac.width / 2 + 14, y: macCenter.y)
    case "top": CGPoint(x: macCenter.x, y: macCenter.y - mac.height / 2 - 14)
    default: CGPoint(x: macCenter.x, y: macCenter.y + mac.height / 2 + 14)
    }
  }
}

struct Slab: View {
  let title: String
  let subtitle: String
  let symbol: String
  let size: CGSize
  let emphasized: Bool

  var body: some View {
    VStack(spacing: 6) {
      Image(systemName: symbol).font(.system(size: 26, weight: .light))
      Text(title).font(.system(.headline, design: .rounded))
        .lineLimit(1).truncationMode(.middle)
      Text(subtitle).font(.caption).foregroundStyle(Palette.graphite).lineLimit(1)
    }
    .padding(.horizontal, 10)
    .frame(width: size.width, height: size.height)
    .background(
      RoundedRectangle(cornerRadius: 10)
        .fill(emphasized ? Palette.canvas : Palette.sheet)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 10)
        .strokeBorder(
          emphasized ? Palette.ink.opacity(0.75) : Palette.graphite,
          style: StrokeStyle(lineWidth: emphasized ? 1.5 : 1, dash: emphasized ? [] : [5, 4]))
    )
  }
}

struct EdgeHandle: View {
  @EnvironmentObject var c: ServerController
  let side: String
  @State private var hover = false

  var body: some View {
    Button {
      c.settings.edge = side
      c.save()
    } label: {
      Image(systemName: "plus")
        .font(.system(size: 10, weight: .semibold))
        .frame(width: 20, height: 20)
        .background(Circle().fill(hover ? Palette.cobalt : Palette.sheet))
        .overlay(Circle().strokeBorder(hover ? Palette.cobalt : Palette.hairline))
        .foregroundStyle(hover ? Color.white : Palette.graphite)
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .help("把 Linux 放到\(["left": "左邊", "right": "右邊", "top": "上面", "bottom": "下面"][side] ?? side)")
    .accessibilityLabel("把 Linux 放到 \(side)")
  }
}

struct ControlStrip: View {
  @EnvironmentObject var c: ServerController
  @Binding var showLog: Bool

  var body: some View {
    HStack(spacing: 14) {
      Button {
        c.running ? c.stop() : c.start()
      } label: {
        HStack(spacing: 8) {
          Image(systemName: c.running ? "stop.fill" : "play.fill")
          Text(c.running ? "停止分享" : "開始分享")
        }
        .font(.system(.body, design: .rounded).weight(.semibold))
        .padding(.horizontal, 18).padding(.vertical, 9)
        .background(Capsule().fill(c.running ? Palette.ink : Palette.cobalt))
        .foregroundStyle(c.running ? Palette.sheet : Color.white)
      }
      .buttonStyle(.plain)
      .keyboardShortcut(.return, modifiers: .command)
      .disabled(c.isStopping || c.savedConfigUnreadable)

      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 6) {
          Circle().fill(Palette.level(c.link.level)).frame(width: 8, height: 8)
          Text(c.link.title).font(.subheadline.weight(.medium))
        }
        .accessibilityElement(children: .combine)
        if let failure = c.serverFailure {
          Text(failure).font(.caption).foregroundStyle(.red)
        }
        ForEach(c.link.details, id: \.self) { detail in
          Text(detail).font(.caption)
            .foregroundStyle(c.link.level == .attention ? Palette.warn : Palette.graphite)
            .fixedSize(horizontal: false, vertical: true)
        }
        if c.interfaceWarning {
          Label(c.interfaceStatus.displayText, systemImage: "exclamationmark.triangle")
            .font(.caption).foregroundStyle(Palette.warn)
        }
        if c.link.offersAutomatic || c.link.offersClientRestart {
          HStack(spacing: 8) {
            if c.link.offersAutomatic {
              Button("改成接受所有網路並重新啟動") { c.acceptAnyInterface() }
                .help("同一個網路上的其他裝置也能嘗試連線")
            }
            if c.link.offersClientRestart {
              Button("重啟 Linux client") { c.restartClient() }
            }
          }
          .controlSize(.small)
        }
        if c.canReturnToChosen {
          Button("中斷並回到指定介面") { c.returnToChosenInterface() }
            .disabled(c.isStopping)
        }
        if c.hasPendingServerChanges {
          Button("重新啟動以套用設定") { c.restartToApply() }
            .disabled(c.isStopping)
        }
      }
      Spacer()
      Picker("", selection: $showLog) {
        Text("設定").tag(false)
        Text("記錄").tag(true)
      }
      .pickerStyle(.segmented)
      .frame(width: 140)
      .labelsHidden()
    }
  }
}

struct SheetBox<Content: View>: View {
  let title: String
  @ViewBuilder var content: Content
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(title).font(.system(.subheadline, design: .rounded).weight(.semibold))
      content
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .topLeading)
    .background(
      RoundedRectangle(cornerRadius: 12).fill(Palette.sheet)
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.hairline))
    )
  }
}

struct Field<Content: View>: View {
  let label: String
  var hint: String? = nil
  @ViewBuilder var content: Content
  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(label).font(.caption).foregroundStyle(Palette.graphite)
      content
      if let hint { Text(hint).font(.caption2).foregroundStyle(Palette.graphite) }
    }
  }
}

struct ConnectionSheet: View {
  @EnvironmentObject var c: ServerController
  @State private var advanced = false
  @State private var showAllInterfaces = false
  var body: some View {
    SheetBox(title: "這台 Mac") {
      Field(label: "Linux 的螢幕名稱", hint: "要跟 Linux client 的 --name 一樣") {
        TextField("", text: $c.settings.clientName).textFieldStyle(.roundedBorder)
      }
      .disabled(c.running)
      Field(label: "連接埠") {
        TextField("", value: $c.settings.port, format: .number.grouping(.never))
          .textFieldStyle(.roundedBorder).frame(width: 100)
      }
      .disabled(c.running)
      Field(label: "網路介面") {
        Picker("網路介面", selection: Binding(
          get: { c.settings.interfaceName }, set: { c.selectInterface(named: $0) }
        )) {
          Text("Automatic（自動）").tag("")
          ForEach(InterfacePicker.visible(
            c.interfaces ?? [], saved: c.settings.interfaceName, showAll: showAllInterfaces
          )) { entry in
            // verbatim: names come from the catalog, never parsed as Markdown or localized.
            Text(verbatim: entry.label).tag(entry.name)
          }
          if !c.settings.interfaceName.isEmpty && c.selectedInterface == nil {
            Text("已儲存的介面（未列出）").tag(c.settings.interfaceName)
          }
        }
        if c.interfaces != nil, !c.settings.interfaceName.isEmpty, c.selectedInterface?.state != .up {
          Text("已選的介面目前無法使用或沒有可用 IP。")
            .font(.caption).foregroundStyle(.orange)
        }
        if let all = c.interfaces {
          let hidden = InterfacePicker.hiddenCount(all, saved: c.settings.interfaceName)
          if showAllInterfaces || hidden > 0 {
            Toggle(showAllInterfaces ? "顯示所有介面" : "顯示所有介面（另有 \(hidden) 個）",
              isOn: $showAllInterfaces)
              .font(.caption)
          }
        }
        Button("重新整理介面") { Task { await c.refreshInterfaces() } }
        if let error = c.interfaceError { Text(error).foregroundStyle(.red) }
        if c.settings.interfaceKindChanged(c.selectedInterface) {
          Text("介面種類已改變；名稱不代表固定裝置，請確認選擇。").foregroundStyle(.orange)
        }
        Toggle("允許退回所有網路介面", isOn: Binding(
          get: { c.settings.allowInterfaceFallback },
          set: { c.settings.allowInterfaceFallback = $0; c.save() }
        ))
          .disabled(c.settings.interfaceName.isEmpty)
        Text("開啟後，指定介面無法使用時可能在其他網路上接受連線。")
          .font(.caption).foregroundStyle(.orange)
      }
      .disabled(c.isStopping || c.savedConfigUnreadable)
      Toggle("開啟 App 時自動開始分享", isOn: $c.settings.autoStartServer)
        .disabled(c.running)
      DisclosureGroup("進階", isExpanded: $advanced) {
        VStack(alignment: .leading, spacing: 10) {
          Toggle("只接受本機連線", isOn: $c.settings.loopbackOnly)
          Field(label: "憑證身分標籤", hint: "換掉會產生新憑證，Linux 要重新信任") {
            TextField("", text: $c.settings.identityLabel).textFieldStyle(.roundedBorder)
          }
          Field(label: "Server 程式（留空用 App 內建）") {
            TextField("", text: $c.settings.serverBinary).textFieldStyle(.roundedBorder)
          }
        }
        .padding(.top, 8)
      }
      .font(.callout)
      .disabled(c.running)
    }
    .task { await c.refreshInterfaces() }
    .onChange(of: c.binaryURL) { c.invalidateInterfaces() }
    .onSubmit { c.save() }
  }
}

struct ClientSheet: View {
  @EnvironmentObject var c: ServerController
  var body: some View {
    SheetBox(title: "Linux client") {
      Field(label: "SSH 主機") {
        TextField("", text: $c.settings.clientSSHHost).textFieldStyle(.roundedBorder)
      }
      Field(label: "重啟指令", hint: "例如 systemctl --user restart mackvm-client") {
        TextField("", text: $c.settings.clientRestartCommand).textFieldStyle(.roundedBorder)
      }
      Button {
        c.restartClient()
      } label: {
        Label("重啟 Linux client", systemImage: "arrow.clockwise")
      }
      .help("滑鼠卡住或不動時先按這個")
    }
    .onSubmit { c.save() }
  }
}

struct LogPane: View {
  @EnvironmentObject var c: ServerController
  @State private var diagOnly = false
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Toggle("只看 DIAG", isOn: $diagOnly).toggleStyle(.checkbox)
        Spacer()
        Button("複製全部") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(c.log.joined(separator: "\n"), forType: .string)
        }
        Button("清除") { c.log.removeAll() }
      }
      ScrollViewReader { proxy in
        ScrollView {
          let lines = diagOnly ? c.log.filter { $0.contains("DIAG") } : c.log
          LazyVStack(alignment: .leading, spacing: 2) {
            if lines.isEmpty {
              Text("開始分享後，server 的訊息會出現在這裡。")
                .foregroundStyle(Palette.graphite).padding(.vertical, 20)
            }
            ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
              Text(line)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(line.contains("DIAG") ? Palette.cobalt : Palette.ink)
                .textSelection(.enabled).id(i)
            }
          }
          .padding(12)
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: c.log.count) { _, n in proxy.scrollTo(n - 1, anchor: .bottom) }
      }
      .frame(minHeight: 220)
      .background(
        RoundedRectangle(cornerRadius: 12).fill(Palette.sheet)
          .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.hairline))
      )
    }
  }
}

struct Footer: View {
  @EnvironmentObject var c: ServerController
  var body: some View {
    HStack(spacing: 14) {
      Text("⌃⌥⌘↩ 隨時把滑鼠鍵盤拉回這台 Mac")
        .font(.caption).foregroundStyle(Palette.graphite)
      if let n = c.notice {
        Text(n).font(.caption).foregroundStyle(Palette.cobalt).lineLimit(1)
          .onTapGesture { c.notice = nil }
      }
      Spacer()
      Button("匯入設定檔…") { c.importFile() }.buttonStyle(.link)
      Button("匯出設定檔…") { c.exportFile() }.buttonStyle(.link)
    }
    .font(.caption)
  }
}

struct ExternalBanner: View {
  @EnvironmentObject var c: ServerController
  let ext: LauncherSettings
  @State private var showDiff = false

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 10) {
        Image(systemName: "doc.badge.arrow.up").foregroundStyle(Palette.cobalt)
        Text("找到設定檔 ~/.config/mackvm/config.json，內容跟目前不同。").font(.callout)
        Spacer()
        Button(showDiff ? "收起" : "看差異") { showDiff.toggle() }.buttonStyle(.link)
        Button("略過") { c.pendingExternal = nil }
        Button("套用設定檔") { c.applyExternal() }.buttonStyle(.borderedProminent)
      }
      if showDiff {
        Text(diffText).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.graphite)
      }
    }
    .padding(.horizontal, 28).padding(.vertical, 12)
    .background(Palette.cobalt.opacity(0.08))
    .overlay(alignment: .bottom) { Rectangle().fill(Palette.hairline).frame(height: 1) }
  }

  var diffText: String {
    let a = c.settings, b = ext
    var lines: [String] = []
    func row(_ name: String, _ x: String, _ y: String) { if x != y { lines.append("\(name): \(x) → \(y)") } }
    row("clientName", a.clientName, b.clientName)
    row("edge", a.edge, b.edge)
    row("port", "\(a.port)", "\(b.port)")
    row("interface", a.interfaceName, b.interfaceName)
    row("interfaceKind", a.interfaceKind?.rawValue ?? "", b.interfaceKind?.rawValue ?? "")
    row("allowInterfaceFallback", "\(a.allowInterfaceFallback)", "\(b.allowInterfaceFallback)")
    row("loopbackOnly", "\(a.loopbackOnly)", "\(b.loopbackOnly)")
    row("identityLabel", a.identityLabel, b.identityLabel)
    row("serverBinary", a.serverBinary, b.serverBinary)
    row("clientSSHHost", a.clientSSHHost, b.clientSSHHost)
    row("clientRestartCommand", a.clientRestartCommand, b.clientRestartCommand)
    row("autoStartServer", "\(a.autoStartServer)", "\(b.autoStartServer)")
    return lines.joined(separator: "\n")
  }
}

// MARK: - Menu bar

struct MenuBarContent: View {
  @EnvironmentObject var c: ServerController
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    Text(c.shareStatus)
    if let failure = c.serverFailure { Text(failure) }
    ForEach(c.link.details, id: \.self) { Text($0) }
    if c.usesNamedInterface { Text(c.interfaceStatus.displayText) }
    if c.link.offersAutomatic {
      Button("改成接受所有網路並重新啟動") { c.acceptAnyInterface() }
    }
    if c.canReturnToChosen {
      Button("中斷並回到指定介面") { c.returnToChosenInterface() }.disabled(c.isStopping)
    }
    if c.hasPendingServerChanges {
      Button("重新啟動以套用設定") { c.restartToApply() }.disabled(c.isStopping)
    }
    Divider()
    Button(c.running ? "停止分享" : "開始分享") { c.running ? c.stop() : c.start() }
      .disabled(c.isStopping || c.savedConfigUnreadable)
    Button("重啟 Linux client") { c.restartClient() }
    Divider()
    Button("開啟 MacKVM 視窗…") { showMainWindow() }
    Divider()
    Button("結束 MacKVM（會停止分享）") { NSApp.terminate(nil) }
      .keyboardShortcut("q")
  }

  private func showMainWindow() {
    NSApp.setActivationPolicy(.regular)
    openWindow(id: "main")
    NSApp.activate(ignoringOtherApps: true)
  }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
  weak var controller: ServerController?
  private var observer: NSObjectProtocol?

  /// Closing the window keeps the app (and the server) running in the menu bar.
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

  func applicationDidFinishLaunching(_ notification: Notification) {
    observer = NotificationCenter.default.addObserver(
      forName: NSWindow.willCloseNotification, object: nil, queue: .main
    ) { note in
      guard let w = note.object as? NSWindow, w.identifier?.rawValue.hasPrefix("main") == true
      else { return }
      // Leave the Dock and live only in the menu bar.
      DispatchQueue.main.async { NSApp.setActivationPolicy(.accessory) }
    }
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
    NSApp.setActivationPolicy(.regular)
    return true
  }

  func applicationWillTerminate(_ notification: Notification) {
    MainActor.assumeIsolated { controller?.stop() }
    Thread.sleep(forTimeInterval: 1)
  }
}

@main
struct MacKVMLauncherApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
  @StateObject private var controller = ServerController()

  var body: some Scene {
    Window("MacKVM", id: "main") {
      ContentView()
        .environmentObject(controller)
        .onAppear { delegate.controller = controller }
    }
    .windowResizability(.contentMinSize)

    MenuBarExtra {
      MenuBarContent().environmentObject(controller)
    } label: {
      HStack {
        Image(systemName: menuBarSymbol)
        if let text = controller.link.menuBarText { Text(text) }
      }
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(controller.shareStatus)
    }
  }

  private var menuBarSymbol: String {
    if controller.serverFailure != nil { return "exclamationmark.triangle" }
    if controller.interfaceWarning { return "exclamationmark.network" }
    switch controller.link.level {
    case .connected: return "rectangle.connected.to.line.below"
    case .attention: return "exclamationmark.triangle"
    case .waiting: return "ellipsis.rectangle"
    case .idle, .failed: return "rectangle.on.rectangle"
    }
  }
}
