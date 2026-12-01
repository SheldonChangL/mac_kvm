# M4-NETIF-006 Evidence Summary

## Scope

Files: `Packages/LinuxPlatform/Sources/LinuxPlatform/LinuxTLSTransport.swift`,
`Packages/LinuxPlatform/Tests/LinuxPlatformTests/LinuxTLSTransportTests.swift`,
`docs/platform/linux/M4-NETIF-006-linux-bind-to-interface.md`, this directory, and one disclosed
file outside the list (see Residual notes). Issue #384, PR #392, Tier S (TLS transport). Base
`fb014f0`; round 1 on `e5af62e`; review fixes on `9a42ee2`; evidence head `c429d59`. Design source:
`docs/adr/M4-NETIF-001-interface-selection.md`.

## What was implemented

- **Request fields.** `LinuxTLSConnectionRequest` gains `interfaceIndex: UInt32?` and
  `strictInterface: Bool`. Both default to the old behaviour; `ClientRuntime` is unchanged.
- **Bind.** `SO_BINDTOIFINDEX` (`SOL_SOCKET`, 62, exported by Glibc) is set in the bootstrap's
  channel initializer, which NIO runs for every happy-eyeballs socket (IPv4 and IPv6) before
  register and connect. If the initializer throws, NIO closes the socket and it never connects.
- **Refused before any socket exists.** Index 0, an index above `Int32.max`, and
  `strictInterface` without an index all fail with `transport(.unavailable)`.
- **Strict verification.** Strict mode reads the option back with `getsockopt` and fails the
  socket on a mismatch or a failed read.
- **Error remapping, binding failures.** The `setsockopt` errno is classified into a private kind
  (`EPERM`, `ENODEV`, `EINVAL`, and a `default` that fails closed because errno is open-ended).
  Every kind then maps to `transport(.unavailable)` through an exhaustive switch with no
  `default`. If any socket failed to bind, that failure wins over other addresses' errors. No
  errno text, index or name reaches an error or a log.
- **Phase split.** One deadline still bounds TCP and TLS together. The phase flips when the TCP
  connection exists, set from both the bootstrap success callback and `channelActive`, on the
  event loop.

| Phase | Failure | Reported as |
| --- | --- | --- |
| before TCP | existing mapping, unchanged | `transport(.unavailable)` (all binding failures), `transport(.refused)`, `timeout(.connect)` |
| after TCP | deadline, `ETIMEDOUT`, channel connect timeout | `timeout(.handshake)` |
| after TCP | `unavailable`, `refused` (`EHOSTUNREACH`, `ENETUNREACH`, `ECONNREFUSED`) | `transport(.disconnected)` |
| after TCP | `ECONNRESET` | `transport(.reset)` |
| after TCP | TLS errors | `security(*)`, unchanged |

Retry dispositions are unchanged. The #373 backpressure code is untouched.

## Acceptance criteria

| Criterion | Result | Evidence |
| --- | --- | --- |
| Optional `interfaceIndex` via a socket option at `SOL_SOCKET`, constant 62 | Done; Glibc exports it, a test pins the value | design doc, `binding` suite |
| Bind `lo`, server on 127.0.0.1 connects | Pass (strict and not strict; strict reads back the index) | `binding` suite |
| Bind `eth0`, server on 127.0.0.1 fails fast, no leaked channel | Pass: counted code within the deadline, every socket closes, server never accepts | `nonLoopbackUpFails` |
| `EPERM` / `ENODEV` / invalid index to `transport(.unavailable)` | `ENODEV` and invalid index pass; `EPERM` mapped but not reproducible here | Residual notes |
| Index 0 and above `Int32.max` refused, every socket bound, strict `getsockopt` | Pass, including dual stack (`dualStackEverySocketBound`) | `binding` suite; mutants |
| Stalled handshake is `timeout(.handshake)` | Pass, unbound and bound | `handshakeTimeout`, `boundStalledHandshake` |
| Kernel version recorded, no `--cap-add` | `6.12.76-linuxkit`, none used | `environment.json` |
| Binding suite without `CAP_NET_RAW` | Pass (14 tests with `--cap-drop=NET_RAW`) | `commands.json` `no-net-raw` |

## ADR resolutions by the implementer

