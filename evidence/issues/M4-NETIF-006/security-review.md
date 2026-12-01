# M4-NETIF-006 Security Review (Tier S, fresh context)

Reviewer: fresh-context Opus, which the owner decided on 2026-11-17 replaces the Codex Security
Reviewer for Tier S. PR #392, reviewed at `862e33d`, re-reviewed at `c429d59` (delta only).
Method: code reading only, against swift-nio 2.104.0 and the ADR's Client semantics and Security
considerations. No Barrier or Deskflow source was opened.

## Verdicts

- At `862e33d`: APPROVE. No Critical, High or Medium finding.
- At `c429d59`: APPROVE. L-1, L-2 and L-3 resolved; no blocking item.

## Threat model checked

- **Bind is enforced.** Index 0 and above `Int32.max` are refused before any socket. NIO runs the
  initializer for every happy-eyeballs target before connect, with no other bootstrap path (no
  `bindTarget`, no MPTCP). A throwing initializer closes the channel. Any `setsockopt` failure
  fails closed, and strict mode also reads back with `getsockopt`. A binding failure on any
  address outranks other addresses' errors.
- **Error classification as a security boundary.** `tcpEstablished` flips before any TLS event,
  on the same event loop as the deadline. After TCP, an attacker's RST, ICMP or stalled
  ServerHello cannot become one of the three counted codes (`unavailable`, `refused`,
  `timeout(.connect)`). Before TCP, drops can still push a client to automatic selection; the ADR
  accepts that, and pinning limits the worst case to denial of service or metadata exposure.
- **Trust and pinning.** `clientConfiguration`, `verifyPeer` and `resolveConnect` are unchanged;
  the new paths can only fail a connect, never make one succeed.
- **Resources.** Failed binds and verifications close the channel. The #373 read gate and limits
  are untouched.
- **Privileges.** No capability needed (a `--cap-drop=NET_RAW` run is recorded). On kernels before
  5.7 `EPERM`, and before 5.0 `ENOPROTOOPT`, both end in `unavailable`, fail closed, and are
  reviewed in code only.
- **Logging.** The new code logs nothing and errors carry no index, name or errno text.

## Findings and dispositions

| # | Severity | Finding | Disposition |
| --- | --- | --- | --- |
| L-1 | Low | The phase boundary depended on NIO's callback order. | Resolved in `9a42ee2`: `channelActive` also sets the flag (before NIOSSL's handshake step), plus an RST-after-accept test and the `afterTCP` mutant evidence. |
| L-2 | Low | Strict without an index silently connected on automatic selection. | Resolved: refused in `connect()` with `transport(.unavailable)`, test `strictWithoutIndexRejected`. |
| L-3 | Low/Info | `interfaceReadBackForTesting` could mask a mismatch. | Resolved: the hook can only force failure; the real `getsockopt` value is used. |
| I-1 | Info, pre-existing | With several addresses, a losing channel can overwrite `state.inbound`, so a backpressure resume hits the wrong handler (stall, DoS). Not hit for IP literals. | Not changed here. Opened as issue #393. |
| I-2 | Info | DNS resolution is not bound to the interface. | Known in the ADR (strict users should give an address); pinning prevents a trust bypass. |
| I-3 | Info | Old-kernel paths (`EPERM`, `ENOPROTOOPT`, `ENODEV` at `setsockopt`) were not tried on a real kernel. | All fail closed. Handed to #385. |
| I-4 | Info | The two test hooks are `package`-visible and in release builds. | Accepted; analysed below. Follow-up suggested. |

## Owner decisions

1. Kernel before 5.7 shows no distinct status (a non-strict client silently falls back after 3
   counted failures per `ReconnectManager` generation): handed to #385 (M4-NETIF-007), within the
   ADR's closed vocabulary.
2. Where strict-without-index is enforced: resolved in the transport (L-2).
3. I-1: opened as #393.

## Test hook threat analysis (at `c429d59`)

- **Reach.** Both hooks are `package` visible. The root package `MacKVM` also holds the production
  `MacKVMClient`, so production code could technically call them. Other SwiftPM consumers
  cannot. `git grep` of `Sources` at `c429d59` finds them only at their definitions. They compile
  into release builds.
- **`forceInterfaceVerificationFailureForTesting`.** It can only make strict verification fail.
  Worst case on misuse: strict never connects (denial of service). It cannot weaken verification.
- **`injectChannelErrorForTesting`.** It acts only once `state.channel` exists, which is set under
  the same lock as `tcpEstablished`, so only after TCP. An injected error goes through
  `afterTCP`: `timeout(.connect)`, `unavailable` and `refused` become uncounted codes, and
  `security` is kept. After the connection is established, `security` becomes `reset`. It cannot
  make a connect succeed, touch `verifyPeer` or `state.verification`, or produce a counted code.
  Worst case is a failed connection, or an exit 78 via a `security` failure (denial of service).
- **Compile-time exclusion.** Not needed and not recommended: `#if DEBUG` could break release
  configuration tests (the evidence uses a `.build-linux/release` path).
- **Suggested follow-up (non-blocking).** Add a `make architecture-check` rule forbidding
  `ForTesting(` in `Sources/` outside the definitions, or move the hooks to `@_spi(Testing)`.
