# M4-NETIF-007 Evidence Summary

## Scope

Issue #385, PR #398, Tier S. Base `3990a5e`; round 1 on `acdf411`; review fixes and evidence head
`66f3e91`. Design source: `docs/adr/M4-NETIF-001-interface-selection.md`; details in
`docs/platform/linux/M4-NETIF-007-linux-runtime-fallback.md`.

## What was implemented

- **Per-attempt choice.** `ClientRuntime` resolves the chosen interface name on every attempt with
  `LinuxInterfaceResolver` (`if_nametoindex`, `SIOCGIFFLAGS`, a `SO_BINDTOIFINDEX` probe, a usable
  address check; no netlink, no `getifaddrs`) and asks `ClientInterfacePolicy` how to connect.
- **Fallback and return (ADR).** Only `transport(.unavailable)`, `transport(.refused)` and
  `timeout(.connect)` count; 3 consecutive counted failures connect automatically. Trust, TLS,
  `timeout(.handshake)`, disconnect and reset never count; trust-unknown still exits 78. The client
  returns to the chosen interface with a fresh counter after an established session ends and at
  every new reconnect generation. Strict never falls back.
- **Hand-offs closed.** #383 (interim strict refusal and "not applied" line removed) and #384
  (`EPERM` gets a distinct fixed line and status-file state).
- **Status file.** `$XDG_RUNTIME_DIR/mackvm-client/status`: safe directory checks, 0700 directory,
  0600 file, `O_EXCL|O_NOFOLLOW` temporary file and rename, closed vocabulary with no names;
  `mackvm-client status` prints fixed text. The unit is unchanged (no `AF_NETLINK`).

## Review round 2 (`66f3e91`)

| Item | Change |
| --- | --- |
| Tier C F1 | Test for a fallback session that ends with an error; mutant killed. |
| Security L-1 | Post-connect read/write errors map to `transport(.disconnected)` (`LinuxTLSTransport.swift`, M4-NETIF-006's file). |
| Security L-2 | Status file `flock` uses `LOCK_NB`, plus `LOCK_UN` before close (fixes a forked-child lock flake, 4 of 15 to 0 of 20). |
| O2 | Availability requires a usable address. |
| O1 | `EPERM` line added to the ADR status table. |
| F2 / O6 | M4-NETIF-005 doc no longer describes the removed interim refusal. |
| O3 | Stale status file after a crash is documented. |
| O4 | GitHub #385 title fixed. |
| O5 | Real systemd user-unit check deferred to M4-NETIF-010. |
| F3-F5, I-2..I-4 | No change (see the review files). |

## Review history

| Review | At acdf411 | At 66f3e91 |
| --- | --- | --- |
| Tier C (fresh context) | APPROVE | APPROVE |
| Security, Tier S (fresh context) | APPROVE | APPROVE |

Details in `independent-review.md` and `security-review.md`.

## Verification (from `commands.json`)

Linux runs use the native arm64 `swift:6.2.3-jammy` image, no `--cap-add`.

- RED: the new tests did not compile on `origin/main`; six runtime mutants all fail the new suites;
  round 2 has RED for L-1 and an F1 mutant (`tests/red-*.txt`).
- Round 2 Linux, root: 692 tests in 68 suites; KVMContracts 118; BarrierCompatibility 374; Xvfb
  LinuxPlatformTests 241 (minimum 15).
- Round 2 Linux, non-root (uid 1500): 81 tests in 9 suites. Under the address-family filter
  (seccomp emulation) the resolver suite (10 tests) passes.
- macOS `swift test`: 389 tests in 33 suites. `make verify`: 24 of 24 gates.
  `python3 Tools/Backlog/validate_package.py`: 228 issues, 5 milestones, 17 epics.
- CI on head `66f3e91` (`gh pr checks 398`, run 46583478798, rerun): `build-test-manifest` pass,
  `dist-linux-x86_64` pass, `verify-linux` pass.

## Residual notes

- **Real systemd user unit not run.** The filter was emulated; owner-hardware confirmation is
  deferred to M4-NETIF-010 (host decision O5).
- **`EPERM` only through injection.** The test kernel accepts the option without `CAP_NET_RAW`.
- **No local amd64 run.** amd64 is covered by CI only.
- **Edits outside the Exact Files (host accepted).** `LinuxTLSTransport.swift` and its tests
  (M4-NETIF-006), the ADR status table, and the M4-NETIF-005 doc.
- **Hand-off to #387 (M4-NETIF-009 GUI).** Neither the status file nor `status` carries an interface
  name. Show "busy" or a stale status as unknown.
- **Hand-off, IPv6-only interface vs an IPv4 server.** Availability does not consider the address
  family, so the interface counts as available and the connection fails (strict retries, non-strict
  falls back after 3). Usability only; security neutral.
- **Status file can lag.** A write that finds the lock held is skipped until the next status line;
  a crash leaves a stale file (documented).
- **CI flakes, unrelated.** The first `verify-linux` attempt failed only in Xvfb tests outside this
  change: the trust-store test (tracked in #396, comment added) and the TLS "matching pin" test
  (#400, [M1-055-FOLLOWUP-004]). The rerun passed.
