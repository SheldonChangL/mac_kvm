# M4-NETIF-005 Independent Review (Tier C)

Reviewer: fresh-context Opus, 2026-12-01. PR #395, reviewed at `7e4b5d4`, re-reviewed at
`014db00` (delta `7e4b5d4..014db00`: fix `a9edd6e` plus evidence). Spec: the ADR, the issue, and
PR #394's Mac catalog for comparison. Security was out of scope. No Barrier or Deskflow source was
opened.

## Verdicts

- At `7e4b5d4`: REQUEST CHANGES (small). Contract met, but a non-root test failed (M2) and the
  owner had to decide M1 and M3.
- At `014db00`: APPROVE (Tier C). One new Low finding (N1).
- At `b958ba0`: N1 fixed in `c6432d9` by the implementer; the reviewer did not re-review it.

## Findings and dispositions

| # | Severity | Finding | Disposition | Fix |
| --- | --- | --- | --- | --- |
| M1 | Medium | `connect` accepts strict but connects automatically | Fixed: a strict preference (flag or file) exits 69 with a fixed line before any X11 or network work; a named non-strict one prints a "not applied" line. Interim until #385. | `a9edd6e` |
| M2 | Medium | The root-only test fails when run as non-root | Fixed: `.enabled(if: geteuid() == 0)`. As uid 1500: 46 passed, 1 skipped (later 47 and 1). | `a9edd6e` |
| M3 | Medium | A closed kind vocabulary turns renames into lost preferences | Fixed: `ethernet` renamed `wiredEthernet`; an unknown kind reads as no kind; shared and Linux-only values documented. | `a9edd6e` |
| L1 | Low | `virtual` and `phy80211` rules untested (mutants survived) | Fixed: fake links into `devices/virtual/net` and a `phy80211` entry; both mutants killed. | `a9edd6e` |
| L2 | Low | `settings show` reports a bad file only on stderr | Fixed: `file=ok\|missing\|refused\|unreadable` on stdout. | `a9edd6e` |
| L3 | Low | Exit codes inconsistent with the repo | Fixed: write failure 78, catalog failure 1; `ClientExitCode` comments updated. | `a9edd6e` |
| L4 | Low | The parser accepts duplicate keys and `null` | Fixed: a strict hand-written parser rejects both. | `a9edd6e` |
| L5 | Info | The resolution is not handed to the runtime | Deferred to #385, as decided; recorded in the doc and in `summary.md`. | none |
| Nits | Info | `kind(forListed:)` used only by tests; Scope says `getifaddrs` | No change; sysfs ratified. | none |
| N1 | Low (new) | `noAddress` counted IPv4 `169.254/16` as an address, unlike the Mac | Fixed: link-local IPv4 and IPv6 are not addresses; `169.253` and `169.255` boundaries tested; the mutant that counts 169.254 is killed. | `c6432d9` |

## Host decisions

1. M1: fail closed (strict exits 69 until #385). Done.
2. Kind rename to `wiredEthernet`; an unknown kind means no kind. Done.
3. Exit codes: write failure 78, catalog failure 1. Done.
4. `file=` line on stdout. Done.
5. sysfs ratified over the issue Scope's `getifaddrs`. No change needed.
6. TSV is the stable contract; no `--json`. Done.

## What the reviewer ran

Native arm64 `swift:6.2.3-jammy`, no `--cap-add`.

- At `7e4b5d4`: full suite as root, 619 tests in 62 suites passed; the new suites as uid 1500, 39
  of 40 passed with 1 failure (M2); six mutants, of which `virtual` and `phy80211` survived.
- At `014db00`: full suite as root, 625 tests in 62 suites passed; the new suites as uid 1500, 46
  passed and 1 skipped; three mutants (`virtual`, `phy80211`, strict guard without the return), all
  killed; CLI smoke as uid 1500 (`file=ok`, strict file exits 69, an 0755 directory exits 78).
- CI at `7e4b5d4`: all three jobs passed.

## Scope and evidence

Only the Exact Files and `evidence/issues/M4-NETIF-005/` changed. No home path, user name, host
name or address was found in the diff or the evidence.
