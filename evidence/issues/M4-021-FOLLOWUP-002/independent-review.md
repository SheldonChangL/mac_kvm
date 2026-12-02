# M4-021-FOLLOWUP-002 Independent Review (Tier B)

Reviewer: fresh-context reviewer. PR #406 (issue #405), reviewed at `dd4dc48`. No Barrier or
Deskflow source was opened.

## Verdict

At `dd4dc48`: APPROVE, no blocker. Tier B. A separate security review is not needed. No TLS,
authentication, trust store or network input changed.

## What the reviewer ran

The C probe (`xge_race.c`, 8 threads × 300 iterations) in arm64 `swift:6.2.3-jammy`: 5 of 5 runs
crashed without the lock and 0 of 10 with it. The regression test was not rerun because it needs a
full Swift build.

## Checked by reading

- **Open paths.** Product code opens a display in exactly three places: the screen backend, the
  injector and the clipboard. In each one, the open and the first extension query run inside
  `serialized`.
- **Close paths.** Every `XCloseDisplay` either runs inside `serialized` or goes through
  `XlibDisplayLifecycle.close`.
- **Later extension calls.** `XRRSelectInput` and `XTestFake*` only run on displays that are
  already registered.
- **GenericEvent.** No XShape, XInput/XI2, Xinerama, `XGenericEvent` or `XGetEventData` is used,
  so GenericEvent is never selected.
- **Test helpers.** `XTestClient` registers RandR under the lock. The other helpers do not use
  extensions.
- **`XInitThreads`.** Production calls it first in `ClientBootstrap`, and an existing test pins
  that. The test process calls it through the live-X11 suite condition.
- **Locks.** No nesting and no re-entry. The only order is ScreenSession `lock`, then the
  lifecycle lock.
- **Status-file reads without the lock.** These are safe: writes go to an `O_EXCL` temp file,
  then fsync, then `renameat`. The forced-overlap RED, which failed 5 of 5 times, is convincing.
- **Evidence.** The numbers match the files: full Xvfb loop 298/2 before and 300/0 after, C probe
  20/20 before and 0/20 after, regression test 20/20 failing before and 50/50 passing after.
- **Privacy.** No privacy leaks.

## Findings and dispositions

| # | Severity | Finding | Disposition |
| --- | --- | --- | --- |
| F1 | Medium, pre-existing, product | The production `mackvm-client status` still takes the shared lock. A dialog poll that overlaps the `connected` write makes the writer skip it, and the file stays stale. | Out of scope. Tracked in #407 (M4-NETIF-013). |
| F2 | Low | If the Xlib IO error handler parks a thread inside `serialized` or `close`, that thread holds the global lock forever. | Accepted and documented in the PR as a known limit. Production has one X server, and a close on a dead connection already parked before this change. |
| F3 | Low | `XlibDisplayLifecycleX11Tests` has no timeout of its own. | Accepted. The X11-pass `timeout` from #404 bounds it. The workload is 480 local open and close cycles. |
| F4 | Low, licence | `xge-source-excerpt.txt` quoted 83 lines of libXext without MIT notices. | Fixed in `0800116`. The file now has 11 code lines with file and line references, the libXext 1.3.4 package source, and both MIT/X11 copyright and permission notices. |
