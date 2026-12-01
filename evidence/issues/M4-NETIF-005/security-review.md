# M4-NETIF-005 Security Review (Tier S)

Reviewer: fresh-context Opus, 2026-12-01, code reading only (no build or run). PR #395, reviewed
at `7e4b5d4`, re-reviewed at `014db00`. Scope: `LinuxClientSettingsStore.swift`,
`LinuxNetworkInterfaceCatalog.swift`, `ClientConfiguration.swift`, `ClientReport.swift`,
`main.swift`, compared with the M4-021 trust store and KVMCore's `InterfacePreference`.

## Verdicts

- At `7e4b5d4`: APPROVE (no Critical, High or Medium).
- At `014db00`: APPROVE. F1 to F5 resolved; the new parser, `SIOCGIFADDR` and `if_inet6` handling
  have no finding above Info.
- At `b958ba0`: Info R2 fixed in `c6432d9` by the implementer; not re-reviewed.

## Confirmed correct (no finding)

- Read path: `openat` with `O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC` then `fstat` on the same fd (no
  TOCTOU); regular file, owner = euid; 4 KiB cap enforced on the fd; a FIFO cannot block and is
  refused; a link is refused.
- Directory rules equal to the trust store's; one level created at a time, mode 0700.
- Write path: `O_CREAT|O_EXCL|O_NOFOLLOW` 0600 temp, `fchmod`, `fsync`, `renameat`, directory
  `fsync`; stale temp cleanup under `LOCK_EX` with a prefix that does not overlap the trust
  store's.
- Root is refused before anything is read (owner rule and `sudo -E` directory-creation hazards).
- Interface names pass `InterfaceName.isValid` before any ioctl; stdout is shell-safe; status lines
  are fixed texts; no `AF_NETLINK`; nothing logged.

## Findings and dispositions

| # | Severity | Finding | Disposition | Fix |
| --- | --- | --- | --- | --- |
| F1 | Low | File mode rule (`0o022`) looser than the trust store's `0o7177` | Fixed: mask `0o7177`; 0644, 0640, 0604 and 04600 refused, tested. Host decision. | `a9edd6e` |
| F2 | Low | Strict can be stored, but `connect` does not enforce it | Fixed (fail closed): strict from the flag or the file exits 69 with a fixed line; a named fallback preference prints a "not applied" line. Interim until #385. | `a9edd6e` |
| F3 | Low | `settings show` prints `strict=false`, exit 0 for a refused or unreadable file; a GUI could persist the loosening | Fixed: `file=` field; contract for #387: prefill only when `file=ok\|missing`. | `a9edd6e` |
| F4 | Info | JSON `null` accepted as an absent field | Fixed: the hand-written parser rejects `null`, numbers, nesting, escapes, non-ASCII, trailing data. | `a9edd6e` |
| F5 | Info | CLI rejects `--`, which the ADR's zenity call uses | Fixed: `--` ends the options; a name after it is still validated. | `a9edd6e` |
| F6 | Info | No `fstatat` before open, unlike the trust store | No change: `O_NOFOLLOW|O_NONBLOCK` plus fd `fstat` is equivalent; a device node needs `CAP_MKNOD`. | none |
| F7 | Info | `flock` has no timeout | No change: same as the trust store; the same user can already kill the client. | none |
| F8 | Info | Duplicate keys: the value taken is unspecified | Fixed together with F4: duplicates make the file unreadable. | `a9edd6e` |
| R1 | Info (new) | An unknown `interfaceKind` is now accepted as no kind; old `ethernet` files lose their kind | Accepted: only a kind warning is lost; nothing was released. | none |
| R2 | Info (new) | Tentative and DAD-failed IPv6 addresses counted as addresses | Fixed: tentative (0x40) and DAD-failed (0x08) excluded, deprecated still counts; mutant killed. Hand-off to #385 recorded. | `c6432d9` |

## New hand-written parser (at `014db00`)

No recursion, no arithmetic that can overflow, every read bounds-checked, strict ASCII, whole input
must be consumed, duplicate and unknown keys rejected, worst case O(n) with n at most 4096. No
input found that traps or bypasses a check. `serialize` refuses a value it cannot store, so a
written file always reads back.

## Host decisions and hand-offs

- O1 mask `0o7177`; O2 strict fails closed until #385; O3 `file=` field; O4 `--` accepted. All done.
- #387 (GUI): prefill only when `file=ok` or `file=missing`; do not save back otherwise.
- #385: if address state is used for fallback, tentative and DAD-failed addresses are already
  excluded by the catalog; remove the strict refusal.
