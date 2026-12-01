# M4-NETIF-005 Evidence Summary

## Scope

Issue #383, PR #395, Tier S (settings-file handling). Base `d33cdc1`. Commits: feature `e29dd6e`;
review fixes `a9edd6e` (round 2); `noAddress` alignment `c6432d9` (round 3). Code head is
`c6432d9`; evidence-only commits follow it. Files: the Exact Files of
`MacKVM_Implementation_Package_v2/issues/M4/M4-NETIF-005-linux-interface-settings.md` and this
directory. Design source: `docs/adr/M4-NETIF-001-interface-selection.md`. Platform doc:
`docs/platform/linux/M4-NETIF-005-linux-interface-settings.md`.

## What was implemented

- **`LinuxNetworkInterfaceCatalog`** (LinuxPlatform). Source: `/sys/class/net`, `if_nametoindex`,
  `SIOCGIFFLAGS`, plus `SIOCGIFCONF` and `/proc/net/if_inet6` for `noAddress`. No `getifaddrs` and
  no `if_nameindex`, so no `AF_NETLINK` and no new permission. Names failing KVMCore's
  `InterfaceName.isValid` (including `auto`) are dropped; the rule is an injected closure because
  LinuxPlatform does not depend on KVMCore. Output is sorted by name bytes and carries no index and
  no address.
