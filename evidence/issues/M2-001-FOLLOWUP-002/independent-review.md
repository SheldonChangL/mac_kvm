# M2-001-FOLLOWUP-002 Independent Review (Tier S, input safety)

Reviewer: fresh-context reviewer, safety and correctness. PR #415 (issue #414), reviewed at
`2b491d0`. No Barrier or Deskflow source was opened. No `MacKVM serve` ran and no event tap
was installed on the agent's Mac. TCC settings were not changed.

## Verdict

At `2b491d0`: APPROVE with Medium findings, no blocker.

## What the reviewer ran

In a separate worktree, since removed:

- `swift test --package-path Packages/MacPlatform`: 447 tests in 17 suites passed.
- `swift test --filter EventTapPermissionRevocation`: 1 test passed.
- `make verify`: 26 `[PASSED]`, last `[PASSED] native-arm64-build exit=0 durationMs=1198`.
- `MacKVM permission-probe` five times: prints `listenAccessDenied`, exit 0. The first run
  took 0.44 s (cold), later runs 0.01 s. Any extra argument exits 64.
- A 40-run harness mixing timeouts and normal probes: no leftover child processes. On a GCD
  queue the fd count stayed at 4.

## Checked by reading

- **Threads.** The watch runs on its own queue and never blocks the main run loop or the tap
  callback. The hard deadline is armed after the re-check, which takes at most about
  0.75 s, so a stop completes in about 2.5 s or less.
- **What the probe checks.** The probe runs `preflight()`: ListenEvent, then Accessibility,
  then PostEvent. It covers kTCCServicePostEvent, the check WindowServer made in both
  incidents.
- **Tests and evidence.** The RED is genuine: a stub with the #413 in-process read fails 8
  issues. Evidence privacy and commit format are fine.

## Findings and dispositions

| # | Severity | Finding | Disposition |
| --- | --- | --- | --- |
| F1 | Medium | Two probe failures in a row (load, missing binary, exit 64) counted as `accessibilityDenied`, so a healthy server stopped with 77 and a misleading permission message. | Fixed in `dff6536`. They now count as `unconfirmed`. The tap is still removed first; the server reports "could not confirm input permissions (the permission probe failed)" and stops with 78. The Launcher shows 「無法確認輸入權限（權限檢查程式失敗）」. RED: 13 issues; GREEN: 15 tests. |
| F2 | Medium | A rebuild, deletion or swap of the binary during sharing makes every probe fail. | Fixed in `dff6536`. The executable's identity (device, inode, size, mtime) is recorded at launch, and the failure reason names "executable changed or missing". Owner check H8 added. |
| F3 | Low | SIGKILL after a timeout could in theory hit a reused pid. | Fixed in `dff6536`: SIGKILL is sent only while `process.isRunning`. |
| F4 | Low | A startup probe failure exited 1, which the Launcher shows as code 1 with no reason. | Fixed in `dff6536`: it now exits 78 with the F1 message. |
| F5 | Low | The system test injected a fixed readiness instead of serve's wiring. | Fixed in `dff6536`: the test goes through `FreshEventTapReadiness` with a `/bin/sh` probe and covers both 77 and 78. RED: a failing probe stopped with 77; GREEN: 2 of 2. |
| F6 | Low | Cost of one probe process every 500 ms. | Kept at 500 ms; halving the worst-case lockout outweighs the cost. The cost (about 57,600 spawns and 230,400 tccd requests in 8 hours) is in the PR body. |
| F7 | Nit | A probe still hung when serve exits becomes an orphan. | Done: the probe subcommand sets `alarm(5)`. |

## Fix round and hardware

- **Rerun at `a52673a`.** The implementer reran `make verify`: 26 `[PASSED]`, last
  `[PASSED] native-arm64-build exit=0 durationMs=1203`. The closer reran it at `a52673a`
  plus this evidence: 26 `[PASSED]`, 0 `[FAILED]`, last
  `[PASSED] native-arm64-build exit=0 durationMs=1204`. The fix round was not re-reviewed by a second fresh reviewer.
- **Owner hardware run, before merge (`owner-run-2026-12-07.txt`).**
  - H1, launch: pass.
  - H2, the #414 test: pass. With the terminal's Accessibility turned off while connected,
    input came back within 2 s and the server stopped. This is the check PR #413 failed.
  - H3–H8: not run.
