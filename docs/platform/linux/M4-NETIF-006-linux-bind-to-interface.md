# M4-NETIF-006 Linux TLS Transport: Interface Binding and TCP/TLS Phases

## Outcome

`LinuxTLSTransport` can connect out from a chosen local interface, and it reports which phase
a failed connect ended in, so the client fallback (M4-NETIF-007) can count TCP-connect
failures and never TLS failures. The design source is
[`docs/adr/M4-NETIF-001-interface-selection.md`](../../adr/M4-NETIF-001-interface-selection.md)
("Client semantics (Linux)"); GitHub Issue #384.

Exact Files:

- `Packages/LinuxPlatform/Sources/LinuxPlatform/LinuxTLSTransport.swift`
- `Packages/LinuxPlatform/Tests/LinuxPlatformTests/LinuxTLSTransportTests.swift`
- `docs/platform/linux/M4-NETIF-006-linux-bind-to-interface.md` (this file)
- `evidence/issues/M4-NETIF-006/` (`security-review.md` is written by the fresh-context
  security reviewer, not by the implementer)

One file outside the Exact Files is also updated:
`docs/platform/linux/M1-055-FOLLOWUP-001-linux-tls-transport.md`. Its error table and
connect-deadline text said a stalled handshake throws `timeout(.connect)`, which this change
makes wrong, so it now describes the phase-aware mapping (review finding F4 of PR #392).

Nothing calls the new API yet: `ClientRuntime` keeps building a request without an
interface, so the client behaves as before apart from the phase split below. Wiring the
chosen interface in is M4-NETIF-007.

## API

```swift
package struct LinuxTLSConnectionRequest: Equatable, Sendable {
  package init(host: String, port: UInt16, connectTimeout: Duration,
               interfaceIndex: UInt32? = nil, strictInterface: Bool = false)
  package let interfaceIndex: UInt32?
  package let strictInterface: Bool
}
package struct LinuxTLSInterfaceBindingAttempt: Sendable {  // for tests
  package let family: Int32            // AF_INET or AF_INET6, from SO_DOMAIN
  package let applied: Bool            // SO_BINDTOIFINDEX was set
  package let readBack: Int32?         // the real getsockopt value; nil unless strict
  package let closed: EventLoopFuture<Void>
}
extension LinuxTLSTransport {
  package static let bindToInterfaceIndexOption: Int32  // SO_BINDTOIFINDEX, 62
  package init(request:group:trustEvaluator:forceInterfaceVerificationFailureForTesting: = false)
  package var interfaceBindingAttempts: [LinuxTLSInterfaceBindingAttempt] { get }  // for tests
  package func injectChannelErrorForTesting(_ error: any Error) -> Bool  // for tests
}
```

The old three-argument initializers still compile unchanged. Production code never passes
either test hook:

- `forceInterfaceVerificationFailureForTesting` makes the strict check fail after the real
  `getsockopt`, standing in for a kernel that did not keep the binding. It can only make
  verification fail, never pass.
- `injectChannelErrorForTesting` delivers an error into the connected channel's pipeline, as
  the socket would. It pins the post-TCP mapping for errors that a loopback peer cannot
  provoke, such as ICMP unreachable.

## Binding

- The index is the kernel's interface index (`if_nametoindex`); resolving a name is the
  caller's job (M4-NETIF-005, M4-NETIF-007).
- Index 0 means "unbind" to the kernel and would connect automatically. It is refused before
  any socket exists, and so is an index above `Int32.max` (the option is a C `int`):
  `connect()` throws `transport(.unavailable)` with `.backoff`.
- `strictInterface` without an interface index is refused the same way, because strict never
  connects without the chosen interface. The transport enforces this as well as the caller.
- The option is set in the bootstrap's channel initializer. NIO runs it for every socket it
  creates, one per address the host resolves to (happy eyeballs, IPv6 and IPv4), after the
  channel options and before the socket registers or connects. `ChannelOptions.socketOption`
  at `SOL_SOCKET` carries the option. The pinned Glibc module exports `SO_BINDTOIFINDEX` (62),
  so no local definition is needed; a test pins the value.
- Strict mode reads the option back with `getsockopt` before `connect`. A mismatch, or a failed
  read, throws inside the initializer: NIO closes that socket and fails its attempt.
- Binding failures go through two switches:
  1. The `setsockopt` errno is classified into a private `InterfaceBindingFailure`: `EPERM`,
     `ENODEV`, `EINVAL`, and a `default` for every other errno, because errno is open-ended.
     That `default` maps to `optionRejected`, which fails closed.
  2. Each kind maps to `transport(.unavailable)`. This second switch is exhaustive and has no
     `default`. The kinds are invalid index, strict without index, `EPERM`, `ENODEV`, other
     `setsockopt` failure and verification mismatch.
- If any socket of an attempt failed to bind, the attempt reports the binding failure, whatever
  the other addresses reported. No errno text, index or interface name reaches an error.
- This is a device bind for routing, not a source-address bind: a server with no route through
  the chosen device cannot be reached.

### Kernel behaviour measured in the test container

Docker Desktop's LinuxKit kernel `6.12.76-linuxkit` (aarch64), `swift:6.2.3-jammy`, no
`--cap-add`:

| Case | Result |
| --- | --- |
| `setsockopt(SO_BINDTOIFINDEX)` with an index no interface has | accepted; `connect` then fails at once with `ENODEV`, mapped as before to `transport(.unavailable)` |
| bound to `lo`, server on 127.0.0.1 | connects |
| bound to `eth0` (up), server on 127.0.0.1 | no error; the SYN goes nowhere and the deadline ends the attempt with `timeout(.connect)` |
| bound to `eth0`, IPv6 `::1` | `ENETUNREACH` at once, `transport(.unavailable)` |
| bound to a down tunnel interface, server on 127.0.0.1 | fails at once with a counted code |
| without `CAP_NET_RAW` (`--cap-drop=NET_RAW`) | the binding suite passes: kernels from 5.7 need no capability |

So on this kernel the ADR's "invalid index → `ENODEV`" arrives from `connect`, not from
`setsockopt`; the mapping is the same. `EPERM` needs a kernel before 5.7, or a socket that is
already bound, which a fresh bootstrap socket never is. It is mapped but cannot be reproduced
here.

## Phases

One deadline (`connectTimeout`) still bounds the TCP connect and the handshake together, as
before. A failure is now mapped by the phase it ends in.

The phase changes when the TCP connection exists. Two places set it: the bootstrap's success
callback, and the inbound handler's `channelActive`. The second keeps the split independent of
the order in which NIO calls them. Both run on the channel's event loop, which is also where
the deadline and every channel event run.

| Phase | Codes it can end with |
| --- | --- |
| before the TCP connection exists | the existing mapping, unchanged: in practice `transport(.unavailable)` (including every binding failure), `transport(.refused)` or `timeout(.connect)` |
| after it, before the handshake completes | `timeout(.handshake)`, `security(*)`, `transport(.disconnected)`, `transport(.reset)` (or a cancellation) |

After the TCP connection:

- the deadline is `timeout(.handshake)`;
- an errno or channel error that the old mapping turned into `transport(.unavailable)` or
  `transport(.refused)` (for example `EHOSTUNREACH`, `ENETUNREACH` or `ECONNREFUSED`) becomes
  `transport(.disconnected)`;
- `ETIMEDOUT` and a channel connect timeout become `timeout(.handshake)`.

Every TLS error is still `security(.trustRejected)` with `.userActionRequired`, and every
network failure keeps `.backoff`, so no retry disposition changes. A peer that closes or resets
during the handshake can still be reported by NIOSSL as a TLS error. That is the ADR's
pre-existing exit-78 known issue, and it is unchanged.

Behaviour change for every caller, as the ADR's compatibility section states: a server that
accepts TCP and never answers TLS now ends in `timeout(.handshake)` instead of
`timeout(.connect)`.

## Tests

Linux only (`make verify-linux`), in-process servers on 127.0.0.1, ephemeral certificates. The
suite `LinuxTLSTransport interface binding (M4-NETIF-006)` covers:

- the option constant is 62;
- bound to `lo`, strict and not strict: connects and carries bytes; strict reads back the
  index on every socket.
- Bound to an up non-loopback interface (`eth0`), with the server on 127.0.0.1, the attempt
  fails within the deadline with a counted code. The server never accepts, the evaluator is
  never asked, every socket closes and the stream ends with an error.
- The same with a down non-loopback interface. This case runs only where one exists:
  - Docker Desktop's LinuxKit kernel loads the tunnel modules, so `tunl0` and similar devices
    exist there.
  - A GitHub runner's container has only `lo` and `eth0`.
  - Creating a down device would need `CAP_NET_ADMIN`, and the suite uses no `--cap-add`.
  - It is gated with `.enabled(if:)`. The up case runs everywhere.
- Index 0, an index above `Int32.max`, and strict without an index: `transport(.unavailable)`.
  No socket is created and the server never accepts.
- an index no interface has: `transport(.unavailable)` in well under the deadline, every socket
  closes, the server never accepts;
- strict with a forced verification failure: `transport(.unavailable)`, the recorded read-back
  is the real index, every socket closes, the server never accepts; without strict the check
  is not consulted;
- `localhost` (IPv6 and IPv4): every socket of both families gets the option, bound to `lo`
  (connects) and to `eth0` (fails, all sockets closed);
- TCP accepted, TLS silent: `timeout(.handshake)` with `.backoff`, unbound and bound to `lo`;
- post-TCP remapping (pins `afterTCP`). After the TCP connection, the injected errors map to:

  | Injected error | Result |
  | --- | --- |
  | `EHOSTUNREACH`, `ENETUNREACH`, `ECONNREFUSED` | `transport(.disconnected)` |
  | `ETIMEDOUT`, channel connect timeout | `timeout(.handshake)` |
  | `ECONNRESET` | `transport(.reset)` |
- a peer that closes, and a peer that resets (`SO_LINGER` 0), right after the TCP accept:
  never a connect-phase code, with the existing disposition;
- cancelling a bound connect during a stalled handshake: `cancellation(.requested)`, the socket
  closes.

The existing transport suite runs unchanged except `handshakeTimeout`, which now expects
`timeout(.handshake)`. The M1-055-FOLLOWUP-002 backpressure tests are untouched and pass.

## Privacy

Nothing logs. Errors carry only frozen codes. The interface index lives in the request and in
the test-only attempt records; neither is logged or shown.

## Known limitations and follow-ups

- Strict covers only the KVM TCP connection: resolving a host name can still use another
  network (ADR security considerations). Strict users should give an address.
- `EPERM` is mapped but not exercised; the kernel under test never returns it for a fresh
  socket.
- Kernel before 5.7: there, every bound attempt gets `EPERM` and the transport reports it as
  `transport(.unavailable)`.
  - A non-strict client falls back to automatic after 3 counted failures, in every
    `ReconnectManager` generation.
  - The user cannot tell "the kernel cannot bind" from "the interface failed".
  - This transport does not distinguish the two. M4-NETIF-007 (#385) must surface it as a
    distinct status, within the ADR's closed vocabulary (security review, owner item 1).
- With several addresses, a losing happy-eyeballs socket that had already connected is closed by
  NIO. Its handler events reach the transport as before this issue; this is unchanged behaviour
  and no test exercises it.

## Rollback

Revert this issue's commits on the PR branch. With no interface index in the request, the only
behaviour that changes back is the stalled-handshake code (`timeout(.connect)` again).
