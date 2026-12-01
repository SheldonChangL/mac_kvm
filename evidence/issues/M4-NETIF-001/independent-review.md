# M4-NETIF-001 Independent Review

- Reviewer: fresh-context Opus agent, Tier C
- Dates: 2026-12-01 (initial review and re-review)
- Target: PR #389 at `353a442` (initial), `54719c9` (re-review)
- Verdicts: REQUEST CHANGES at `353a442`; APPROVE with notes at `54719c9`
- Design review only; the reviewer ran `validate_package.py`, the contract test, `make docs-check` and
  `make architecture-check` in a scratch worktree, and opened no Barrier or Deskflow source.

## Findings and disposition

| ID | Severity | Finding | Round 2 (`54719c9`) | Round 3 (`21e65c6`) |
| --- | --- | --- | --- | --- |
| H1 | High | "Reconnect generation" misdescribed; a fallback could stick | Resolved: term defined; return at the first attempt after an established session ends and at each new generation; RED tests in 002 and 007 | none needed |
| H2 | High | Counted vs never-counted split not implementable (stalled TLS counted) | Resolved: 006 splits TCP and TLS phases, `timeout(.handshake)`; `disconnected` and `reset` never counted | none needed |
| H3 | High | Evidence tools reject `M4-NETIF-nnn` IDs | Partially resolved: new M4-NETIF-011 blocks 010; 010's script path missing (became N3) | N3 fixed |
| M1 | Medium | False claim that a launcher setting change restarts the server | Resolved: takes effect at next start, plus a restart offer | none needed |
| M2 | Medium | Port reuse on a swap can turn a fallback into a fatal `EADDRINUSE` | Resolved: risk row and RED test in 004 | Security N1 proof requirement added to 004 |
| M3 | Medium | 005 Exact Files did not cover its scope | Resolved: `ClientReport.swift` and the integration test added; `status` moved to 007 | none needed |
| M4 | Medium | Boilerplate acceptance; missing RED tests; guessed kernel behaviour | Resolved: RED tests added in 004 and 006; argument parsing moved to a tested type | none needed |
| M5 | Medium | 005 tier B did not match its security load | Resolved: Tier S with `security-review.md` | none needed |
| M6 | Medium | Contract order test brittle | Resolved: `test_series_orders_follow_their_dependencies` | none needed |
| L1 | Low | Stale 217 counts | Deferred to a docs follow-up, owner named in the ADR | still deferred |
| L2 | Low | Error taxonomy incomplete | Resolved | none needed |
| L3 | Low | Unspecified edges | Resolved | none needed |
| L4 | Low | Launcher corrupt-config path unrecorded | Resolved: ADR rule plus 008 acceptance | none needed |
| L5 | Low | Contract test mostly phrase presence | Partially resolved: unit file value pinned, name regex run on hostile names | accepted |
| Nits | Nit | `Equatable`/`Sendable` for the scope; live-session definition | Resolved | none needed |
| N1 | Medium | A strict server could exit on a cable pull before the path update arrives | new | Fixed: ADR lines 172 to 176 (grace of at most 2 s); RED tests in 002 (line 96) and 004 (line 100) |
| N2 | Low | Saved launcher kind had no persistence key | new | Fixed: `interfaceKind`, ADR lines 249 to 250; 008 lines 63 and 94 |
| N3 | Low | 010 script missing from Exact Files | new | Fixed: `M4-NETIF-010-interface-selection-e2e.md:57` |
| N4 | Nit | Client status line described a session that may not exist yet | new | Fixed: ADR line 301 |
| N5 | Nit | 004 may need `MacKVMApplication.swift` | new | Fixed: `M4-NETIF-004-mac-listener-interface-scope.md:56` |

## Verdict history

- `353a442`: REQUEST CHANGES (H1 and H2 froze semantics the real code cannot deliver; H3 blocked 010).
- `54719c9`: APPROVE with notes. N1 to be folded into the ADR before merge or carried as an acceptance
  criterion in 002 and 004; N2 to N5 may ride with the implementing issues.
- `21e65c6`: N1 to N5 addressed by the implementer and verified against the files (summary.md).
  No new independent review was run on this delta.
