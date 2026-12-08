import AppKit
import BarrierCompatibility
import CoreGraphics
import Foundation
import KVMContracts
import KVMCore
import MacPlatform

@main
struct MacKVMApplication {
  static func main() {
    guard let configuration = ServerConfiguration.parse(Array(CommandLine.arguments.dropFirst()))
    else {
      print(ServerConfiguration.usage)
      exit(64)
    }
    let store = MacServerIdentityStore(label: configuration.identityLabel)
    switch configuration.command {
    case .forgetIdentity:
      do {
        try store.remove()
        report("server identity removed; clients must trust the next one")
        exit(0)
      } catch {
        report("could not remove the server identity: \(error)")
        exit(1)
      }
    case .fingerprint:
      reportFingerprint(loadIdentity(store))
      exit(0)
    case .interfaces(let json):
      listInterfaces(json: json)
    case .permissionProbe:
      // One fresh process, so TCC is asked again rather than an in-process cache (#414).
      // The parent kills it after 0.75 s; this ends it even if the parent is gone.
      alarm(5)
      let reading = EventTapPermissionService().preflight()
      FileHandle.standardOutput.write(Data(EventTapPermissionProbe.output(reading).utf8))
      exit(0)
    case .serve:
      serve(configuration, store: store)
    #if DEBUG
      case .smoke:
        SmokeDriver.run(configuration, identity: loadIdentity(store))
    #endif
    }
  }

  /// `MacKVM interfaces [--json]` (M4-NETIF-003). Stdout carries only the listing; a failure
  /// writes one fixed line to stderr. Names never reach `report`.
  private static func listInterfaces(json: Bool) -> Never {
    let catalog = MacNetworkInterfaceCatalog(
      probe: MacSystemNetworkInterfaceProbe(), isValidName: { InterfaceName.isValid($0) })
    Task {
      let status = await MacNetworkInterfaceCatalogOutput.run(
        catalog, json: json,
        standardOutput: { FileHandle.standardOutput.write(Data($0.utf8)) },
        standardError: { FileHandle.standardError.write(Data($0.utf8)) })
      exit(status)
    }
    dispatchMain()
  }

