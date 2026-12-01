# M4-NETIF-003 Evidence Summary

## Scope

Issue #381, PR #394, Tier B. Base `fb014f0`; code reviewed at `8d35b7f` and `ff6c665`; final
code fix at `42a070d`. Files: `Packages/MacPlatform/Sources/MacPlatform/MacNetworkInterfaceCatalog.swift`,
its test file, `Apps/macOS/MacKVM/ServerConfiguration.swift`, `Apps/macOS/MacKVM/MacKVMApplication.swift`,
`docs/components/M4-NETIF-003-mac-interface-catalog.md`, and this directory. ADR:
`docs/adr/M4-NETIF-001-interface-selection.md`.

## What was implemented

`MacNetworkInterfaceCatalog` (MacPlatform) lists the Mac network interfaces and resolves a chosen
name to its `NWInterface`. The platform calls (`getifaddrs`, `NWPathMonitor`) sit behind
`MacNetworkInterfaceProbe`; the tests use a fake probe. `MacKVM interfaces [--json]` prints the
listing. Names are filtered by an injected rule; the app passes KVMCore `InterfaceName.isValid`.

Frozen `--json` schema v1: one line, sorted keys, for example
`{"interfaces":[{"kind":"wifi","name":"en0","state":"up"}],"schemaVersion":1}`. Each entry has only
`name`, `kind` and `state`; no address, index or flag field. Entries are sorted by the UTF-8 bytes of
the name.

State vocabulary:

- `kind`: `wifi | wiredEthernet | cellular | loopback | other | unknown`.
- `state`: `up | noAddress | down`. `down` unless both `IFF_UP` and `IFF_RUNNING` are set. `up` needs
  a non link-local IPv4 or IPv6 address. Link-local only (`fe80::/10`, `169.254.0.0/16`) is `noAddress`.

Exit codes: 0 listing; 64 usage error (any argument other than a single `--json`); 1 listing failed.
On failure, a fixed line with no detail goes to stderr only and stdout stays empty.

## Acceptance mapping

| Criterion | Evidence | Status |
| --- | --- | --- |
| Listing carries name, kind and state only, no address, index or flags | `jsonSchemaIsFixed`, `jsonCarriesOnlyNameKindAndStateAndNoAddress`; manual run: every entry has keys `kind/name/state` | Met |
| JSON is stable and schema-versioned | exact one-line string pinned in a test; `schemaVersion` 1 | Met |
| Names filtered by the ADR rule, in listing and lookup | `hostileNamesAreDropped`, `theNameRuleIsTheInjectedOne`, `lookupRejectsInvalidNamesEvenWhenThePathReportsThem`; app wiring `isValidName: { InterfaceName.isValid($0) }` | Met |
| `interface(named:)` resolves a name to the `NWInterface` the supervisor scopes to | path-monitor lookup tests with the fake probe | Met for Wi-Fi and loopback; wired Ethernet not verified (see Residual notes) |
| Failure is not an empty list; no error leaks a name, index, address or errno | `aFailedRunWritesOnlyTheFixedLineToStandardError`; failure exits 1 | Met |
| No hang if the path monitor never reports | 2 s deadline plus cancellation; timeout, cancel-during, cancel-before and late-update tests | Met |
| Usage errors exit 64 | manual run: `--bogus`, `--json --json` give 64 | Met (app target has no unit tests; checked by hand) |
| Tests written first | `red-build` failed with `cannot find 'MacNetworkInterfaceCatalog' in scope` | Met |

## Implementer ADR resolutions

1. Name rule injected, not imported: MacPlatform depends only on KVMContracts and its tests live in a
   standalone package that cannot see KVMCore. The rule exists once in production code; tests use the
   ADR rule as a fixture.
2. State instead of IPv4/IPv6 fields, because the ADR allows only name, kind and state.
3. Kind `unknown` when neither the path monitor nor `IFF_LOOPBACK` identifies the interface
   (Wi-Fi and wired are both `IFT_ETHER` in `getifaddrs`).
