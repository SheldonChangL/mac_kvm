# M4-NETIF-005 Linux Interface Catalog and Client Settings File

## Outcome

The Linux client can list its network interfaces, store an interface preference in a
settings file, and take one on the command line, as
[`M4-NETIF-001`](../../adr/M4-NETIF-001-interface-selection.md) decides:

- `mackvm-client interfaces` lists name, kind and state, without netlink;
- `mackvm-client settings show` and `settings set-interface [--strict] [--] <name|auto>`
  read and write `${XDG_CONFIG_HOME:-~/.config}/mackvm/client-settings.json`;
- `mackvm-client connect … --interface=<name|auto> [--strict-interface]` resolves the
  preference with the precedence flag > file > automatic, and prints the settings file's
  fixed status line when the file is refused or unreadable.

Binding the connection to the chosen interface is M4-NETIF-006 (`SO_BINDTOIFINDEX` in
`LinuxTLSTransport`) and M4-NETIF-007 (runtime fallback, status file, `status`); see
"Connect behaviour".

Exact Files:

- `Packages/LinuxPlatform/Sources/LinuxPlatform/LinuxNetworkInterfaceCatalog.swift`
- `Packages/LinuxPlatform/Sources/LinuxPlatform/LinuxClientSettingsStore.swift`
- `Packages/LinuxPlatform/Tests/LinuxPlatformTests/LinuxNetworkInterfaceCatalogTests.swift`
- `Packages/LinuxPlatform/Tests/LinuxPlatformTests/LinuxClientSettingsStoreTests.swift`
- `Apps/Linux/MacKVMClient/ClientConfiguration.swift`
- `Apps/Linux/MacKVMClient/ClientReport.swift`
- `Apps/Linux/MacKVMClient/main.swift`
- `Tests/Integration/LinuxClientRuntimeTests.swift`
- `docs/platform/linux/M4-NETIF-005-linux-interface-settings.md`
- `evidence/issues/M4-NETIF-005/`

## Name rule

Names are validated by KVMCore's `InterfaceName` (M4-NETIF-002): 1–15 bytes of
`[A-Za-z0-9._-]`, the first a letter or digit, and never `auto`. `LinuxPlatform` does not
depend on KVMCore, so the catalog takes the rule as an injected `isValidName` closure and
the settings store does not judge names; the app passes `InterfaceName.isValid` to the
catalog and validates the file's fields with `InterfacePreference.settings(interface:strict:)`
before anything uses or prints them. The rule is never copied.

| Where a name enters | A name that fails |
| --- | --- |
| `connect --interface=<name>` | usage error, exit 64 |
| `settings set-interface <name>` | usage error, exit 64 |
| the settings file | unreadable: automatic, not strict, its own status line |
| `/sys/class/net` | dropped from the catalog before any lookup |

## Catalog

