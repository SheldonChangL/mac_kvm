# M4-NETIF-012 Evidence Summary

## Scope

Issue #399, Tier S. Base `80474ed` (`main`). Files:
`Packages/MacPlatform/Sources/MacPlatform/ServerListenerSupervisor.swift`,
`Packages/MacPlatform/Tests/MacPlatformTests/ServerListenerSupervisorTests.swift`,
`docs/adr/M4-NETIF-001-interface-selection.md` (amended),
`docs/components/M4-NETIF-004-server-listener-supervisor.md`, and this directory.

## Problem

A wired interface with a manual address and no router (a direct cable to the Linux client) is
never offered by `NWPathMonitor`, so `MacInterfacePathMonitor` reported no handle and a strict
`MacKVM serve --interface=<name>` waited forever (with fallback opted in, it did not listen and
never widened, by the kernel-confirmation rule of PR #397).

## Diagnosis (`platform-probes.txt`, this Mac, macOS 26.7.3, en8 = USB 10/100/1000 LAN)

| Source | en8 (manual IPv4, no router) |
| --- | --- |
| `NWPathMonitor` (any type, `.wiredEthernet`, `.other`) | not listed |
| `getifaddrs` | listed, `IFF_UP` and `IFF_RUNNING`, link + IPv4 + IPv6 entries |
| `if_nametoindex` | found |
| SystemConfiguration (`SCNetworkInterface`) | type Ethernet, "USB 10/100/1000 LAN" |
| Dynamic store | `Link` Active, IPv4 present, service without `Router` |
| `NWConnection` toward the cable's subnet | path satisfied on en8 (`wiredEthernet`) |
| `IPv4Address("<x>%en8").interface` | en8 (`wiredEthernet`), equal across builds; Network resolves the scope by name (security review S3) |

A plain listener scoped to that `NWInterface` accepted a connection to en8's own address and
refused connections to en0's address and to loopback (`ECONNREFUSED`).

## Decision (ADR M4-NETIF-001 "Server semantics", amended)

- When no path monitor offers the chosen interface, the kernel decides presence: up and
  running, media not reported inactive (no media status does not block), and an IPv4 or IPv6
  address that is not link-local. The handle is resolved from the name alone and accepted only
  when it carries that name. No address text is built or kept.
- Presence only narrows (starts or restores the scoped listener). Absence, the only evidence
  that widens, is unchanged: no handle and kernel-confirmed absence. The pure composition
  `MacInterfacePresence.evidence` never returns a handle together with a confirmed absence.

## Acceptance mapping

| Criterion | Evidence |
| --- | --- |
| Diagnose first: `NWPathMonitor`, `getifaddrs`, SystemConfiguration; how to get an `NWInterface` | `platform-probes.txt`, `probes/` |
| Presence source that sees it and keeps the 10 s fallback evidence-based; ADR amended | ADR diff; `evidenceTable` (9 rows); `confirmedAbsenceStillWidens`, `mediaInactiveIsUnconfirmed` |
| RED tests with fakes | `tests/red.log` (compile failure: `MacInterfacePresence` missing); suite "M4-NETIF-012 …" |
| Recorded manual check on the real adapter | `tests/green-with-live-en8.log`: LIVE test with `MACKVM_LIVE_DIRECT_CABLE_INTERFACE=en8` passed (monitor reports en8's handle, absence not confirmed; a listener on it accepts en8's address, refuses loopback) |
| `MacKVM interfaces --json` lists it with state and kind | `interfaces-en8.json`: `wiredEthernet`, `up` (the kind fallback came with M4-NETIF-014; unchanged here) |
| Strict server on it listens immediately and refuses other interfaces | `strictListensAtOnce`, `fallbackListensAndNeverWidens`, `pullAndReplug`; same-Mac refusal as above. A peer on another network addressing the cable's IP is untested: gate in M4-NETIF-010 (#388) |

## Gates

See `commands.json`. Mutation results in `mutations.txt` (5 of 6 killed; M6, the defensive
name check, survives). Security review (fresh context, not the implementer):
`security-review.md`, verdict accept with conditions S1 and S2, both addressed; disposition at
the end of that file. The fixes after the review were not re-reviewed.

## Not verified

- Inbound rejection from another host (S1) and the cable-pull behaviour while the kernel still
  reads up (S4): M4-NETIF-010 (#388), owner hardware.
- `MacKVM serve` itself was not run here: it installs the event tap, and a run belongs on the
  owner's supervised hardware session (#388).
