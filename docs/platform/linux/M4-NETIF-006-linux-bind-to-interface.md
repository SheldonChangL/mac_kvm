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

No other file is touched. Nothing calls the new API yet: `ClientRuntime` keeps building a
request without an interface, so the client behaves as before apart from the phase split
below. Wiring the chosen interface in is M4-NETIF-007.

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
  package let readBack: Int32?         // getsockopt value; nil unless strict
  package let closed: EventLoopFuture<Void>
}
extension LinuxTLSTransport {
  package static let bindToInterfaceIndexOption: Int32  // SO_BINDTOIFINDEX, 62
  package init(request:group:trustEvaluator:interfaceReadBackForTesting: = nil)
  package var interfaceBindingAttempts: [LinuxTLSInterfaceBindingAttempt] { get }  // for tests
}
```

The old three-argument initializers still compile unchanged. `interfaceReadBackForTesting`
replaces the value the strict check read back, so a test can stand in for a kernel that did
not keep the binding; production code never passes it.

## Binding

- The index is the kernel's interface index (`if_nametoindex`); resolving a name is the
  caller's job (M4-NETIF-005, M4-NETIF-007).
- Index 0 means "unbind" to the kernel and would connect automatically. It is refused, and so
  is an index above `Int32.max` (the option is a C `int`), before any socket exists:
  `connect()` throws `transport(.unavailable)` with `.backoff`.
- The option is set in the bootstrap's channel initializer, which NIO runs for every socket
  it creates, one per address the host resolves to (happy eyeballs, IPv6 and IPv4), after the
  channel options and before the socket registers or connects. `ChannelOptions.socketOption`
  at `SOL_SOCKET` carries it. The pinned Glibc module exports `SO_BINDTOIFINDEX` (62), so no
  local definition is needed; a test pins the value.
- Strict mode reads the option back with `getsockopt` before `connect`. A mismatch, or a
  failed read, throws inside the initializer: NIO closes that socket and fails its attempt.
- Binding failures are classified into a private `InterfaceBindingFailure` (invalid index,
  `EPERM`, `ENODEV`, other `setsockopt` failure, verification mismatch) and mapped to
  `transport(.unavailable)` by an exhaustive `switch` with no `default`. If any socket of an
  attempt failed to bind, the attempt reports the binding failure, whatever the other
  addresses reported. No errno text, index or interface name reaches an error.
- This is a device bind for routing, not a source-address bind: a server with no route
  through the chosen device cannot be reached.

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

So the ADR's "invalid index → `ENODEV`" arrives from `connect`, not from `setsockopt`, on this
kernel; the mapping is the same. `EPERM` needs a kernel before 5.7 or a socket that is already
bound, which a fresh bootstrap socket never is; it is mapped but not reproducible here.

## Phases

One deadline (`connectTimeout`) still bounds the TCP connect and the handshake together, as
before, but a failure is now mapped by the phase it ends in. The phase changes when the
bootstrap reports the TCP connection, on the channel's event loop, which is also where the
deadline and every channel event run.

| Phase | Codes it can end with |
| --- | --- |
| before the TCP connection exists | the existing mapping, unchanged: in practice `transport(.unavailable)` (including every binding failure), `transport(.refused)` or `timeout(.connect)` |
| after it, before the handshake completes | `timeout(.handshake)`, `security(*)`, `transport(.disconnected)`, `transport(.reset)` |

After the TCP connection: the deadline is `timeout(.handshake)`; an errno or channel error that
the old mapping turned into `transport(.unavailable)` or `transport(.refused)` becomes
`transport(.disconnected)`; `timeout(.connect)` (an `ETIMEDOUT`) becomes `timeout(.handshake)`.
Every TLS error is still `security(.trustRejected)` with `.userActionRequired`, and every
network failure keeps `.backoff`, so no retry disposition changes. A peer that closes during
the handshake is still reported by NIOSSL as a TLS error (the ADR's pre-existing exit-78 known
issue, unchanged).

Behaviour change for every caller, as the ADR's compatibility section states: a server that
accepts TCP and never answers TLS now ends in `timeout(.handshake)` instead of
`timeout(.connect)`. The `M1-055-FOLLOWUP-001` document's error table still says
`timeout(.connect)` for "no handshake within `connectTimeout`"; it is outside this issue's
Exact Files and is left for a docs follow-up.

## Tests

Linux only (`make verify-linux`), in-process servers on 127.0.0.1, ephemeral certificates. The
suite `LinuxTLSTransport interface binding (M4-NETIF-006)`:

- the option constant is 62;
- bound to `lo`, strict and not strict: connects and carries bytes; strict reads back the
  index on every socket;
- bound to a non-loopback interface (an up one, `eth0`, and a down one) with the server on
  127.0.0.1: fails within the deadline with a counted code, the server never accepts, the
  evaluator is never asked, every socket closes, the stream ends with an error;
- index 0 and an index above `Int32.max`: `transport(.unavailable)`, no socket created, the
  server never accepts;
- an index no interface has: `transport(.unavailable)` in well under the deadline, every socket
  closes, the server never accepts;
- strict with a read-back that does not match: `transport(.unavailable)`, every socket closes,
  the server never accepts; without strict the read-back is not consulted;
- `localhost` (IPv6 and IPv4): every socket of both families gets the option, bound to `lo`
  (connects) and to `eth0` (fails, all sockets closed);
- TCP accepted, TLS silent: `timeout(.handshake)` with `.backoff`, unbound and bound to `lo`;
- a peer that closes right after the TCP accept: never a connect-phase code;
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
- The phase flag is set from the bootstrap's success callback. With several addresses, a
  losing happy-eyeballs socket that had already connected is closed by NIO; its handler events
  reach the transport as before this issue (unchanged behaviour, not exercised by a test).
- Docs follow-up: update the `timeout(.connect)` row in
  `docs/platform/linux/M1-055-FOLLOWUP-001-linux-tls-transport.md`.

## Rollback

Revert this issue's commit. With no interface index in the request the only behaviour that
changes back is the stalled-handshake code (`timeout(.connect)` again).
