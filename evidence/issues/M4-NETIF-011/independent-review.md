# M4-NETIF-011 Independent Review (Tier B)

Reviewer: fresh-context reviewer. PR #403, reviewed at `dab5315`. Spec: issue #390, the
M4-NETIF-001 ADR, and the owner's 2026-12-02 approval to also change
`MacKVM_Implementation_Package_v2/schemas/e2e-result.schema.json` (no other schema). No Barrier or
Deskflow source was opened.

## Verdict

At `dab5315`: APPROVE, no blocker.

## What the reviewer ran

- Evidence suite in a separate worktree: 268 tests, OK.
- `make e2e ISSUE=M4-NETIF-010` with no script: `script_missing`, exit 66. The ID passed validation.
- `make e2e ISSUE=M4-NETIF-10`: exit 64 (`invalid_issue`).
- A temporary `M4-NETIF-010` dry-run script, with an artifact under `evidence/e2e/M4-NETIF-010/`:
  disposition `passed`, exit 0. The script was removed with the worktree.

## Checked by reading

- Every ID and path check uses `fullmatch`, so a trailing newline is rejected. Schema patterns are
  anchored with `^...$`.
- The six copies of the grammar agree.
- Path protection is unchanged: absolute paths, backslashes, NUL and `.`/`..` segments are still
  rejected, and an artifact must live under its own ID directory.
- Script discovery cannot claim another ID's scripts.
- `issue.schema.json:20` keeps the old pattern. It is not on the E2E path and was out of the
  approved scope.
- No absolute paths, user names, host names or IP addresses in the evidence files.

## Findings and dispositions

| # | Severity | Finding | Disposition |
| --- | --- | --- | --- |
| F1 | Low | Schema tests only checked acceptance. Nothing failed if the schema and Python patterns drifted apart. | Fixed in `246b7eb`. Three tests were added: schema rejection, literal pattern equality, and table agreement. Widening each of the four patterns one at a time turns the suite red (`tests/red-2-*.txt`). |
| F2 | Very low | The red and green entries in `commands.json` showed the same duration. | No numeric change. Both runs printed `5.015s` (`tests/red-unittest.txt` line 676). A `durationSource` field now records this. |

## Fix round

The host checked the `dab5315..246b7eb` delta, which changes only tests and evidence, and reran the
evidence suite: 271 tests, OK.
