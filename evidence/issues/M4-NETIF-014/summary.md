# M4-NETIF-014 Evidence Summary

## Scope

Issue #408, PR #411, Tier A. Base `4335646`. The implementation is in `947af63` and the review
fixes are in `0a0e00c`. The decisions are recorded in
`docs/tooling/M4-NETIF-014-interface-picker-labels.md`.

## Problem

Both interface pickers listed every interface, 24 rows on the test Mac. With the company network
and a direct cable to the Linux PC both connected, the owner could not tell which row was which.

## What changed

- **Default list on both ends.** Wi-Fi and wired Ethernet interfaces that are `up` or `noAddress`,
  plus the saved interface even when it is not in that set. All other interfaces are behind
  "Show all".
- **Mac link state.** On the Mac, unplugged Thunderbolt and built-in ports still report
  `IFF_RUNNING`. The catalog now reads `linkActive` with `SIOCGIFMEDIA`, and the Launcher hides
  ports without a link.
- **Mac kind fallback.** A direct cable with no router is invisible to `NWPathMonitor` (see #399),
  so its kind used to be `unknown`. The catalog now falls back to the SystemConfiguration hardware
  type. Server binding and the ADR's absence rules are unchanged.
- **Labels.**
  - Mac: the hardware port name, the BSD name, the state and a route hint, for example
    "USB 10/100/1000 LAN (en8) · available · link only (no router)". The route hint is shown only
    when the port has a link.
  - Linux: the device name, the kind and a route column.
- **Route hint sources.**
  - Mac: whether the interface's service has a `Router` key in the dynamic store. The key's value
    is never read.
  - Linux: default routes in `/proc/net/route` and `/proc/net/ipv6_route` that are up, not reject
    routes, and not on `lo`. Gateways are never read, and netlink is not used.
- **Schema.**
  - `MacKVM interfaces --json` stays at schema version 1. It gains three optional fields:
    `displayName`, `defaultRoute` and `linkActive`.
  - `mackvm-client interfaces --details` adds a route column.
  - The Zenity script uses the old three-column output only when the client exits 64.
- **Show all.**
  - The Launcher has a toggle.
  - The Zenity list ends with a "Show all interfaces…" row whose value `:all` can never be saved.

## Verification

| Check | Result |
| --- | --- |
| MacPlatform | RED: compile failure. GREEN: 422 tests in 12 suites, full run |
| Launcher catalog checks | RED: compile failure, then 3 of 33 (route hint). GREEN: 33 of 33 |
| Zenity suite | RED: 8 of 21 failed. GREEN: 21 of 21 on macOS bash 3.2 and GNU bash 5.1. Host rerun: 21, OK |
| Linux, native arm64 `swift:6.2.3-jammy` | RED: compile failure, then 1 of 5 (`lo`). GREEN: root 700 tests, LinuxPlatform 248 tests under Xvfb |
| `make verify` | 26 of 26 gates passed at `0a0e00c` |
| Rows on the test Mac (counts only) | Before: 24. After: 2 by default, 24 with "Show all" |

## Not verified here

- The real Launcher window and the real Zenity dialog on the owner's desktop. The owner must look
  at both before merge.

## Rollback

Revert PR #411. Both pickers go back to listing every interface. Saved preferences are unaffected.
