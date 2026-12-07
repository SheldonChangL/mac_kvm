# M4-NETIF-003 Mac Interface Catalog

## Outcome

`MacPlatform` now has `MacNetworkInterfaceCatalog`, which lists the Mac's network
interfaces for `MacKVM interfaces [--json]` and resolves a chosen name to the
`NWInterface` that the listener supervisor (M4-NETIF-004) scopes to, as
[`M4-NETIF-001`](../adr/M4-NETIF-001-interface-selection.md) defines. The platform calls
sit behind `MacNetworkInterfaceProbe`; `MacSystemNetworkInterfaceProbe` is the production
probe and the tests use a fake one. Declarations are `package`.

## Command

| Invocation | Result |
| --- | --- |
| `MacKVM interfaces` | One line per interface: name, kind and state in aligned columns. Exit 0. |
| `MacKVM interfaces --json` | One JSON document on one line. Exit 0. |
| Any other argument after `interfaces` | Usage text, exit 64. |
| `getifaddrs` fails | Exactly `could not list the network interfaces` and a newline on stderr, nothing on stdout, exit 1. Never an empty list. |

Stdout carries only the listing, and only on exit 0. A consumer checks the exit status
first and parses stdout only when it is 0. `MacNetworkInterfaceCatalogOutput.run` owns this
split and is tested with a fake probe; the app only connects it to the file handles.

The command needs no permission, identity or Keychain access, and it does not listen.

## JSON schema (version 1)

```json
{"interfaces":[{"kind":"wifi","name":"en0","state":"up"}],"schemaVersion":1}
```

- Keys are sorted (`JSONEncoder` `.sortedKeys`); the document is one line followed by a
  newline.
- `interfaces` is ordered by the UTF-8 bytes of `name` (so `en10` sorts before `en2`),
  whatever order the system reports.
- Each entry has `name`, `kind` and `state`, all strings. Since M4-NETIF-014 an entry may
  also carry `displayName` (string), `defaultRoute` and `linkActive` (booleans); each is
  left out when the system does not report it, so the schema stays at version 1. See
  [M4-NETIF-014](../tooling/M4-NETIF-014-interface-picker-labels.md). There is no address,
  interface index, MAC address or flag field, and the probe never reads an address.
- `kind`: `wifi`, `wiredEthernet`, `cellular`, `loopback`, `other`, `unknown`.
- `state` (frozen vocabulary; the address is never output, only these facts about it):

| `state` | Exactly when |
| --- | --- |
| `down` | The flags do not include both `IFF_UP` and `IFF_RUNNING`. |
| `up` | `IFF_UP` and `IFF_RUNNING`, and at least one IPv4 address outside `169.254.0.0/16` (`169.253.x.x` and `169.255.x.x` count) or at least one IPv6 address outside `fe80::/10` (global, ULA `fc00::/7`, site-local `fec0::/10` and `::1` all count). |
| `noAddress` | `IFF_UP` and `IFF_RUNNING`, and neither of the above: no IP address at all, or only link-local addresses in either family (`169.254.0.0/16`, `fe80::/10`), as on `utun*`, `awdl0`, `llw0` or a Wi-Fi interface whose DHCP failed. |
- `schemaVersion` changes only with an incompatible change; a consumer rejects a version
  it does not know.

## Rules