- **`LinuxClientSettingsStore`** (LinuxPlatform). File
  `${XDG_CONFIG_HOME:-~/.config}/mackvm/client-settings.json`.
  - Directory: the trust store's rules (lstat, no link, owner = euid, no group/other bits,
    `O_DIRECTORY|O_NOFOLLOW` plus fstat on the same inode; the parent may be a link but not
    group/other-writable unless sticky; `flock`).
  - Read: `openat(O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC)` plus `fstat`: regular file, owner =
    euid, mode mask `0o7177` (the trust store's, stricter than the ADR's "no group or world write
    bit"), at most 4096 bytes, enforced again on the fd.
  - Write: `O_CREAT|O_EXCL|O_NOFOLLOW` 0600 temp file, `fsync`, `renameat`, directory `fsync`.
    Automatic is stored as an absent field, never `auto`.
  - Parser: a strict flat-object parser. Known keys only, each once; values are printable-ASCII
    strings without escapes, or booleans. Duplicate keys, `null`, numbers, nesting, escapes,
    non-ASCII and trailing data make the file unreadable. An unknown `interfaceKind` reads as no
    kind and keeps the interface choice.
- **App** (`ClientConfiguration.swift`, `ClientReport.swift`, `main.swift`): `interfaces`,
  `settings show`, `settings set-interface`, `connect --interface=` and `--strict-interface`.
  Precedence is flag > file > automatic, taken as one unit; a flag never reads the file. As root,
  `interfaces` and `settings` are refused (exit 1) before anything is read.

## Contracts

### CLI

| Command | Behaviour | Exit |
| --- | --- | --- |
| `interfaces` | TSV, see below | 0; catalog unreadable: fixed line, 1 |
| `settings show` | four `key=value` lines | 0 |
| `settings set-interface [--strict] [--] <name\|auto>` | stores the choice and the catalog's current kind | 0; write failure: fixed line, 78 |
| `connect --interface=<name\|auto> [--strict-interface]` | single token only; precedence flag > file > automatic | see Interim behaviour |
| usage errors | `--strict-interface` alone, with `auto` or twice; `set-interface auto --strict`; `--interface eth0` as two tokens; `--interface=`; unknown flags | 64 |

- `--` ends the options of `set-interface`; a name after it still goes through the name rule.
- There is no `--json`. TSV is the stable contract; `interfaces --json` is a usage error.

### TSV (`interfaces`)

One line per interface: `name<TAB>kind<TAB>state`, sorted by name bytes, empty list prints
nothing. The name rule forbids tab, newline and `=`, so lines are safe to split in bash or zenity.

### `settings show`

```
interface=<name or empty>
kind=<kind or empty>
strict=true|false
file=ok|missing|refused|unreadable
```

On `refused` or `unreadable` the first three fields are the automatic values in effect, the fixed
status line goes to stderr, and the exit code is 0.

### Vocabulary

| | Values |
| --- | --- |
| kind | `loopback`, `wifi`, `virtual`, `wiredEthernet`, `other` |
| state | `up`, `noAddress`, `down`, `unknown` |

- `up`: UP and RUNNING with a usable address. `noAddress`: UP and RUNNING without one. `down`:
  not UP or not RUNNING. `unknown`: the flags ioctl failed.
- A usable address (as the Mac catalog): IPv4 other than `169.254/16`, or IPv6 other than
  `fe80::/10`, not tentative (0x40) and not DAD-failed (0x08). Deprecated addresses still count.
- Shared with the Mac: `wifi`, `wiredEthernet`, `loopback`, `other`. Linux-only: `virtual`.
  Mac-only: `cellular`, `unknown` kind. An unknown kind in a file is read as no kind.

### Interim `connect` behaviour (until M4-NETIF-007)

- A strict preference (flag or file) prints `strict interface selection is not available in this
  build; not connecting` and exits 69 before any X11 or network work.
- A named preference that may fall back prints `the chosen interface is not applied in this build;
  connecting automatically` and connects automatically.
- Status lines are fixed texts and carry no name, index or address.

## Acceptance criteria

| Criterion | Result | Evidence |
| --- | --- | --- |
| Every Focus item has an implementation, test or sign-off | Done | this summary; `independent-review.md`; `security-review.md` |
| Happy path, boundary, invalid input, error and cleanup tests pass | Pass | 627 root tests; 48 new tests (47 passed and 1 root-only skipped as uid 1500) |
| Behaviour matches the ADR; deviations are decided | Pass; sysfs, mask `0o7177`, exit codes ratified by the host | ADR resolutions below |
| Architecture checker, lint, build, unit tests pass, no new warning | Pass | `make verify` 24 gates (`-warnings-as-errors`) |
| Logs and status lines carry no name, index or address | Pass | fixed texts in `ClientReport.swift`; tests assert no name |
| RED: refuse symlink, FIFO, foreign-owned, group/world-writable, over 4 KiB, wrong owner/mode directory; `~/.config` as a link still readable | Pass; the foreign-owner case by hooks everywhere and by a real `chown` as root | `LinuxClientSettingsStoreTests` (25) |
| RED: write keeps directory permissions; `O_EXCL\|O_NOFOLLOW` temp; automatic stored as absent field | Pass | store tests; CLI smoke shows `{"strict":false}` and 700/600 |
| RED: `auto --strict-interface`, `set-interface auto --strict`, lone `--strict-interface`, two-token `--interface <name>` exit 64 | Pass | usage matrix; CLI smoke |
| RED: a flag never reads the file; corrupt and refused files give two distinct fixed lines | Pass (`spy.reads == 0`) | `LinuxClientInterfaceSettingsTests`, `connectPrecedence` |
| RED: `set-interface` stores the kind; an old file without a kind shows an empty `kind=` | Pass | `setInterfaceStoresKind`, `showWithoutKind` |
| Fresh-context security review of the file handling | APPROVE twice | `security-review.md` |

## ADR resolutions and host decisions

| Question | Resolution |
| --- | --- |
| M1 / F2: strict is stored but not applied | Strict refuses to start, exit 69, until #385 (M4-NETIF-007) |
| Kind vocabulary | `ethernet` renamed `wiredEthernet`; an unknown kind means no kind |
| Exit codes | Write failure 78 (the trust store's code for the same directory); catalog failure 1 (as the Mac) |
| `settings show` for a bad file | `file=` line on stdout, exit 0 |
| Catalog source | sysfs plus ioctls ratified over the issue Scope's `getifaddrs` |
| Output format | TSV, no `--json` |
| File mode | Mask `0o7177`, as the trust store |
| `--` | Accepted by `set-interface` |
| Duplicate keys and `null` | Make the file unreadable |
| `noAddress` (round 3) | Aligned with the Mac: link-local only or tentative/DAD-failed only gives `noAddress`; deprecated still counts |

## Review history

| Review | At 7e4b5d4 | At 014db00 | At b958ba0 (code `c6432d9`) |
| --- | --- | --- | --- |
| Tier C (fresh Opus) | REQUEST CHANGES (M1-M3, L1-L5) | APPROVE; new Low N1 | N1 fixed by `c6432d9`, mutation-checked; not re-reviewed |
| Security, Tier S (fresh Opus) | APPROVE (F1-F8) | APPROVE; new Info R1, R2 | R2 fixed by `c6432d9`; not re-reviewed |

Details in `independent-review.md` and `security-review.md`.

## Verification

All Linux runs used native linux/arm64 `swift:6.2.3-jammy`, without `--cap-add`. Numbers are from
`commands.json`.

| Run (round 3, code `c6432d9`) | Result |
| --- | --- |
| Root package (uid 0) | 627 tests in 62 suites passed |
| X11 under Xvfb | 195 tests in 22 suites passed |
| New suites, uid 0 | 48 tests in 4 suites passed |
| New suites, uid 1500 | 48 tests: 47 passed, 1 skipped (the root-only `chown` test) |
| Mutations of the catalog (169.254 counted as routable; tentative/DAD flags ignored; `fe80::/10` check removed) | all killed (4, 4 and 1 issues) |
| macOS `swift test` | 389 tests in 33 suites passed |
| `make verify` | 24 gates passed |

- KVMContracts 118 tests and BarrierCompatibility 374 tests passed in round 2 (`r2-linux-package-tests`);
  those packages are untouched by round 3.
- Non-root CLI smoke (round 2): `file=` reports `missing`, `ok`, `refused` (0666 and 0644) and
  `unreadable`; `auto --strict` and `-x` exit 64; strict from the file and from the flag exits 69;
  `set-interface --strict -- lo` exits 0; an unusable directory exits 78.
- `make docs-check` passes on the closing commit (see the PR).
- CI on head `b958ba0` (`gh pr checks 395`): `verify-linux` pass (5m12s), `build-test-manifest`
  pass (6m50s), `dist-linux-x86_64` pass (1m19s), run 46568919972. The first `verify-linux` run on
  this head failed only in the pre-existing M4-021 test `concurrentDifferentPeers` in the Xvfb
  pass; a rerun passed (see Residual notes).
- Earlier failures kept in `commands.json`: `red-build-linux` (the intended RED), `linux-green-first-attempt`
  (a `read`/`write` name clash), `r2-linux-build-failure` (a non-literal `@Test` name).

## Residual notes

- **Hand-off to #385 (M4-NETIF-007).** It must remove the interim strict refusal and the
  "not applied" line. If it uses address state for fallback, the catalog already excludes
  tentative and DAD-failed addresses (done here, `c6432d9`). `ClientInterfaceResolution` is not
  handed on, so 007 resolves again inside `ClientMain.connect` or reworks the dispatch; the status
  line must also reach the status file.
- **Hand-off to #387 (GUI).** Prefill the form only when `file=ok` or `file=missing`; on `refused`
  or `unreadable`, do not prefill and do not save back. Do not rely on stderr.
- **Flaky test, issue #396.** The M4-021 test `LinuxTrustedServerStore` `concurrentDifferentPeers`
  failed once in the Xvfb pass of `verify-linux` on `b958ba0` and passed on rerun. Pre-existing;
  not touched by this PR. Tracked in #396, "[M4-021-FOLLOWUP-001] Flaky LinuxTrustedServerStore
  concurrentDifferentPeers test".
- **`connect --interface` is not applied yet.** The preference is parsed and resolved, but the
  runtime does not bind (006 provides the transport option, 007 wires it). Strict refuses to
  start; a named non-strict preference connects automatically and says so. No release or dist
  artifact should rely on interface selection before 007.
- **No amd64 local run.** `make verify-linux` forces `--platform linux/amd64`, so it was not run;
  its script was mirrored natively on arm64. The x86_64 build is covered by CI (`verify-linux`,
  `dist-linux-x86_64`).
- **Non-root runs used the test binary directly** (`MacKVMPackageTests.xctest`, uid 1500, Swift
  Testing filter), not `swift test`.
- `SIOCGIFADDR`-style detection reports the primary IPv4 address only; accepted by Tier C.