4. Byte-order sort (`en10` before `en2`): deterministic and locale-free.
5. One `NWPathMonitor(requiredInterfaceType:)` per type, because an unconstrained monitor omits `lo0`.

## Host decisions

- F1: the failure line goes to stderr only.
- O1: link-local-only is `noAddress`. IPv6 `fe80::/10` first; IPv4 `169.254.0.0/16` added at the host's request.
- O2: the launcher never persists `unknown` and gives no kind warning if either side is `unknown`. Binds M4-NETIF-008.
- O3: wired-Ethernet lookup is deferred to #382, to be verified with a real adapter.
- F4: 2 s timeout plus cancellation.
- F2: doc note only (the wiring is checked by review).
- N2: no action.

## Review history

- `8d35b7f`: fresh-context review, approve after F1. Findings F1 to F6 and owner items O1 to O3.
- `ff6c665`: re-review, APPROVE. F1, F3/O1, F4, F5 fixed with tests; F2, O2, O3 handled as decided.
  N1 (Low, stale comment) and N2 (Info).
- Closing commit: N1 fixed (comment only). Per-finding table in `independent-review.md`.

## Verification

All numbers from `commands.json`. Final code at `42a070d` (round 3); `ff6c665` and this commit add
evidence or a comment only.

| Gate | Result | Commit |
| --- | --- | --- |
| RED build | exit 1, `cannot find 'MacNetworkInterfaceCatalog' in scope` | `fb014f0` + tests |
| MacPlatform tests (r3) | `✔ Test run with 362 tests in 9 suites passed` | `42a070d` |
| Catalog filter (r3) | `✔ Test run with 32 tests in 0 suites passed` | `42a070d` |
| Root `swift test` (r3) | `✔ Test run with 389 tests in 33 suites passed` | `42a070d` |
| `make verify` (r3) | 24 `[PASSED]` gates, 0 `[FAILED]` | `42a070d` |
| Mutation, IPv4 prefix check (r3) | `✘ Test run with 32 tests in 0 suites failed with 2 issues` (killed) | `42a070d` |
| Mutation, count IPv6 link-local as address (r2) | `✘ Test run with 29 tests in 0 suites failed with 1 issue` (killed) | `9501891` |
| `make docs-check`, architecture-check | `docs check OK`, `architecture check OK` | `91e719a` tree |
| `validate_package.py` | `PACKAGE OK: 228 issues, 5 milestones, 17 epics` | `91e719a` tree |
| `xcodebuild` scheme MacKVM | `** BUILD SUCCEEDED **`, 0 warning lines | `91e719a` tree |
| Linux arm64 `make verify-linux` (r1) | root 579, KVMContracts 118, BarrierCompatibility 374, X11 161; `verify-linux OK` | `91e719a` |
| Manual run (r2) | schemaVersion 1, 24 entries (equals `ifconfig -l`), stderr 0 bytes | `9501891` |

Comment fix (N1), run in the closing session: `swift build` succeeded; the catalog filter gave
`✔ Test run with 32 tests in 0 suites passed`; `make verify` exited 0 with all gates `[PASSED]`
(including `swift-package-test:MacPlatform`). These closing runs are not recorded in `commands.json`.

Linux reports are from round 1 because later rounds touch macOS-only files. The macOS reports are from round 3.

## Residual notes

- Wired-Ethernet lookup is unverified on hardware: the test Mac had no wired link and the
  `wiredEthernet` monitor returned an empty list. Deferred to #382 with a real adapter.
- `utun*` interfaces are not offered by the path monitor, so they list as `unknown` and resolve to `nil`.
- The Linux catalog (PR #395) aligns the kind vocabulary with this one.
- `interface(named:)` is a snapshot; M4-NETIF-004 owns the long-lived monitor.
- `ServerConfiguration` parsing has no unit test (the app target has no test target).
- CI result: see PR checks.
