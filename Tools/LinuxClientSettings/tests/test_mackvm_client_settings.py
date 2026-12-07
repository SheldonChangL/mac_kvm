"""Exercise the settings frontend against the documented CLI contracts."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "Apps/Linux/settings/mackvm-client-settings"
STATUS = "connection: connected\ninterface: connecting through the chosen interface"
AUTOMATIC = "interface=\nkind=\nstrict=false\nfile=missing"
SAVED = "interface=en0\nkind=wifi\nstrict=true\nfile=ok"
CATALOG = "en0\twifi\tup\nen1\twiredEthernet\tnoAddress\nvnet0\tvirtual\tunknown"
START_SECONDS = 1736121600
START = f"t {START_SECONDS}123456"
HOSTILE = [
    "$(id)", "`id`", ";", "bad\n--new-line", "<b>x</b>", "--strict", "--version",
    "auto", "abcdefghijklmnop", "", "\u00e9n0",
]

STUB = """#!/usr/bin/env python3
import json, os, sys
from datetime import datetime, timezone
from pathlib import Path

fixture = Path(os.environ["MACKVM_TEST_FIXTURE"])
data = json.loads((fixture / "responses.json").read_text())
command = Path(sys.argv[0]).name
args = sys.argv[1:]
log = fixture / "calls.jsonl"
prior = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
with log.open("a") as handle:
    handle.write(json.dumps([command, *args]) + "\\n")

if command == "mackvm-client":
    if args == ["interfaces"]:
        sys.stdout.buffer.write(bytes.fromhex(data["catalog"]))
        sys.exit(data["catalog_exit"])
    if args == ["interfaces", "--details"]:
        # A client older than M4-NETIF-014 rejects the flag as a usage error.
        if data["details"] is None:
            print("usage: mackvm-client ...", file=sys.stderr)
            sys.exit(64)
        sys.stdout.buffer.write(bytes.fromhex(data["details"]))
        sys.exit(data["details_exit"])
    if args == ["settings", "show"]:
        reads = sum(call == [command, *args] for call in prior)
        print(data["next_settings"] if reads and data["next_settings"] is not None else data["settings"])
        sys.exit(data["settings_exit"])
    if args == ["status"]:
        print(data["status"])
        sys.exit(data["status_exit"])
    if args[:2] == ["settings", "set-interface"]:
        sys.exit(data["save_exit"])
elif command == "systemctl":
    if args == ["--user", "is-active", "--quiet", "mackvm-client.service"]:
        sys.exit(data["unit_exit"] if data["active"] == "active" else 3)
    if args == ["--user", "try-restart", "mackvm-client.service"]:
        sys.exit(data["restart_exit"])
elif command == "busctl":
    if args == [
        "--user", "get-property", "org.freedesktop.systemd1",
        "/org/freedesktop/systemd1/unit/mackvm_2dclient_2eservice",
        "org.freedesktop.systemd1.Service", "ExecMainStartTimestamp",
    ]:
        print(data["start"])
        sys.exit(data["bus_exit"])
