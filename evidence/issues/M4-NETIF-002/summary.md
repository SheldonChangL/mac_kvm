# M4-NETIF-002 Evidence Summary

## Scope

Issue #380, PR #391, Tier B, branch `codex/m4-netif-002-interface-fallback-policy`. Base `fb014f0`
(ADR PR #389 merge). Code commits `100cc14` (feat), `57592f2` (review fixes), `8b9cf2a` (re-review
fixes). Exact Files: `InterfacePreference.swift`, `InterfaceFallbackPolicy.swift`, the two test files in
`Packages/KVMCore/`, and `docs/components/M4-NETIF-002-interface-preference.md`. One further file changed
with an owner decision: the O1 wording of one Acceptance Criteria line in the issue file.

## What is implemented

Pure `KVMCore` types for `docs/adr/M4-NETIF-001-interface-selection.md`; nothing is wired yet
(M4-NETIF-004 server, M4-NETIF-007 client, M4-NETIF-005 settings).

- `InterfaceName`: `[A-Za-z0-9][A-Za-z0-9._-]{0,14}`, `auto` reserved; description, debugDescription and
  mirror redact the name.
- `InterfacePreference` (`.automatic | .named(name, fallback:)`): command-line parsing (server strict by
  default, `--allow-interface-fallback` opts in; client falls back by default, `--strict-interface` opts
  out), settings parsing (`nil` = unreadable), `unusableSettingsFile` = automatic, non-strict.
- `InterfaceFallbackPolicy.counting(for:)`: exhaustive nested `switch`, no `default`; only
  `transport(.unavailable)`, `transport(.refused)`, `timeout(.connect)` count.
- `ClientInterfacePolicy`: threshold 3, return after an established session ends, fresh counter per
  generation, strict never plans an automatic attempt; `ClientAttemptToken` rejects stale reports.
- `ServerInterfacePolicy`: injected monotonic `Duration` (`InterfacePolicyTimeSource`), `awaitingPath`
  initial state, fallback only from 10 s of continuous path absence, 2 s listener-failure grace,
  immediate restore, `liveSessionStarted(acceptedBy:)`.

## Acceptance Criteria

| AC | Evidence |
|---|---|
| Name rule rejects/accepts the listed names | `InterfacePreferenceTests.rejectsInvalidNames`, `acceptsValidNames`, `byteLimitBoundary` |
| Counted set exactly three codes; all others never count | `InterfaceFailureClassificationTests`, `ClientInterfacePolicyTests.neverCountedLeavesCounter` |
| Automatic attempt keeps counter; 3rd counted failure switches; return after session end; new generation resets | `missingInterfaceIsAutomatic`, `automaticAttemptDuringFallbackDoesNotCount`, `thresholdBoundary`, `returnsAfterSessionEnds`, `newGenerationResets`, `stale*` |
| Server: failure with path up fatal; 9.9 s no fallback; 10 s fallback; immediate restore; live session flagged | `listenerFailureWithPathAvailableIsFatal`, `hysteresisBoundary`, `restoreIsImmediate`, `liveSessionFlaggedAcrossRestore`, `fallbackSessionCompletingAfterRestoreIsFlagged` |
| Strict never falls back | `strictWaits`, seeded client and server `strictNeverFallsBackFuzz` |
| Listener failure before path update; < 2 s loss; exactly 2.000 s fatal | `listenerFailureThenPathLossStrict`, `listenerFailureThenPathLossFallback`, `graceAvailableThenAbsent`, `pathLossAfterGraceIsFatal` |
| Happy, boundary, invalid input, cleanup/idempotency | `happyPath`, boundary tests, `invalidCommandLineName`, `settingsInvalid`, `failureIdempotency`, `liveSessionOnChosenInterface` |
| ADR consistency; no name in logs or status | `descriptionHidesName`; the types never log |
| Architecture, lint, build, tests, no new warnings | see Verification |

## ADR ambiguity resolutions (7) and host decisions

