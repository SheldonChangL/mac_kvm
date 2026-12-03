#if os(Linux)
  import CX11
  import Foundation

  // M4-021-FOLLOWUP-002 (#405): one process-wide lock for the Xlib steps that change libXext's
  // process-global Generic Event Extension (XGE) state.
  //
  // libXext (1.3.4 on Ubuntu 22.04) keeps one XGE display list for the whole process, behind the
  // global pointer `xge_info` in Xge.c:
  // - The first use of a libXext-based extension on a display (RandR, XTest) registers the
  //   display there: `XextAddDisplay` -> `xgeExtRegister` -> `_xgeFindDisplay`, which creates
  //   the list when `xge_info` is NULL.
  // - `XCloseDisplay` removes it again (`_xgeDpyClose`). When the last registered display
  //   closes, `_xgeDpyClose` frees the list and sets `xge_info` to NULL.
  // Creating, freeing and reading `xge_info` take no lock, not even after `XInitThreads()`
  // (`_Xglobal_lock` covers only the walk of the list). So one thread closing the last such
  // display while another registers or closes a display frees the list under the other
  // thread: it then reads through NULL (`xge_info->ndisplays`, a fault at 0x10), writes into
  // the freed block, or frees it twice. glibc aborts later, in whichever `malloc` or `free`
  // meets the damage, often in `XCloseDisplay`.
  //
  // The rule: every `XCloseDisplay`, and the first extension call on a newly opened display,
  // runs inside `serialized` (or through `close`). Later extension calls on a registered
  // display only look the display up, which `_Xglobal_lock` covers, so they need no lock here.
  // (Decoding a GenericEvent also reads `xge_info`; no backend selects one.)
  // The composition root still calls `XInitThreads()` before any display is opened.

  /// Serializes the Xlib steps that touch libXext's process-global XGE state.
  package enum XlibDisplayLifecycle {
    private static let lock = NSLock()

    /// Runs `body` while no other thread is inside `serialized` or `close`. Open a display and
    /// make its first extension call (`XRRQueryExtension`, `XTestQueryExtension`, ...) in one
    /// `body`; a display closed inside `body` is closed with `XCloseDisplay` directly. Never
    /// nest it, and never call `close` from `body`: the lock is not recursive.
    package static func serialized<T, E: Error>(_ body: () throws(E) -> T) throws(E) -> T {
      lock.lock()
      defer { lock.unlock() }
      return try body()
    }

    /// `XCloseDisplay(display)`, serialized with every other open and close.
    package static func close(_ display: OpaquePointer) {
      serialized { _ = XCloseDisplay(display) }
    }
  }
#endif
