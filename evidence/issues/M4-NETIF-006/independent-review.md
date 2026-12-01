# M4-NETIF-006 Independent Review (Tier C)

Reviewer: fresh-context Opus, 2026-12-01. PR #392, reviewed at `862e33d`, re-reviewed at
`c429d59` (delta `862e33d..c429d59`: fix `9a42ee2` plus evidence). Spec: the ADR, the issue and
`docs/platform/linux/M1-055-FOLLOWUP-001-linux-tls-transport.md`. No Barrier or Deskflow source was
opened.

## Verdicts

- At `862e33d`: REQUEST CHANGES. Design and code correct, but `verify-linux` failed on CI (F1) and
  the evidence named a host (F2).
- At `c429d59`: APPROVE (Tier C).

## Findings and dispositions

| # | Severity | Finding | Disposition |
| --- | --- | --- | --- |
| F1 | High (blocker) | `nonLoopbackFails(interfaceUp: false)` needs a down non-loopback interface; CI runs (run 46557071434) found only `lo` and `eth0` and failed with exit code 2. | Fixed in `9a42ee2`: the up case runs everywhere, the down case is gated with `.enabled(if:)`. `verify-linux` passes on `c429d59`. The down case is skipped on CI (O2). |
| F2 | Medium | `environment.json` contained a host name. | Fixed: removed; the reviewer's grep of evidence and design doc found no host name, user name or home path. |
| F3 | Medium | The post-TCP remap (`afterTCP`) had no test; removing it left 35/35 passing. | Fixed: `postTCPErrorsRemapped`, `postTCPChannelTimeoutRemapped`, `resetAfterAccept`. The mutant now fails with 9 issues (re-run by the reviewer). |
| F4 | Low | `M1-055-FOLLOWUP-001` error table and deadline text stale; outside the Exact Files. | Updated in the PR and disclosed. Accepted by the host (O1): content correct, and this change invalidated the old table. |
| F5 | Low | PR wording said the errno switch had no `default`; only the kind switch is exhaustive. | Fixed in the PR body and design doc. |
| F6 | Low | Negative "nothing connected" checks use fixed 200 ms sleeps. | Acknowledged. They can only miss a stray connection, never mask a race; index 0 and out-of-range are already asserted deterministically. |
| F7 | Info | Doc said "revert this issue's commit" while the PR has two commits. | Fixed in the doc and PR body. |
| N1 | Low (new) | `injectChannelErrorForTesting` is a `package` method on the production type. | Accepted; it can only inject a failure. Analysed in `security-review.md`. |
| N2 | Low (new) | `postTCPFailure` polls up to 200 x 10 ms for `state.channel`, and stops the server in an unstructured `Task`. | Accepted: once the channel is set, `tcpEstablished` already is, so the result is deterministic. |

## Host decisions

- O1: accept the doc update outside the Exact Files. Accepted.
- O2: accept that `nonLoopbackDownFails` is always skipped on CI and runs only where a down
  non-loopback interface exists. Accepted; recorded as residual.

## Checks that passed

- Bind in the channel initializer, verified against the pinned swift-nio `Bootstrap.swift`: every
  happy-eyeballs socket, and a failed bind closes the socket without connecting. Mutants removing
  the IPv6 bind or only its `setOption` were killed (2 failures each).
- Index 0 and above `Int32.max` are refused before any socket.
- Phase split: deadline, connect callback and channel events share one event loop, so there is no
  race. A mutant making the deadline always `timeout(.connect)` was killed.
- Callers: `ReconnectManager` stops only on a non-`.backoff` disposition, and every remapped code
  keeps `.backoff`; `ClientRuntime` exits 78 only on `security` codes, unchanged. The only visible
  change is the report string `timeout.handshake` instead of `timeout.connect`, as the ADR says.
- No diff hunk touches the #373 backpressure code.

## What the reviewer ran (native arm64, `swift:6.2.3-jammy`, no `--cap-add`)

At `c429d59`: `swift build --build-tests` (no warnings); `swift test --filter LinuxTLSTransport`
40 tests in 3 suites, three runs in a row; root `swift test` 541 tests in 55 suites; the
`afterTCP`-removed mutant, 9 issues; `gh pr checks 392`, all three checks pass. KVMContracts,
BarrierCompatibility and X11 were not re-run (packages untouched by the diff).
