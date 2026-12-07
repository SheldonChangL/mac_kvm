# M2-001-FOLLOWUP-002 Evidence Summary

## Scope

Issue #414, Tier S (input safety). Base `8cf5d9e`. Branch
`codex/m2-001-followup-002-fresh-permission-probe`, PR #415. Changed: how the #413 watch and
the revocation handler read permissions (fresh probe process), a hidden
`MacKVM permission-probe` subcommand, a launch-time probe in `serve`, a new stop status 78
(permissions unconfirmed) and its Launcher message. Handler order unchanged.

## Root cause

Assumption A1 of #413 is false. A long-running process asks tccd for Accessibility once and
for post-event access only until granted; later `AXIsProcessTrusted()` /
`CGPreflightPostEventAccess()` answer from an in-process cache. Owner's log: Accessibility 2,
PostEvent 2 (launch), ListenEvent 366. Measured here (`tcc-caching-measurement.txt`): one
process, 10 rounds: Accessibility 2, PostEvent 10 (denied, re-asked), ListenEvent 10; each
fresh process: Accessibility 2, PostEvent 1, ListenEvent 1, same responsible app as parent;
spawn-to-exit 66.4-135.1 ms (tiny probe), `MacKVM permission-probe` 0.55 s cold then 0.02 s.

## Fix

- Fresh probe process (public API, no cache, same responsible app). Tap-side signal rejected
  (callback does not run while input is held; nothing documented changes); private SPI excluded.
- `EventTapPermissionProbe`: Foundation `Process`, 750 ms deadline (3 s at launch), SIGKILL
  only while `isRunning` (no reused pid). Records the executable's device/inode/size/mtime at
  launch; a failure after a rebuild/replace/delete reads "executable changed or missing; ...".
- `FreshEventTapReadiness`: in-process non-ready wins, else the probe's reading. One failed
  probe is inconclusive and reported; 2 in a row read `unconfirmed` (new EventTapReadiness case).
- Handler: `unconfirmed` reports "could not confirm input permissions (the permission probe
  failed)"; tap removed first as before; re-check: ready 75, unconfirmed 78, denied 77.
- `serve`: watch and re-check read fresh; launch probe must answer ready (77 not ready, 78 if
  it cannot run). Subcommand arms `alarm(5)` so an orphaned probe ends.
- Launcher: 78 → 「分享已停止（代碼 78）：無法確認輸入權限（權限檢查程式失敗），已停止分享，
  輸入已回到這台 Mac。若剛重新建置過 MacKVM，請再按開始分享。」
- Interval kept at 500 ms (finding 6): halving the worst lockout outweighs the cost; cost is
  about 57,600 short spawns and 230,400 tccd requests (~4 log lines each) per 8 h of sharing.

## Verification

| Check | Result |
| --- | --- |
| Caching measurement (no tap, no TCC change) | `tcc-caching-measurement.txt` |
| New tests, `read()` stubbed to #413 in-process reading | RED: 8 issues in 1 suite (`tests/red-1-fresh-readiness-stub.txt`) |
| New tests, fix | GREEN: 12 tests in 2 suites (`tests/green-1-fresh-readiness.txt`) |
| MacPlatform, full | GREEN: 447 tests in 17 suites (`tests/green-2-macplatform.txt`) |
| System test, first round | GREEN: 1 of 1 (`tests/green-3-system.txt`) |
| Review round: unconfirmed status/reason, executable identity | RED: 13 issues, 15 tests in 2 suites (`tests/red-2-review-unconfirmed.txt`) |
| Review round: system test through FreshEventTapReadiness + /bin/sh probe | RED: probe failing stops 77, not 78 (`tests/red-3-review-system.txt`) |
| Review round, new tests | GREEN: 15 tests in 2 suites (`tests/green-4-review-fresh-readiness.txt`) |
| Review round, MacPlatform full | GREEN: 450 tests in 17 suites (`tests/green-5-review-macplatform.txt`) |
| Review round, system test | GREEN: 2 of 2 (`tests/green-6-review-system.txt`) |
| Launcher sources | `swiftc -typecheck` OK (build.sh not run) |
| `MacKVM permission-probe` (debug) | prints `listenAccessDenied`, exit 0 |
| `make verify` (review round) | exit=0, 26 `[PASSED]`, last `[PASSED] native-arm64-build exit=0 durationMs=1203` |

## Owner run on hardware (before merge)

`owner-run-2026-12-07.txt`, PR head `a52673a`, server from Ghostty:

- H1 launch: pass. The rebuilt ad-hoc binary needed one keychain approval for the server
  key; until then the first handshake stalled and the client stopped with trustRejected.
- H2 (the #414 test): pass. With the terminal's Accessibility turned off while connected,
  keys and clicks came back within 2 s; the server removed the tap, reported
  `accessibilityDenied`, stopped and the client saw the disconnect. This also confirms A2
  of #413 in practice: input was back before the process exit.

## Not verified here

- H3-H8 (Input Monitoring, Launcher, remote input, sleep/wake, cost, probe failure) not run.
- Launcher 78 message: typechecked only, not shown in a running Launcher.
- The line "the system disabled the event tap; input is local, tap re-enabled" printed after
  the tap was removed is wording only (`handleSystemDisable` returned `.notRunning`); a
  follow-up can make the message match the decision.

## Rollback

Revert the PR. The watch reads in-process again and misses an Accessibility revocation (#414).
