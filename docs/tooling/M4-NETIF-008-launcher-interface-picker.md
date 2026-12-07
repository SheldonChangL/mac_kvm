# Mac Launcher network interface setting

The launcher reads schema version 1 from `MacKVM interfaces --json` after a successful exit.
The picker shows Automatic and, by default, the usable physical interfaces with a friendly
label and a route hint; a toggle shows every interface
([M4-NETIF-014](M4-NETIF-014-interface-picker-labels.md)).
A saved choice stays selected if it drops out of the catalog. A catalog error is shown
without changing the saved choice. Names must follow the same 1–15 byte rule used by
`MacKVM serve`.

The launcher saves the selected name in `interface`, along with `allowInterfaceFallback`
and the interface kind when known. Old files default to Automatic. A file that uses the
earlier local preview key `interfaceName` is read and written back with the canonical key.
An invalid saved name blocks server start. An unreadable saved file remains in place until
the operator explicitly imports or applies a replacement.

Fallback to all interfaces is off by default. Selecting an interface passes a single
`--interface=<name>` argument. Enabling the option also passes
`--allow-interface-fallback`. The layer that supervises the listener decides whether to
fall back. The launcher omits the saved kind when the catalog reports `unknown` for a
new choice and shows a kind-change warning only when both kinds are known.

While sharing, changing the configuration offers **Restart to apply**. The ongoing
process keeps its launch configuration until an explicit restart. If the server reports
that the live session is still on another interface after restoring the listener, the
launcher offers **Disconnect and return to the chosen interface**. This stops the
process and restarts it with the same launch configuration after a clean exit.

The launcher recognizes the server's fixed interface status lines and retains the most
recent recognized state through ordinary log output. It shows warning states in the
window and menu bar. A non-zero exit or signal is shown as a sharing failure. A failed
process is not restarted automatically. The launcher does not include its argument list
in the log.

## Verification

See [the verification record](../../evidence/issues/M4-NETIF-008/manual.md) for
automated results and the independent Mac checklist.

## Rollback

Revert the PR and rebuild the Launcher. Review the existing configuration before starting
the previous version because that version does not use the named-interface preference.
The Mac wired interface without a default route is tracked separately in
[#399](https://github.com/SheldonChangL/mac_kvm/issues/399).
