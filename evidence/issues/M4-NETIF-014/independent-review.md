# M4-NETIF-014 Independent Review (Tier A)

Reviewer: fresh-context reviewer. PR #411 (issue #408), reviewed at `947af63`. No Barrier or
Deskflow source was opened.

## Verdict

At `947af63`: APPROVE, no blocker. Tier A. A separate security review is not needed: the change
is UI filtering and labels plus two read-only system queries (a key-presence check in the
SystemConfiguration dynamic store, and `/proc` route tables). No TLS, trust, binding or privilege
code changed.

## What the reviewer ran

In a separate worktree, since removed:

- Zenity suite: 21 tests passed.
- Launcher catalog checks: passed.
- `swift test` for MacPlatform: 422 tests passed.

## Checked by reading

- **Linux route parsing.** IPv4 uses fields 0/1/3/7 and IPv6 uses 0/1/8/9. `RTF_UP` is 0x1 and
  `RTF_REJECT` is 0x200. When both tables are unreadable the result is `unknown`. The gateway
  column is never read.
- **Zenity.** Rows are passed after `--`. Names are validated, and route and state values come from
  an allowlist. The `:all` sentinel can never be saved: `valid_name` and `has_choice` reject it.
  The 3-column fallback runs only on exit 64.
- **Mac `displayName`.** The catalog and the Launcher validate it the same way. An invalid name
  rejects the whole document. It is rendered with `Text(verbatim:)`.
- **Saved interface.** Neither picker ever hides the saved interface.
- **Kind fallback.** The fallback to the SystemConfiguration hardware type affects only catalog
  output. `interface(named:)` and the ADR's absence rules still rely on the path monitor and the
  kernel, so server binding and strictness are unchanged.
- **Schema compatibility.** The new fields are optional, and both old and new documents decode in
  tests.
- **CI gates.** The gate count is 26 in the cigates test, `M1-008-cigates.md` and the PR.
- **Privacy.** The evidence has no IP addresses, MAC addresses, user paths, host names or SSIDs.

## Findings and dispositions

| # | Severity | Finding | Disposition |
| --- | --- | --- | --- |
| F1 | Low | The Launcher route hint checked only `state != .down`. An unplugged port (`linkActive == false`), or `linkActive == nil` with `noAddress`, was labelled "link only (no router)". | Fixed in `0a0e00c`. A route hint is shown only with a link. RED: 3 of 33 checks failed. GREEN: 33 of 33 passed. |
| F2 | Low | The IPv4 default-route reader did not exclude `lo`, although the docs say it does. | Fixed in `0a0e00c` with an `ipv4Loopback` test. RED: 1 of 5 failed. GREEN on native arm64. |
| F3 | Nit | `green-1-macplatform.txt` showed a filtered run of 40 tests with no filter recorded. | Replaced in `0a0e00c` by the full unfiltered run, 422 tests in 12 suites. The command is in the file header. |

## Fix round

The host reran the Zenity suite (21 tests, OK) and the Launcher catalog test (OK) at `0a0e00c`.
