# Evidence tools accept M4-NETIF issue IDs

Issue M4-NETIF-011 (GitHub Issue #390), from ADR
[`M4-NETIF-001`](../adr/M4-NETIF-001-interface-selection.md). It extends the FOLLOWUP id
rule in [`M1-TOOLING-001`](M1-TOOLING-001-e2e-evidence-gate.md) so that `make e2e` and
`Tools/Evidence/validate_evidence.py` work for the M4-NETIF series.

## Grammar

An E2E issue id is

```
(?:M[1-5]|M4-NETIF)-[0-9]{3}(?:-FOLLOWUP-[0-9]{3})?
```

matched as a whole string. The only new base is the exact prefix `M4-NETIF-`: `M4-NETIF-010`
and `M4-NETIF-010-FOLLOWUP-001` are accepted. Other milestones (`M5-NETIF-010`), other words
(`M4-NETX-010`), lower case, two or four digits, a second suffix, a trailing slug and
surrounding white space are rejected. Every existing `Mx-nnn` and `Mx-nnn-FOLLOWUP-nnn` id
keeps its meaning.

The same grammar appears in four places, which must stay identical:

| Place | Use |
|---|---|
| `Tools/Evidence/run_e2e.py` `ISSUE_PATTERN` | `--issue` / `make e2e ISSUE=...` |
| `Tools/Evidence/run_e2e.py` `SCRIPT_NAME_PATTERN` | the resolved script name, `<id>-<slug>.sh` |
| `Tools/Evidence/validate_evidence.py` `ISSUE_PATTERN` and `ARTIFACT_PATH_PATTERN` | `issueId`, `--expected-issue` and the `evidence/e2e/<id>/` artifact root |
| `MacKVM_Implementation_Package_v2/schemas/e2e-result.schema.json` | `issueId` and the artifact `path` pattern |

`SchemaContractTests` keeps the schema equal to the validator, and
`IssueGrammarConsistencyTests` keeps the runner equal to the validator.

## Script resolution

Script resolution does not change. `M4-NETIF-010` resolves only
`Tests/SystemTests/Scripts/M4-NETIF-010-<slug>.sh`. It never claims a
`M4-NETIF-010-FOLLOWUP-nnn-<slug>.sh` script and never claims the scripts of `M4-010`,
`M4-NETIF-011` or any other id; those ids never claim its script either.

## Not changed

- `schemas/issue.schema.json` (backlog issue ids) and the other schemas.
- `evidence/registers/M1-023.json` `relatedIssuePattern`, which is a register rule, not an
  E2E id.
- The pattern text quoted in `docs/tooling/M1-TOOLING-001-e2e-evidence-gate.md`, which is
  outside this issue's Exact Files; this document supersedes it for M4-NETIF ids.

## Tests

`python3 -I -m unittest discover -s Tools/Evidence/tests -p 'test_*.py' -v`:

- `test_validate_evidence.py`: the shared accept and reject tables (validator and schema),
  `NetifIssueTests` (every status, own artifacts, path traversal, artifacts and
  `--expected-issue` of other ids).
- `test_run_e2e.py`: the shared tables, `NetifScriptResolutionTests`,
  `NetifExecutionTests` and `IssueGrammarConsistencyTests`.
