# M4-NETIF-007 Linux Client Runtime: Interface Choice, Fallback and Status File

## Outcome

`mackvm-client connect` now uses the chosen interface. Every attempt resolves the name again
inside the systemd unit without netlink, binds the connection through `LinuxTLSTransport`
(M4-NETIF-006), falls back to automatic selection after 3 consecutive connect-phase failures,
and returns to the chosen interface when a session ends and at every new `ReconnectManager`
generation. Strict never falls back. The client writes its state to
`$XDG_RUNTIME_DIR/mackvm-client/status`, and `mackvm-client status` prints it as fixed text.
The design source is
[`docs/adr/M4-NETIF-001-interface-selection.md`](../../adr/M4-NETIF-001-interface-selection.md)
("Client semantics (Linux)", "Status vocabulary", "Security considerations"); GitHub Issue #385.

Exact Files:

- `Apps/Linux/MacKVMClient/ClientRuntime.swift`, `ClientReport.swift`, `ClientConfiguration.swift`
  (`main.swift` needed no change: it already builds `ClientInterfaceEnvironment.live`, which
  now includes the status file)
- `Packages/LinuxPlatform/Sources/LinuxPlatform/LinuxInterfaceResolver.swift` (new)
- `Packages/LinuxPlatform/Sources/LinuxPlatform/LinuxClientStatusFile.swift` (new)
- `Packages/LinuxPlatform/Tests/LinuxPlatformTests/LinuxInterfaceResolverTests.swift` (new)
- `Packages/LinuxPlatform/Tests/LinuxPlatformTests/LinuxClientStatusFileTests.swift` (new)
- `Tests/Integration/LinuxClientRuntimeTests.swift`
- `docs/platform/linux/M4-NETIF-007-linux-runtime-fallback.md` (this file)
- `evidence/issues/M4-NETIF-007/` (`security-review.md` is written by the fresh-context security
  reviewer, not by the implementer)

No file outside the Exact Files changed. The systemd unit is unchanged; its structure test now
also pins that it has no `AF_NETLINK` and no `--interface` in `ExecStart`.

The GitHub issue's title still says "unit gains AF_NETLINK". The ADR (decision 9) and the issue
file both say it does not, and the issue body defers to them; this change follows the ADR.

## Hand-offs closed

