# M4-NETIF-001 Evidence Summary

## Scope

An ADR, a backlog, and a contract test. No product code.

Files: `docs/adr/M4-NETIF-001-interface-selection.md`, the issue files
`MacKVM_Implementation_Package_v2/issues/M4/M4-NETIF-001..011-*.md`, `issues_manifest.json`,
`issues_index.csv`, `EXECUTION_ORDER.md`,
`Tests/Contracts/test_m4_netif_001_interface_selection.py`, and this directory.
Issue #379, PR #389, Tier S (docs). Base `e40646e`; first reviewed at `353a442`; re-reviewed at
`54719c9`; third-round fixes at `21e65c6`.

The ADR fixes the network-interface selection semantics for both ends (Mac server and Linux client),
the fallback and return rules, persistence, the two settings UIs, and the security threat model. The
backlog registers M4-NETIF-002..011 as the implementation series (011 is new: evidence tools accept
M4-NETIF IDs, and it blocks 010). The contract test pins the invariants, the name rule, the unit's
address families and the issue map.

## Decisions recorded (final state)

Owner decisions of 2026-12-01 (the second set, after the PR reviews, supersedes the first where they
conflict).

| Question | Final decision |
| --- | --- |
| Mac server, named interface | Strict by default. Fallback to all interfaces is opt-in (`--allow-interface-fallback`, launcher warning). The client has fingerprint pinning; the server does not authenticate the client. |
| Fallback trigger (server) | Path evidence only, after the chosen interface is absent for 10 s. A listener failure waits at most 2 s for a path update, then is fatal if the interface still looks available. Port in use stays fatal. |
| Restore (server) | Immediate. A live session that came in over another interface is kept, flagged, and offered "disconnect and return to the chosen interface". |
| Linux client | Fallback on by default, `--strict-interface` opt-out. 3 consecutive counted connect failures. Trust, TLS (including a stalled handshake), `disconnected`, `reset` and cancellation never count. Return at the first attempt after an established session ends and at each new `ReconnectManager` generation. |
| Binding | `SO_BINDTOIFINDEX` with index > 0 on every socket, `getsockopt` check in strict mode. |
| systemd unit | No `AF_NETLINK`. Names resolve through `if_nametoindex`, `SIOCGIFFLAGS` and sysfs. |
| Names | `[A-Za-z0-9][A-Za-z0-9._-]{0,14}`, `auto` reserved, single-token `--interface=<name>`. Settings store automatic as an empty or absent value. |
| Settings | Corrupt or refused Linux file: automatic, not strict, with its own fixed status line. Interface kind is persisted on both ends; a kind change warns and does not block. |
| Linux GUI | zenity dialog. The launcher is extended in place. A change applies at the next start or restart. |
| Series | M4-NETIF-002..011, Mac and Linux tracks in parallel; 005 is Tier S; 011 blocks 010. |

## Review history

| Round | Head | Tier C | Security |
| --- | --- | --- | --- |
| 1 | `353a442` | REQUEST CHANGES: H1 to H3, M1 to M6, L1 to L5 | REQUEST CHANGES: F1 to F13, D1 to D5 |
| 2 | `54719c9` | APPROVE with notes: N1 to N5 | APPROVE with notes: F13 partial, N1, R1 |
| 3 | `21e65c6` | N1 to N5 fixed (verified below) | F13, N1 and R1 fixed (verified below) |

Round 3 was a self-check against the notes; it was not a new independent review. Details are in
`independent-review.md` and `security-review.md`.

Round 3 verification at `21e65c6`:

| Item | Where |
| --- | --- |
| Tier C N1: 2 s grace after a listener failure | ADR lines 172 to 176; RED tests in `M4-NETIF-002-interface-preference.md:96` and `M4-NETIF-004-mac-listener-interface-scope.md:100` |
| Security N1: `allowLocalEndpointReuse` proven unneeded or extra tests | ADR line 65 (the listener never sets it) and line 457 (risk row); `M4-NETIF-004-mac-listener-interface-scope.md:106` |
| Security N2/R1/F13: kind persisted on both ends | ADR lines 249 to 250 (`interfaceKind`), 259 to 260 (Linux settings file), 323 to 325 (warning, same rule on Linux); `M4-NETIF-008-launcher-interface-picker.md:63,94` |
| Tier C N3: 010 script in Exact Files | `M4-NETIF-010-interface-selection-e2e.md:57` |
| Tier C N4: status wording | ADR line 301 ("until a session established this way ends") |
| Tier C N5: `MacKVMApplication.swift` in 004 | `M4-NETIF-004-mac-listener-interface-scope.md:56` |

## Validation

From `commands.json` (exit 0 unless noted):

| Round | Command | Result |
| --- | --- | --- |
| 1 | `python3 -m unittest Tests/Contracts/test_m4_netif_001_interface_selection.py` (RED, ADR moved aside) | exit 1; `Ran 9 tests; FAILED (errors=6).` |
| 1 | `make docs-check` | `docs check OK` |
| 1 | `python3 Tools/Backlog/validate_package.py` | `PACKAGE OK: 227 issues, 5 milestones, 17 epics` |
| 1 | contract test | `Ran 9 tests; OK.` |
| 1 | `python3 -m unittest discover -s Tests/Contracts -p 'test_*.py'` | `Ran 186 tests; OK.` |
| 1 | `make verify` | `cigates report status passed: 24 gates passed` |
| 3 | `make docs-check` | `docs check OK` |
| 3 | `python3 Tools/Backlog/validate_package.py` | `PACKAGE OK: 228 issues, 5 milestones, 17 epics` |
| 3 | contract test | `Ran 12 tests; OK.` |
| 3 | `python3 -m unittest discover -s Tests/Contracts -p 'test_*.py'` | `Ran 189 tests; OK.` |

Round 2 recorded the same four results as round 3 (228 issues, 12 tests, 189 tests).

## Residual notes

- `make verify` ran only in round 1 (24 gates). Rounds 2 and 3 changed documents, issue files and the
  contract test only, and ran the four commands above.
- The stale "217" issue counts (`README.md`, `BACKLOG_STATISTICS.md`, `package_report.json`) are a
  docs follow-up, recorded in the ADR's known-issues table.
- Launcher issues I3 (TLS errors map to exit 78 with `RestartPreventExitStatus=78`) and I4 (launcher
  imported `serverBinary`, `clientSSHHost` with a leading `-`, `clientRestartCommand`) pre-date this
  work and are out of scope. They are listed in the ADR with an owner for separate follow-ups.
- Kernel and `NWListener` risks (does `requiredInterface` isolate, does a session survive cancelling
  its listener, device-bound connect behaviour, unprivileged `SO_BINDTOIFINDEX` needs Linux 5.7) are
  deferred to M4-NETIF-004, 006 and 007, which carry RED tests and stop conditions.
- CI: see PR checks.
- The security reviewer was a fresh-context Opus agent (owner decision 2026-11-17: fresh-context review
  replaces Codex for Tier S). Merge is the owner's decision.
