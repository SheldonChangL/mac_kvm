# M2-001-FOLLOWUP-002 Evidence Summary

## Scope

Issue #414, Tier S (input safety). Base `8cf5d9e`. Branch
`codex/m2-001-followup-002-fresh-permission-probe`. Changed: how the #413 permission watch
and the revocation handler read the permissions, a hidden `MacKVM permission-probe`
subcommand, and a launch-time probe in `serve`. The handler's order and statuses are
unchanged.

## Root cause

Assumption A1 of #413 is false. A long-running process asks tccd for Accessibility once,
and for post-event access only until it is granted; later `AXIsProcessTrusted()` and
`CGPreflightPostEventAccess()` calls answer from an in-process cache. On the owner's Mac
the server sent Accessibility 2 and PostEvent 2 requests (at launch) and ListenEvent 366,
so the watch read `ready` while WindowServer had already denied post-event access for the
terminal. Measured here as well (`tcc-caching-measurement.txt`): in one process,
Accessibility 2 requests for 10 rounds; in each fresh process, every service is asked.

## Fix

- Options weighed. A fresh probe process: no cache, same responsible app (measured),
  public API only. A tap-side signal: rejected. The callback stops running
  once WindowServer holds input back, and no field of `CGGetEventTapList` is documented to
  change on a TCC denial; checking one would need a real tap, which may not be installed
  here. Private TCC SPI: excluded.
- `MacKVM permission-probe` (hidden): one non-prompting `preflight()`, prints the reading
  (`ready`, `listenAccessDenied`, `accessibilityDenied`), exits 0.
- `EventTapPermissionProbe` (MacPlatform): runs it with Foundation `Process`, stdout piped,
  a 750 ms deadline (3 s at launch, when no tap exists yet). A probe past the deadline is
  killed with SIGKILL and the run fails; the caller never waits longer.
- `FreshEventTapReadiness` (MacPlatform): an in-process reading that is not `ready` wins
  (listen access is re-read in-process); otherwise the probe's reading wins. A failed probe
  is reported and inconclusive: one failure keeps the in-process reading, so one bad spawn
  never stops a healthy server; 2 in a row read as `accessibilityDenied`, because post-event
  access can no longer be confirmed. A conclusive reading resets the count.
- `serve`: the watch and the handler's re-check both read through `FreshEventTapReadiness`.
  Before the tap is installed the probe must answer `ready` (77 if not ready, 1 if it
  cannot run), so a broken probe cannot leave an unwatched tap.
- The handler is unchanged: remove the tap and stop suppression first, re-check 100 ms
  later (now fresh), hard exit 1.5 s after that, 77 if still not ready, 75 if recovered.

Worst cases: revoked with a working probe, the tap is removed at the next reading, about
0.5 s plus one probe (0.02-0.14 s measured). Probes hanging, the tap is removed after 2
failed readings, about 2.5 s.

## Verification

| Check | Result |
| --- | --- |
| Caching measurement (standalone program, no tap, no TCC change) | `tcc-caching-measurement.txt` |
| New tests, `read()` stubbed to the #413 in-process reading | RED: 8 issues in 1 suite (`tests/red-1-fresh-readiness-stub.txt`) |
| New tests, fix in place | GREEN: 12 tests in 2 suites (`tests/green-1-fresh-readiness.txt`) |
| MacPlatform, full package | GREEN: 447 tests in 17 suites (`tests/green-2-macplatform.txt`) |
| System test: serve's wiring, stuck stop, deadline exit 77 | GREEN: 1 of 1 (`tests/green-3-system.txt`) |
| `MacKVM permission-probe` (debug build) on this Mac | prints `listenAccessDenied`, exit 0; extra arguments exit 64 |
| `make verify` | exit=0, 26 `[PASSED]` gates, last `[PASSED] native-arm64-build exit=0 durationMs=1182` |

The RED test "cached in-process reads say ready, a fresh probe says revoked: the watch
fires" is the #414 failure: with the old reading the watch stays `ready` and never fires.

## Not verified here

- Real hardware: H1-H7 in `owner-hardware-checks.txt`, with the ssh safety net. In
  particular, that the probe reads "denied" for the terminal or the Launcher once its
  Accessibility is off. The measurement shows a fresh process asks tccd and keeps the
  responsible app; it could not show a granted-to-revoked change, because nothing here has
  grants and TCC settings must not be changed.
- Assumption A2 of #413 (removing the tap gives input back) is still untested; the hard
  exit covers it.
- Cost: about 4 tccd requests and one short process every 500 ms while sharing.

## Rollback

Revert the PR. The watch then reads in-process again and does not detect an Accessibility
revocation (the #414 failure).
