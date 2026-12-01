# M4-NETIF-007 Security Review (Tier S, fresh context)

Reviewer: fresh-context reviewer, which the owner decided on 2026-11-17 replaces the Codex
Security Reviewer for Tier S. PR #398, reviewed at `acdf411`, re-reviewed at `66f3e91` (delta
only). Method: code reading only. No Barrier or Deskflow source was opened.

## Verdicts

- At `acdf411`: APPROVE. No Critical, High or Medium finding.
- At `66f3e91`: APPROVE. L-1 and L-2 resolved; only Info items remain.

## Threat model checked

- **Fallback abuse.** Only the three connect-phase codes count; security, handshake timeout,
  disconnect, reset and cancellation never do. A link-level attacker can force fallback by dropping
  SYNs or sending RST; the ADR accepts this (pinning bounds it; strict is the countermeasure).
  Tokens are local, so a peer cannot cause a stale report to count. Strict never falls back and
  fails closed on every missing, ioctl-failure and EPERM path.
- **Trust path.** The evaluator and the stored-fingerprint lookup are unchanged and independent of
  the interface; trust-unknown still exits 78.
- **Status file.** Directory checks (absolute, owned, 0700, no symlink, dev/ino verified), 0600
  file via `O_EXCL|O_NOFOLLOW` and rename, closed vocabulary with no names, bounded reads.
- **Unit.** `RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6` unchanged; no `AF_NETLINK`.
- **Logs.** All new lines are fixed text with no names, indexes or addresses.

## Findings and dispositions

| # | Severity | Finding | Disposition |
| --- | --- | --- | --- |
| L-1 | Low | Read/write errors after TLS but before the Barrier hello could map to a counted code (`transport(.unavailable)`). | Fixed in `66f3e91`: `afterConnected` maps `unavailable` and `refused` to `disconnected` on the post-connect path (`LinuxTLSTransport.swift`, M4-NETIF-006's file; host accepted). Security-neutral: it only applies when not connecting. Test and RED: `tests/red-3-review-l1.txt`. |
| L-2 | Low | Blocking `flock` in the status file could stall the client for a same-user process. | Fixed in `66f3e91`: `LOCK_NB` (write once, read up to 20 x 10 ms, then "status busy: try again"), `LOCK_UN` before close. |
| I-1 | Info | The dispatch described the status file as carrying the interface name; it does not (ADR-conformant, safer). | Documented. #387 (GUI) must not expect a name. |
| I-2 | Info | `XDG_RUNTIME_DIR` may be any user-owned 0700 directory. | No change; no privilege boundary crossed. |
| I-3 | Info | Non-strict with `EPERM` falls back after 3 attempts, with a fixed status line each time. | No change; matches the ADR. |
| I-4 | Info | ifindex TOCTOU between resolve and connect. | No change; strict verifies with `getsockopt`. |
| I-5 | Info | A same-user process holding the lock can leave the status file stale or make `status` report busy. | Accepted: same user is in the TCB, vocabulary is closed, stdout/journal lines are unaffected. Hand-off to #387: show busy or stale as unknown. |
| I-6 | Info | Availability ignores the server's address family: an IPv6-only interface vs an IPv4 server counts as available and the connection fails. | Accepted; usability only. Recorded as a hand-off. |

## O2 (usable address required)

The new guard only turns an interface into `missing` more often. Strict waits; non-strict connects
automatically at once. A link controller who removes the address gets the same effect as unplugging
the link, which the ADR already accepts. The check uses the existing catalog code (`SIOCGIFCONF`
and `/proc/net/if_inet6`), no netlink.

## Residual notes

- Not verified: a real systemd user unit (deferred to M4-NETIF-010); the filter was emulated.
- `EPERM` is exercised only through injection.
- Out-of-Exact-Files edits (transport, ADR, 005 doc) were accepted by the host.
