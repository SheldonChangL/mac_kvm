# M4-036-FOLLOWUP-002 Independent Review

- Reviewer: fresh-context Opus agent, Tier C, Correctness and Security (CI/workflow) passes
- Date: 2026-11-30
- Target: PR #378 at `ebbd002`
- Verdict: Correctness APPROVE with notes; Security APPROVE with notes. No Blocker, High or Medium.
  Correctness: 3 Low (C1 to C3), 4 Nit (C4 to C7). Security: 2 Low (S1, S2), 1 Nit (S3).

## Review

The workflow diff is purely additive (93 insertions, no deletions in `.github/`); `build-test-manifest`
and `verify-linux` are byte-identical. The job reuses `make dist-linux` unchanged. Permissions,
pinning, injection surface, fork-PR behavior and cache scoping were checked against the run logs.
The 4-package runtime list is sufficient for the loader on minimal Ubuntu 22.04; real X11 operation
is not proved and belongs to the owner run. The reviewer opened no Barrier or Deskflow source.

## What the reviewer ran

- `gh pr view/diff 378`, `gh issue view 377`; files read through `git fetch origin pull/378/head`
  and `git show FETCH_HEAD:...` (no branch switch).
- Full `dist-linux-x86_64` logs of runs 46415141679 (head `cafcbc8`) and 46417269780 (head
  `ebbd002`), both all-success. In 46417269780: cache miss, build 200.94 s, cache saved (the chown fix
  works); in 46415141679: `Failed to save: tar exit code 2`. Token permissions in the log:
  `Contents: read`, `Metadata: read`.
- Runtime check output: 15 libraries resolved, none `not found`; `--help` exit 64; non-root connect
  with no DISPLAY exit 69.
- Downloaded the run 46417269780 artifact: `file` ELF 64-bit LSB pie, x86-64, BuildID `055fd3af...`;
  `shasum -a 256 -c SHA256SUMS` three `OK`; size 120393040; exec bit preserved; `SOURCE_COMMIT` equals
  `built_commit`, `pr_head_commit` equals the PR head.
- `strings` scan of the binary: no user name, host name, IP or token string; only container paths and
  upstream toolchain paths; library names match the 8 direct dependencies.
- `llvm-size -A`: `.rodata` 36.8 MB, `.text` 21.1 MB, about 30 MB debug sections; uploaded zip 41.8 MB.
- Not run: real X11 operation.

## Findings and disposition

Fixes are in `2447f96`; the record of the final code run is in `f8a66eb`.

| Finding | Severity | Summary | Disposition |
| --- | --- | --- | --- |
| C1 | Low | `manual.md` copy-paste block installs the binary even if `sha256sum -c` fails | Fixed in `2447f96`: install is chained on `sha256sum -c`. |
| C2 | Low | Steps 4 and 5 call bare `mackvm-client`, not on PATH until re-login after `install -D` created `~/.local/bin` | Fixed in `2447f96`: full path `~/.local/bin/mackvm-client`. |
| C3 | Low | `commands.json` recorded run 46415141679 at `cafcbc8`, one head behind the reviewed code | Fixed: the final code run 46422014438 at `2447f96` is recorded (`2447f96`, `f8a66eb`); the earlier run stays in `ciRunHistory`. |
| C4 | Nit | `SOURCE_COMMIT` vs `git rev-parse HEAD` is near-tautological | Fixed in `2447f96`: compared with `EXPECTED_COMMIT=${{ github.sha }}`. |
| C5 | Nit | Cache key hard-codes the swift image digest that the Makefile also holds | Deferred, same pattern as `verify-linux`. |
| C6 | Nit | Local `SOURCE_COMMIT` is `HEAD` even on a dirty tree | Not changed; not a CI concern. |
| C7 | Nit | PR-run `SOURCE_COMMIT` is the ephemeral merge commit | Not changed; the summary states the mapping and `BUILD_INFO` records run id and PR head. |
| S1 | Low | `SHA256SUMS` gives no tamper resistance (same job, same files) | Accepted in part: note added in `2447f96` that it guards only against corruption; signing deferred to M5-019. |
| S2 | Low | Manual does not exclude fork-PR runs | Fixed in `2447f96`: use only runs from `main` or a branch of this repo; `gh run list --workflow "M1 CI" --branch main`. |
| S3 | Nit | Runtime container installs unpinned apt packages | Accepted; affects only the CI check, not the artifact. |

Process note (not a finding): the workflow commits were pushed over SSH because the gh token lacks
the `workflow` scope.
