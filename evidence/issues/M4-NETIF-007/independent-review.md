# M4-NETIF-007 Independent Review (Tier C)

Reviewer: fresh-context reviewer. PR #398, reviewed at `acdf411`, re-reviewed at `66f3e91` (delta
`acdf411..66f3e91`). Spec: the ADR, the issue file, `InterfaceFallbackPolicy` and the M4-NETIF-005
and 006 platform docs. No Barrier or Deskflow source was opened.

## Verdicts

- At `acdf411`: APPROVE (no blocker; one Medium test gap).
- At `66f3e91`: APPROVE. No new blocker.

## Findings and dispositions

| # | Severity | Finding | Disposition |
| --- | --- | --- | --- |
| F1 | Medium | The `sessionEnded` report on the error-ending session path had no test (mutant survived 16/16). | Fixed in `66f3e91`: new test covers `disconnected` and `reset`; the mutant is now killed. |
| F2 | Low | M4-NETIF-005 doc still described the removed interim exit-69 behaviour. | Fixed in `66f3e91` (outside the Exact Files, host accepted, O6). |
| F3 | Low | Existing window between the `connect()` refusing check and `manager.connect()`. | No change: not a regression, recorded. |
| F4 | Info | Two interleaved `connect()` calls could in theory count one extra failure. | No change. |
| F5 | Info | Status file write is synchronous I/O with a blocking `flock`. | Fixed in `66f3e91` as security L-2 (`LOCK_NB`, `LOCK_UN` before close). |

## Host decisions (O1-O6)

- O1: EPERM status line is outside the ADR table. Accepted; line added to the ADR table in `66f3e91`.
- O2: availability counted only up and running. Changed: a usable address is now required.
- O3: stale status file after a crash. Documented, no mechanism added.
- O4: GitHub #385 title. Fixed.
- O5: real systemd user-unit verification. Deferred to M4-NETIF-010.
- O6: F2 doc drift. Fixed in this PR, accepted outside the Exact Files.

## Mutants (re-review)

F1 (remove the catch-path `sessionEnded`), O2 (remove the address guard) and L-1 (remove
`afterConnected`) were each killed by the new tests.

## Residual notes

- Edits outside the Exact Files (`LinuxTLSTransport.swift` and tests, ADR table, 005 doc) are
  disclosed in the PR and accepted.
- The first `verify-linux` attempt failed only in unrelated Xvfb tests: the trust-store test (#396)
  and the TLS "matching pin" test (#400). The reviewer judged neither caused by this change; the
  rerun passed.
- Not verified here: real systemd user unit (M4-NETIF-010), `EPERM` beyond injection, local amd64.