1. `transport(.resourceExhausted)` is not counted (the ADR list is exhaustive).
2. Any failure of the fallback listener is fatal (unknown failures never widen exposure).
3. Inclusive boundaries: exactly 10.000 s falls back; exactly 2.000 s after a listener failure is fatal.
4. A live session is flagged by the listener that accepted it, not by the current state (changed by F2).
5. A strict client keeps counting but never switches; 007 must not render the count.
6. Only lowercase `auto` is reserved; `Auto` is a valid name.
7. Settings API shape: `settings(...) -> InterfacePreference?` plus `unusableSettingsFile`; the
   refused/unreadable split is file-level and stays in 005.

Host decisions on PR #391:

- O1: exactly 2.000 s after a listener failure is fatal (the side that does not widen exposure); the
  issue AC wording was updated to match.
- O2: F2 is fixed in this PR (`liveSessionStarted(acceptedBy:)`).
- O3: a missing `strict` in settings is unreadable, per the ADR.

## Review history

- Review at `6624364`: approve code; F1 High (wrong PR body), F2 Medium, F3 to F8; 8/8 mutations killed.
- Fixes at `57592f2` (F2 to F8, O1 to O3); evidence `07cfb26`.
- Re-review at `07cfb26`: APPROVE, N1 to N3; 3 of 4 mutations killed (R3 survived = N3).
- Fixes at `8b9cf2a` (N1 doc ordering note, N2 legacy init removed, N3 test
  `endForLaterAttemptWithoutEstablishIgnored`); evidence `a9be933`. Details in `independent-review.md`.

## Verification (from `commands.json`)

RED: `r1-red-build` and `r2-red-build` fail as expected against the earlier sources. Mutations: `r2-mutations`
4 killed (one test tightened first), `r3-mutation-n3` killed after the N3 test (2 issues).

At `8b9cf2a`:

- macOS `swift test`: 389 tests in 33 suites passed; `--filter Interface`: 57 passed.
- `make verify`: 24 PASSED, 0 FAILED. `make docs-check`, `make architecture-check` OK;
  `make backlog-check`: PACKAGE OK, 228 issues.
- Linux arm64 (native `swift:6.2.3-jammy`), KVMCoreTests filter: 383 tests in 31 suites passed.

At `57592f2` (last full Linux run): root 578 tests in 58 suites; KVMContracts 118; BarrierCompatibility
374; X11 under Xvfb 161. macOS then: 388 / `--filter KVMCoreTests` 382 / `--filter Interface` 56.

CI: see PR checks.

## Residual notes

- The last full Linux suite ran at `57592f2`; round 3 touched only KVMCore and its tests, so it ran only
  the KVMCore filter.
- No amd64 run: `make verify-linux` pins `--platform linux/amd64`, which is not run locally.
- `commands.json` round-1 count correction: 374 is the BarrierCompatibility count; the root run was 568.
  The XML `tests=` attribute undercounts parameterized tests versus `<testcase>` elements.
- API notes for M4-NETIF-004 and 007:
  - Client: report `sessionEnded` before the next `nextAttempt`; a late report is ignored as stale and the
    return to the chosen interface is delayed until the next generation.
  - Server: tag every accepted connection and call `liveSessionStarted(acceptedBy:)`; do not pass the
    policy's current `listener`. Close non-live fallback connections when `listener` goes from
    `allInterfaces` to `chosenInterface`.
  - Tokens: carry the `ClientAttemptToken` of each attempt into every outcome report.
  - `awaitingPath`: build the server policy with `init(fallbackAllowed:now:)` and let the first path
    update decide; do not seed it with a guessed path value.
  - Time: use `InterfacePolicyTimeSource.continuous()`; `KVMClock` has no reading API.
- Process incident: the PR body first posted for #391 belonged to another PR (a shared scratchpad file was
  reused). The review caught it (F1) and the body was replaced.
- Rollback: revert the PR's commits; nothing else uses these types yet.
