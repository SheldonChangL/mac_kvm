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
| `getifaddrs` fails | "could not list the network interfaces" on stderr, exit 1. Never an empty list. |

The command needs no permission, identity or Keychain access, and it does not listen.

## JSON schema (version 1)

```json
{"interfaces":[{"kind":"wifi","name":"en0","state":"up"}],"schemaVersion":1}
```

- Keys are sorted (`JSONEncoder` `.sortedKeys`); the document is one line followed by a
  newline.
- `interfaces` is ordered by the UTF-8 bytes of `name` (so `en10` sorts before `en2`),
  whatever order the system reports.
- Each entry has exactly `name`, `kind` and `state`, all strings. There is no address,
  interface index, MAC address or flag field, and the probe never reads an address.
- `kind`: `wifi`, `wiredEthernet`, `cellular`, `loopback`, `other`, `unknown`.
- `state`: `up`, `noAddress`, `down`.
- `schemaVersion` changes only with an incompatible change; a consumer rejects a version
  it does not know.

## Rules

| Item | Rule |
| --- | --- |
| Listing | `getifaddrs`. A name appears once, however many address families it has. |
| Name filter | The injected rule; the app passes KVMCore's `InterfaceName.isValid` (M4-NETIF-002), so `-x`, `auto`, a 16-byte name and every other invalid name is dropped from the output and never resolved. |
| State | `down` unless the flags include both `IFF_UP` and `IFF_RUNNING`; otherwise `up` with at least one IPv4 or IPv6 address, else `noAddress`. |
| Kind | The `NWInterface.type` the path monitor reports for the name; else `loopback` when the flags include `IFF_LOOPBACK`; else `unknown`. |
| Lookup | `interface(named:)` returns the `NWInterface` the path monitor offers under the name now, or `nil` when the name is invalid, missing, down or has no usable path. Each call reads the current path; nothing is cached. |
| Path monitor | One `NWPathMonitor(requiredInterfaceType:)` per type (Wi-Fi, wired, cellular, loopback, other), each cancelled after its first update. A monitor without a required type reports only the primary path's interfaces. |

## Privacy

Names appear only in the command's stdout, as the ADR allows for catalog output. The
failure line carries no name, index, address or errno, and the catalog itself never logs.

## Wiring for M4-NETIF-004 and M4-NETIF-008

- M4-NETIF-004 builds the catalog with `InterfaceName.isValid` and uses
  `interface(named:)` for the first resolution. The live absent/available evidence for the
  policy comes from its own long-lived path monitor, not from this snapshot.
- M4-NETIF-008 parses `--json`, checks `schemaVersion`, and stores `kind` as
  `interfaceKind`. `unknown` means the kind could not be read now (the interface is down or
  has no usable path), not that the interface changed; the launcher should not raise a
  kind warning on `unknown` alone.

## Tests

`MacNetworkInterfaceCatalogTests` (19 tests, fake probe) cover byte-order sorting
independent of probe order, kind and state derivation including down, not running,
no-address and IPv6-only interfaces, the exact JSON string, the key set of every entry,
the frozen kind and state spellings, the text layout, an empty catalog, hostile names
(`-x`, `auto`, 16 bytes, `.`, `..`, whitespace, control and non-ASCII bytes, `--json`)
with the 15-byte boundary kept, the injected rule, a failed listing that throws instead of
returning an empty list, repeated listings, and lookup of present, missing, down and
invalid names. One test reads the real `getifaddrs` and checks only that `lo0` is there.

## Known limitations

- `unknown` kinds: Wi-Fi and wired Ethernet are both `IFT_ETHER` in `getifaddrs`, so a
  down interface's kind is not known until the path monitor offers it again.
- The path monitor does not offer tunnel interfaces such as `utun*` here, so they list as
  `unknown` and resolve to `nil`.
- The tests use the ADR rule written out as a fixture, because `MacPlatform` does not
  depend on `KVMCore`; the app passes the real rule.

## Rollback

Revert the five M4-NETIF-003 files and `evidence/issues/M4-NETIF-003/`.
