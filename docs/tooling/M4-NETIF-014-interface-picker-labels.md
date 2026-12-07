# M4-NETIF-014 Interface picker: usable interfaces first, with labels

Issue #408. The Mac Launcher picker (M4-NETIF-008) and the Linux Zenity dialog
(M4-NETIF-009) listed every interface the system reports. With the company network and a
direct cable to the Linux PC both connected, the owner could not tell them apart. This change
does not alter server or client connection behaviour.

## Decisions

1. **Default list.** Both pickers show, by default, interfaces whose kind is `wifi` or
   `wiredEthernet` and whose state is `up` or `noAddress`, plus the saved interface even when
   it is outside that set. On the Mac an interface whose media status is reported inactive
   (`linkActive: false`) is also left out. Everything else (virtual, tunnel, bridge,
   AWDL/LLW, `utun`, loopback, down and unknown) is listed only under "Show all".
2. **Why media status on the Mac.** macOS keeps `IFF_RUNNING` set on Ethernet ports
   without a cable (Thunderbolt ports, internal adapters), so the flags alone list them as
   `noAddress`. `SIOCGIFMEDIA` (`IFM_ACTIVE`) tells a connected cable from an empty port.
   On Linux `IFF_RUNNING` follows the carrier, so an unplugged port is already `down`.
3. **Mac kind.** The path monitor offers only interfaces that have a usable path, so a
   direct cable without a router listed as `unknown` (see #399). The catalog now falls back
   to the SystemConfiguration hardware type (`SCNetworkInterfaceCopyAll`,
   `SCNetworkInterfaceGetInterfaceType`): `IEEE80211` is `wifi`, `Ethernet` is
   `wiredEthernet`, `WWAN` is `cellular`, any other type is `other`. The path monitor's kind
   and the loopback flag still come first.
4. **Mac label.** The hardware port name from `SCNetworkInterfaceGetLocalizedDisplayName`
   ("Wi-Fi", "USB 10/100/1000 LAN") followed by the BSD name, the state and the route hint,
   for example `Wi-Fi（en0） · 可用 · 預設路由`. The hardware port name is used, not the
   network service name, because users can rename services. A display name must be 1 to 64
   characters with no leading or trailing space and no control, format (bidirectional or
   zero-width), line separator, private-use or unassigned characters. The catalog leaves
   out a name that fails the rule. The Launcher rejects the whole document if one appears,
   as it already does for invalid interface names. SwiftUI shows the label with
   `Text(verbatim:)`, so it is never parsed as Markdown.
5. **Linux label.** The device name with a fixed kind label (`Wi-Fi`, `Wired Ethernet`,
   `Virtual`, `Loopback`, `Other`), the state and the route hint, in separate columns.
   Nothing from the catalog is shown except a validated name and allowlisted values.
6. **Route hint.** "default route" or "link only (no router)", shown only while the interface
   is `up` or `noAddress`. The Launcher also leaves it out when there is no link: media
   reported inactive, or media status unknown and no address.
   - Mac: a service in the SystemConfiguration dynamic store
     (`State:/Network/Service/*/IPv4` or `IPv6`) for that interface has a `Router` key. The
     router value is never read.
   - Linux: an IPv4 route in `/proc/net/route` with destination and mask 0, or an IPv6
     route in `/proc/net/ipv6_route` with destination `::/0`, that is up (`RTF_UP`) and not
     a reject route, and not on `lo`. Gateway and next-hop columns are never parsed. No
     `AF_NETLINK` is needed, so the ADR's decision 9 holds. If neither table can be read,
     the hint is `unknown` and the dialog shows `—`.
7. **Privacy.** No address, gateway, host name or SSID is read into output, logged or
   stored. The hardware port names are fixed system strings.
8. **Mac schema.** `MacKVM interfaces --json` stays at `schemaVersion` 1. `displayName`,
   `defaultRoute` and `linkActive` are optional and are left out when unknown. A version 1
   reader that ignores unknown keys, including the M4-NETIF-008 Launcher, keeps working. The
   new Launcher accepts documents with or without the fields. It still rejects any other
   version, duplicate or invalid names, wrong field types, and unsafe display names. The
   text form of `MacKVM interfaces` is unchanged.
9. **Linux CLI.** `mackvm-client interfaces` keeps its three-column contract.
   `mackvm-client interfaces --details` adds a fourth column, `default`, `none` or `unknown`.
   The settings script asks for `--details` first. Only when the client rejects the flag as
   a usage error (exit 64, an older client) does it fall back to three columns, with no
   route hint. Any other failure is reported as before, not masked. In each mode a row must
   have exactly the expected number of fields and allowlisted values, or it is dropped.
10. **Show all.** The Launcher has a toggle, "顯示所有介面（另有 N 個）", which appears
    only when something is hidden. The Zenity list ends with a **Show all interfaces…**
    row whose hidden value is `:all`. That value can never be an interface name, because
    names start with a letter or digit. Choosing it reopens the list with every interface.
    `:all` is never passed to `settings set-interface`.
11. **Saved preference.** The settings formats are unchanged. The saved name is always in
    the default list. A saved name that is missing from the catalog is still shown as
    before.

## Out of scope

- #399: a strict server bound to a manually addressed interface without a router waits,
  because the path monitor does not offer that interface. This change only labels it. It
  does not change listener scoping.
- Server and client connection behaviour, the settings files and the status lines.

## Result on the implementer's Mac

`MacKVM interfaces --json` was run from a debug build with Wi-Fi and a USB Ethernet direct
cable connected. It returned 24 rows. Before this change, the Launcher listed all 24. The
new Launcher filter (`InterfacePicker.visible`, run on that output) lists 2 by default
and 24 with "Show all". Only the counts are recorded.

## Verification

- MacPlatform: `MacNetworkInterfaceLabelTests` (fake probe: labels, kind precedence,
  display name rule, JSON compatibility, SystemConfiguration type mapping, router presence).
- Launcher: `Tools/MacKVMLauncher/tests/test_launcher_interface_catalog.py` builds
  `Sources/InterfaceCatalog.swift` with `tests/InterfaceCatalogChecks.swift` and runs the
  checks (decoding both schema shapes, strict rejection, filter, labels).
- Linux: `LinuxDefaultRoutesTests` (LinuxPlatform) and the `interfaces --details` test in
  `Tests/Integration/LinuxClientRuntimeTests.swift`.
- Zenity: `InterfaceFilterTests` in `Tools/LinuxClientSettings/tests`.
- Test output (RED and GREEN) is under `evidence/issues/M4-NETIF-014/tests/`; the Mac row
  counts are in
  [mac-row-counts.txt](../../evidence/issues/M4-NETIF-014/mac-row-counts.txt).
- Still needs the owner: the actual Launcher window on the Mac (default list, labels, the
  "顯示所有介面" toggle) and the Zenity dialog on the Ubuntu desktop (Route column,
  **Show all interfaces…** and the second list). The tests drive a stub, not a real window.

## Rollback

Revert the PR. Older Launchers and settings scripts keep working with the new binaries,
and the new ones keep working with older binaries.