| Item | Rule |
| --- | --- |
| Listing | `getifaddrs`. A name appears once, however many address families it has. |
| Name filter | The injected rule; the app passes KVMCore's `InterfaceName.isValid` (M4-NETIF-002), so `-x`, `auto`, a 16-byte name and every other invalid name is dropped from the output and never resolved. |
| State | As the `state` table above (owner decision O1: link-local addresses alone, IPv4 or IPv6, are `noAddress`). The probe reads only the first two bytes of an address to tell `169.254.0.0/16` or `fe80::/10`; no address is kept or output. |
| Kind | The `NWInterface.type` the path monitor reports for the name; else `loopback` when the flags include `IFF_LOOPBACK`; else (M4-NETIF-014) the SystemConfiguration hardware type (`IEEE80211` → `wifi`, `Ethernet` → `wiredEthernet`, `WWAN` → `cellular`, any other → `other`); else `unknown`. |
| Lookup | `interface(named:)` returns the `NWInterface` the path monitor offers under the name now, or `nil` when the name is invalid, missing, down or has no usable path. Each call reads the current path; nothing is cached. |
| Path monitor | One `NWPathMonitor(requiredInterfaceType:)` per type (Wi-Fi, wired, cellular, loopback, other), each cancelled after its first update. The monitors overlap (the `.other` monitor also reports the Wi-Fi interface); the kind is the reported `NWInterface.type`, not the monitor's type. A monitor without a required type reports only the primary path's interfaces. |
| Path deadline | Each monitor gets 2 seconds for its first update. After the deadline, or when the task is cancelled, the monitor is cancelled and counts as no report: its interfaces list as `unknown` and do not resolve. A later update is ignored. |

## Privacy

Names appear only in the command's stdout, as the ADR allows for catalog output. The
failure line carries no name, index, address or errno, and the catalog itself never logs.

## Wiring for M4-NETIF-004 and M4-NETIF-008

- M4-NETIF-004 builds the catalog with `InterfaceName.isValid` and uses
  `interface(named:)` for the first resolution. The live absent/available evidence for the
  policy comes from its own long-lived path monitor, not from this snapshot.
- M4-NETIF-008 parses `--json` only after exit 0 and checks `schemaVersion`. Owner
  decision O2 fixes the launcher's kind rules:
  - It never persists `unknown` as `interfaceKind`. When the chosen interface's current kind
    is `unknown`, it leaves `interfaceKind` absent (absent means no kind warning) or keeps
    the kind already stored for that name.
  - It does not warn about a kind change when either the stored or the current kind is
    `unknown`. `unknown` means the kind cannot be read now (the interface is down or has no
    usable path), not that the interface changed.
- The app must build the catalog with KVMCore's `InterfaceName.isValid`
  (`MacKVMApplication.swift`). The app target has no test target, so that one line is
  checked by review only; the tests' fixture rule was cross-checked against
  `InterfaceName.isValid` on edge inputs in the PR #394 review (review F2).

## Tests

`MacNetworkInterfaceCatalogTests` (32 tests, fake probe and fake monitor) cover byte-order sorting
independent of probe order, kind and state derivation including down, not running,
no-address and IPv6-only interfaces, the exact JSON string, the key set of every entry,
the frozen kind and state spellings, the text layout, an empty catalog, hostile names
(`-x`, `auto`, 16 bytes, `.`, `..`, whitespace, control and non-ASCII bytes, `--json`)
with the 15-byte boundary kept, the injected rule, a failed listing that throws instead of
returning an empty list, repeated listings, and lookup of present, missing, down and
invalid names. They also cover link-local-only interfaces (`noAddress`), link-local plus an
IPv4, ULA or global address (`up`), IPv4 link-local only (`noAddress`) and IPv4 link-local plus a routable address (`up`), the `fe80::/10` and `169.254.0.0/16` classifiers at both edges, the command's
stdout/stderr split and exit status on success and failure, and the first-update wait: the
first value wins and stops the monitor once, a silent monitor times out, cancellation
during and before the wait, and a late update after the deadline. One test reads the real `getifaddrs` and checks only that `lo0` is there.

## Known limitations

- `unknown` kinds: Wi-Fi and wired Ethernet are both `IFT_ETHER` in `getifaddrs`, so a
  down interface's kind is not known until the path monitor offers it again.
- The path monitor does not offer tunnel interfaces such as `utun*` here, so they list as
  `unknown` and resolve to `nil`.
- The tests use the ADR rule written out as a fixture, because `MacPlatform` does not
  depend on `KVMCore`; the app passes the real rule.
- Wired Ethernet lookup is unverified: the test Mac has no wired link, and its
  `wiredEthernet` monitor reports nothing. M4-NETIF-004 (#382) verifies it with a real
  adapter (owner decision O3), as the ADR risk table already assigns.

## Rollback

Revert the five M4-NETIF-003 files and `evidence/issues/M4-NETIF-003/`.
