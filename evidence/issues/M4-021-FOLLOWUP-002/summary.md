# M4-021-FOLLOWUP-002 Evidence Summary

## Scope

Issue #405, PR #406, Tier B. Base `e96772c`. Fix `0b21a2a`, evidence `dd4dc48`, review fix
`0800116`.

## Root cause

libXext 1.3.4 (Ubuntu 22.04) keeps the Generic Event Extension display list in a process-global
pointer, `xge_info`. A display's first RandR or XTest call registers it, and the list is created if
it is empty. When the last registered display closes, `_xgeDpyClose` frees the list and sets the
pointer to NULL. None of these steps is locked. `XInitThreads` does not help, because
`_Xglobal_lock` covers only the list walk. When two threads open and close displays at the same
time, two things can happen:

- a NULL+0x10 read inside libXext;
- a write into the freed 24-byte block, which corrupts glibc's free list. The process then aborts
  later in an unrelated `malloc` or `free`, for example in `XCloseDisplay` from
  `ScreenSession.shutdown()` or `X11Observer.deinit`.

A C probe and gdb with Ubuntu debug symbols confirmed the mechanism (`xge-race-c-probe.txt`,
`red-gdb-backtraces.txt`). The audit of our display owners found no cross-thread misuse and no
double close.

## Fix

- `XlibDisplayLifecycle.swift` adds one process-wide lock. `serialized {}` wraps each display open
  together with its first extension query: RandR in the screen backend, XTest in the injector and
  XFixes in the clipboard. `close(_:)` wraps every `XCloseDisplay`. Test helpers use the same lock.
- The test process calls `XInitThreads` before any Xlib call. Production already did.
- New regression test `XlibDisplayLifecycleX11Tests`: 8 threads open and close a backend and an
  injector at the same time.
- Test-only fix: `LinuxClientRuntimeTests` now reads the status file without the lock.
  `waitForState(.connected)` returned before the `connected` record was written. A poll that
  overlapped that single write made the writer skip it (L-2), so the test waited forever. A forced
  overlap failed 5 of 5 times. The production side of this race is #407.

## Results (arm64 `swift:6.2.3-jammy`)

| Check | Before | After |
| --- | --- | --- |
| C probe, 8 threads × 300 iterations | 20/20 crash | 0/20 |
| Regression test only | 20/20 crash | 0/50 |
| Full Xvfb pass | 2/300 crash; 9/640 including #404 runs | 0/300 |

## Verification

- `make verify`: 25 of 25 gates passed.
- Native arm64 `verify-linux`: root 694, KVMContracts 118, BarrierCompatibility 374 and X11 pass
  243 tests; `verify-linux OK`.

## Known limit

If an X server connection dies, Xlib's IO error handler parks the calling thread. That thread can
hold the lifecycle lock. Production has one X server and exits 69 through a path that does not
use Xlib.

## Rollback

Revert PR #406. The heap-corruption crash, about 2% of full Xvfb passes, returns.