`LinuxNetworkInterfaceCatalog` reads the entries of `/sys/class/net`, keeps the names the
rule accepts, drops a name whose `if_nametoindex` is 0 (it vanished), and sorts by name
bytes. Glibc's `getifaddrs` and `if_nameindex` open an `AF_NETLINK` socket, which the
client's systemd unit does not allow (ADR decision 9). The issue's Scope names
`getifaddrs`; the owner ratified sysfs plus ioctls instead (PR #395 review), so one
implementation serves the CLI and the unit alike.

| Kind | Rule, in order |
| --- | --- |
| `loopback` | `type` is 772 (`ARPHRD_LOOPBACK`) |
| `wifi` | a `wireless` or `phy80211` entry exists |
| `virtual` | the device resolves below `/sys/devices/virtual/` (bridge, veth, tunnel, …) |
| `wiredEthernet` | `type` is 1 (`ARPHRD_ETHER`) |
| `other` | anything else |

| State | Rule |
| --- | --- |
| `up` | `IFF_UP` and `IFF_RUNNING` (`SIOCGIFFLAGS`), and a usable address: an IPv4 address outside 169.254/16 (any label of the interface, from `SIOCGIFCONF`), or an IPv6 address from `/proc/net/if_inet6` that is not link-local (scope `20` or fe80::/10), not tentative (`IFA_F_TENTATIVE` 0x40) and not DAD-failed (`IFA_F_DADFAILED` 0x08); deprecated addresses still count |
| `noAddress` | `IFF_UP` and `IFF_RUNNING`, but no address, or only link-local (169.254/16, fe80::/10), tentative or DAD-failed ones, as the Mac catalog |
| `down` | either flag is clear |
| `unknown` | the flags ioctl failed |

The address is read only to choose the state and never leaves the catalog.

Shared with the Mac catalog (M4-NETIF-003): kinds `wifi`, `wiredEthernet`, `loopback`,
`other`, and states `up`, `noAddress`, `down`. Platform-specific: the Linux kind `virtual`
(sysfs can tell; `NWInterface` cannot) and the Linux state `unknown`; the Mac kinds
`cellular` and `unknown`. Kinds are compared only on one machine, so the differences break
nothing.

`mackvm-client interfaces` prints one `name<TAB>kind<TAB>state` line per interface and exits
0, or prints "the interface list is unavailable" and exits 1 (as the Mac's `interfaces`)
when `/sys/class/net` cannot be read. No index and no address is printed. This TSV is the
stable contract for the zenity GUI (M4-NETIF-009); there is no `--json` form.

## Settings file

`LinuxClientSettingsStore` follows the trust store's rules
([`M4-021-FOLLOWUP-001`](M4-021-FOLLOWUP-001-linux-trusted-server-store.md)):

| Step | Rule |
| --- | --- |
| directory | `mackvm` is checked with `lstat` (never a link), must be a directory owned by the effective user with no group or other bits, is opened `O_DIRECTORY\|O_NOFOLLOW` and checked again with `fstat` (same inode); the configuration directory may be a link (`~/.config`) but must not be group or world writable unless sticky; `flock` shared to read, exclusive to write |
| read | `openat(O_RDONLY\|O_NOFOLLOW\|O_NONBLOCK\|O_CLOEXEC)`, then `fstat`: a regular file owned by the effective user, with the trust store's mask (at most 0600, no setuid, setgid or sticky bit; stricter than the ADR's "no group or world write bit"), at most 4096 bytes (also enforced while reading) |
| write | a `0600` temporary file `.client-settings.json.<random>.tmp` created `O_CREAT\|O_EXCL\|O_NOFOLLOW`, `fchmod 0600`, `fsync`, `renameat` over the file, `fsync` of the directory; stale temporary files are removed under the exclusive lock first; missing directories are created 0700 one level each; an existing directory's mode is never changed |
| format | one flat JSON object: `strict` (bool, required), `interface` (string, absent or empty for automatic), `interfaceKind` (string); each key at most once; strings are printable ASCII without escapes; automatic is written as `{"strict":false}`, never `auto` |

An `interfaceKind` this build does not know (a renamed or future kind) is read as no kind:
the interface choice is kept and only the kind-change warning is suppressed.

| Read result | Meaning for `connect` | Status line |
| --- | --- | --- |
| no file, no directory | automatic | none |
| a valid file | its preference | none |
| refused: a link, FIFO, directory, another owner, a mode beyond 0600 or a special bit, over 4 KiB, an unsafe `mackvm` or configuration directory | automatic, not strict | `interface settings refused: unsafe file` |
| unreadable: bad JSON, an unknown or duplicate key, `null`, a wrong type, an escape or non-ASCII string, missing `strict`, an invalid name, `auto`, strict without a name | automatic, not strict | `interface settings unreadable; using automatic selection` |

The two texts are the ADR's status vocabulary and never carry a name, index or address.

## Commands

| Command | Output | Exit |
| --- | --- | --- |
| `interfaces` | `name<TAB>kind<TAB>state` lines | 0; 1 when the list is unavailable |
| `interfaces --details` | `name<TAB>kind<TAB>state<TAB>route` lines, route `default`, `none` or `unknown` ([M4-NETIF-014](../../tooling/M4-NETIF-014-interface-picker-labels.md)) | 0; 1 when the list is unavailable |
| `settings show` | `interface=<name or empty>`, `kind=<kind or empty>`, `strict=true\|false`, `file=ok\|missing\|refused\|unreadable` | 0; a refused or unreadable file also prints its status line on stderr, and the first three fields are then the automatic values in effect |
| `settings set-interface [--strict] [--] <name\|auto>` | "saved; the client uses it from its next start" | 0; 78 (`EX_CONFIG`, the trust store's code for the same directory) when the file cannot be written |
| `connect … --interface=<name\|auto> [--strict-interface]` | the settings file's status line, then see below | see below |

- `file=` lets the GUI tell a refused or unreadable file from automatic, so it never
  overwrites the stored choice by mistake.
- `set-interface` takes one name and an optional `--strict` in any order; `--` ends the
  options, so the zenity script can pass the name after it. The name still goes through the
  rule (`set-interface -- --strict` is a usage error).
- `set-interface` stores the kind the catalog reports for the name at that moment; a name
  the catalog does not list is stored without a kind. A file without a kind shows `kind=`.
- Precedence is flag > file > automatic, as one unit: with `--interface=` (including
  `--interface=auto`) the file is not read at all, and strict comes only from
  `--strict-interface`.
- Usage errors (exit 64): `--strict-interface` without `--interface=`, with
  `--interface=auto`, or twice; `--interface <name>` as two tokens; a repeated or empty
  `--interface=`; a name that fails the rule; `settings set-interface auto --strict`; a
  missing or extra argument to `interfaces` or `settings`.
- As root, `interfaces`, `settings` and `connect` are refused (exit 1) before the settings
  file is read, as the trust store requires.
- The settings change applies at the next start (ADR decision 7); the zenity GUI
  (M4-NETIF-009) runs `systemctl --user try-restart mackvm-client.service`.

## Connect behaviour

Until M4-NETIF-007, this issue's build refused strict with exit 69 and connected a named
preference automatically with a "not applied" line. M4-NETIF-007 removed that interim
refusal and both lines. After resolving the preference, `connect` now hands it to the runtime
([`M4-NETIF-007-linux-runtime-fallback.md`](M4-NETIF-007-linux-runtime-fallback.md)):

| Resolved preference | Behaviour |
| --- | --- |
| automatic | connects as before |
| named, may fall back | every attempt binds to the chosen interface; it connects automatically for one attempt when the interface is missing, and after 3 connect-phase failures until the session established that way ends |
| named, strict (flag or file) | every attempt binds to the chosen interface and is verified; it never connects without it, and a missing interface is an ordinary failed attempt under the backoff |

## Tests

- `LinuxNetworkInterfaceCatalogTests` (LinuxPlatform): the live `lo` and `eth0`, every kind
  rule (including `virtual` through a link into a fake `devices/virtual` tree and a
  `phy80211`-only entry) and every state over a fake sysfs tree, the IPv6 table, name
  filtering before lookup, vanished names, an unreadable or empty directory.
- `LinuxClientSettingsStoreTests` (LinuxPlatform): absent and valid files, the 0600 atomic
  write and its round trip, automatic as an absent field, unknown kinds kept as no kind,
  unstorable interfaces, unreadable formats (duplicate keys, `null`, escapes), refused
  links, FIFOs, directories, modes beyond 0600 and setuid, sizes (4096 read, 4097
  refused), another owner, unsafe and linked `mackvm` directories, a linked configuration
  directory, a world-writable parent, directory creation, a planted temporary link or file
  (`O_EXCL`), stale temporary files, and a link at the file's place replaced without being
  followed.
- `LinuxClientInterfaceCommandLineTests` and `LinuxClientInterfaceSettingsTests`
  (integration): the parser (including `--`), the usage and exit-code matrix, root
  refusal, the catalog's output and hostile sysfs names through KVMCore's rule, the
  precedence (a flag never reads the file), the status lines, strict failing closed, the
  stored kind, `file=`, a file without a kind or with an unknown one, corrupt and refused
  files.

Another owner is simulated through `LinuxClientSettingsEnvironment.adjustStatus` (it
rewrites `st_uid` of every status the store sees) or `effectiveUserID`, which needs no
privilege. When the tests run as root (the Docker verification image), one more test
`chown`s the file and then the directory to an unused uid for real; it is disabled for
non-root runs.

## Known limitations

- Binding, fallback and strict are M4-NETIF-007's; see its document.

## Rollback

Revert the files above and `evidence/issues/M4-NETIF-005/`. No other component reads the
settings file yet; an existing `client-settings.json` is then ignored.