| From | Item | Done here |
| --- | --- | --- |
| M4-NETIF-005 (#383) | Remove the interim strict refusal (exit 69) and the "not applied" line | Both `ClientStatus` cases and the refusal are gone. The resolved preference goes to the runtime (`ClientMain.run(_:process:interface:)`). Tests that pinned the interim behaviour now pin the preference that reaches the runtime and that no output contains either old line. |
| M4-NETIF-005 | The settings file's status line must reach the status file | `connect` wraps its output in `ClientStatusFileOutput` before the line is printed, so `settingsRefused` and `settingsUnreadable` are written to the file and stay there while the preference is automatic. |
| M4-NETIF-005 | Address state, if used | Not used: the resolver decides on up/down only, as the ADR says. The catalog keeps excluding tentative and DAD-failed addresses. |
| M4-NETIF-006 (#384) | Kernel before 5.7 / `EPERM` must not be a silent fallback | The resolver probes `SO_BINDTOIFINDEX` on a fresh socket. `EPERM` gives the distinct line "the chosen interface cannot be applied: the kernel refused to bind to it" and the state `bindingNotPermitted` in the status file (see below). |
| M4-NETIF-006 | Wire the interface index and strict verification | `ClientTLSConnector` passes `interfaceIndex` and `strictInterface` to `LinuxTLSConnectionRequest`. |

## Per-attempt resolution (inside the unit)

`LinuxInterfaceResolver.resolve(name)`, once per attempt that has a chosen name:

1. `if_nametoindex`. An index of 0 or above `Int32.max` is missing. Index 0 would unbind the
   socket.
2. `SIOCGIFFLAGS` on an `AF_INET` datagram socket (`LinuxNetworkInterfaceCatalog.liveFlags`).
   Both `IFF_UP` and `IFF_RUNNING` must be set. A failed ioctl is missing.
3. A probe: `SO_BINDTOIFINDEX` set on a fresh, unconnected `AF_INET` stream socket, which is then
   closed. No packet is sent.
   - `EPERM` → `bindingNotPermitted(index)`.
   - `ENODEV` → missing.
   - Any other result → `available(index)`. The transport sets the option again on every socket
     and fails closed itself.

No `getifaddrs` and no netlink are used. The evidence includes a run of the resolver suite under
a seccomp filter equivalent to the unit's `RestrictAddressFamilies` (see "Evidence").

## Attempt routing

`ClientRuntime` keeps one `ClientInterfacePolicy` (KVMCore, M4-NETIF-002) under its lock. For
every attempt, after the previous cleanup has returned (`prepareGeneration`), it resolves the name
and calls `nextAttempt(chosenInterfaceAvailable:)` (`bindingNotPermitted` counts as available):

| Policy plan | Binding | Status line (fixed) | Status file `interface` |
| --- | --- | --- | --- |
| `automatic` (no name chosen) | none | none (unchanged behaviour) | `automatic`, or `settingsRefused` / `settingsUnreadable` |
| `chosenInterface` | `index`, `strict` = the preference's | `connecting through the chosen interface` | `chosenInterface` |
| `chosenInterface`, probe said `EPERM` | `index`, `strict` | `the chosen interface cannot be applied: the kernel refused to bind to it` | `bindingNotPermitted` |
| `automaticInterfaceMissing` | none | `the chosen interface is missing; connecting automatically for this attempt` | `chosenInterfaceMissing` |
| `automaticAfterFailures` | none | `the chosen interface failed 3 times; connecting automatically until a session established this way ends` | `fallbackAfterFailures` |
| `strictWaitingForInterface` | no transport at all | `strict: waiting for the chosen interface` | `strictWaiting` |

A strict attempt whose interface is missing runs its generation's cleanup and throws
`transport(.unavailable)` with `.backoff` and no "connection ended" line. That is an ordinary
failed attempt under the existing backoff. The policy never counts it, because only a
`chosenInterface` plan can count.

Outcome reports, each with the attempt's token:

- `sessionEstablished` when the session's handshake completed. This happens inside the
  `established` callback, before `ReconnectManager` sees the connection.
- `sessionEnded` when an established session ends, however it ended. It is reported in the
  attempt itself, before it returns to the manager, so always before the next `nextAttempt`. The
  policy requires this order.
- `attemptFailed(code)` for a failure before any session. The policy counts it only for a
  `chosenInterface` attempt whose code is `transport(.unavailable)`, `transport(.refused)` or
  `timeout(.connect)`; its switch is exhaustive with no `default`. A failure caused by a cleanup
  claimed elsewhere (a wake, a sleep or a signal; `slot.superseded`) is never reported as a
  failure.
- Nothing is reported once the attempt's task is cancelled: its generation was retired.

New generations: `ClientRuntime.connect()` is the only path to `ReconnectManager.connect()`. It
serves run start, a trust accepted, and recovery on wake or network change through
`ClientReconnector`. It now:

1. calls `manager.disconnect()`, which retires the running generation and cancels its task;
2. calls `beginGeneration()` on the policy, under the lock;
3. calls `manager.connect()`.

So an attempt of the old generation either planned before step 2, and its token is now stale, or
sees its task cancelled and neither plans nor reports. The new generation starts on the chosen
interface with a fresh counter. A live session reached by fallback is never dropped to return;
only its end, or a new generation, returns.

Trust is unchanged. An unknown identity on the chosen interface is `security(.identityUnknown)`:
never counted, the generation stops, and a non-interactive client exits 78. A test proves this
even after two counted failures, and shows that no automatic attempt is made.

## Status file

`LinuxClientStatusFile`, `$XDG_RUNTIME_DIR/mackvm-client/status`:

- `XDG_RUNTIME_DIR` must be absolute and must be a directory, not a link (`lstat`), owned by the
  effective user, with mode exactly 0700. It is opened with `O_DIRECTORY|O_NOFOLLOW` and
  re-checked with `fstat` against the same inode.
  - Unset or empty: no file, and `status` reads absent.
  - Relative, wrong owner, wrong mode, or a link: no file, and `status` reads refused.
- `mackvm-client` is made with `mkdirat(…, 0700)`.
  - A directory created here is `fchmod`ed to 0700, whatever the umask.
  - An existing directory's mode is never changed.
  - It is checked with `fstatat(AT_SYMLINK_NOFOLLOW)`: a directory owned by the effective user,
    mode exactly 0700.
  - It is opened `O_DIRECTORY|O_NOFOLLOW`, re-checked with `fstat`, and locked with `flock`
    (exclusive to write, shared to read).
- Write:
  1. Remove stale `.status.*.tmp` files under the lock.
  2. Create a 0600 temporary file with `O_CREAT|O_EXCL|O_NOFOLLOW` and `fchmod` it to 0600.
  3. Write, `fsync`, and `renameat` over `status`.
  4. `fsync` the directory.

  A link at `status` is replaced, not followed.
- Read: `O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC`, then `fstat`.
  - The file must be regular, owned by the effective user, with no bits outside 0600 and at
    most 4 KiB. Otherwise the read is refused.
  - A file that passes these checks but does not match the format byte for byte is unreadable.
- Format (closed vocabulary; no name, index or address can be represented):

  ```text
  {"schemaVersion":1,"connection":"<starting|connecting|connected|reconnecting|stopped>","interface":"<automatic|chosenInterface|chosenInterfaceMissing|fallbackAfterFailures|strictWaiting|bindingNotPermitted|settingsRefused|settingsUnreadable>"}
  ```

`ClientStatusFileOutput` wraps `connect`'s output.

- Each status line that names a connection or interface state updates that field.
- The file is rewritten under a lock when the record changes. A failed write is retried on the
  next change, and the status lines still go out.
- `stopping`, `displayLost` and `shutdownTimedOut` freeze the connection field at `stopped`, so
  the cleanup's last lines do not overwrite it.
- `stopped(code)` does not freeze the field, because an interactive trust decision can still
  connect afterwards.

## `mackvm-client status`

Reads the file with the checks above and prints only fixed text on standard output:

| File | Output | Exit |
| --- | --- | --- |
| valid | `connection: <text>` and `interface: <text>` (two lines; the interface texts are the status lines above, `automatic selection`, or the two settings-file lines) | 0 |
| absent | `no status: the client has not written one` | 1 |
| refused | `status refused: the runtime directory or the status file is not private to you` | 1 |
| unreadable | `status unreadable` | 1 |

`status` with any argument is a usage error (64). As root it is refused like the other commands.
The zenity GUI (M4-NETIF-009) matches these lines exactly and never reads the JSON.

## `LinuxSystemProbes.network` under the unit (recorded, not changed)

The reconnect network probe uses `getifaddrs`, which needs an `AF_NETLINK` socket. Under the
unit's address-family filter it fails, and `LinuxSystemProbes.network` treats a failure as
"available". The probe is therefore expected to report "available" all the time inside the unit:
the poll while a reconnect waits never sees a change, and reconnects rely on the backoff alone.
The seccomp emulation in the evidence shows `getifaddrs` failing with `EAFNOSUPPORT` under the
filter. A real user unit was not run (see "Known limitations"). The ADR's known-issues table
keeps moving the probe to sysfs `operstate` as a separate follow-up.

## Tests

LinuxPlatform:

- `LinuxInterfaceResolverTests` (8 tests):
  - live `lo` and `eth0`, an unknown name, and the live probe on `lo`;
  - the flag matrix;
  - index bounds;
  - the probe matrix (`EPERM`, `ENODEV`, others);
  - the probe is skipped when the interface is down, and it receives the resolved index.
- `LinuxClientStatusFileTests` (15 tests, 29 cases):
  - round trip with 0700 and 0600 modes and a new inode on each write;
  - the full vocabulary;
  - absent and unset;
  - refusals: a relative `XDG_RUNTIME_DIR`, 6 wrong modes, another owner (hook, plus a real
    `chown` as root), a link or file as the runtime directory, the `mackvm-client` directory
    with a wrong mode, as a link or file, or with another owner (root);
  - a link at `status` is replaced, not followed;
  - refused file modes, owner and size;
  - 10 malformed contents;
  - stale temporary files;
  - concurrent writers.

`Tests/Integration/LinuxClientRuntimeTests.swift`:

- M4-NETIF-007 fallback, with fake transports and a manual clock:
  - automatic binds nothing;
  - 3 failures → fallback → connected, with the status file showing it;
  - return after the session ends with a fresh counter;
  - return on a new generation (a wake), with a fresh counter, also after two failures;
  - a TLS stall, disconnect or reset never counts;
  - trust-unknown exits 78 with no fallback;
  - strict never falls back (counted failures, missing, `EPERM`), then connects strict;
  - missing means automatic for that attempt only;
  - `EPERM` shows its status and status-file state, then falls back after 3;
  - the counting table over every frozen code through the runtime (41 cases, with the expected
    table written again as an exhaustive switch with no `default`);
  - the fixed texts.
- M4-NETIF-007 over `LinuxTLSTransport`, gated on `eth0`: the live resolver binds `eth0` while
  the TLS server listens on 127.0.0.1. The result is 3 × `timeout(.connect)`, then fallback,
  then connected through the real transport, with the status file showing the fallback and no
  name.
- M4-NETIF-007 `status`: the fixed texts; one text per state; absent, refused and unreadable;
  root; `connect` writing `settingsRefused` and `settingsUnreadable`.
- Updated M4-NETIF-005 tests:
  - `connectPrecedence` now checks the preference that reaches the runtime;
  - `strictReachesRuntime` replaces `strictFailsClosed`;
  - the usage matrix gains `status extra` and `status --json`.
- The unit structure test also asserts no `AF_NETLINK` and no `--interface` in `ExecStart`.

## Known limitations

- **Not run under a real systemd user unit.** No host with a user session was used, and the
  owner's Ubuntu host was not touched. The address-family filter was emulated with seccomp (see
  "Evidence"). The ADR's risk "if_nametoindex or SIOCGIFFLAGS failing under the unit's
  address-family filter" is covered by that emulation, not by the real unit. M4-NETIF-010
  (owner-hardware E2E) should confirm it.
- `EPERM` is reproduced only through the injected probe. Docker Desktop's 6.12 kernel accepts
  the option without `CAP_NET_RAW`.
- The status file survives a `SIGKILL` or a crash with its last state. systemd restarts the unit
  on failure, and the restart writes a fresh state. `XDG_RUNTIME_DIR` is cleared at logout.
- Strict covers only the KVM TCP connection. Name resolution can still use another network
  (ADR); strict users should give an address.
- A failed status-file write is silent: the status lines still go out, as the ADR specifies.

## Rollback

Revert this issue's commits. That restores M4-NETIF-005's interim behaviour with them: strict
refuses to start (exit 69), and a named preference that may fall back connects automatically
with the "not applied" line. A status file already written stays in `$XDG_RUNTIME_DIR` until
logout; nothing reads it.
