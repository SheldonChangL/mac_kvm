# M4-NETIF-004 Security Review (Tier S, fresh context)

Reviewer: fresh-context Opus, which the owner decided on 2026-11-17 replaces Codex for Tier S.
PR #397, reviewed at `c59648a`, re-reviewed at `998cdfe` and `3ec6098`. Method: code reading plus
foreground probes on unused ports; no Barrier or Deskflow source was opened.

## Verdicts

- At `c59648a`: conditional (two Medium findings, F1 and F2).
- At `998cdfe`: pass; R1 (Low) recommended before merge.
- At `3ec6098`: pass; R1 closed, no new findings.

## Threat model checked

- Strict mode cannot widen exposure; unknown failures and `EADDRINUSE` are fatal; a listener
  error alone cannot trigger fallback; restore is immediate and closes pending fallback
  connections; the live marker follows the accepting listener.
- A scoped listener binds the wildcard address and relies on the kernel's bound-interface filter;
  no `SO_REUSEPORT`; no local endpoint reuse; one listener at a time.
- Status lines are fixed text; no name or address in any report.

## Findings and dispositions

| # | Severity | Finding | Disposition |
| --- | --- | --- | --- |
| F1 | Medium | A path-monitor blind spot or `.unsatisfied` was treated as "interface absent", so a wired direct cable could force an all-interfaces fallback. | Fixed in `595ee8e`: the kernel must confirm absence. Verified at `998cdfe`. |
| F2 | Medium | Inbound restriction verified only locally and over IPv4; a weak-host bypass is not excluded. | Host decision: a two-host IPv4/IPv6 inbound negative test is a gate before strict mode counts as a verified control. Handed to #388. Unverified until then. |
| F3 | Low | Docs and tests said no other socket can bind the port; a same-user process can bind a more specific address. | Fixed in `595ee8e`: doc corrected; out of the threat model, denial of service only (the client pins the certificate, so no impersonation). |
| F4 | Low | Fallback connections were closed only on the all-to-chosen transition. | Fixed in `595ee8e`: closed whenever the all-interfaces listener stops. |
| F5 | Low | Policy drift untested. | Fixed in `595ee8e`: differential test, 300 seeds of 150 steps, plus strict-never-widens. |
| F6 | Info | Event stream unbounded. | Accepted; a restore event is delayed but not blocked. |
| F7 | Info | `stopped()` could hang between start and cancel. | Probed by Tier C: `cancelled` is still delivered; not a defect. |
| R1 | Low | A failed `socket()` or `ioctl` (for example fd exhaustion) counted as "confirmed absent". | Fixed in `a31e168`: `missing`, `down`, `up`, `unknown`; only a successful read confirms absence. Closed at `3ec6098`; the reviewer's probe showed exhausting fds does not fake `missing`. |

## Owner decisions and hand-offs

1. Fallback may ship because absence needs kernel confirmation (F1, R1).
2. The two-host IPv4/IPv6 inbound negative test is a gate; also the wired direct-cable check
   (#399). Posted to #388.
3. Same-user port takeover is out of the threat model; doc corrected (F3).
4. The launcher must keep showing "the live session did not arrive on the chosen interface",
   offer disconnect-and-return, and treat non-zero exit as failure. Posted to #386.

## Residual notes

- `NWPathMonitor` misses a manually addressed wired interface (#399). Strict mode there waits
  forever until it is fixed; exposure does not widen.
- Kernel reads cover up/down/missing only; a real up interface with no route has no automated
  test.
- The reviewer re-ran nothing at `998cdfe`; evidence from the PR was used. At `3ec6098` one probe
  was run and deleted.
