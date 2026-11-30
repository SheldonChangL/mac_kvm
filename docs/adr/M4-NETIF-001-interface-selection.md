# M4-NETIF-001 Network Interface Selection, Fallback and Settings UI

## Status

Accepted on 2026-12-01 for the Product Owner decisions below, recorded in GitHub Issue #379.
The issue map and backlog entries take effect when the Product Owner merges this ADR.

Product Owner decisions (2026-12-01):

1. Both ends let the user choose a network interface: the macOS server chooses the
   interface it accepts connections on; the Linux client chooses the local interface it
   connects out from.
2. Fallback to automatic selection is on by default. Both ends also offer an optional
   strict mode, "never fall back", in the GUI and as a matching command-line flag and
   setting.
3. Return to the chosen interface automatically, but never tear down a live session to
   do so.
4. Client threshold: 3 consecutive connect-phase failures. Trust and TLS failures never
   count.
5. A settings change applies by restarting the server or the client (a brief drop). Live
   switching is deferred.
6. Notification: on the Mac, a menu-bar symbol variant and a banner; on Linux, the status
   file, the GUI header and the journal. No `notify-send` in this version.
7. `AF_NETLINK` is added to the client's systemd unit.
8. The Mac GUI extends `Tools/MacKVMLauncher` in place; formalizing it is later work.
9. Linux GUI: a zenity dialog.
10. The work is a new M4-NETIF series with the Mac and Linux tracks in parallel. M1-066 and
    M1-067 (Mac client-role UI) are untouched.

## Decision owners

- Scope and GUI choices: Product Owner
- Security interpretation (fallback exposure, strict mode, systemd sandbox): designated
  Security Reviewer
- Manual evidence (M4-NETIF-008, M4-NETIF-009, M4-NETIF-010): a reviewer who is not the
  implementing agent

## Context

Facts on `origin/main` at `e40646e`:

- The Mac server is the `MacKVM serve` command. `MacTLSServerListenerScope` has two cases,
  `.loopback` and `.anyInterface`; `--loopback-only` selects `.loopback`, which sets
  `NWParameters.requiredInterfaceType = .loopback`
  (`Packages/MacPlatform/Sources/MacPlatform/MacTLSServerListener.swift`). Every other
  run listens on every interface.
- `MacTLSServerListener` treats `NWListener` `.failed` and `.waiting` alike as terminal: a
  port in use, a lost interface and a dead listener all end in the same
  `transport(.unavailable)`. `ServerRuntime` then reports "the listener stopped" and the
  server exits. Nothing today tells a port in use from a lost interface.
- A Mac GUI exists: `Tools/MacKVMLauncher/Sources/main.swift`, a SwiftUI `MenuBarExtra`
  that wraps `MacKVM serve` and persists its settings to
  `~/Library/Application Support/MacKVM/config.json` (it can also import
  `~/.config/mackvm/config.json`). It has no tests, and its built-in defaults are personal
  values. Missing keys in a saved file keep their defaults.
- The Linux client is `mackvm-client connect <host> --name <name>`.
  `LinuxTLSTransport` builds a `ClientBootstrap` per connection request and never binds a
  local address or device. `ClientRuntime.attempt` makes one request per attempt; a
  reconnect generation is a run of attempts after a session ends or the system resumes.
- Connect failures in `LinuxTLSTransport` map to frozen codes: `ECONNREFUSED` →
  `transport(.refused)`, a connect timeout → `timeout(.connect)`, every other connect
  error (including "network unreachable") → `transport(.unavailable)`, and every TLS
  error → `security(.trustRejected)`. No separate "unreachable" code exists.
- The user unit `Apps/Linux/systemd/mackvm-client.service` sets
  `RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6`. glibc's `getifaddrs` opens an
  `AF_NETLINK` socket, so under the unit it is expected to fail. `LinuxSystemProbes.network`
  counts a failing `getifaddrs` as "available", so the reconnect network probe is expected
  to be a silent no-op under the unit today. M4-NETIF-007 verifies this.
