# M2-001-FOLLOWUP-001 Evidence Summary

## Scope

Issue #412, Tier S (input safety). Base `f465f45`. Branch
`codex/m2-001-followup-001-input-safe-without-listener`. Changed: the event-tap permission
check in MacPlatform, a new permission watch, and its wiring in `MacKVM serve`. The
interface supervisor, the listener and #399 are unchanged.

## Root cause

It was not the missing listener. While the Launcher's server (pid 98195) ran with its HID
tap installed, Accessibility was changed for the Launcher in System Settings (on the
agent's wrong advice). In the same millisecond WindowServer re-checked post-event access
for the tap and got "denied" (`incident-timeline.txt`, 12:09:16). The server never
re-checks permissions once the tap is installed:

- `Apps/macOS/MacKVM/MacKVMApplication.swift:61` calls `preflight()` once, before
  `lifecycle.start()` (line 124); nothing reads the permissions again.
- `Packages/MacPlatform/Sources/MacPlatform/EventTapPermissionService.swift:65-69` read
  Input Monitoring and `AXIsProcessTrusted()` only, never post-event access, which is what
  WindowServer checked.
- The only fail-open paths are inside the tap callback (`InputTap.swift:36-52`:
  `tapDisabled*`, the emergency chord). The callback does not get the input macOS holds
  back, so neither can run.

The tap stayed until the process exited at 12:15:32; input came back then. The missing
listener (#399) only led to the advice to change permissions.

Ruled out: suppression with no session (enabled only for a committed remote state with a
ready client, `ServerCoordinator.swift:360-371`; existing test "no client ... keeps input
local"); the supervised path (supervisor, path monitor and kernel poll never touch the
main queue or the coordinator lock; `awaitingPath` has no deadline); the first server 97713
(the owner typed while it ran; it exited at 12:07:55, before the TCC changes).

## Fix

- `preflight()` / `requestMissingAccess()` also require post-event access
  (`CGPreflightPostEventAccess`), reported as `accessibilityDenied`.
- New `EventTapPermissionWatch` (MacPlatform): reads the permissions every 500 ms on its own
  queue, never the main thread. The first reading that is not `ready` cancels the timer,
  then calls `onRevoked` once. The interval stays at 500 ms: one reading costs about 22 ms
  of tccd XPC off the main thread, and halving the worst-case lockout is worth that.
- New `EventTapRevocationHandler` (MacPlatform), the handler `serve` runs, with every effect
  injected:
  1. Remove the tap (`lifecycle.terminate()`), stop suppression and report, before
     anything waits.
  2. Re-read the permissions 100 ms later.
  3. Arm a hard `exit` 1.5 s later, then call the orderly stop: 77 if the second read is
     still not ready, 75 if it recovered (one bad tccd read, for example around wake).
  The tap is never installed again. A recovered read stops with its own status rather
  than re-arming a tap that captures input (simplest safe option). The hard exit does not
  wait for `runtime.shutdown`, whose `session.close` and `gate.stop` have no deadline. It
  flushes reports for at most 200 ms (`flushReports(timeout:)`).
- `FirstStatusLatch`: concurrent stops (signal, listener failure, revocation) race; the
  first status wins, and later stops are refused. The deadline exit uses the winning
  status.
- Launcher: status 77 now reads 「權限缺少或在分享中被撤銷」; status 75 has its own message.
- The emergency chord is read by the tap callback, so it cannot help while macOS holds
  input back. The watch replaces it there, within about 0.6 s and with no user action.

## Verification

| Check | Result |
| --- | --- |
| MacPlatform, new tests on `f465f45` sources | RED: compile failure, no watch and no post-event check (`tests/red-1-macplatform-compile.txt`) |
| MacPlatform, API stubbed | RED: 10 issues in 2 suites (`tests/red-2-macplatform-stub.txt`) |
| System test "no listener, no session, permission revoked", API stubbed | RED: tap still installed, lifecycle running (`tests/red-3-system-stub.txt`) |
| MacPlatform, first fix round | GREEN: 428 tests in 13 suites (`tests/green-1-macplatform.txt`) |
| System test, first fix round | GREEN: 1 of 1 (`tests/green-2-system.txt`) |
| Review round: handler and latch tests on `624d26d` | RED: compile failure (`tests/red-4-review-handler-compile.txt`) |
| Review round: the watch keeps reading after a revocation | RED: 11 reads instead of 1 (`tests/red-5-review-watch-timer.txt`) |
| MacPlatform, full package, review round | GREEN: 435 tests in 15 suites (`tests/green-3-review-macplatform.txt`) |
| System test: serve's wiring, stuck stop, deadline exit 77 | GREEN: 1 of 1 (`tests/green-4-review-system.txt`) |
| Launcher sources | `swiftc -typecheck` OK |
| `make verify` | exit=0, 26 `[PASSED]` gates, last `[PASSED] native-arm64-build exit=0 durationMs=1200` |

## Not verified here

- The owner must confirm on real hardware. No real tap was installed and no `serve` ran on
  this Mac, because that would capture the owner's live input. Checks H1-H5 are in
  `owner-hardware-checks.txt`.
- Assumption A1, false on hardware (2026-12-07, issue #414): `AXIsProcessTrusted` and a
  granted `CGPreflightPostEventAccess` are cached in-process after the first call, so the
  watch never fired; only `CGPreflightListenEventAccess` is re-read. Fixed by reading
  through a fresh probe process (M2-001-FOLLOWUP-002).
- Assumption A2, untested: removing the tap in-process gives input back. If it does not,
  the hard exit at 1.5 s still ends the process.
- Assumption A3, untested: `CGPreflightPostEventAccess()` is true in working setups. If it
  is false, `serve` refuses at launch with exit 77.
- Cost: each reading asks tccd (2-3 requests every 500 ms) and adds unified-log lines.

## Rollback

Revert the PR. The server then checks permissions only at launch again.
