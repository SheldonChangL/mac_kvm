# M4-NETIF-004 Evidence Summary

## Scope

Issue #382, PR #397, Tier S (listener exposure). Base `main` at the time of branching; round 1 on
`d64b409` (evidence `c59648a`); review fixes on `595ee8e`; R1 fix on `a31e168`; evidence head
`3ec6098`. Design source: `docs/adr/M4-NETIF-001-interface-selection.md`. Component doc:
`docs/components/M4-NETIF-004-server-listener-supervisor.md`.

## What was implemented

- **Scoped listener.** The Mac server can bind its listener to a chosen interface
  (`--interface=<name>`), with `--loopback-only` and `--interface=auto` as the other selections.
  Invalid or conflicting options exit 64.
- **Supervisor.** `ServerListenerSupervisor` runs one listener at a time and follows the
  `KVMCore` interface policy: strict mode waits and never widens; with
  `--allow-interface-fallback` it falls back to all interfaces only after the interface has been
  absent for the 10 s hysteresis, and restores immediately when it returns. A live session is
  kept and marked across the restore.
- **Fail-closed failures.** `EADDRINUSE` and unclassified listener failures are fatal and never
  widen. Every supervised fatal stop exits 69 with a fixed reason.
- **Kernel confirmation of absence.** Absence starts or continues the hysteresis only when the
  kernel confirms it (`if_nametoindex`, `SIOCGIFFLAGS`). A failed `socket()` or `ioctl` is
  `unknown` and never confirms absence; unconfirmed evidence ends a run.
- **Fallback connections.** Every non-live connection accepted by the all-interfaces listener is
  closed whenever that listener stops, for any reason.
- **Fixed status lines.** Names and addresses never appear in a status line or report.

## Acceptance criteria

| Criterion | Result | Evidence |
| --- | --- | --- |
| Strict mode never listens on a wider scope | Pass, policy and supervisor tests, and a differential test | `ServerListenerSupervisor` suite, `ServerPolicyDifferentialTests` |
| Fallback only after 10 s of confirmed absence, opt-in | Pass, 9.999 s and 10 s boundaries tested | supervisor suite |
| Restore is immediate, live session kept | Pass | supervisor suite |
| `EADDRINUSE` and unknown failures fatal, exit 69 | Pass | supervisor suite, smoke in `platform-probes.txt` |
| CLI usage errors exit 64 | Pass (8 cases) | `ServerInterfaceOptions` suite |
| Seven status lines match the ADR | Pass | supervisor suite |
| Inbound traffic limited to the chosen interface (local, IPv4) | Pass locally. Cross-host and IPv6 unverified | Residual notes, #388 |

## Review history

| Review | At c59648a | At 998cdfe | At 3ec6098 |
| --- | --- | --- | --- |
| Tier C (fresh Opus) | APPROVE with nits | APPROVE | not re-run |
| Security, Tier S (fresh Opus) | Conditional (F1, F2 Medium) | Pass (R1 Low) | Pass, R1 closed |

Details in `independent-review.md` and `security-review.md`.

## Verification

Final-head counts from `commands.json`:

- `swift test --package-path Packages/MacPlatform`: 414 tests in 12 suites; the listener and
  supervisor filter: 52 tests in 3 suites.
- Flake loop on the supervisor and listener suites: 50 of 50 passed (30 idle, 20 with every core
  busy), recorded in `tests/flake-loop-round3.txt`.
- Root `swift test`: 391 tests in 34 suites, including `ServerPolicyDifferentialTests`.
- `make verify`: 24 gates passed, 0 failed.
- Mutants: the reviewers' five supervisor mutants were killed; changing the KVMCore hysteresis
  to 9 s and the reference grace to 3 s both fail the differential test.
- `make verify-linux`: first run on `d64b409` passed locally (native arm64). Rounds 2 and 3 touch
  only macOS targets and docs; CI runs it.
- CI on head `3ec6098` (`gh pr checks 397`): `build-test-manifest` pass (6m23s),
  `dist-linux-x86_64` pass (1m18s), `verify-linux` pass (6m32s).

## Host decisions

- Security F1: absence requires kernel confirmation; failures are unknown and never confirm it
  (R1).
- Security F4: non-live all-interfaces connections are closed whenever that listener stops.
- Security F3: same-user port takeover is out of the threat model (denial of service only); the
  doc was corrected.
- Security F5 / Tier C F4: a differential test in `MacKVMSystemTests`, sharing the adapter and
  reference policy through symlinks.
- Tier C F1: flaky test fixed. Tier C F2: race accepted and documented. Tier C F3: supervised
  fatal stops exit 69.
- Files outside the Exact Files are host-accepted: the ADR amendment (kernel-confirmation
  definition), `ServerPolicyAdapter.swift`, `ReferenceServerPolicy.swift`, the two symlinks under
  `Tests/SystemTests/`, and `ServerPolicyDifferentialTests.swift`.

## Residual notes

- **Cross-host and IPv6 inbound test: unverified.** The negative tests connect from the same
  machine over IPv4. A two-host IPv4 and IPv6 inbound negative test is a gate before strict mode
  counts as a verified control. Handed to #388, together with the wired direct-cable check (#399).
- **Wired direct-cable case: unverified.** No test covers a real up interface with no route.
- **#399.** `NWPathMonitor` does not report a manually addressed wired interface. With the
  kernel-confirmation rule this no longer widens exposure, but strict mode on such an interface
  waits forever until #399 is fixed.
- **Launcher hand-off, #386.** A persistent "session not on chosen interface" warning, a
  disconnect-and-return action, and a non-zero exit code treated as a failure. Today the marker
  is a single stdout line.
- **Restore/live race (Tier C F2).** A fallback connection that has claimed the slot but whose
  live event is not yet queued can be closed by a restore. The client reconnects; exposure does
  not grow. Documented in the component doc.
- **Symlinks.** The two test symlinks need `core.symlinks=true`; one source is compiled into two
  modules. Accepted.
- **Unbounded event stream (security F6) and `stopped()` start-before-cancel (F7).** Info only;
  F7 was probed by Tier C and is not a defect.
- **CI flake.** The first `verify-linux` run failed in the #396 trust-store test, which this PR
  does not touch; the rerun passed.
- **No amd64 local run.** Local Linux runs were native arm64; x86_64 is covered by CI.