  private static func serve(_ configuration: ServerConfiguration, store: MacServerIdentityStore)
    -> Never
  {
    let permissions = EventTapPermissionService()
    guard permissions.preflight() == .ready else {
      _ = permissions.requestMissingAccess()
      report(
        "Input Monitoring and Accessibility are required for the event tap;"
          + " grant them and retry")
      exit(77)
    }
    // This process's Accessibility and post-event reads are cached after the first call, so
    // the watch reads through a fresh child (#414). It must work before the tap goes in.
    guard let probe = EventTapPermissionProbe.ofCurrentExecutable() else {
      report("could not confirm input permissions (the permission probe is unavailable)")
      exit(EventTapRevocationHandler.unconfirmedStatus)
    }
    switch probe.run(deadline: EventTapPermissionProbe.launchTimeout) {
    case .reading(.ready):
      break
    case .reading(.unconfirmed):
      report("could not confirm input permissions (the permission probe failed)")
      exit(EventTapRevocationHandler.unconfirmedStatus)
    case .reading:
      report(
        "Input Monitoring and Accessibility are required for the event tap;"
          + " grant them and retry")
      exit(77)
    case .failed(let reason):
      report("could not confirm input permissions (the permission probe failed: \(reason))")
      exit(EventTapRevocationHandler.unconfirmedStatus)
    }
    let freshPermissions = FreshEventTapReadiness(
      inProcess: { permissions.preflight() }, probe: { probe.run() }, report: { report($0) })
    guard let desktop = MacDesktop.bounds(), let mouse = MacMouseCapture(bounds: desktop) else {
      report("no usable display")
      exit(1)
    }
    let identity = loadIdentity(store)
    reportFingerprint(identity)
    if !MacDesktop.allowCursorHidingInBackground() {
      report("the cursor cannot be hidden while another app is frontmost; it stays visible")
    }

    let suppressor = LocalEventSuppressor(
      filter: .live(), isEmergencyEscape: { EmergencyEscape.isChordKey($0) })
    let secureInput = SecureInputWatch()
    guard
      let runtime = ServerRuntime(
        configuration: configuration, identity: identity, desktop: desktop,
        suppressor: suppressor, cursor: CursorRestorer(),
        clipboard: ServerClipboard(MacPasteboardAdapter()),
        inputCapturable: { secureInput.allowsCapture() })
    else { exit(1) }
    let input = InputTap(coordinator: runtime.coordinator, suppressor: suppressor, mouse: mouse)
    // At the HID level a swallowed motion never reaches the window server, and
    // the emergency chord's Delete release still arrives (owner run).
    let tap = MacEventTap(location: .cghidEventTap) { type, event in input.handle(type, event) }
    guard
      let lifecycle = EventTapLifecycle(
        control: MacEventTapControl(tap: tap), restartBudget: 10)
    else { exit(1) }
    // Signals, listener failures and a revocation can race: the first status wins.
    let stopLatch = FirstStatusLatch()
    // The tap goes first, so nothing new is captured while the session
    // drains; local input never depends on the network.
    let stopWithStatus: @Sendable (InputLifecycleTrigger, Int32) -> Void = { trigger, status in
      lifecycle.terminate()
      guard stopLatch.claim(status) else { return }
      if Thread.isMainThread {
        runtime.effects.showCursor()
      } else {
        DispatchQueue.main.sync { runtime.effects.showCursor() }
      }
      Task {
        await runtime.shutdown(trigger)
        report("stopped; input is local")
        flushReports()
        exit(status)
      }
    }
    let stop: @Sendable (InputLifecycleTrigger) -> Void = { stopWithStatus($0, 0) }
    let fail: @Sendable (String) -> Void = { reason in
      report("stopping: \(reason)")
      stop(.termination)
    }
    input.attach(lifecycle, onFailure: fail)
    // A supervised listener that finds the port in use exits 69 (M4-NETIF-004).
    runtime.onFailure { reason, status in
      report("stopping: \(reason)")
      stopWithStatus(.termination, status)
    }
    do {
      try lifecycle.start()
    } catch {
      report("the event tap could not be created: \(error.code)")
      flushReports()
      exit(77)
    }
    // A permission revoked while the tap is installed makes macOS hold keys and clicks
    // back system-wide, and the tap callback (the emergency chord too) stops running
    // (M2-001-FOLLOWUP-001). The handler removes the tap from the watch's queue first,
    // re-checks once, and stops with a hard exit deadline.
    let revocation = EventTapRevocationHandler(
      removeTap: { lifecycle.terminate() },
      stopSuppression: { suppressor.tapFailed() },
      recheck: { freshPermissions.read() },
      report: { report($0) },
      stop: { stopWithStatus(.termination, $0) },
      exit: { status in
        flushReports(timeout: .milliseconds(200))
        exit(stopLatch.status ?? status)
      },
      after: { delay, work in
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + delay) {
          work()
        }
      })
    let permissionWatch = EventTapPermissionWatch(
      readiness: { freshPermissions.read() }, onRevoked: { revocation.handle($0) })
    permissionWatch.start()
    let signals = installSignalHandlers(stop)
    let sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
    ) { _ in
      runtime.coordinator.dispatch(.lifecycle(.sleep))
      report("system sleep: input is local")
    }
    Task {
      do throws(CoreError) {
        try await runtime.start()
        report(
          "move the pointer across the \(configuration.edge.rawValue) edge to control the client")
        report("Control+Option+Command+Return returns input to this Mac at any time")
      } catch {
        lifecycle.terminate()
        report("could not listen: \(error.code)")
        flushReports()
        exit(69)
      }
    }
    withExtendedLifetime(
      (signals, sleepObserver, tap, input, runtime, lifecycle, permissionWatch)
    ) {
      CFRunLoopRun()
    }
    exit(0)
  }

  /// Reports when secure keyboard entry starts or stops blocking input capture. Blocking is
  /// immediate; capture returns only after secure input has been off for 500 ms, so an app
  /// that flaps it costs one pair of lines, not one per tick (M2-035-FOLLOWUP-001, #419).
  final class SecureInputWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var gate = SecureInputGate(releaseDelay: .milliseconds(500))

    func allowsCapture() -> Bool {
      let secure = MacSecureInput.isEnabled
      let time = uptime()
      let (allows, transition) = lock.withLock { gate.observe(secure: secure, at: time) }
      switch transition {
      case .blocked:
        report("secure keyboard entry is on in an app on this Mac; input stays here")
      case .released:
        report("secure keyboard entry is off again")
      case nil:
        break
      }
      return allows
    }
  }

  static func loadIdentity(_ store: MacServerIdentityStore) -> MacServerIdentity {
    do {
      return try store.loadOrCreate()
    } catch {
      report("the server identity is unavailable: \(error)")
      exit(1)
    }
  }

  static func reportFingerprint(_ identity: MacServerIdentity) {
    let digest = [UInt8](identity.certificateSHA256)
    report(
      "server certificate SHA-256: "
        + digest.map { String(format: "%02X", $0) }.joined(separator: ":"))
    if let line = BarrierTrustedServerEntry.line(sha256: digest) {
      report("Barrier client trust line (SSL/Fingerprints/TrustedServers.txt): \(line)")
    }
  }

  /// SIGINT and SIGTERM stop the server through the lifecycle path.
  static func installSignalHandlers(_ stop: @escaping @Sendable (InputLifecycleTrigger) -> Void)
    -> [any DispatchSourceSignal]
  {
    [SIGINT, SIGTERM].map { number in
      signal(number, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
      source.setEventHandler { stop(.termination) }
      source.resume()
      return source
    }
  }
}
