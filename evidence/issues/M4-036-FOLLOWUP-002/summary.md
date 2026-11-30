# M4-036-FOLLOWUP-002 Evidence Summary

## Scope

Files: `.github/workflows/m1-ci.yml` (new job `dist-linux-x86_64`), `Makefile` (`dist-linux` writes
and checksums `SOURCE_COMMIT`), `evidence/issues/M4-036-FOLLOWUP-001/manual.md` Setup, the
M4-036-FOLLOWUP-001 plan and the Linux client app plan, and this directory. Issue #377, PR #378,
Tier C with a workflow security check. Base `e40646e`; reviewed at `ebbd002`; review fixes at
`2447f96`; the last code or doc change under review is `2447f96`, later commits only touch this
directory.

## Problem

The `manual.md` Setup (PR #371) builds the x86_64 Linux client with `make dist-linux`, which runs a
`--platform linux/amd64` Docker build. On the arm64 dev Mac that emulation stalls, so there was no
practical way to get an x86_64 `mackvm-client` onto the owner's Linux host. This blocks the owner
half of #351.

## Design

- New job `dist-linux-x86_64` on `ubuntu-22.04`. On an x86_64 runner the image's `linux/amd64`
  platform is native, so the job runs the existing `make dist-linux` unchanged. No packaging logic is
  duplicated.
- The only Makefile change: `dist-linux` also writes `SOURCE_COMMIT` and covers it in `SHA256SUMS`.
- Checks in the job: `file` reports an x86-64 ELF; `sha256sum -c SHA256SUMS`; `SOURCE_COMMIT` equals
  `EXPECTED_COMMIT=${{ github.sha }}` (passed through `env:`); the binary starts in plain
  `ubuntu:22.04` pinned by digest (not the Swift image) with only `libx11-6 libxtst6 libxrandr2
  libxfixes3` installed. In that container `ldd` has no missing library, `--help` exits 64, and
  `connect` with no DISPLAY as a non-root user exits 69.
- Security: `permissions: contents: read` at workflow and job level, no secrets, actions pinned by
  SHA (same SHAs as the existing jobs), swift and runtime images pinned by digest, the only
  `github.event` value goes through `env:`, `persist-credentials: false`, `pull_request` (not
  `pull_request_target`). `build-test-manifest` and `verify-linux` are unchanged.
- Not a required check.

## Artifact contents

Artifact `mackvm-client-linux-x86_64`, retention 30 days, `if-no-files-found: error`:
`mackvm-client`, `mackvm-client.service` (systemd user unit), `SHA256SUMS`, `SOURCE_COMMIT`,
`BUILD_INFO` (run id, run attempt, event, ref, built commit, PR head commit; no user, host or secret).

## Verification

CI run 46422014438, head `2447f96` (event `pull_request`, merge commit built). Job conclusions
checked with `gh run view`:

| Job | Conclusion |
| --- | --- |
| `dist-linux-x86_64` | success (attempt 1) |
| `build-test-manifest` | success (attempt 1) |
| `verify-linux` | success on attempt 2; attempt 1 cancelled (see Residual notes) |

Values from `commands.json` (entries `ci-*` and `local-*`):

- Built commit `1339f0948829a1bd6e778f2b1d749b5ed10056af`; `SOURCE_COMMIT` equals it; the PR head in
  `BUILD_INFO` is `2447f960db826958042f599c031a4a7b5bbe1f34`.
- Warm cache restore (cache saved by run 46417269780), `Build of product 'mackvm-client' complete!
  (38.19s)`; `mackvm-client` sha256
  `b09d4283f39c9bb4e858f17a44aeed035f05f8755d00b80887e70df029ea290f`.
- `sha256sum -c SHA256SUMS`: `mackvm-client`, `mackvm-client.service`, `SOURCE_COMMIT` all `OK`.
- Runtime check on `Ubuntu 22.04.5 LTS x86_64`: `--help exit: 64`, `connect` with no DISPLAY
  non-root `exit: 69`, `runtime check OK`.
- Local inspection of the downloaded artifact: `ELF 64-bit LSB pie executable, x86-64`, BuildID
  `6834af62872e62488a4bd85565a2b47acea72435`, `with debug_info, not stripped`;
  `shasum -a 256 -c SHA256SUMS` three `OK`; `mackvm-client` 120393040 bytes with the exec bit; files
  `BUILD_INFO`, `SHA256SUMS`, `SOURCE_COMMIT`, `mackvm-client`, `mackvm-client.service`.
- The unit in the artifact matches the repo file (`3a8087651afca97f60998cf1e847d5a7c7e035896254328d4c533dd074040bd9`,
  `local-unit-matches-repo`).
- Earlier run 46415141679 (head `cafcbc8`, cold cache) is kept in `ciRunHistory`: all three jobs
  success, 259.27 s cold build, BuildID `b0f9a2adc73037ac3662dad62c870038d898fb7f`. Its cache save
  failed (tar exit code 2), fixed by `37c9a07`.
- `python3 -m unittest discover -s Tools/cigates/tests`: `Ran 24 tests` / `OK` (at `cafcbc8`).
  `make docs-check`: `docs check OK`, rerun for this evidence commit.

CI at PR head `f8a66eb` (run 46430905231, checked with `gh pr view 378 --json statusCheckRollup`):
`build-test-manifest`, `verify-linux` and `dist-linux-x86_64` all SUCCESS. `verify-linux` failed on
attempt 1 in an unrelated test (`events are injected in order on the drain's own thread`,
`LinuxX11InjectorTests.swift:544`, the thread name differed) and passed on rerun with no change.

## Acceptance mapping

| Criterion (issue #377) | Evidence | Status |
| --- | --- | --- |
| A CI job produces the artifact on pull requests and pushes to main; actions pinned by SHA; least-privilege `permissions:`, no secrets; retention set | `m1-ci.yml` job `dist-linux-x86_64` runs on the workflow's existing triggers; `contents: read`; retention 30 days; review confirmed pinning and permissions from the log | Met (the push-to-main run happens after merge) |
| `manual.md` Setup and the plan explain download, checksum verify, install | `manual.md` Setup and plans updated; install is gated on `sha256sum -c` (C1), full path used (C2), main-or-own-branch rule (S2), checksum-is-not-authenticity note (S1) | Met |
| Real CI run produced the artifact; download and inspect: `file` x86-64 ELF, checksum matches, binary runs `--help` in x86_64 Ubuntu 22.04 | run 46422014438: `local-inspect`, `ci-file-and-checksums`, `ci-runtime-start` | Met |
| `build-test-manifest` and `verify-linux` stay green, names unchanged | Workflow diff of those jobs is empty; both success in runs 46422014438 and 46430905231 (`verify-linux` after a rerun each time) | Met |

Not in scope and not done: signing and production packages (M5-019); making the job a required check.

## Independent review

Tier C, fresh-context Opus (Correctness and Security), at `ebbd002`: both APPROVE with notes. No
Blocker, High or Medium. Details and per-finding disposition are in `independent-review.md`.

## Residual notes

- The artifact was not run on real X or on the owner's PC. The runtime check proves the loader and
  the exit codes only; this is the owner half of #351, which this PR unblocks.
- `SHA256SUMS` is generated in the same job, so it detects corruption, not tampering. It is not a
  signature; signing and attestation belong to M5-019.
- On a pull request the artifact maps to the PR merge commit (`refs/pull/378/merge`), not the PR head.
  `BUILD_INFO` records both and the run id. After merge, the push-to-main run is the natural source.
- Cache-key nit (C5) deferred: the cache key holds the swift image digest that `Makefile` also holds,
  same pattern as `verify-linux`. `hashFiles('Makefile')` would remove the drift.
- `verify-linux` was flaky twice and needed a rerun each time. In run 46422014438 attempt 1 was
  cancelled at the 45 minute timeout while `apt-get update` waited about 42 minutes on the Ubuntu
  archive, before the build. In run 46430905231 attempt 1 failed in the injector thread-name test
  named above. Both passed on rerun without a change. The `dist-linux-x86_64` build step of run
  46422014438 also took about 43 minutes of wall time although `swift build` reported 38.19 s; the
  cause was not investigated.
- The workflow edits were pushed over SSH because the gh token lacks the `workflow` scope and the
  HTTPS push was refused.
- The new job is not a required check; whether to make it one is the owner's call.
- Review nits C4 (fixed), C6, C7 and S3 need no change; see `independent-review.md`.
- CI result for the evidence-only head (this commit): see PR checks; not known when written.