- `ClientStatus` (`Apps/Linux/MacKVMClient/ClientReport.swift`) is a closed vocabulary:
  every case is fixed text, and associated values are counts or frozen codes.
- [`M4-001`](M4-001-cross-platform-toolchain.md) left "Linux tray or settings UI" open,
  owned by the Product Owner and blocking any Linux UI work. This ADR answers it for a
  settings dialog only; a tray stays open.
- Frozen Decision 12 requires an ADR before an unfrozen M4 decision is taken; this ADR is
  that record for interface selection and the Linux settings UI. The Architecture
  Guardrails require that a UI only renders state and sends intents.

## Preference model

`KVMCore` gains a pure value type (M4-NETIF-002):

```text
InterfacePreference = .automatic | .named(name, strict: Bool)
```

- A name is 1–15 bytes of `[A-Za-z0-9._-]`. Anything else is rejected where it enters
  (a flag is a usage error, exit 64; a settings value makes the file invalid). The limit
  is `IFNAMSIZ − 1` on both systems.
- An unknown but valid name is not a parse error. It is resolved at run time and, when
  missing, handled by the fallback rules below.
- On the command line the literal `auto` means `.automatic`, so an interface that is
  literally named `auto` cannot be chosen.
- `strict` has meaning only with `.named`. `--strict-interface` without `--interface` is a
  usage error (exit 64).
- Strict means never fall back: the end uses the chosen interface or nothing.
- Default: `.automatic`, which is exactly today's behaviour on both ends.

`InterfaceFallbackPolicy`, also pure and in `KVMCore`, holds the state machine for both
ends and is driven by injected events in tests.

## Server semantics (macOS)

- Resolution: `MacKVM serve --interface <name>` resolves the name to an `NWInterface` through
  an `NWPathMonitor` (`MacNetworkInterfaceCatalog`, M4-NETIF-003). The listener sets
  `NWParameters.requiredInterface` to it. A new scope case, `.interface(NWInterface)`,
  carries it.
- Fallback triggers (strict off). The server stops the interface-scoped listener and starts
  an `.anyInterface` listener on the same port when:
  1. the name is missing, or the interface is down, at start;
  2. the interface-scoped listener reaches `.waiting` or `.failed` for any reason other
     than the port being in use;
  3. the path monitor reports the interface gone while the server listens.
- Restore rule: when the path monitor reports the chosen interface available again and no
  session is live, the server swaps back to the interface-scoped listener on the same port.
  While a session is live the restore waits until that session ends. A live session is
  never torn down to restore.
- During a swap the port is briefly unbound; a client connecting in that gap is refused
  and retries on its own schedule. The two listeners never run at the same time.
- Port in use stays fatal. `EADDRINUSE`, on either the scoped or the fallback listener,
  ends the server exactly as today; it never triggers a fallback. M4-NETIF-004 must tell it
  apart from an interface loss (the listener collapses both today) without logging the
  platform error.
- `--interface` with `--loopback-only` is a usage error: exit 64.
- Strict on: no fallback listener is ever started. While the chosen interface is missing
  the server does not listen and reports so; it starts the scoped listener when the
  interface appears, and stops listening when it goes away. A live session is not torn down
  by the server; it ends only if its connection fails.
- `ServerListenerSupervisor` (in `MacPlatform`, testable with a fake listener factory and
  a fake path source) owns the swaps and feeds every listener's transports into the
  existing accept loop. TLS identity, the `--client` screen-name allowlist and the session
  rules are unchanged.
- The server stays stateless: it reads no settings file. The launcher passes the flags.

## Client semantics (Linux)

