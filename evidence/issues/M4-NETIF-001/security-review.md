# M4-NETIF-001 Security Review

- Reviewer: fresh-context Opus agent (owner decision 2026-11-17: fresh-context review replaces Codex
  for Tier S)
- Target: PR #389 at `353a442` (initial) and `54719c9` (re-review of the delta `353a442..54719c9`)
- Verdicts: REQUEST CHANGES at `353a442`; APPROVE with notes at `54719c9`
- Design review only. The reviewer did not run the contract test in the re-review and did not
  independently verify `tests/results.json`. No Barrier or Deskflow source was opened.

Threat model established by the reviewer: the server does not authenticate the client (screen-name
match only, first come first served), and TLS pinning is one-way. A fallback on the server therefore
widens who can become the client, not who can impersonate the server.

## Findings and disposition

| ID | Severity | Finding | Round 2 (`54719c9`) | Round 3 (`21e65c6`) |
| --- | --- | --- | --- | --- |
| F1 | High | Server fallback on by default exposes keyboard and clipboard to excluded networks | Resolved: server strict by default, fallback opt-in with warning; threat model in the ADR; "client connected during fallback" status | none needed |
| F2 | Medium | Catch-all fallback trigger is fail-open | Resolved: path evidence is the only trigger; other listener failures are fatal | Grace of at most 2 s before classifying a failure (Tier C N1) |
| F3 | Medium | Restore can be held by a squatting session; "live" undefined | Resolved: restore does not wait for a session; live defined; non-live connections closed | none needed |
| F4 | Medium | Strict isolation unproven; alternative would weaken it | Resolved: negative inbound test; `requiredLocalEndpoint` is not isolation | none needed |
| F5 | Medium | Attacker can trigger the widening by flapping the link | Resolved: 10 s hysteresis; flap does not leak listeners | none needed |
| F6 | Medium | `AF_NETLINK` in the unit is unneeded attack surface | Resolved: not added; `if_nametoindex`, `SIOCGIFFLAGS`, sysfs; contract test pins the unit | none needed |
| F7 | Medium | `SO_BINDTOIFINDEX` index 0 unbinds silently | Resolved: index > 0, every channel, `getsockopt` check in strict, exhaustive switch | none needed |
| F8 | Low | Name rule allows a leading `-` or `.` | Resolved: first character alphanumeric; single-token `--interface=` | none needed |
| F9 | Low | Settings file read and write needs a testable spec | Resolved: flags, `fstat`, 4 KiB cap, directory checks; 005 is Tier S | none needed |
| F10 | Low | Status file content and path checks unclear | Resolved: no names, `XDG_RUNTIME_DIR`, `lstat`, `O_EXCL` | none needed |
| F11 | Low | zenity script, `.desktop`, `systemctl` requirements | Resolved: 009 acceptance | none needed |
| F12 | Low | Launcher name validation, invalid config, fallback indicator | Resolved: invalid name refuses start; fixed status lines | none needed |
| F13 | Low | Interface name is not a stable identity | Partially resolved: Mac kind warning only; no persistence key | Fixed: `interfaceKind` persisted on Mac and Linux, warning does not block (ADR lines 249 to 260, 323 to 325) |
| D1 | Decision | Server fallback default | Applied: strict default, opt-in | none needed |
| D2 | Decision | `AF_NETLINK` | Applied: not added | none needed |
| D3 | Decision | Live session at restore | Applied: keep, warn, "disconnect and return" | none needed |
| D4 | Decision | Hysteresis | Applied: 10 s, restore immediate | none needed |
| D5 | Decision | Rejected settings file | Applied: fail-open with a distinct fixed status line | none needed |
| N1 | Low | `allowLocalEndpointReuse` may weaken "port in use is fatal" (possible `SO_REUSEPORT`) | new | Addressed: ADR line 65 (listener never sets it) and line 457; 004 line 106 prefers proof it is unneeded, otherwise RED test with reuse on, a second-process bind test, and the observed socket options recorded |
| R1 | Info | ADR inconsistent: saved kind had no key | new | Fixed: `interfaceKind` (see F13) |
| I1 to I6 | Info | Client fallback DoS only; strict covers TCP not DNS; I3 and I4 pre-existing; no Bonjour (004 keeps `includePeerToPeer = false`); names in argv acceptable | I3 and I4 recorded as out of scope in the ADR with an owner | unchanged |

## Verdict history

- `353a442`: REQUEST CHANGES. F2, F3, F7 and F8 were frozen-rule problems; D1 and D2 needed an owner
  answer.
- `54719c9`: APPROVE with notes. F1 to F12 and D1 to D5 resolved; F13 partial (Low); N1 (Low) and R1
  (Info) can be handled in 004 and 008. Merge remains the owner's decision.
- `21e65c6`: F13, N1 and R1 addressed by the implementer and verified against the files. No new
  independent security review was run on this delta.
