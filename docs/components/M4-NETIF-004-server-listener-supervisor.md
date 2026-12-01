# M4-NETIF-004 Server Listener Interface Scope and Supervisor

## Outcome

`MacKVM serve --interface=<name> [--allow-interface-fallback]` listens only on the chosen
interface, as [`M4-NETIF-001`](../adr/M4-NETIF-001-interface-selection.md) defines under
"Server semantics". Without `--interface=` the server behaves exactly as before: one
listener, on every interface or, with `--loopback-only`, on loopback.

## Pieces

| Piece | Where | Role |
| --- | --- | --- |
| `MacTLSServerListenerScope.interface(NWInterface)` | `MacTLSServerListener.swift` | Sets `NWParameters.requiredInterface`. `NWInterface` is `Hashable` and `Sendable`, so the scope stays `Equatable` and `Sendable`. |
| `MacTLSServerListener.failure` | same | Why a listener ended on its own: `.addressInUse` (`EADDRINUSE` only) or `.other`. `nil` after a stop by the owner. No platform detail is kept. |
| `MacTLSServerListener.stopped()` | same | Returns once the `NWListener` reached `.cancelled`, so the port is free. |
| `ServerInterfaceOptions` | `ServerInterfaceOptions.swift` | Pure parser for the exit-64 rules; the name rule is injected (the app passes KVMCore's `InterfaceName.isValid`). |
| `ServerListenerSupervisor` | `ServerListenerSupervisor.swift` | Runs the one listener the policy names, tags accepted connections, closes the fallback listener's connections whenever it stops, emits the fixed status lines. |
| `ServerListenerPolicy` | same | The calls of KVMCore's `ServerInterfacePolicy`. MacPlatform is a separate package and cannot see KVMCore's `package` declarations; `ServerPolicyAdapter` (`Apps/macOS/MacKVM/ServerPolicyAdapter.swift`) maps the real policy one to one. |
| `MacInterfacePathMonitor` | same | One `NWPathMonitor` per interface type, as in the catalog, plus the kernel state of the name (`MacKernelInterfaceState`), re-read every second while no monitor offers the interface. Reports both on every change. Resolution goes through this monitor rather than the catalog's `interface(named:)`; both use the same per-type monitors. |
| `MacKernelInterfaceState` | same | `if_nametoindex` and `SIOCGIFFLAGS`: `missing`, `down`, `up` or `unknown`. Only `missing` and `down` (a successful read without `IFF_UP` or `IFF_RUNNING`) confirm an absence; a failed `socket()` or `ioctl` is `unknown`. |

## Command line

| Arguments | Result |
| --- | --- |
| no `--interface=` | today's behaviour |
| `--interface=<name>` | strict: listen only on `<name>`; while it is missing, do not listen |
| `--interface=<name> --allow-interface-fallback` | after 10 s of continuous absence, listen on every interface |
| `--interface=auto` | automatic |
| `--interface <name>` (two tokens), `--interface` alone | exit 64 |
| `--interface=` twice | exit 64 |
| a name that fails the rule (empty, leading `-`, over 15 bytes, ...) | exit 64 |
| `--allow-interface-fallback` without a name, or with `auto` | exit 64 |
| `--interface=` (any value, `auto` included) with `--loopback-only` | exit 64 |
| `--interface=` on `fingerprint`, `forget-identity` or `interfaces` | exit 64 |

## Supervisor rules

- Every input (path update, listener ready or failed, accepted connection, deadline, live
  session start or end, stop) is an event on one task, handled in order.
- Before the first path update nothing listens and no hysteresis runs.
- Absence needs kernel confirmation (security review F1 of PR #397). A path report with a
  handle means available. A report without a handle means absent only when the kernel
  also reports the name missing, or reads its flags without `IFF_UP`/`IFF_RUNNING`. When
  the kernel reports it present and up, or cannot be read (no socket under `EMFILE`, a
  failed `ioctl`), the evidence is unconfirmed: it never starts or continues
  the hysteresis, and a running hysteresis or fallback ends (the policy starts over in
  `awaitingPath`, keeping the live session's flag; the fallback listener stops). The
  server then does not listen and says so: strict with the strict line, opted in with
  "the chosen interface is unavailable; not listening" (no hysteresis is running). So a lost
  gateway (path `.unsatisfied`, link up) or a direct cable without a router (never offered
  by the path monitor, tracked as #399) never widens exposure.
- A swap stops the old listener and awaits `stopped()` before the new one starts, so two
  listeners never run at once. Network framework closes the socket asynchronously: a bind
  right after `cancel()` without waiting fails with `EADDRINUSE` (probe below), which this
  ADR makes fatal.
- Whenever the all-interfaces listener stops (restore, unconfirmed evidence, a fatal
  failure or `stop()`), every connection it accepted is closed, except the live session.
- A live session is the one that completed its handshake, passed the `--client` allowlist
  and claimed the client slot (`ServerRuntime` reports it right after `ClientSlot.claim`).
  The supervisor passes the listener that accepted it to the policy; a fallback session
  stays flagged after the restore until it ends.
- Deadlines are absolute: the supervisor sleeps until the reading reaches the deadline,
  then calls `advance(to:)`.
- Every fatal stop exits 69, the status of an automatic listener that cannot bind, so the
  launcher can tell it from a normal stop (exit 0): `EADDRINUSE` with "could not listen:
  the port is in use", any other unexplained listener failure with "could not listen: the
  listener failed".

## Status lines

Fixed text, frozen by `ServerListenerSupervisorTests.fixedStatusLines`; none carries a
name, an index or an address.

| Line | When |
| --- | --- |
| `listening on the chosen interface` | the chosen listener is ready after the first path update, or again after a flagged session ended |
| `strict: the chosen interface is unavailable; not listening` | strict, interface missing |
| `the chosen interface is unavailable; waiting before fallback` | opted in, interface missing, hysteresis running |
| `fallback: listening on all interfaces` | the fallback listener is ready |
| `a client connected during fallback` | a fallback connection became the live session during fallback |
| `the chosen interface is back; listening on it again` | the chosen listener is ready after a wait or a fallback |
| `the live session did not arrive on the chosen interface` | after a restore with a flagged live session, or when a fallback connection becomes live after the restore |
| `the chosen interface is unavailable; not listening` | opted in, and the absence is unconfirmed (kernel up or unreadable): not listening, no fallback pending |

## Verified platform behaviour (this Mac, macOS 26.7.3)

- `requiredInterface` filters inbound connections. Scoped to `lo0`, a connection to a
  physical interface's address is refused (`ECONNREFUSED`) and never reaches the listener;
  scoped to a physical interface, a loopback connection is refused. Covered by
  `MacTLSServerListenerTests` (Wi-Fi) and by a scratch probe that also covered a USB
  wired-Ethernet adapter (refused from `lo0` and Wi-Fi addresses, accepted on its own).
- `EADDRINUSE` arrives as `NWListener.State.failed(.posix(.EADDRINUSE))`.
- `allowLocalEndpointReuse` is not needed: with it off, a swap with a live accepted
  connection and a swap right after a server-closed session (`TIME_WAIT` on the port)
  both bind.
- The listener binds the wildcard address (`tcp46 *.port`, `SO_REUSEADDR` set by Network
  framework, no `SO_REUSEPORT`) and relies on the kernel's bound-interface filter. Another
  socket cannot bind the wildcard address on the port while the listener runs, with or
  without `SO_REUSEADDR` or `SO_REUSEPORT`. A process of the same user can, however, bind a
  more specific address (for example the chosen interface's address) on the same port with
  `SO_REUSEADDR` or `SO_REUSEPORT`, and then receives the connections to that address; it
  can also take the port in the gap of a swap, which ends the server with exit 69. This is
  outside the threat model: the client pins the server certificate, so the effect is denial
  of service (and connection metadata), the same as in automatic mode. Network framework
  offers no exclusive-address option.

## Known limitations

- A wired interface without a default route (for example a direct cable to the client
  with a manual address and no router) is not offered by `NWPathMonitor`: every monitor
  type, including `.wiredEthernet`, reports it unavailable. Both the catalog's
  `interface(named:)` (M4-NETIF-003) and `MacInterfacePathMonitor` therefore treat it as
  missing, so a strict server never listens on it. A listener scoped to that interface's
  `NWInterface` (obtained another way) does work. Needs a follow-up decision before
  M4-NETIF-010.
- Inbound filtering was verified only from the same Mac. Rejection of a peer on another
  network that addresses the chosen interface's IP is part of M4-NETIF-010.
- A new handle for the same name while listening (no absence reported in between) keeps
  the running listener on the old handle.
- A fallback session that claims the client slot just as a restore is handled may be
  closed: the restore can run before the supervisor learns the session is live. The client
  reconnects, now on the chosen interface; exposure never widens (Tier C F2 of PR #397,
  accepted).
- The interface options are tested in `ServerInterfaceOptionsTests`; the app's
  `ServerPolicyAdapter` over the real KVMCore policy is compared with the supervisor tests'
  `ReferenceServerPolicy` in `Tests/SystemTests/ServerPolicyDifferentialTests.swift`, which
  compiles both files through symlinks (the system test target sees KVMCore and
  MacPlatform but not the app executable, and Package.swift stays unchanged).
- The DEBUG `smoke` command accepts the interface options but installs no failure
  handler, so a supervised stop there prints nothing.

## Rollback

Revert the M4-NETIF-004 files and `evidence/issues/M4-NETIF-004/`; without `--interface=`
nothing changes.