- Binding: `LinuxTLSTransport` gains an optional interface index. When set, it applies
  `SO_BINDTOIFINDEX` (`SOL_SOCKET`, option 62) to the socket before `connect` through a NIO
  socket option (M4-NETIF-006). The constant is defined locally if the Glibc module lacks
  it. This binds the socket to the device for routing; it is not a source-address bind, so
  a server with no route through that device fails to connect.
- Kernel: `SO_BINDTOIFINDEX` needs Linux 5.0 or later; binding without `CAP_NET_RAW`
  needs 5.7 or later. Ubuntu 22.04 ships 5.15. The client never asks for a capability.
  `EPERM`, `ENODEV` or an invalid index map to `transport(.unavailable)`.
- Per attempt: the name is resolved to an index for every attempt. If the name is missing,
  that attempt connects automatically (strict off).
- Counted failures (connect phase, before the TCP connection exists):
  `transport(.unavailable)` (including a bind error and "network unreachable"),
  `transport(.refused)` and `timeout(.connect)`.
- Never counted: every `security` code (including `identityUnknown`, `identityChanged` and
  `trustRejected`, which is how every TLS error surfaces), every `cancellation`, every
  `protocol` code, `timeout(.handshake)` and later timeouts, and `transport(.disconnected)`
  or `transport(.reset)` after the connection exists. A trust failure still exits 78 with
  no fallback. A never-counted failure leaves the counter unchanged.
- Threshold: the threshold is 3. After 3 consecutive counted failures the rest of that
  reconnect generation connects automatically. An established session resets the counter.
- Per generation: a new reconnect generation prefers the chosen interface again with a
  fresh counter. A live session that was reached by fallback is never dropped to return
  to the chosen interface.
- Strict on: the client never connects without the chosen interface. A missing interface
  or a counted failure is an ordinary failed attempt under the existing backoff; the
  counter never switches anything.

## Persistence and precedence

- Mac: the launcher's `config.json` gains `interface` (string; empty means automatic) and
  `strictInterface` (bool). A file without these keys loads as automatic and not strict.
  The launcher passes `--interface <name>` and `--strict-interface` to `MacKVM serve`.
  `MacKVM serve` stays stateless.
- Linux: `${XDG_CONFIG_HOME:-~/.config}/mackvm/client-settings.json`, in the existing 0700
  `mackvm` directory, file mode 0600, written atomically (temporary file, `fsync`,
  `rename`) only by `mackvm-client settings set-interface <name|auto> [--strict]`
  (M4-NETIF-005). Reading refuses a symlink, a file owned by another user and a group- or
  world-writable file.
- Precedence on Linux: `connect --interface` (and `--strict-interface`) flag > settings
  file > automatic.
- A corrupt, refused or invalid settings file means automatic, not strict, plus a fixed
  status line. The client keeps running.
- The unit's `ExecStart` is unchanged; the client reads the settings file itself. A GUI
  applies a change with `systemctl --user try-restart mackvm-client`.

## Status vocabulary

New status lines are fixed text, like `ClientStatus` today. They never carry an interface
name, an interface index or an address, and neither do logs. Names appear only in the
interface catalog output, the settings file, the command line and the GUIs. The exact
strings are frozen by the M4-NETIF-004 and M4-NETIF-007 tests; the meanings are:

| End | Meaning |
|---|---|
| Server | listening on the chosen interface |
| Server | the chosen interface is unavailable; listening on all interfaces (fallback) |
| Server | the chosen interface is back; listening on it again |
| Server | strict: waiting for the chosen interface, not listening |
| Client | connecting through the chosen interface |
| Client | the chosen interface is missing; connecting automatically for this attempt |
| Client | the chosen interface failed 3 times; connecting automatically until the next reconnect |
| Client | strict: waiting for the chosen interface |
| Client | interface settings unreadable; using automatic selection |

The Linux client also writes its current state to `$XDG_RUNTIME_DIR/mackvm-client/status`
(directory 0700, file 0600, atomic rename) in the same vocabulary, as a small JSON object
with a schema version (M4-NETIF-007). Without an absolute `XDG_RUNTIME_DIR` it writes no
status file and keeps the status lines.

