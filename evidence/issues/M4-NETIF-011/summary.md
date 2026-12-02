# M4-NETIF-011 Evidence Summary

## Scope

Issue #390, PR #403, Tier B. Base `6ded36b`. Implementation `dab5315`, review fix `246b7eb`.
Design source: `docs/adr/M4-NETIF-001-interface-selection.md`. Details are in
`docs/tooling/M4-NETIF-011-evidence-id-pattern.md`.

## What was implemented

- `Tools/Evidence/validate_evidence.py` and `Tools/Evidence/run_e2e.py` accept
  `M4-NETIF-nnn` and `M4-NETIF-nnn-FOLLOWUP-nnn`. They still reject malformed IDs.
- The grammar is `(?:M[1-5]|M4-NETIF)-[0-9]{3}(?:-FOLLOWUP-[0-9]{3})?`, always fully matched. It
  lives in six places: the runner's issue and script-name patterns, the validator's issue and
  artifact-path patterns, and the `issueId` and artifact `path` patterns in `e2e-result.schema.json`.
- The schema change is outside the issue's Exact Files. The owner approved it on 2026-12-02 because
  `make e2e` would otherwise still reject M4-NETIF IDs. No other schema changed.

## Verification

| Check | Result |
| --- | --- |
| RED, before the change | 268 tests: 50 failures and 15 errors, all from rejected M4-NETIF IDs (`tests/red-unittest.txt`) |
| GREEN, at `dab5315` | 268 tests, OK (`tests/green-unittest.txt`) |
| Drift tests, one pattern widened at a time | All four runs red (`tests/red-2-*.txt`) |
| GREEN, at `246b7eb` | 271 tests, OK (`tests/green-2-unittest.txt`); host rerun: 271 tests, OK |
| `make verify` | 25 of 25 gates passed (`commands.json`) |
| Reviewer end-to-end run | A dry-run `M4-NETIF-010` script passed through `make e2e` with exit 0 |

## Not changed

- `schemas/issue.schema.json`: out of the approved scope, and not on the E2E path.
- The old pattern in `docs/tooling/M1-TOOLING-001-e2e-evidence-gate.md`. The new tooling doc
  supersedes it.
- Historical evidence and register files that quote the old pattern.

## Rollback

Revert PR #403. M4-NETIF evidence and E2E runs will be rejected again.
