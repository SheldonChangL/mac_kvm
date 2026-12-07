# M4-NETIF-001 Network Interface Selection, Fallback and Settings UI

## Status

Accepted on 2026-12-01 for the Product Owner decisions below, recorded in GitHub Issue #379.
The decisions were revised the same day after the Tier C and security reviews of PR #389;
where the two rounds conflict, the revised decisions below are the record. The issue map
and backlog entries take effect when the Product Owner merges this ADR.

Product Owner decisions (2026-12-01, revised after the PR #389 reviews):

1. Both ends let the user choose a network interface: the macOS server chooses the
   interface it accepts connections on; the Linux client chooses the local interface it
   connects out from.
2. Asymmetric defaults. On the Mac server a chosen interface is strict by default: it never
   falls back. Fallback to all interfaces is opt-in, with a warning next to the option in
   the launcher. On the Linux client fallback to automatic selection is on by default,
   with an optional strict mode, "never fall back". The reason: the server does not
   authenticate the client, while the client pins the server's fingerprint.
3. Return to the chosen interface automatically, but never tear down a live session to
   do so. On the Mac, a live session that arrived during fallback is kept after the
   restore, with a persistent warning and a launcher action "disconnect and return to the
   chosen interface".
4. Server fallback needs the chosen interface to be gone for at least 10 seconds
   (hysteresis). Restore has no delay.
5. Client threshold: 3 consecutive connect-phase failures. Trust and TLS failures never
   count, including a TLS handshake that stalls after the TCP connection exists.
6. The client returns to the chosen interface once the session established during
   fallback ends.
7. A settings change applies by restarting the server or the client (a brief drop). Live
   switching is deferred.
8. Notification: on the Mac, a menu-bar symbol variant and a banner; on Linux, the status
   file, the GUI header and the journal. No `notify-send` in this version.
9. `AF_NETLINK` is not added to the client's systemd unit. Inside the unit the client
   resolves names with `if_nametoindex` and reads up/down state with the `SIOCGIFFLAGS`
   ioctl or sysfs (`/sys/class/net`).
10. The Mac GUI extends `Tools/MacKVMLauncher` in place; formalizing it is later work.
11. Linux GUI: a zenity dialog.
12. A strict server whose chosen interface is missing does not listen and waits for it.
13. A corrupt, refused or invalid Linux settings file means automatic and not strict, with
    its own fixed status line.
14. `auto` is reserved; settings files store automatic as an empty or absent field.
15. An interface name starts with a letter or digit, and is passed as the single token
    `--interface=<name>` after validation.
16. The work is a new M4-NETIF series with the Mac and Linux tracks in parallel, plus a
    tooling issue that lets the evidence tools accept M4-NETIF IDs. M1-066 and M1-067
    (Mac client-role UI) are untouched.

## Decision owners

- Scope and GUI choices: Product Owner
- Security interpretation (exposure on fallback, strict mode, systemd sandbox): designated
  Security Reviewer
- Manual evidence (M4-NETIF-008, M4-NETIF-009, M4-NETIF-010): a reviewer who is not the
  implementing agent

## Context

Facts on `origin/main` at `e40646e`:

- The Mac server is the `MacKVM serve` command. `MacTLSServerListenerScope` has two cases,
  `.loopback` and `.anyInterface`; `--loopback-only` selects `.loopback`, which sets
  `NWParameters.requiredInterfaceType = .loopback`
  (`Packages/MacPlatform/Sources/MacPlatform/MacTLSServerListener.swift`). Every other
  run listens on every interface. The listener never sets `allowLocalEndpointReuse`.
- `MacTLSServerListener` treats `NWListener` `.failed` and `.waiting` alike as terminal: a
  port in use, a lost interface and a dead listener all end in the same
  `transport(.unavailable)`. `ServerRuntime` then reports "the listener stopped" and the
  server exits. Nothing today tells a port in use from a lost interface.
- The server does not authenticate the client. TLS peer authentication is off
  (`sec_protocol_options_set_peer_authentication_required(..., false)`), and
  `ServerRuntime.serve` accepts the first connection whose Barrier screen name equals
  `--client`, one session at a time. Whoever holds that session receives the owner's
  keyboard input when the cursor crosses the edge, and shares the clipboard.
- A Mac GUI exists: `Tools/MacKVMLauncher/Sources/main.swift`, a SwiftUI `MenuBarExtra`
  that wraps `MacKVM serve` and persists its settings to
  `~/Library/Application Support/MacKVM/config.json` (it can also import
  `~/.config/mackvm/config.json`). It has no tests, and its built-in defaults are personal
  values. Missing keys in a saved file keep their defaults, and a file that fails to decode
  silently yields the built-in defaults. Settings take effect when the user starts the
  server; changing a setting does not restart a running server.
- The Linux client is `mackvm-client connect <host> --name <name>`.
  `LinuxTLSTransport` builds a `ClientBootstrap` per connection request and never binds a
  local address or device. `ClientRuntime.attempt` makes one request per attempt.
- `ReconnectManager.run` (`Packages/KVMCore/Sources/KVMCore/ReconnectManager.swift`) keeps
  one generation across sessions: a session that ends cleanly or with a back-off failure
  is retried inside the same generation. A new `ReconnectManager` generation starts only
  through `connect()`: at run start, after a trust is accepted, and from recovery on wake
  or a network change. `ClientRuntime` separately calls one attempt a "session
  generation". This ADR uses "`ReconnectManager` generation" and "attempt" only.
- Connect failures in `LinuxTLSTransport` map to frozen codes: `ECONNREFUSED` →
  `transport(.refused)`; a connect timeout or `ETIMEDOUT` → `timeout(.connect)`;
  `ECONNRESET` or `EPIPE` → `transport(.reset)`; a `ChannelError` other than a connect
  timeout → `transport(.disconnected)`; every other connect error (including "network
  unreachable") → `transport(.unavailable)`; every TLS error →
  `security(.trustRejected)`. No separate "unreachable" code exists.
- The `timeout(.connect)` timer starts before the TCP connect and is cancelled only after
  TLS verification, so today it also covers a TLS handshake that stalls. Errors raised
  during the handshake are mapped with the connect phase. The code alone cannot tell a
  TCP-connect failure from a TLS-phase failure; M4-NETIF-006 changes that.
- The user unit `Apps/Linux/systemd/mackvm-client.service` sets
  `RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6`. glibc's `getifaddrs` needs an
  `AF_NETLINK` socket, so under the unit it is expected to fail; `if_nametoindex` and the
  interface ioctls use an `AF_INET` or `AF_UNIX` socket and are expected to work.
  `LinuxSystemProbes.network` counts a failing `getifaddrs` as "available", so the
  reconnect network probe is expected to be a silent no-op under the unit today.
- `ClientStatus` (`Apps/Linux/MacKVMClient/ClientReport.swift`) is a closed vocabulary:
  every case is fixed text, and associated values are counts or frozen codes.
- The evidence tools accept only `Mx-nnn` IDs with an optional `-FOLLOWUP-nnn` suffix
  (`Tools/Evidence/validate_evidence.py` and `Tools/Evidence/run_e2e.py`, `ISSUE_PATTERN`),
  so they reject every M4-NETIF ID. `make verify-linux` accepts them.
- [`M4-001`](M4-001-cross-platform-toolchain.md) left "Linux tray or settings UI" open,
  owned by the Product Owner and blocking any Linux UI work. This ADR answers it for a
  settings dialog only; a tray stays open.
- Frozen Decision 12 requires an ADR before an unfrozen M4 decision is taken; this ADR is
  that record for interface selection and the Linux settings UI. The Architecture
  Guardrails require that a UI only renders state and sends intents.

## Preference model

`KVMCore` gains a pure value type (M4-NETIF-002):

```text
InterfacePreference = .automatic | .named(name, fallback: Bool)
```

- A name is 1–15 bytes of `[A-Za-z0-9._-]` whose first byte is a letter or digit
  (`[A-Za-z0-9][A-Za-z0-9._-]{0,14}`). This excludes `.`, `..` and every name that starts
  with `-`, so a name can never read as an option. The limit is `IFNAMSIZ − 1` on both
  systems.
- A name that fails the rule is rejected where it enters: a flag is a usage error (exit
  64); a settings value makes the file invalid; a catalog entry is dropped from output.
- An unknown but valid name is not a parse error. It is resolved at run time and, when
  missing, handled by the rules below.
- `auto` is reserved: on the command line it means `.automatic`, so an interface that is
  literally named `auto` cannot be chosen, and the catalogs omit it. Settings files store
  automatic as an empty or absent field, never as the string `auto`.
- Every command-line use passes the name as one token, `--interface=<name>`. A separate
  `--interface <name>` form is not accepted.
- `fallback` is the inverse of strict. Defaults differ by end (decision 2):
  - server: `--interface=<name>` alone is strict; `--allow-interface-fallback` opts in;
  - client: `--interface=<name>` alone falls back; `--strict-interface` opts out.
- Either modifier without a named interface, including with `--interface=auto`, is a
  usage error (exit 64), and so is `settings set-interface auto --strict`.
- Default without a name: `.automatic`, which is exactly today's behaviour on both ends.

`InterfaceFallbackPolicy`, also pure and in `KVMCore`, holds the state machine for both
ends and is driven by injected events in tests. Its error classification is an exhaustive
`switch` over the frozen codes with no `default`, so a new code fails to compile instead
of being counted silently.

## Server semantics (macOS)

- Resolution: `MacKVM serve --interface=<name>` resolves the name to an `NWInterface`
  through an `NWPathMonitor` (`MacNetworkInterfaceCatalog`, M4-NETIF-003). The listener
  sets `NWParameters.requiredInterface` to it. A new scope case, `.interface(NWInterface)`,
  carries it; M4-NETIF-004 confirms that `NWInterface` keeps the scope `Equatable` and
  `Sendable`.
- Presence has two sources (amended for #399, M4-NETIF-012). The path monitor never offers
  an up interface without a default route, such as a direct cable with a manual address
  and no router, although `getifaddrs`, `if_nametoindex` and SystemConfiguration all see
  it. When no path monitor offers the chosen interface, the kernel decides presence: the
  interface is up and running (`SIOCGIFFLAGS`), its media is not reported inactive
  (`SIOCGIFMEDIA`; no media status does not block), and it has an IPv4 or IPv6 address
  that is not link-local. The handle is then the `NWInterface` Network resolves from the
  name alone (the unspecified IPv4 address scoped to the name; Network resolves the scope
  by name, so the interface's address is only a condition, never part of the resolution),
  accepted only when it carries exactly that name. The listener scoped to it is the same
  kind as with a path-monitor handle; from the same Mac it refuses connections to other
  local addresses and to loopback. Rejection of a peer on another network that addresses
  the cable's IP has not been tested and stays a gate in M4-NETIF-010, as for every
  scoped listener. Presence only narrows: it starts or restores the scoped listener. It
  never starts or widens to the all-interfaces listener, so the rule below that only
  confirmed absence widens is unchanged and stays the sole trigger for a fallback.
- Strict (the default with a named interface): the server listens only on the chosen
  interface. While the interface is missing or down it does not listen and reports so; it
  starts the scoped listener when the interface appears and stops listening when it goes
  away. A live session is never torn down by the server; it ends only if its connection
  fails.
- Fallback (only with `--allow-interface-fallback`). The only trigger is path evidence:
  the chosen interface is absent, continuously for at least 10 seconds. Then the server
  starts an `.anyInterface` listener on the same port. During the 10 seconds it does not
  listen. Absent means the path monitor does not offer the interface (absent, down or
  unsatisfied) and the kernel confirms it: `if_nametoindex` does not find the name, or
  `SIOCGIFFLAGS` succeeds and lacks `IFF_UP` or `IFF_RUNNING`. Any other outcome (the
  kernel reports the interface present and up, as with a lost gateway, or with a link the
  path monitor never offers whose media is inactive or that has no usable address, #399; or
  the kernel cannot be read) leaves the absence
  unconfirmed: it never starts or continues the hysteresis, it ends a running hysteresis
  or fallback, and the server does not listen (amended after the security reviews of
  PR #397). A listener `.failed` or `.waiting` is
  never a trigger by itself; it is classified as below. Unknown failures never widen
  exposure.
- Listener failure classification, in both modes. A scoped listener can fail before the
  path monitor reports the interface gone (a cable pull). After a listener failure that is
  not `EADDRINUSE`, the supervisor stops that listener, does not listen, and waits a grace
  period of at most 2 seconds for a path update. If the path then shows the chosen
  interface absent, confirmed by the kernel as above, the failure is an interface loss
  (unconfirmed evidence is not): strict goes to
  its wait, opt-in fallback starts its 10-second hysteresis (counted from the failure). If
  the path still shows the interface available when the grace period ends, the failure is
  fatal, exactly as today.
- Restore: as soon as the path monitor reports the chosen interface available again, the
  server swaps back to the interface-scoped listener on the same port, with no delay.
  Connections that the fallback listener accepted but that are not live are closed. The
  live session, if any, is kept (decision 3): it is marked as accepted during fallback, a
  persistent status line says so, and the launcher offers "disconnect and return to the
  chosen interface". That action restarts `MacKVM serve`; there is no new control channel.
- A live session is the one session whose handshake completed, whose screen name passed
  the `--client` allowlist and which claimed the client slot. A connection that is pending,
  still in its handshake or refused is not live.
- During a swap the two listeners never run at the same time, and the port is briefly
  unbound; a client connecting in that gap is refused and retries on its own schedule.
- Port in use stays fatal. `EADDRINUSE`, on either the scoped or the fallback listener,
  ends the server exactly as today; it never triggers a fallback. M4-NETIF-004 must tell
  it apart from an interface loss without logging the platform error, and must prove that
  a swap does not hit `EADDRINUSE` from its own sockets (see the risks).
- `--interface` with `--loopback-only` is a usage error: exit 64.
- Fallback listeners keep `includePeerToPeer` off and advertise nothing.
- `ServerListenerSupervisor` (in `MacPlatform`, testable with a fake listener factory, a
  fake path source and a fake clock) owns the swaps and feeds every listener's transports
  into the existing accept loop. TLS identity, the `--client` screen-name allowlist and the
  session rules are unchanged.
- The server stays stateless: it reads no settings file. The launcher passes the flags.

## Client semantics (Linux)

- Binding: `LinuxTLSTransport` gains an optional interface index. When set, it applies
  `SO_BINDTOIFINDEX` (`SOL_SOCKET`, option 62) through a NIO socket option to every
  socket the bootstrap creates (IPv4 and IPv6) before `connect` (M4-NETIF-006). The
  constant is defined locally if the Glibc module lacks it. This binds the socket to the
  device for routing; it is not a source-address bind, so a server with no route through
  that device fails to connect.
- The index must be greater than 0. Index 0 means "unbind" to the kernel and would
  silently connect automatically; the transport rejects it as `transport(.unavailable)`.
  In strict mode the transport reads the option back with `getsockopt` before `connect`
  and fails the attempt if it does not match.
- Kernel: `SO_BINDTOIFINDEX` needs Linux 5.0 or later; binding without `CAP_NET_RAW`
  needs 5.7 or later. Ubuntu 22.04 ships 5.15. The client never asks for a capability.
  `EPERM`, `ENODEV` or an invalid index map to `transport(.unavailable)`.
- Phases: M4-NETIF-006 splits the transport's timer and error mapping at the moment the
  TCP connection exists. Before it, failures surface as `transport(.unavailable)`,
  `transport(.refused)` or `timeout(.connect)`. After it, they surface only as
  `timeout(.handshake)`, `security(*)`, `transport(.disconnected)` or `transport(.reset)`,
  never as one of the three connect-phase codes. A TCP connection that the peer accepts
  and then leaves silent therefore ends in `timeout(.handshake)`. 006 keeps the existing
  retry disposition of every failure.
- Name resolution, inside the unit: `if_nametoindex` for the index and `SIOCGIFFLAGS` or
  `/sys/class/net/<name>/operstate` for up/down, on every attempt. `getifaddrs`
  enumeration is used only by `mackvm-client interfaces`, which runs outside the unit.
- Counted failures (connect phase, before the TCP connection exists, on an attempt that
  used the chosen interface): `transport(.unavailable)` (including a bind error and
  "network unreachable"), `transport(.refused)` and `timeout(.connect)`.
- Never counted: every `security` code (including `identityUnknown`, `identityChanged` and
  `trustRejected`, which is how every TLS error surfaces), every `cancellation`, every
  `protocol` code, `timeout(.handshake)` and later timeouts, `transport(.disconnected)`
  and `transport(.reset)`. A trust failure still exits 78 with no fallback. A
  never-counted failure leaves the counter unchanged.
- Missing name: if the chosen interface is missing at an attempt (and strict is off), that
  attempt connects automatically. An automatic attempt never changes the counter.
- Threshold: the threshold is 3. After 3 consecutive counted failures the client connects
  automatically.
- Return point: the client prefers the chosen interface again, with a fresh counter, at
  the first attempt after an established session ends, and at the start of every new
  `ReconnectManager` generation (run start, trust accepted, recovery on wake or network
  change). A live session that was reached by fallback is never dropped to return.
- Strict on: the client never connects without the chosen interface. A missing interface
  or a counted failure is an ordinary failed attempt under the existing backoff; the
  counter never switches anything.

## Persistence and precedence

- Mac: the launcher's `config.json` gains `interface` (string; empty or absent means
  automatic), `allowInterfaceFallback` (bool; absent means false) and `interfaceKind`
  (the kind the catalog reported when the name was chosen; absent means no kind warning).
  The launcher
  validates `interface` with the name rule and passes `--interface=<name>` and, when
  opted in, `--allow-interface-fallback`. An invalid stored name stops the launcher from
  starting the server and shows an error; it never turns into automatic silently.
  `MacKVM serve` stays stateless.
- Linux: `${XDG_CONFIG_HOME:-~/.config}/mackvm/client-settings.json`, in the existing 0700
  `mackvm` directory that also holds the trusted-server pins. It is written only by
  `mackvm-client settings set-interface <name|auto> [--strict]` (M4-NETIF-005), which
  also stores the kind the catalog reports for the name at that moment (absent means no
  kind warning). `mackvm-client settings show` prints the stored name, kind and strict
  flag as fixed fields for the GUI:
  - write: a 0600 temporary file created with `O_CREAT|O_EXCL|O_NOFOLLOW` in the same
    directory, `fsync`, `rename`, then `fsync` of the directory; the directory mode is
    never loosened;
  - read: `open` with `O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC`, then `fstat`: a regular
    file, owned by the effective user, with no group or world write bit, at most 4 KiB.
    The `mackvm` directory's owner and mode are checked too; a symlinked `~/.config` is
    allowed.
- Precedence on Linux: flag > settings file > automatic, taken as one unit. If
  `connect --interface=` is given, strict comes only from `--strict-interface`; the file is
  not read for either value.
- A corrupt, refused or invalid settings file means automatic, not strict. "Refused"
  (unsafe owner, mode or type) and "unreadable" (missing fields, bad JSON, invalid name)
  have different fixed status lines, so tampering is visible. The client keeps running.
- The unit's `ExecStart` is unchanged; the client reads the settings file itself. A GUI
  applies a change with `systemctl --user try-restart mackvm-client.service`.
- On the Mac a change takes effect at the next start of the server. When the server is
  running, the launcher offers "restart to apply" (M4-NETIF-008); it never restarts on its
  own.

## Status vocabulary

New status lines are fixed text, like `ClientStatus` today. They never carry an interface
name, an interface index or an address, and neither do logs. Names appear only in the
interface catalog output, the settings file, the command line and the GUIs. On Linux a
name can embed a hardware address (`enx` followed by 12 hex digits), which is one more
reason to keep names out. The exact strings are frozen by the M4-NETIF-004 and
M4-NETIF-007 tests; the meanings are:

| End | Meaning |
|---|---|
| Server | listening on the chosen interface |
| Server | strict: the chosen interface is unavailable; not listening |
| Server | the chosen interface is unavailable; waiting before fallback |
| Server | fallback: listening on all interfaces |
| Server | a client connected during fallback |
| Server | the chosen interface is back; listening on it again |
| Server | the live session did not arrive on the chosen interface |
| Server | opted in, but the chosen interface's absence is unconfirmed; not listening, no fallback pending |
| Client | connecting through the chosen interface |
| Client | the chosen interface is missing; connecting automatically for this attempt |
| Client | the chosen interface failed 3 times; connecting automatically until a session established this way ends |
| Client | strict: waiting for the chosen interface |
| Client | the chosen interface cannot be applied: the kernel refused to bind to it (`EPERM`, Linux before 5.7; added by M4-NETIF-007, owner decision O1 on PR #398) |
| Client | interface settings refused: unsafe file |
| Client | interface settings unreadable; using automatic selection |

The Linux client also writes its current state to `$XDG_RUNTIME_DIR/mackvm-client/status`
as a small JSON object with a schema version, in the same vocabulary and with no names
(M4-NETIF-007). `XDG_RUNTIME_DIR` must be absolute, owned by the effective user and mode
0700; the `mackvm-client` subdirectory is created 0700 and checked with `lstat`; the file
is 0600, written through an `O_EXCL|O_NOFOLLOW` temporary file and `rename`. Otherwise
the client writes no status file and keeps the status lines. `mackvm-client status`
(M4-NETIF-007) validates the file and prints the fixed text; the GUI reads that output,
never the JSON.

## GUI

### macOS: extend the launcher (M4-NETIF-008)

- An Interface picker, "Automatic" plus the entries from `MacKVM interfaces --json`
  (M4-NETIF-003: stable schema, deterministic order, name, kind and state only, no
  addresses), each shown with its kind. An "Allow fallback to all interfaces" option with a
  warning next to it, off by default.
- If the chosen name's current kind differs from the stored `interfaceKind`, the launcher
  warns (it does not block): names are not stable identities. The zenity dialog applies
  the same rule with the kind stored in the settings file.
- The launcher recognizes state only by an exact match of the fixed status lines and keeps
  the last state category; an unrecognized state shows "status unknown", never "normal".
  Fallback and "not listening" switch the menu-bar symbol to a variant and show a banner
  that stays until the state changes. "The live session did not arrive on the chosen
  interface" shows a persistent warning with "disconnect and return to the chosen
  interface".
- No new personal defaults are added. The launcher's argv log may show the name in the
  GUI, but never in a file or evidence.

### Linux: zenity dialog (M4-NETIF-009)

- `Apps/Linux/settings/mackvm-client-settings` (bash and zenity) and a `.desktop` entry: a
  status header from `mackvm-client status`, a radiolist of "Automatic" plus the entries
  from `mackvm-client interfaces` with their kinds, a warning when the stored kind
  differs from the current one, a strict option, then
  `settings set-interface`, then a confirmation and
  `systemctl --user try-restart mackvm-client.service`.
- The script holds no network or protocol logic; it calls the client's commands at
  `~/.local/bin/mackvm-client`. zenity joins the runtime dependencies, and the script and
  entry join the `dist-linux` artifact.
- Headless tests run it with stub `zenity`, `systemctl` and `mackvm-client`.

### Rejected alternatives

| Alternative | Reason |
|---|---|
| Swift with GTK3 | About three times the effort; worth it only for live status, which is deferred. It stays the upgrade path. |
| Python with GTK | M4-001 rejected Python for this product, and it adds a runtime dependency. |
| A localhost web UI | It adds a listening socket on the client. |
| A tray icon | It needs an extra indicator stack on GNOME and a live status channel that does not exist yet; M4-001's tray question stays open. |
| Editing the systemd unit's `ExecStart` | Hand-edited units drift; the settings file keeps the unit unchanged. |
| `AF_NETLINK` in the unit | It opens every netlink family to the client, which without `RestrictNamespaces=` reaches known kernel privilege-escalation paths; ioctl and sysfs cover what the unit needs. |
| `notify-send` notifications | Deferred by owner decision 8. |
| Formalizing the Mac launcher first | Deferred by owner decision 10. |

## Security considerations

- Threat model on the server side. The server does not authenticate the client: TLS peer
  authentication is off and the only check is the `--client` screen name, which is often
  close to a host name and guessable. Whoever takes the single client slot receives the
  owner's keystrokes (including passwords) when the cursor crosses the edge, shares the
  clipboard and locks the legitimate client out. TLS pinning protects the other
  direction (the client against a fake server) and does nothing here.
- Exposure widening on server fallback. A user who picks a wired interface usually means
  "not Wi-Fi". Fallback listens on every interface, so any peer on any attached network
  that guesses the name can take the slot. Fallback is never wider than today's default
  (`.anyInterface`), but it is wider than what the user chose.
- Strict mode is the mitigation, and on the server it is the default (decision 2):
  fallback is opt-in with a warning, needs 10 seconds of confirmed absence, is triggered
  only by path evidence, and every unknown listener failure stays fatal instead of
  widening. While fallback is active the launcher's indicator persists, and a session that
  arrives during fallback is reported and stays flagged after the restore.
- An attacker who controls the chosen link (pulling a cable, cutting a switch port, a
  rogue DHCP or IPv6 router advertisement) can choose when an opted-in server falls back.
  The hysteresis raises the cost; strict removes the path. Repeated flaps must not leak
  listeners or run two listeners at once.
- Restore cannot be held off: it does not wait for sessions, and pending or unauthenticated
  connections are closed on restore. Only a live session survives, flagged.
- Strict depends on `requiredInterface` actually filtering inbound connections, which is
  unverified (see the risks). `requiredLocalEndpoint` with the interface's address is not
  interface isolation under the macOS weak host model: a peer on Wi-Fi can still address
  the wired IP. Switching to it needs an ADR amendment, a fresh-context security review,
  and a GUI that calls the mode "address binding".
- On the client, TLS pinning and the allowlist are unchanged: unknown means a prompt or
  exit 78, changed means a reject. Trust and TLS failures, including a stalled handshake,
  never count toward a fallback, so a fallback cannot route around a trust failure. An
  attacker on the chosen link who drops packets can push the client to automatic; with
  pinning the worst case is denial of service or traffic metadata on another path.
- Strict on the client covers only the KVM TCP connection. Resolving the server's host name
  (DNS or mDNS) can still use another network; strict users should give an address.
- Index 0 unbinds a socket; the transport refuses it, applies the option to every socket,
  and in strict mode verifies it with `getsockopt`.
- No `AF_NETLINK`: the unit's `RestrictAddressFamilies` stays
  `AF_UNIX AF_INET AF_INET6`. Allowing netlink would expose every netlink family, and
  because the unit has no `RestrictNamespaces=`, a compromised client could create a user
  namespace and reach nf_tables over netlink. In-unit resolution uses `if_nametoindex`,
  `SIOCGIFFLAGS` and sysfs.
- No new listening sockets. The Linux client still listens on nothing; the Mac server still
  runs exactly one listener at a time, with `includePeerToPeer` off and no advertising.
- Settings file permissions: see "Persistence and precedence". A refused file means
  automatic and not strict; under the same-user threat model a tamperer could do more
  anyway, and the distinct status line makes it visible.
- Hostile interface names. Names are validated before they are listed, stored, passed or
  shown, and must start with a letter or digit; a name that fails is dropped. The zenity
  script re-validates every name, passes arguments as arrays and after `--`, never uses
  `eval` or `sh -c`, and disables markup. Names never reach logs, status lines or the
  status file.
- Privacy: no address, interface name or index in logs (Frozen Decision 8 and
  [`M1-011`](M1-011-logging-policy.md)).

## Known issues outside this series

Each needs its own follow-up issue; none is fixed by the M4-NETIF series.

| Item | Owner | Note |
|---|---|---|
| Launcher `serverBinary` can name any executable, which then runs with the launcher's Accessibility and Input Monitoring permissions; an imported config can set it | Product Owner | Pre-existing. A change to it should be highlighted before it is applied. |
| Launcher `clientSSHHost` beginning with `-` is read by `ssh` as an option (for example a proxy command) | Product Owner | Pre-existing. Reject a leading `-` and pass `--` before the host. |
| Every TLS error ends the client with exit 78, which the unit does not restart, so an on-path reset during the handshake stops it | Product Owner with Security Reviewer | Pre-existing denial of service; unchanged by this series. |
| The reconnect network probe (`LinuxSystemProbes.network`) is likely a no-op under the unit | M4-NETIF-007 owner records it | Moving it to sysfs `operstate` is a separate follow-up. |
| `README.md`, `BACKLOG_STATISTICS.md` and `package_report.json` still say 217 issues | Backlog maintainer | Docs follow-up; the validator does not read them. |

## Issue map

Each issue is a separate PR with its Exact Files fixed in its issue file.

| ID | Work | Tier | Depends on |
|---|---|---|---|
| M4-NETIF-001 | This ADR, backlog entries and contract test | S | — |
| M4-NETIF-002 | `KVMCore` `InterfacePreference` and `InterfaceFallbackPolicy` | B | M4-NETIF-001 |
| M4-NETIF-003 | Mac interface catalog and `MacKVM interfaces [--json]` | B | M4-NETIF-002 |
| M4-NETIF-004 | Mac listener interface scope, supervisor fallback and restore, `serve --interface=` | S | M4-NETIF-002, M4-NETIF-003 |
| M4-NETIF-005 | Linux interface catalog, `mackvm-client interfaces` and `settings`, `connect --interface=`, settings file | S | M4-NETIF-002 |
| M4-NETIF-006 | `LinuxTLSTransport` interface index through `SO_BINDTOIFINDEX`, TCP and TLS phases split | S | M4-NETIF-001 |
| M4-NETIF-007 | Linux runtime fallback, status file, `mackvm-client status`, in-unit resolution without `AF_NETLINK` | S | M4-NETIF-002, M4-NETIF-005, M4-NETIF-006 |
| M4-NETIF-008 | Launcher interface picker, fallback opt-in, indicators, disconnect and return | A/H | M4-NETIF-003, M4-NETIF-004 |
| M4-NETIF-009 | zenity settings GUI, `.desktop` entry, packaging | A/H | M4-NETIF-005, M4-NETIF-007 |
| M4-NETIF-011 | Evidence tools accept M4-NETIF IDs | B | M4-NETIF-001 |
| M4-NETIF-010 | Owner-hardware E2E of selection and fallback | H | M4-NETIF-001, M4-NETIF-002, M4-NETIF-003, M4-NETIF-004, M4-NETIF-005, M4-NETIF-006, M4-NETIF-007, M4-NETIF-008, M4-NETIF-009, M4-NETIF-011 |

Tracks: M4-NETIF-001 → {M4-NETIF-002, M4-NETIF-006, M4-NETIF-011}; M4-NETIF-002 →
{M4-NETIF-003, M4-NETIF-005}; Mac: M4-NETIF-003 → M4-NETIF-004 → M4-NETIF-008; Linux:
M4-NETIF-005 and M4-NETIF-006 → M4-NETIF-007 → M4-NETIF-009; M4-NETIF-010 last.
M4-NETIF-004, M4-NETIF-005, M4-NETIF-006 and M4-NETIF-007 need a fresh-context security
review as Tier S.

## Risks to check early

| Risk | Where | Check |
|---|---|---|
| `NWListener` may not honour `requiredInterface` for inbound connections, or `NWPathMonitor.availableInterfaces` may list interfaces that are up but unrouted | M4-NETIF-004 | Negative inbound tests first: scoped to a non-loopback interface, a loopback connection fails; scoped to `lo0`, a connection through a physical interface fails. If `requiredInterface` does not filter, stop and amend this ADR (see Security) |
| Rebinding the same port on a swap may hit `EADDRINUSE` from the server's own sockets (a live accepted connection, or TIME_WAIT after a session), which this ADR makes fatal | M4-NETIF-004 | RED tests: swap with a live accepted connection, and swap right after a session ends. Prefer proving `allowLocalEndpointReuse` unnecessary; if it must be set, it may imply `SO_REUSEPORT`, so the "port taken → fatal" test runs with reuse on, a test shows another process cannot bind the same port, and the security review records the socket options actually set |
| A scoped listener may fail before the path monitor reports the interface gone, so a strict server would exit on a cable pull | M4-NETIF-002, M4-NETIF-004 | RED test: the listener failure arrives before the path update, and the server waits instead of exiting |
| Cancelling a listener might end connections it accepted, breaking "keep the live session" | M4-NETIF-004 | A test that restores while a live session exists and checks the session survives |
| Telling a port in use from an interface loss in `NWListener` states | M4-NETIF-004 | A RED test that binds the port first and expects a fatal exit, not a fallback |
| The Docker Desktop kernel used for `make verify-linux` may be older than 5.7 | M4-NETIF-006 | Record the kernel version, and that no `--cap-add` was used |
| `SO_BINDTOIFINDEX` missing from the Glibc module | M4-NETIF-006 | Define 62 locally |
| `if_nametoindex` or `SIOCGIFFLAGS` failing under the unit's address-family filter | M4-NETIF-007 | Run resolution under the real user unit |
| The evidence tools reject M4-NETIF IDs | M4-NETIF-011 | Widen `ISSUE_PATTERN` and its tests before M4-NETIF-010 |
| zenity or the user D-Bus missing for `systemctl --user` from the dialog; which zenity 3.42 dialogs take `--no-markup` | M4-NETIF-009 | Check on the owner's Ubuntu 22.04 desktop |

## Compatibility impact

With no interface chosen, both ends behave exactly as today. The client's unit keeps its
address families. M4-NETIF-006 changes which code a stalled TLS handshake reports
(`timeout(.handshake)` instead of `timeout(.connect)`) but keeps its retry disposition.

## Rollback

Revert this ADR, its backlog entries and its contract test. Each later issue reverts on its
own; with every issue reverted both ends return to automatic selection.
