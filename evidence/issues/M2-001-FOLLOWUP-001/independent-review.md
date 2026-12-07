# M2-001-FOLLOWUP-001 Independent Review (Tier S, input safety)

Reviewer: fresh-context reviewer, safety and correctness. PR #413 (issue #412), reviewed at
`624d26d`. No Barrier or Deskflow source was opened. No `MacKVM serve` ran and no real event
tap was installed on the owner's Mac.

## Verdict

At `624d26d`: REQUEST CHANGES, no blocker. The main reason was F1: revocation relied on
process exit, and the exit waited for a shutdown with no deadline.

## What the reviewer ran

In a separate worktree, since removed:

- `swift test --package-path Packages/MacPlatform`: 428 tests in 13 suites passed.
- `swift test --filter EventTapPermissionRevocation`: 1 test passed.
- `make verify`: exit 0, no `[FAILED]` gate.
- A small program that calls only the three preflight functions: one reading takes about
  22.6 ms. All three were false, because the reviewer's process has no grants, so it could not
  show whether Accessibility can be granted while post-event access is denied.

## Checked by reading

- **Threads.** Removing the tap from the watch queue is safe: `CFRunLoopRemoveSource`, tap
  disable and `CFMachPortInvalidate` are thread-safe. The lifecycle lock is released before
  `DispatchQueue.main.sync`, and in the failure mode the main thread is idle. No deadlock
  found.
- **Startup regression.** The incident log shows ListenEvent, Accessibility and PostEvent all
  allowed (authValue=2) for the Launcher's child. Post-event access is granted through the
  Accessibility list. The new preflight is therefore not expected to refuse a setup that
  worked, but this was not measured (A3 below).
- **Scope and privacy.** No scope creep. The evidence holds PIDs, the BSD name and bundle IDs
  only: no IP addresses, host or user names, fingerprints or SSIDs.

## Findings and dispositions

| # | Severity | Finding | Disposition |
| --- | --- | --- | --- |
| F1 | High | After the tap was removed, `exit(77)` waited for `runtime.shutdown`, whose `session.close` and `gate.stop` have no deadline. A stuck shutdown could recreate the lockout. | Fixed in `c36d507`. `EventTapRevocationHandler` removes the tap, re-reads after 100 ms, then arms a hard exit at 1.5 s before the orderly stop. Reports flush for at most 200 ms. RED: compile failure. GREEN: a system test with a stop that never finishes exits 77 at about 1.6 s. |
| F2 | Medium | Child TCC readings are assumed to follow the Launcher's change at once. Untested. | Documented as A1 in `owner-hardware-checks.txt` and `summary.md`. Needs an owner check. |
| F3 | Medium | The system test wired its own `onRevoked` and did not test serve's wiring. | Fixed in `c36d507`. The handler is injectable; unit tests check call order, status 77 and the deadline exit. The system test now wires watch → handler as `serve` does. |
| F4 | Low | One non-ready reading exited 77. A tccd hiccup around wake could stop a healthy server. | Fixed in `c36d507`. The tap is still removed at once; a second read 100 ms later decides 77 (still revoked) or 75 (recovered). The tap is never re-installed. |
| F5 | Low | About 22 ms of tccd XPC per reading, and the timer kept running after a revocation. | Fixed in `c36d507`. The timer is cancelled before `onRevoked`. RED: 11 reads instead of 1. The interval stays at 500 ms: the readings run off the main thread, and halving the worst-case lockout is worth the cost. |
| F6 | Low | Concurrent stops raced to `exit`; the final status could be 0 instead of 77. | Fixed in `c36d507` with `FirstStatusLatch`: the first status wins. |
| F7 | Nit | The Launcher's message for 77 did not mention revocation during sharing. | Fixed in `2c7a246`: 「權限缺少或在分享中被撤銷」, plus a message for 75. |

## Fix round

At `8d99e71`, the closer reran `make verify` on the branch: exit 0, 26 `[PASSED]` gates, 0
`[FAILED]`, the last line `[PASSED] native-arm64-build exit=0 durationMs=1175`. The fix round was not re-reviewed by a second fresh reviewer. Hardware checks
H1–H5 are the owner's.