elif command == "stat":
    if args[:3] == ["-c", "%i|%Y|%y", "--"] and len(args) == 4:
        file = os.lstat(args[3])
        seconds, nanoseconds = divmod(file.st_mtime_ns, 10**9)
        wall = datetime.fromtimestamp(seconds, timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
        print(f"{file.st_ino}|{seconds}|{wall}.{nanoseconds:09d} +0000")
        sys.exit(0)
elif command == "zenity":
    if "--list" in args:
        mode = "interface" if "--column=Interface" in args else "strict"
        reply = data[mode + "_reply"]
        if mode == "interface" and data["interface_replies"] is not None:
            shown = sum(call[0] == "zenity" and "--column=Interface" in call for call in prior)
            reply = data["interface_replies"][shown]
        sys.stdout.buffer.write(bytes.fromhex(reply))
        sys.exit(data[mode + "_exit"])
    if "--question" in args:
        sys.exit(data["confirm_exit"])
    if "--error" in args or "--info" in args or "--warning" in args:
        sys.exit(0)
sys.exit(99)
"""


class DialogHarness(unittest.TestCase):
    """Runs the settings script against stub commands; holds no tests."""

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.fixture = Path(temp.name)
        self.bin = self.fixture / "bin"
        self.home = self.fixture / "home with space"
        self.runtime = self.fixture / "runtime"
        self.bin.mkdir()
        (self.home / ".local/bin").mkdir(parents=True)
        stubs = [
            self.bin / "zenity", self.bin / "systemctl", self.bin / "busctl",
            self.home / ".local/bin/mackvm-client",
        ]
        # The macOS repository gate uses BSD stat. Linux tests exercise GNU stat directly.
        if sys.platform == "darwin":
            stubs.append(self.bin / "stat")
        for path in stubs:
            path.write_text(STUB, encoding="utf-8")
            path.chmod(0o755)
        self.status_path = self.runtime / "mackvm-client/status"
        self.status_path.parent.mkdir(parents=True)
        self.status_path.write_text("The frontend must never parse this file.")
        os.utime(self.status_path, (START_SECONDS + 1, START_SECONDS + 1))

    def run_dialog(self, **overrides):
        fixture = dict(
            catalog=CATALOG.encode().hex(), catalog_exit=0, settings=SAVED, next_settings=None,
            settings_exit=0, status=STATUS, status_exit=0, active="active", start=START,
            unit_exit=0, bus_exit=0, save_exit=0, restart_exit=0, interface_reply=b"en0\n".hex(),
            interface_exit=0, strict_reply=b"strict\n".hex(), strict_exit=0, confirm_exit=0,
            details=None, details_exit=0, interface_replies=None,
        )
        fixture.update(overrides)
        (self.fixture / "responses.json").write_text(json.dumps(fixture))
        log = self.fixture / "calls.jsonl"
        if log.exists():
            log.unlink()
        env = dict(os.environ, MACKVM_TEST_FIXTURE=str(self.fixture), HOME=str(self.home),
                   XDG_RUNTIME_DIR=str(self.runtime), PATH=f"{self.bin}:{os.environ['PATH']}")
        result = subprocess.run(["bash", str(SCRIPT)], env=env, capture_output=True, timeout=8)
        self.calls = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
        return result

    def dialogs(self, option):
        return [call for call in self.calls if call[0] == "zenity" and option in call]

    def writes(self):
        return [call[3:] for call in self.calls if call[:3] == ["mackvm-client", "settings", "set-interface"]]

    def restarts(self):
        return [call[1:] for call in self.calls if call[:3] == ["systemctl", "--user", "try-restart"]]

    def picker(self):
        return next(call for call in self.dialogs("--list") if "--column=Interface" in call)

    def pickers(self):
        return [call for call in self.dialogs("--list") if "--column=Interface" in call]

    @staticmethod
    def rows(picker):
        """The (Selected, Interface, Kind, State, Route, Value) rows after the `--` marker."""
        cells = picker[picker.index("--") + 1:]
        return [tuple(cells[i:i + 6]) for i in range(0, len(cells), 6)]



class ClientSettingsTests(DialogHarness):
    def test_strict_selection_and_confirmed_restart(self):
        self.assertEqual(self.run_dialog().returncode, 0)
        self.assertEqual(self.writes(), [["--strict", "--", "en0"]])
        self.assertEqual(self.restarts(), [["--user", "try-restart", "mackvm-client.service"]])
        self.assertIn("--radiolist", self.picker())
        self.assertNotIn("--no-markup", self.picker())
        self.assertIn("en0", self.picker())
        self.assertIn("noAddress", self.picker())
        self.assertNotIn("vnet0", self.picker())
        self.assertIn(":all", self.picker())
        self.assertIn(STATUS, " ".join(self.picker()))
        strict_picker = self.dialogs("--list")[1]
        self.assertEqual(strict_picker[strict_picker.index("Strict mode (wait)") - 1], "TRUE")
        self.assertIn("--no-markup", self.dialogs("--question")[0])

    def test_automatic_selection_never_sets_strict(self):
        self.assertEqual(self.run_dialog(settings=AUTOMATIC, interface_reply=b"auto\n".hex()).returncode, 0)
        self.assertEqual(self.writes(), [["--", "auto"]])
        self.assertEqual(len(self.dialogs("--list")), 1)

    def test_choosing_fallback_and_declining_restart_preserves_saved_setting(self):
        result = self.run_dialog(strict_reply=b"fallback\n".hex(), confirm_exit=1)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(self.writes(), [["--", "en0"]])
        self.assertEqual(self.restarts(), [])
        self.assertTrue(self.dialogs("--info"))

    def test_cancelling_either_selection_does_not_save(self):
        for response in (dict(interface_exit=1), dict(strict_exit=1)):
            with self.subTest(response=response):
                self.assertEqual(self.run_dialog(**response).returncode, 0)
                self.assertEqual(self.writes(), [])
                self.assertEqual(self.restarts(), [])

    def test_dialog_errors_and_timeout_do_not_save(self):
        self.assertEqual(self.run_dialog(interface_exit=5).returncode, 0)
        self.assertEqual(self.writes(), [])
        self.assertNotEqual(self.run_dialog(strict_exit=2).returncode, 0)
        self.assertTrue(self.dialogs("--error"))
        self.assertEqual(self.writes(), [])
        self.assertEqual(self.restarts(), [])

    def test_refused_and_unreadable_settings_are_not_used_or_overwritten(self):
        for state in ("refused", "unreadable"):
            with self.subTest(state=state):
                result = self.run_dialog(settings=SAVED.replace("file=ok", f"file={state}"))
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(self.dialogs("--list"), [])
                message = self.dialogs("--error")[0]
                self.assertIn(state, " ".join(message))
                self.assertIn("--no-markup", message)
                self.assertEqual(self.writes(), [])

    def test_refuses_to_overwrite_settings_changed_while_open(self):
        result = self.run_dialog(next_settings=AUTOMATIC.replace("missing", "unreadable"))
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.writes(), [])
        self.assertEqual(self.restarts(), [])

    def test_bad_catalog_rows_are_discarded_and_valid_boundary_is_selectable(self):
        names = [name.encode() for name in HOSTILE] + [b"en\xff", b"valid-15.byte_1"]
        rows = b"\n".join(name + b"\twifi\tup" for name in names)
        rows += b"\nen00\t<b>kind</b>\tup\nen01\tother\t<state>\nen02\tother\tup\textra"
        rows += b"\nvalid-15.byte_1\tother\tdown"
        result = self.run_dialog(catalog=rows.hex(), interface_reply=b"valid-15.byte_1\n".hex())
        self.assertEqual(result.returncode, 0)
        picker = self.picker()
        self.assertEqual(picker.count("valid-15.byte_1"), 2)  # once visible, once as the choice value
        self.assertEqual(picker.count("auto"), 1)
        for name in HOSTILE + ["en00", "en01", "en02", "<b>kind</b>", "<state>"]:
            if name not in ("", "auto"):
                self.assertNotIn(name, picker)
        self.assertEqual(self.writes(), [["--strict", "--", "valid-15.byte_1"]])
        self.assertEqual(result.stdout, b"")
        self.assertEqual(result.stderr, b"")

    def test_unlisted_or_invalid_selection_never_reaches_the_client(self):
        for reply in [name.encode() for name in HOSTILE if name != "auto"] + [b"en\xff", b"en42"]:
            with self.subTest(reply=reply):
                self.assertNotEqual(self.run_dialog(interface_reply=reply.hex()).returncode, 0)
                self.assertEqual(self.writes(), [])
                self.assertEqual(self.restarts(), [])

    def test_kind_change_and_missing_interface_do_not_force_automatic(self):
        self.assertEqual(self.run_dialog(settings=SAVED.replace("kind=wifi", "kind=virtual")).returncode, 0)
        self.assertIn("kind has changed", " ".join(self.picker()))
        self.assertEqual(self.run_dialog(settings=SAVED.replace("kind=wifi", "kind=unknown")).returncode, 0)
        self.assertNotIn("kind has changed", " ".join(self.picker()))
        self.assertEqual(self.run_dialog(catalog=b"en1\twiredEthernet\tup".hex()).returncode, 0)
        self.assertIn("Unavailable", self.picker())
        self.assertNotIn("kind has changed", " ".join(self.picker()))
        self.assertEqual(self.writes(), [["--strict", "--", "en0"]])

    def test_busy_unrecognized_and_inactive_status_is_unknown(self):
        for response in (
            dict(status="status busy: try again", status_exit=1),
            dict(status="connection: <b>wrong</b>\ninterface: automatic selection"),
            dict(active="activating"),
            dict(unit_exit=1),
            dict(bus_exit=1),
            dict(start="t 0"),
        ):
            with self.subTest(response=response):
                self.assertEqual(self.run_dialog(**response).returncode, 0)
                header = " ".join(self.picker())
                self.assertIn("Status unknown", header)
                self.assertNotIn("<b>wrong</b>", header)
                self.assertNotIn(STATUS, header)

    def test_status_from_an_older_process_is_unknown(self):
        before_start = START_SECONDS * 10**9 + 100_000_000
        os.utime(self.status_path, ns=(before_start, before_start))
        self.assertEqual(self.run_dialog().returncode, 0)
        self.assertIn("Status unknown", " ".join(self.picker()))

    def test_command_failures_do_not_trigger_unintended_writes_or_restarts(self):
        for response in (dict(catalog_exit=1), dict(settings_exit=1), dict(save_exit=78)):
            with self.subTest(response=response):
                result = self.run_dialog(**response)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(self.restarts(), [])
                self.assertTrue(self.dialogs("--error"))
        self.assertNotEqual(self.run_dialog(restart_exit=1).returncode, 0)
        self.assertEqual(self.writes(), [["--strict", "--", "en0"]])
        self.assertIn("saved", " ".join(self.dialogs("--error")[-1]))


# M4-NETIF-014: the default list shows usable physical interfaces with labels; "Show all"
# lists everything.
DETAILS = "\n".join([
    "docker0\tvirtual\tnoAddress\tnone",
    "enp3s0\twiredEthernet\tup\tnone",
    "enp4s0\twiredEthernet\tdown\tnone",
    "lo\tloopback\tup\tnone",
    "tun0\tother\tup\tdefault",
    "wlp2s0\twifi\tup\tdefault",
    "wlp9s0\twifi\tnoAddress\tunknown",
])
WIRED_SAVED = "interface=enp3s0\nkind=wiredEthernet\nstrict=false\nfile=ok"


class InterfaceFilterTests(DialogHarness):
    def test_default_list_shows_usable_physical_interfaces_with_labels(self):
        result = self.run_dialog(details=DETAILS.encode().hex(), settings=WIRED_SAVED,
                                 interface_reply=b"enp3s0\n".hex(), strict_reply=b"fallback\n".hex())
        self.assertEqual(result.returncode, 0)
        self.assertEqual(len(self.pickers()), 1)
        picker = self.picker()
        for column in ("--column=Interface", "--column=Kind", "--column=State", "--column=Route"):
            self.assertIn(column, picker)
        self.assertEqual(self.rows(picker), [
            ("FALSE", "Automatic", "—", "—", "—", "auto"),
            ("TRUE", "enp3s0", "Wired Ethernet", "up", "link only (no router)", "enp3s0"),
            ("FALSE", "wlp2s0", "Wi-Fi", "up", "default route", "wlp2s0"),
            ("FALSE", "wlp9s0", "Wi-Fi", "noAddress", "—", "wlp9s0"),
            ("FALSE", "Show all interfaces…", "", "", "4 more", ":all"),
        ])
        for hidden in ("docker0", "enp4s0", "lo", "tun0"):
            self.assertNotIn(hidden, picker)
        self.assertEqual(self.writes(), [["--", "enp3s0"]])

    def test_show_all_lists_every_interface_and_then_saves_the_choice(self):
        result = self.run_dialog(details=DETAILS.encode().hex(), settings=WIRED_SAVED,
                                 interface_replies=[b":all\n".hex(), b"tun0\n".hex()],
                                 strict_reply=b"fallback\n".hex())
        self.assertEqual(result.returncode, 0)
        first, second = self.pickers()
        self.assertNotIn("tun0", first)
        names = [row[1] for row in self.rows(second)]
        self.assertEqual(names, ["Automatic", "docker0", "enp3s0", "enp4s0", "lo", "tun0", "wlp2s0",
                                 "wlp9s0"])
        self.assertNotIn(":all", second)
        self.assertIn(("FALSE", "tun0", "Other", "up", "default route", "tun0"), self.rows(second))
        self.assertIn(("FALSE", "docker0", "Virtual", "noAddress", "link only (no router)", "docker0"),
                      self.rows(second))
        self.assertIn(("FALSE", "enp4s0", "Wired Ethernet", "down", "—", "enp4s0"), self.rows(second))
        self.assertIn(("TRUE", "enp3s0", "Wired Ethernet", "up", "link only (no router)", "enp3s0"),
                      self.rows(second))
        self.assertEqual(self.writes(), [["--", "tun0"]])

    def test_saved_interface_outside_the_filter_stays_visible_and_selected(self):
        saved = "interface=docker0\nkind=virtual\nstrict=true\nfile=ok"
        self.assertEqual(self.run_dialog(details=DETAILS.encode().hex(), settings=saved,
                                         interface_reply=b"docker0\n".hex()).returncode, 0)
        rows = self.rows(self.picker())
        self.assertIn(("TRUE", "docker0", "Virtual", "noAddress", "link only (no router)", "docker0"),
                      rows)
        self.assertEqual(rows[-1], ("FALSE", "Show all interfaces…", "", "", "3 more", ":all"))
        self.assertEqual(self.writes(), [["--strict", "--", "docker0"]])

    def test_no_show_all_row_when_nothing_is_hidden(self):
        details = "enp3s0\twiredEthernet\tup\tnone\nwlp2s0\twifi\tup\tdefault"
        self.assertEqual(self.run_dialog(details=details.encode().hex(), settings=AUTOMATIC,
                                         interface_reply=b"auto\n".hex()).returncode, 0)
        self.assertNotIn(":all", self.picker())
        self.assertEqual(len(self.rows(self.picker())), 3)

    def test_older_client_without_details_falls_back_to_three_columns(self):
        self.assertEqual(self.run_dialog(details=None).returncode, 0)
        commands = [call[1:] for call in self.calls if call[0] == "mackvm-client"]
        self.assertIn(["interfaces", "--details"], commands)
        self.assertIn(["interfaces"], commands)
        rows = self.rows(self.picker())
        self.assertIn(("TRUE", "en0", "Wi-Fi", "up", "—", "en0"), rows)
        self.assertIn(("FALSE", "en1", "Wired Ethernet", "noAddress", "—", "en1"), rows)
        self.assertEqual(rows[-1], ("FALSE", "Show all interfaces…", "", "", "1 more", ":all"))

    def test_details_failure_other_than_usage_is_not_masked(self):
        result = self.run_dialog(details="".encode().hex(), details_exit=1)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(self.dialogs("--error"))
        self.assertEqual(self.dialogs("--list"), [])
        self.assertNotIn(["mackvm-client", "interfaces"], self.calls)

    def test_hostile_route_and_extra_fields_are_discarded(self):
        rows = b"\n".join([
            b"en0\twifi\tup\tdefault",
            b"en1\twiredEthernet\tup\t<b>default</b>",
            b"en2\twiredEthernet\tup\t",
            b"en3\twiredEthernet\tup\tnone\textra",
            b"en4\twiredEthernet\tup\t$(id)",
        ])
        self.assertEqual(self.run_dialog(details=rows.hex()).returncode, 0)
        picker = self.picker()
        self.assertEqual([row[1] for row in self.rows(picker)], ["Automatic", "en0"])
        for text in ("en1", "en2", "en3", "en4", "<b>", "$(id)", "extra"):
            self.assertNotIn(text, " ".join(picker))

    def test_show_all_marker_is_never_saved(self):
        # The second list has no ":all" row, so choosing it there is not a listed choice.
        result = self.run_dialog(details=DETAILS.encode().hex(),
                                 interface_replies=[b":all\n".hex(), b":all\n".hex()])
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.writes(), [])