## GUI

### macOS: extend the launcher (M4-NETIF-008)

- An Interface picker, "Automatic" plus the entries from `MacKVM interfaces --json`
  (M4-NETIF-003: stable schema, deterministic order, name, kind and state only, no
  addresses), and a strict checkbox.
- On fallback the menu-bar symbol switches to a variant and a yellow banner explains it.
  The launcher reads only the fixed status lines; it renders state and sends intents.
- Changing the interface restarts the server, as other settings do today. No new personal
  defaults are added.

### Linux: zenity dialog (M4-NETIF-009)

- `Apps/Linux/settings/mackvm-client-settings` (bash and zenity) and a `.desktop` entry: a
  status header read from the status file, a radiolist of "Automatic" plus the entries
  from `mackvm-client interfaces`, a strict option, then `settings set-interface`, then a
  confirmation and `systemctl --user try-restart mackvm-client`.
- The script holds no network or protocol logic; it calls the client's commands. zenity
  joins the runtime dependencies, and the script and entry join the `dist-linux` artifact.
- Headless tests run it with stub `zenity`, `systemctl` and `mackvm-client`.

### Rejected alternatives

| Alternative | Reason |
|---|---|
| Swift with GTK3 | About three times the effort; worth it only for live status, which is deferred. It stays the upgrade path. |
| Python with GTK | M4-001 rejected Python for this product, and it adds a runtime dependency. |
| A localhost web UI | It adds a listening socket on the client. |
| A tray icon | It needs an extra indicator stack on GNOME and a live status channel that does not exist yet; M4-001's tray question stays open. |
| Editing the systemd unit's `ExecStart` | Hand-edited units drift; the settings file keeps the unit unchanged. |
| `notify-send` notifications | Deferred by owner decision 6. |
| Formalizing the Mac launcher first | Deferred by owner decision 8. |

## Security considerations

- Exposure widening on server fallback. A user who picks a wired interface may expect the
  server to be unreachable over Wi-Fi. Fallback listens on every interface, so a peer on
  any attached network can reach the port. The server does not authenticate the client
  beyond the `--client` screen-name allowlist, and the client side of a session receives
  keyboard input. Fallback is never wider than today's default (`.anyInterface`), but it is
  wider than what the user chose.
- Strict mode is the mitigation: with strict on, the server never listens anywhere but the
  chosen interface and the client never connects through another one. The GUIs show the
  strict option next to the picker, and the fallback indicator makes a widened state
  visible.
- TLS pinning and the allowlist are unchanged. The Linux client still pins the server
  fingerprint (unknown means a prompt or exit 78, changed means a reject); trust and TLS
  failures never count toward a fallback, so a fallback cannot be used to route around a
  trust failure.
- `AF_NETLINK` is added to `RestrictAddressFamilies` so the client can enumerate
  interfaces under the unit. An unprivileged process can read link and address state over
  netlink but cannot change it without `CAP_NET_ADMIN`; `NoNewPrivileges` and the other
  sandbox settings stay.
- No new listening sockets. The Linux client still listens on nothing; the Mac server still
  runs exactly one listener at a time.
- Settings file permissions: 0600 in a 0700 directory, atomic writes, and a refusal to read
  a symlink, a foreign-owned file or a group- or world-writable file. A refused file means
  automatic and not strict, so tampering can at most cancel a strict setting, never widen
  beyond today's default; the status line reports it.
- Hostile interface names. Names are validated (1–15 bytes of `[A-Za-z0-9._-]`) before
  they are listed, stored or shown; a name that fails is dropped from the catalog output.
  The zenity script passes names as separate arguments, never through `eval`, and disables
  markup. Names never reach logs or status lines.
- Privacy: no address, interface name or index in logs (Frozen Decision 8 and
  [`M1-011`](M1-011-logging-policy.md)).

