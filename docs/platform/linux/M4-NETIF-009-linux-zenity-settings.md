# Linux MacKVM Client Settings

The Ubuntu 22.04 client artifact includes `mackvm-client-settings`, its desktop entry,
and a list of runtime dependencies. When the client and its user service are already
installed, run these commands from the extracted artifact:

```bash
sha256sum -c SHA256SUMS
sudo apt-get install zenity
sudo install -m 0755 mackvm-client-settings /usr/local/bin/mackvm-client-settings
install -Dm0644 mackvm-client-settings.desktop "$HOME/.local/share/applications/mackvm-client-settings.desktop"
```

Use **MacKVM Client Settings** from the applications menu while signed in as the user
who runs the client. The launcher calls the executable at `~/.local/bin/mackvm-client`.
See [Linux client and user service setup](M4-020-FOLLOWUP-001-linux-client-app.md) for
first-time client installation. Downloaded GitHub artifacts may need the executable
permissions set by the install commands.

## Selecting an interface

The first dialog shows the reported connection state and the usable physical interfaces:
Wi-Fi and wired Ethernet that are `up` or `noAddress`, plus the saved interface. Each row
shows the device name, a kind label, the state and a route hint ("default route" or "link
only (no router)"). **Show all interfaces…** reopens the list with every interface. See
[M4-NETIF-014](../../tooling/M4-NETIF-014-interface-picker-labels.md). Automatic uses
normal route selection. With a named interface, the
next dialog offers strict mode or automatic fallback. A stored choice that is currently
unavailable stays selected. The settings dialog warns about a kind change when both
the saved and current kinds are known. The Linux catalog recognizes `wifi`,
`wiredEthernet`, `loopback`, `other` and `virtual`, with states `up`, `noAddress`,
`down` and `unknown`.

The dialog saves via `settings set-interface [--strict] -- <name|auto>`. If the user
approves the restart, it asks systemd to restart the running client via
`systemctl --user try-restart mackvm-client.service`. An inactive unit stays inactive.
Declining the restart keeps the saved choice for the next start. Canceling either picker
leaves the settings and the running client as they were.

Only `file=ok` and `file=missing` can supply picker defaults. The dialog reports a refused
or unreadable file and exits. It checks that the settings snapshot is still current before
asking the client to save. The client owns settings file validation and persistence.

The status header accepts the fixed text from `mackvm-client status`. The user unit
must be active, and the status file's modification time must be at or after the unit's
process start time from systemd's D-Bus properties. The launcher checks the metadata
around the status read, and the
client reads and validates the file itself. Busy, stale, and unrecognized status shows
**Status unknown**. The launcher gets interface names only from `settings show`
and the catalog. Those names appear in the picker, and diagnostic messages use fixed
text without catalog values.

## Zenity compatibility

Ubuntu 22.04 provides Zenity 3.42.1. Its `--question`, `--info`, `--error` and
`--warning` dialogs accept `--no-markup`. The list dialog uses a fixed, allowlisted
header and validated row values. It does not take `--no-markup` in this version.
See the [Ubuntu package](https://launchpad.net/ubuntu/jammy/+source/zenity)
and the [Zenity 3.42.1 option definitions](https://raw.githubusercontent.com/GNOME/zenity/3.42.1/src/option.c).

## Verification and rollback

`make dist-linux` runs the focused settings tests and validates the desktop entry before
building the x86_64 artifact. Its checksums include the launcher, desktop entry and
dependency list. See [the reviewer checklist](../../../evidence/issues/M4-NETIF-009/manual.md)
for Ubuntu desktop acceptance.

To remove the settings UI, remove its menu entry and executable at the two install
locations above. This keeps the current client setting. To return to automatic routing,
select **Automatic** first or run `~/.local/bin/mackvm-client settings set-interface -- auto`
and restart the user service when ready.