| Question | Resolution |
| --- | --- |
| Index 0 | Refused before any socket: the kernel treats 0 as "unbind". |
| Index above `Int32.max` | Refused: the option is a C `int`. |
| Strict without an index | Refused in the transport as well as the caller (security L-2). |
| Where to bind | Channel initializer, so every happy-eyeballs socket is covered. |
| Invalid index | The kernel accepts it at `setsockopt` and `connect` fails with `ENODEV`; same mapping. |
| Phase boundary | TCP connection exists; set from two places so it does not depend on NIO callback order. |
| Post-TCP `unavailable`/`refused` | Remapped to `disconnected`, so they never count toward fallback. |
| Peer close inside the handshake | NIOSSL may still report `security(.trustRejected)`; the ADR's pre-existing exit-78 known issue, unchanged. |
| Binding errors | Two switches; the errno one needs a `default` and fails closed, the kind one is exhaustive. |

## Review history

| Review | At 862e33d | At c429d59 |
| --- | --- | --- |
| Tier C (fresh Opus) | REQUEST CHANGES (F1 CI failure, F2 host name, F3 untested remap) | APPROVE |
| Security, Tier S (fresh Opus) | APPROVE (L-1, L-2, L-3 Low) | APPROVE |

Details in `independent-review.md` and `security-review.md`. Round 2 (`9a42ee2`) fixed F1 to F7 and
L-1 to L-3.

## Verification

Linux runs use the native arm64 `swift:6.2.3-jammy` image (kernel `6.12.76-linuxkit`); a docker
wrapper only drops the Makefile's `--platform linux/amd64`. All from `commands.json`:

- RED: the new tests did not compile on `origin/main` (`red-compile`), then 35 tests with 21
  issues once the API surface existed (`red-behaviour`).
- Round 2 `make verify-linux ISSUE=M4-NETIF-006` on `9a42ee2`, exit 0, no warnings:

| Suite | Tests passed |
| --- | --- |
| root package | 541 tests in 55 suites |
| KVMContracts | 118 |
| BarrierCompatibility | 374 |
| X11 under Xvfb | 180 (LinuxPlatformTests cases 180, minimum 15) |
| macOS `swift test` | 332 tests in 29 suites |

- Transport suites: 40 tests in 3 suites, three runs in a row.
- Mutant removing `afterTCP`: killed (9 issues, `tests/mutant-aftertcp-removed.txt`). The
  Tier C reviewer re-ran it and got 9 issues.
- `make verify`: 24 gates passed. `make docs-check`, `make architecture-check` and
  `python3 Tools/Backlog/validate_package.py` (228 issues, 5 milestones, 17 epics): OK.
- CI on head `c429d59` (`gh pr checks 392`, run 46564433411): `verify-linux` pass (7m3s),
  `build-test-manifest` pass (5m29s), `dist-linux-x86_64` pass (1m38s).

## Residual notes

- **`nonLoopbackDownFails` never runs on CI.** A runner has only `lo` and `eth0`; creating a down
  device needs `CAP_NET_ADMIN`, and the suite uses no `--cap-add`. The case is gated with
  `.enabled(if:)` and runs only where a down non-loopback interface exists (local Docker Desktop).
  Host decision: accepted (Tier C O2). The up case runs everywhere.
- **Kernel before 5.7 / `EPERM`.** Not reproducible here (the test kernel never returns it for a
  fresh socket). It is mapped and fails closed. The status that tells a user "the kernel cannot
  bind" is handed to #385 (M4-NETIF-007).
- **Issue #393.** The pre-existing happy-eyeballs `state.inbound` overwrite (a losing channel can
  replace the handler that backpressure resumes) is tracked there; not introduced or changed here.
- **Test hooks.** `forceInterfaceVerificationFailureForTesting` and `injectChannelErrorForTesting`
  are `package`-visible and compile into release builds. They can only force a failure, never make
  a connect or verification succeed (see `security-review.md`). Accepted. Suggested follow-up: an
  architecture-check rule forbidding `ForTesting(` in `Sources/`, or `@_spi(Testing)`.
- **Out-of-scope doc.** `docs/platform/linux/M1-055-FOLLOWUP-001-linux-tls-transport.md` is
  edited outside the Exact Files because this change made its error table and deadline text
  wrong. Disclosed in the PR; host decision: accepted (Tier C O1).
- **No amd64 local run.** Local runs were native arm64. The x86_64 build is covered only by CI
  (`dist-linux-x86_64`, `verify-linux`).
- **CI failure at 862e33d.** The first head failed `verify-linux` (finding F1); fixed in `9a42ee2`.
  The state above is the green run on `c429d59`.