## Issue map

Each issue is a separate PR with its Exact Files fixed in its issue file.

| ID | Work | Tier | Depends on |
|---|---|---|---|
| M4-NETIF-001 | This ADR, backlog entries and contract test | S | — |
| M4-NETIF-002 | `KVMCore` `InterfacePreference` and `InterfaceFallbackPolicy` | B | M4-NETIF-001 |
| M4-NETIF-003 | Mac interface catalog and `MacKVM interfaces [--json]` | B | M4-NETIF-002 |
| M4-NETIF-004 | Mac listener interface scope, supervisor fallback and restore, `serve --interface` | S | M4-NETIF-002, M4-NETIF-003 |
| M4-NETIF-005 | Linux interface catalog, `mackvm-client interfaces`, `settings`, `status`, `connect --interface`, settings file | B | M4-NETIF-002 |
| M4-NETIF-006 | `LinuxTLSTransport` interface index through `SO_BINDTOIFINDEX` | S | M4-NETIF-001 |
| M4-NETIF-007 | Linux runtime fallback, status file, `AF_NETLINK` in the unit | S | M4-NETIF-002, M4-NETIF-005, M4-NETIF-006 |
| M4-NETIF-008 | Launcher interface picker, strict option, fallback indicator | A/H | M4-NETIF-003, M4-NETIF-004 |
| M4-NETIF-009 | zenity settings GUI, `.desktop` entry, packaging | A/H | M4-NETIF-005, M4-NETIF-007 |
| M4-NETIF-010 | Owner-hardware E2E of selection and fallback | H | M4-NETIF-001, M4-NETIF-002, M4-NETIF-003, M4-NETIF-004, M4-NETIF-005, M4-NETIF-006, M4-NETIF-007, M4-NETIF-008, M4-NETIF-009 |

Tracks: M4-NETIF-001 → {M4-NETIF-002, M4-NETIF-006}; M4-NETIF-002 → {M4-NETIF-003,
M4-NETIF-005}; Mac: M4-NETIF-003 → M4-NETIF-004 → M4-NETIF-008; Linux: M4-NETIF-005 and
M4-NETIF-006 → M4-NETIF-007 → M4-NETIF-009; M4-NETIF-010 last. M4-NETIF-004 and
M4-NETIF-007 need a fresh-context security review as Tier S; M4-NETIF-005 needs a security
look at its file handling.

## Risks to check early

| Risk | Where | Check |
|---|---|---|
| `NWListener` may not honour `requiredInterface` for inbound connections, or `NWPathMonitor.availableInterfaces` may list interfaces that are up but unrouted | M4-NETIF-004 | Prove with `lo0` and a fake path source first; the fallback design is `requiredLocalEndpoint` with the interface address, which needs an ADR amendment |
| Telling a port in use from an interface loss in `NWListener` states | M4-NETIF-004 | A RED test that binds the port first and expects a fatal exit, not a fallback |
| The Docker Desktop kernel used for `make verify-linux` may be older than 5.7 | M4-NETIF-006 | Record the kernel version, and that no `--cap-add` was used |
| `SO_BINDTOIFINDEX` missing from the Glibc module | M4-NETIF-006 | Define 62 locally |
| `getifaddrs` failing under the unit without `AF_NETLINK` | M4-NETIF-007 | Run the enumeration under the real unit before and after the change |
| zenity or the user D-Bus missing for `systemctl --user` from the dialog | M4-NETIF-009 | Check on the owner's Ubuntu 22.04 desktop |

## Compatibility impact

With no interface chosen, both ends behave exactly as today. Adding `AF_NETLINK` lets the
existing reconnect network probe see real interface state under the unit for the first
time, so a reconnect may now wait for the network where it did not before.

## Rollback

Revert this ADR, its backlog entries and its contract test. Each later issue reverts on its
own; with every issue reverted both ends return to automatic selection.
