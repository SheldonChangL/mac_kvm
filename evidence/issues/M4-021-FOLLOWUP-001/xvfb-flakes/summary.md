# M4-021-FOLLOWUP-001 Xvfb flakes: Evidence Summary

## Scope

Issue #396, PR #404, Tier C. Base `be4d74f`. Fix `266f951`, loop evidence `31f2893`, review fixes
`f5ede6b`. The earlier files in `evidence/issues/M4-021-FOLLOWUP-001/` belong to the interim
trusted-server store (#348). This directory covers only the Xvfb-pass flakes.

## Root causes

1. **Stray write to a closed fd.** `LinuxX11Clipboard.deinit` calls `requestStop()`, which calls
   `wake()`. `wake()` wrote one byte to a wake pipe that the worker thread had already closed. A
   parallel test had often reused that fd number. When the byte landed in a trust or settings
   store file, the result was "malformed line", `records == nil` or `.unreadable`. When it landed
   on another X11 connection, the protocol desynchronized and a round trip never returned. That
   caused the CI hang on `be4d74f`. The bug only shows up in the Xvfb pass because the clipboard
   suites run only there. The original guess of shared temp directories or environment variables
   was wrong: each store test has its own directory. What the tests shared was the process fd
   table.
2. **Lost thread name.** `LinuxX11Injector.run()` set the thread name before `start()` returned,
   and Foundation sometimes dropped it. A probe lost 10 of 15000 names when set early, and 0 of
   15000 when set after `start()`.

## Fix

- `wake()` writes only under the engine lock, and only while the thread is alive. The thread
  closes the pipe under the same lock.
- The clipboard unregisters its X error scope before `XCloseDisplay` (review F2).
- The injector names its thread after `start()` returns.
- The Makefile wraps the X11 pass in `timeout -k 30 10m`. Exit codes 124 and 137 print a hang
  message and are passed through. A hang now costs at most about 10.5 minutes, not the 45-minute
  job timeout.

## Loop results (arm64 `swift:6.2.3-jammy` + Xvfb)

| Scope | origin/main | After fix |
| --- | --- | --- |
| Full Xvfb pass | 140 runs: 130 pass, 7 fail, 3 hang | 200 runs: 196 pass, 4 fail, 0 hang |
| Store or status file failures | 2 | 0 |
| Thread-name failures | 2 | 0 |
| Hangs | 3 | 0 |
| Heap-corruption crashes | 3 | 4 |
| Stray-write test | 20/20 fail | 0/20 fail |
| Drain suite under CPU load | 1/100 fail | 0/100 fail |

The heap-corruption crash, about 2%, is a separate bug that was already on main. Forcing
`XInitThreads` first did not change it (3/200). It is tracked in #405.

## Verification

- `make verify`: 25 of 25 gates passed.
- Native arm64 `verify-linux` script: root 693, KVMContracts 118, BarrierCompatibility 374 and
  X11 pass 242 tests; `verify-linux OK`.

## Related

- #400 (TLS "matching pin") may share root cause 1. It stays open until CI confirms.
- #405: the remaining heap-corruption crash.

## Rollback

Revert PR #404. The stray write, the thread-name flake and the 45-minute hang return.
