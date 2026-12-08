# Security review (Tier S, fresh context): M4-NETIF-013 / Issue #407

Branch `codex/m4-netif-013-status-file-skip` (`992cf21`, `aa62e5e`) vs `origin/main` (`8e3c96b`).
Reviewed read-only: the diff, the full `LinuxClientStatusFile.swift`, both test files, the `status`
command, `ClientStatusFileOutput`, the zenity dialog script and its Python tests, the M4-NETIF-007
doc and prior reviews (L-2, I-5), and the M4-NETIF-013 evidence.

**Verdict: accept** (no Critical/High/Medium/Low finding; Info items only, none blocking).

## Findings

| ID | Severity | File:line | Defect | Concrete scenario | Fix |
| --- | --- | --- | --- | --- | --- |
| I-1 | Info | `Packages/LinuxPlatform/Sources/LinuxPlatform/LinuxClientStatusFile.swift:102-117,192` | The test seam `whileReading` is a stored closure in the production type and runs inside the production `read()`. | None reachable: the only production construction (`Apps/Linux/MacKVMClient/ClientConfiguration.swift:379`) uses the default `{}`; the init is `package`, and no environment, argument or file content can set it. It runs after the directory checks and before `openat`, so it cannot bypass a check. | None required. Keep the default-only use in `Apps/`; a reviewer of future changes should reject any non-test caller passing it. |
| I-2 | Info | `Apps/Linux/settings/mackvm-client-settings:79-87,146` | With the read lock-free, a write that overlaps the dialog's `status` call now lands between the dialog's two `stat` calls, so that one dialog opening shows "Status unknown" (inode/mtime changed). | Dialog opens exactly as the client writes `connected`: header is "Status unknown" once; the next opening shows `connected`. Before the change the same overlap left `connecting` for the whole session. This is the dialog's existing, honest stale guard, not a regression. No dialog-level test covers this exact path (the stale tests cover an older mtime). | None required. Optional: one dialog test where the status file changes during the `status` stub. |
| I-3 | Info | `LinuxClientStatusFile.swift:185-186` | `read()` keeps an unreachable `.busy` arm mapped to `.refused`. | Not reachable: `locked: false` returns at line 283 before any `flock`. If a later change made it reachable, the user would see "not private to you" for a lock conflict. | None required; the comment states it. |
| I-4 | Info | `evidence/issues/M4-NETIF-013/commands.json` | All logs were produced on a working tree on `8e3c96b`, before the two commits; I did not rerun (Linux-only target, review host is macOS). | The committed tree could differ from the tested one. Checked: `red.log` line numbers (`LinuxClientStatusFileTests.swift:338-340`, `LinuxClientRuntimeTests.swift:2839,2841`) match the committed test files exactly. | CI on the PR head covers it; no action. |

## Answers to the review questions

1. **Lock-free reader.** No partial or mixed file: the writer never writes `status` in place (O_EXCL
   temp, `fsync`, `renameat`), so the opened inode is immutable and complete; there is no window
   without the name. All reader checks are on the opened descriptor (`O_NOFOLLOW|O_NONBLOCK`,
   `fstat`: regular, owner, no bits outside 0600, size <= 4 KiB, bounded read, exact-bytes parse
   into a closed vocabulary). Both directories are still checked (lstat + `O_NOFOLLOW` open +
   `fstat` same dev/ino, 0700, owner) before the read, so another user cannot place a link or
   file; a same-user process is in the TCB (I-5) and could do the same before (flock is
   advisory). The shared lock protected nothing for a reader: stale-temp cleanup only unlinks
   `.status.*.tmp`, which the reader never opens.
2. **`busy` removal.** Exit code for every failed `status` is still 1; the dialog (`:84`) treats
   any non-zero exit or unmatched line as "Status unknown" and never matched the busy text.
   No other reference to `statusBusy`/`.busy` remains in `Apps/`, `Packages/`, `docs/`; the
   Python busy test (`test_mackvm_client_settings.py:258-260`) still passes against a stub.
3. **RED test.** Real: the integration test runs the production `status` command with the
   production `ClientStatusFileOutput` writing `connected` inside `read()`; `red.log` shows the
   file and the output staying at `connecting` with base locking. A mutant reinstating
   `LOCK_SH` is caught by both new tests (the seam runs inside the locked region; the write is
   a different open file description, so `LOCK_EX|LOCK_NB` fails) and by the rewritten
   `heldLockNeverBlocks`/`statusFailures` assertions only for an exclusive holder. Seam: see I-1.
4. **Writer.** Unchanged in behaviour: one `LOCK_EX|LOCK_NB` try, `EINTR` retried,
   `EWOULDBLOCK` -> skip, `LOCK_UN` before close, stale temps removed only under the lock.
5. **Privacy.** No new log or output; one fixed text removed. Evidence logs hold no user path,
   host name or address (only the pre-existing `127.0.0.1` in a doc context line).

## Notes

- Not verified by me: a rerun of the Linux tests or the mutant (reasoned from `red.log` and code).
- Residual, accepted and unchanged (I-5 of M4-NETIF-007): any same-user `flock` holder on the
  directory still makes a write skip until the next status line.
- Not verified by the author either: x86_64 run, and the owner's Ubuntu host with the real dialog.
