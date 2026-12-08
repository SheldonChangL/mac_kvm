# M4-NETIF-013 evidence: a status read never makes the writer skip a record

Issue #407. Found in the review of PR #406 (#405, M4-021-FOLLOWUP-002, finding F1).

## Scope

- `Packages/LinuxPlatform/Sources/LinuxPlatform/LinuxClientStatusFile.swift`: the read takes no
  lock; writes keep the non-blocking exclusive lock. A test seam, `whileReading`, runs inside
  `read()` once the directory is open and checked.
- `Apps/Linux/MacKVMClient/ClientConfiguration.swift`, `ClientReport.swift`: the `busy` result
  and its text `status busy: try again` are removed (no longer reachable).
- Tests: `LinuxClientStatusFileTests.swift`, `Tests/Integration/LinuxClientRuntimeTests.swift`.
- Docs: `docs/platform/linux/M4-NETIF-007-linux-runtime-fallback.md`, new section "Status-file
  lock and readers", with the decision.

The settings dialog (`Apps/Linux/settings/mackvm-client-settings`) and the status file format
are unchanged.

## Defect

`mackvm-client status` took the status directory's shared lock (`LOCK_SH|LOCK_NB`, up to
20 tries). The client writes each record with one `LOCK_EX|LOCK_NB` try (security review L-2)
and skips it if the lock is held. When the settings dialog's `status` read overlapped the
single `connected` write, the write was skipped; with no later status line in the session the
file, and the dialog header, kept "connecting to the server".

## What the lock protects

- Writer against writer (one temporary file and rename at a time).
- Stale `.status.*.tmp` removal, safe only when no other writer is in progress.
- Nothing for a reader: `renameat` after `fsync` makes every `open` see a complete old or new
  file, and the reader's checks apply to the opened descriptor.

## Decision

Option (a): the read is lock-free. It removes the reader/writer overlap entirely instead of
retrying around it, keeps both writer guarantees, and adds no timer to the client. Option (b),
a retry on a later tick, would still let readers make writes fail and needs a never-waiting
timer in `ClientStatusFileOutput`. Without the lock the read cannot be busy, so `busy` is
removed; the dialog shows any failed `status` as "Status unknown" and matches only valid
lines, so its contract does not change. A same-user process holding the lock can still make a
write skip until the next status line (security review I-5, accepted, unchanged).

## Acceptance mapping

| Acceptance (#407) | Evidence |
| --- | --- |
| RED first: a forced overlap between a production reader and the `connected` write leaves the file stale | `tests/red.log`: 2 tests, 5 issues; the file and the `status` output stay at `connecting` |
| The fix makes the file reach `connected` | `tests/green.log`, `tests/repeat.log` (30 of 30 runs), `tests/verify-linux-native.log` |
| The busy and stale handling in the settings dialog still works | `tests/dialog-tests.log`: 21 tests OK, including `test_busy_unrecognized_and_inactive_status_is_unknown` and the stale-file tests |

## RED

The two new tests were added with the seam only (production locking unchanged) and run in the
pinned image natively on arm64:

- `M4-NETIF-013: a status read that overlaps the connected write leaves no stale file`
  (integration, through `ClientStatusFileOutput` and the `status` command): the file stayed
  `connecting`, and `status` printed `connection: connecting to the server`.
- `M4-NETIF-013: a write that overlaps a read is never skipped` (unit): the write returned
  `false` and the file stayed `connecting`.

Result: `Test run with 2 tests in 2 suites failed after 0.008 seconds with 5 issues.`

The overlap is forced, not timed: the `whileReading` seam runs the write inside `read()`.

## GREEN

- Targeted: `Test run with 20 tests in 2 suites passed` (status-file and status-command suites).
- Repeat: the two new tests plus `heldLockNeverBlocks` and `statusFailures`, 30 runs, 30 passed.
- `make verify-linux ISSUE=M4-NETIF-013` with a DOCKER wrapper that drops
  `--platform linux/amd64`: exit 0; root package 702 tests in 70 suites, KVMContracts 118,
  BarrierCompatibility 374, X11 under Xvfb 249 (minimum 15).
- `make verify` (macOS): exit 0, 26 of 26 gates passed.
- Dialog tests: `python3 -m unittest discover -s Tools/LinuxClientSettings/tests -p 'test_*.py'`,
  21 tests OK.

## Not verified

- `make verify-linux` was not run under `--platform linux/amd64` (x86_64 emulation); the pinned
  image ran natively on arm64.
- No run on the owner's Ubuntu host with the real settings dialog and systemd user unit.
- The I-5 case (another same-user process holding the lock) is unchanged and covered only by
  the existing unit test.
