# M4-NETIF-002 Independent Review

- Reviewer: fresh-context agent, Tier B (reviewed as Tier C depth)
- Date: 2026-12-01
- Target: PR #391 at `6624364`, re-review at `07cfb26`
- Verdict: APPROVE (initial: approve code after F1 fix; re-review: approve, N1 to N3 Low/Nit)
- The reviewer did not open any Barrier or Deskflow source.

## Review

The state machines match the ADR. A strict server or client cannot widen exposure; an unknown listener
failure cannot widen exposure without path evidence; trust, TLS and handshake failures never count. The
only transitions into `fallbackListening` come from `waitingBeforeFallback`, reachable only when fallback
is allowed and only from path-absent evidence. Evidence was checked for privacy (no user names, host
names, addresses; paths masked). The 7 ADR resolutions were judged reasonable, except no. 4 (state-based
flagging), fixed under F2.

## Findings and disposition

| # | Severity | Finding | Disposition | Fix |
|---|---|---|---|---|
| F1 | High | PR body belonged to a different PR | Fixed: body replaced with the M4-NETIF-002 AC map and resolutions | PR body |
| F2 | Medium | `liveSessionStarted()` inferred the listener from current state | Fixed: `liveSessionStarted(acceptedBy:)`, two race tests (O2) | `57592f2` |
| F3 | Low | Stale reports from a superseded attempt/generation counted | Fixed: `ClientAttemptToken`, stale tests | `57592f2` |
| F4 | Low | No "path unknown" server input | Fixed: `awaitingPath` state, `init(fallbackAllowed:now:)` | `57592f2` |
| F5 | Low | No monotonic time source for 004 | Fixed: `InterfacePolicyTimeSource`, wiring doc | `57592f2` |
| F6 | Low | Missing `strict` treated as false, ADR says unreadable | Fixed per ADR (O3) | `57592f2` |
| F7 | Nit | Coverage gaps (fuzz depth, grace sequences) | Fixed: longer fuzz, `graceAvailableThenAbsent`, race tests | `57592f2` |
| F8 | Nit | Linux count mismatch in evidence | Fixed: correction note in `commands.json` | `57592f2` |
| O1 | Owner | Exactly 2.000 s: fatal vs loss | Fatal; issue AC wording updated | `57592f2` |
| N1 | Low | `sessionEnded` ordering before `nextAttempt` undocumented | Fixed: doc sentence | `8b9cf2a` |
| N2 | Nit | Legacy init allowed hysteresis without path evidence | Fixed: legacy init removed | `8b9cf2a` |
| N3 | Nit | Mutation R3 survived (no test for it) | Fixed: `endForLaterAttemptWithoutEstablishIgnored` | `8b9cf2a` |
| N4 | Info | Issue file AC line changed | Accepted: owner decision O1 | n/a |

## What the reviewer ran

Scratch detached worktrees, foreground, no pushes:

- At `6624364`: `swift test --filter Interface` passed with 46 tests in 4 suites. 8 mutations
  (threshold 3 to 2; count handshake; non-EADDRINUSE failure straight to hysteresis; strict enters
  hysteresis; grace `>=` to `>`; count disconnected; live session never flagged; `sessionEnded` does not
  reset): 8/8 killed.
- At `07cfb26`: `swift test --filter Interface` passed with 56 tests in 4 suites. 4 mutations: R1
  (state-based flagging), R2 (`sessionEnded` ignores `sessionLive`), R4 (strict hysteresis from
  `awaitingPath`) killed; R3 (`nextAttempt` not clearing `sessionLive`) survived, which is N3.
- After `8b9cf2a`, the implementer re-ran R3: killed (`r3-mutation-n3` in `commands.json`, 2 issues; the
  filter now has 57 tests). The reviewer did not re-review that delta separately.
