#if os(Linux)
  import CX11
  import Foundation
  import LinuxPlatform

  // M4-021-FOLLOWUP-002 (#405): the test process is its own composition root, so it calls
  // `XInitThreads()` before its first Xlib call, as the client does in production (plan a.3).
  // Suites run in parallel, and Xlib without it is not safe from several threads, even on
  // separate connections: the extension display lists that `_Xglobal_lock` guards are
  // process-wide. A lazy global runs it once; a concurrent first use waits for it.
  let xlibThreadsInitialized: Bool = XInitThreads() != 0

  /// The gate of every suite that talks to a live X server. It touches `xlibThreadsInitialized`
  /// whatever the environment, and Swift Testing evaluates suite conditions while it plans the
  /// run, before any test starts, so `XInitThreads()` runs first in every run. Each place that
  /// opens a display touches it too.
  func liveX11TestsEnabled() -> Bool {
    _ = xlibThreadsInitialized
    return LinuxPlatformSkeleton.x11TestsEnabled(environment: ProcessInfo.processInfo.environment)
  }
#endif
