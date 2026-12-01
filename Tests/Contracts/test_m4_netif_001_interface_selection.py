import csv
import json
import re
import unittest
from collections import defaultdict, deque
from pathlib import Path


REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
PACKAGE_ROOT = REPOSITORY_ROOT / "MacKVM_Implementation_Package_v2"
ADR = REPOSITORY_ROOT / "docs/adr/M4-NETIF-001-interface-selection.md"
MANIFEST = PACKAGE_ROOT / "issues_manifest.json"
INDEX = PACKAGE_ROOT / "issues_index.csv"
EXECUTION_ORDER = PACKAGE_ROOT / "EXECUTION_ORDER.md"
NOTE = "docs/adr/M4-NETIF-001-interface-selection.md"

SERIES = tuple(f"M4-NETIF-{number:03d}" for number in range(1, 12))
UNIT = REPOSITORY_ROOT / "Apps/Linux/systemd/mackvm-client.service"

# The issue map the ADR freezes: tier and direct dependencies.
ISSUE_MAP = {
    "M4-NETIF-001": ("S", ()),
    "M4-NETIF-002": ("B", ("M4-NETIF-001",)),
    "M4-NETIF-003": ("B", ("M4-NETIF-002",)),
    "M4-NETIF-004": ("S", ("M4-NETIF-002", "M4-NETIF-003")),
    "M4-NETIF-005": ("S", ("M4-NETIF-002",)),
    "M4-NETIF-006": ("S", ("M4-NETIF-001",)),
    "M4-NETIF-007": ("S", ("M4-NETIF-002", "M4-NETIF-005", "M4-NETIF-006")),
    "M4-NETIF-008": ("A/H", ("M4-NETIF-003", "M4-NETIF-004")),
    "M4-NETIF-009": ("A/H", ("M4-NETIF-005", "M4-NETIF-007")),
    "M4-NETIF-011": ("B", ("M4-NETIF-001",)),
    "M4-NETIF-010": ("H", SERIES[:9] + ("M4-NETIF-011",)),
}

# Owner decisions and the invariants later PRs must not drift from.
INVARIANTS = (
    "Accepted on 2026-12-01",
    "GitHub Issue #379",
    "revised the same day after the Tier C and security reviews of PR #389",
    "On the Mac server a chosen interface is strict by default",
    "Fallback to all interfaces is opt-in, with a warning",
    "On the Linux client fallback to automatic selection is on by default",
    "never tear down a live session",
    "at least 10 seconds (hysteresis). Restore has no delay.",
    "The only trigger is path evidence",
    "waits a grace period of at most 2 seconds for a path update",
    "`interfaceKind`",
    "Unknown failures never widen exposure.",
    "Restore cannot be held off",
    "A live session is the one session whose handshake completed",
    "disconnect and return to the chosen interface",
    "A settings change applies by restarting the server or the client",
    "The Mac GUI extends `Tools/MacKVMLauncher` in place",
    "Linux GUI: a zenity dialog",
    "The work is a new M4-NETIF series",
    "`[A-Za-z0-9][A-Za-z0-9._-]{0,14}`",
    "`auto` is reserved",
    "`--interface=<name>`",
    "NWParameters.requiredInterface",
    "Port in use stays fatal",
    "`--interface` with `--loopback-only` is a usage error: exit 64",
    "`allowLocalEndpointReuse`",
    "`SO_BINDTOIFINDEX` (`SOL_SOCKET`, option 62)",
    "The index must be greater than 0",
    "Linux 5.0 or later",
    "5.7 or later",
    "the threshold is 3",
    "Trust and TLS failures never count",
    "A trust failure still exits 78 with no fallback",
    "at the first attempt after an established session ends, and at the start of every new `ReconnectManager` generation",
    "A TCP connection that the peer accepts and then leaves silent therefore ends in `timeout(.handshake)`",
    "An automatic attempt never changes the counter",
    "flag > settings file > automatic, taken as one unit",
    "`O_CREAT|O_EXCL|O_NOFOLLOW`",
    "`systemctl --user try-restart mackvm-client.service`",
    "never carry an interface name, an interface index or an address",
    "`AF_NETLINK` is not added to the client's systemd unit",
    "No new listening sockets",
    "Hostile interface names",
    "The server does not authenticate the client",
    "Exposure widening on server fallback",
    "Strict mode is the mitigation, and on the server it is the default",
    "is not interface isolation under the macOS weak host model",
    "TLS pinning and the allowlist are unchanged",
)
COUNTED = ("`transport(.unavailable)`", "`transport(.refused)`", "`timeout(.connect)`")
NEVER_COUNTED = ("every `security` code", "every `cancellation`", "every `protocol` code",
                 "`timeout(.handshake)`", "`transport(.disconnected)`", "`transport(.reset)`")
KNOWN_ISSUES = ("`serverBinary`", "`clientSSHHost` beginning with `-`", "still say 217 issues")
NAME_RULE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,14}")
NAMES_ACCEPTED = ("en0", "eth0", "lo0", "wlan0.1", "a")
NAMES_REJECTED = ("", ".", "..", "-x", "--strict", "--loopback-only", "--version", "_x",
                  "en0;id", "$(id)", "a" * 16)
REJECTED = ("Swift with GTK3", "Python with GTK", "A localhost web UI", "A tray icon",
            "`AF_NETLINK` in the unit")
SECTIONS = (
    "## Context",
    "## Preference model",
    "## Server semantics (macOS)",
    "## Client semantics (Linux)",
    "## Persistence and precedence",
    "## Status vocabulary",
    "## GUI",
    "### Rejected alternatives",
    "## Security considerations",
    "## Known issues outside this series",
    "## Issue map",
    "## Risks to check early",
    "## Rollback",
)
IPV4 = re.compile(r"(?<![\d.])\d{1,3}(?:\.\d{1,3}){3}(?![\d.])")


def adr_text():
    return ADR.read_text(encoding="utf-8")


def flat(text):
    """Collapses line wrapping so phrases match across Markdown line breaks."""
    return " ".join(text.split())


def manifest_issues():
    return {issue["id"]: issue for issue in json.loads(MANIFEST.read_text(encoding="utf-8"))["issues"]}


def issue_text(issue):
    return (PACKAGE_ROOT / issue["issue_file"]).read_text(encoding="utf-8")


def frontmatter(text, key):
    match = re.search(rf'(?m)^{key}:\n((?:  - ".*"\n)+|  \[\]\n)', text)
    return tuple(re.findall(r'  - "(.*)"', match.group(1))) if match else None


def index_rows():
    with INDEX.open(encoding="utf-8-sig", newline="") as handle:
        return {row["id"]: row for row in csv.DictReader(handle)}


def execution_order_row(issue_id):
    text = EXECUTION_ORDER.read_text(encoding="utf-8")
    match = re.search(
        rf"(?m)^\| (\d+) \| \[{re.escape(issue_id)}\]\([^)]*\) \| ([^|]*) \|.*\| ([^|]*) \|$", text)
    if not match:
        return None
    cell = match.group(3).strip()
    dependencies = () if cell == "—" else tuple(part.strip() for part in cell.split(","))
    return int(match.group(1)), match.group(2).strip(), dependencies


def adr_issue_map():
    rows = {}
    for match in re.finditer(r"(?m)^\| (M4-NETIF-\d{3}) \| [^\n]* \| ([A-Z/]+) \| ([^|\n]*) \|$", adr_text()):
        cell = match.group(3).strip()
        rows[match.group(1)] = (
            match.group(2), () if cell == "—" else tuple(part.strip() for part in cell.split(",")))
    return rows


class M4Netif001InterfaceSelectionTests(unittest.TestCase):
    def test_adr_has_every_required_section(self):
        text = adr_text()
        for section in SECTIONS:
            self.assertIn(section, text)

    def test_adr_freezes_owner_decisions_and_invariants(self):
        text = flat(adr_text())
        for phrase in INVARIANTS:
            with self.subTest(phrase=phrase):
                self.assertIn(phrase, text)

    def test_counted_and_never_counted_failures_are_disjoint(self):
        text = flat(adr_text())
        counted_start = text.index("Counted failures")
        never_start = text.index("Never counted")
        counted = text[counted_start:never_start]
        never = text[never_start:text.index("- Missing name:", never_start)]
        for code in COUNTED:
            self.assertIn(code, counted)
            self.assertNotIn(code, never)
        for code in NEVER_COUNTED:
            self.assertIn(code, never)
        self.assertNotIn("security", counted)

    def test_rejected_gui_alternatives_carry_reasons(self):
        text = adr_text()
        for alternative in REJECTED:
            self.assertRegex(text, rf"(?m)^\| {re.escape(alternative)} \| \S")

    def test_adr_issue_map_matches_the_frozen_map(self):
        self.assertEqual(adr_issue_map(), ISSUE_MAP)

    def test_series_agrees_in_every_backlog_record(self):
        issues = manifest_issues()
        index = index_rows()
        for issue_id, (tier, dependencies) in ISSUE_MAP.items():
            with self.subTest(issue=issue_id):
                issue = issues[issue_id]
                text = issue_text(issue)
                self.assertEqual(issue["milestone"], "M4")
                self.assertEqual(issue["tier"], tier)
                self.assertEqual(tuple(issue["depends_on"]), dependencies)
                self.assertEqual(frontmatter(text, "depends_on"), dependencies)
                self.assertIn(f'execution_tier: "{tier}"', text)
                self.assertEqual(index[issue_id]["tier"], tier)
                self.assertEqual(tuple(filter(None, index[issue_id]["depends_on"].split(","))), dependencies)
                self.assertEqual(index[issue_id]["issue_file"], issue["issue_file"])
                order, order_tier, order_dependencies = execution_order_row(issue_id)
                self.assertEqual(order, issue["topological_order"])
                self.assertEqual(order_tier, tier)
                self.assertEqual(order_dependencies, dependencies)
                self.assertIn(NOTE, text)
                self.assertIn(NOTE, issue["source_refs"])
                self.assertFalse(issue["low_model_autonomous_merge"])

    def test_series_orders_follow_their_dependencies(self):
        issues = manifest_issues()
        orders = [issue["topological_order"] for issue in issues.values()]
        self.assertEqual(len(set(orders)), len(orders))
        for issue_id in SERIES:
            issue = issues[issue_id]
            for dependency in issue["depends_on"]:
                with self.subTest(issue=issue_id, dependency=dependency):
                    self.assertLess(issues[dependency]["topological_order"], issue["topological_order"])

    def test_name_rule_rejects_option_like_and_hostile_names(self):
        self.assertIn(f"`{NAME_RULE.pattern}`", adr_text())
        for name in NAMES_ACCEPTED:
            self.assertIsNotNone(NAME_RULE.fullmatch(name), name)
        for name in NAMES_REJECTED:
            self.assertIsNone(NAME_RULE.fullmatch(name), name)

    def test_unit_keeps_its_address_families(self):
        families = re.search(r"(?m)^RestrictAddressFamilies=(.*)$", UNIT.read_text(encoding="utf-8"))
        self.assertIsNotNone(families)
        self.assertNotIn("AF_NETLINK", families.group(1))
        self.assertIn("`AF_UNIX AF_INET AF_INET6`", adr_text())

    def test_known_issues_are_recorded_with_owners(self):
        text = adr_text()
        section = text[text.index("## Known issues outside this series"):text.index("## Issue map")]
        for item in KNOWN_ISSUES:
            self.assertIn(item, section)

    def test_no_addresses_in_adr_or_series_issue_files(self):
        issues = manifest_issues()
        texts = [adr_text()] + [issue_text(issues[issue_id]) for issue_id in SERIES]
        for text in texts:
            self.assertIsNone(IPV4.search(text))

    def test_dependency_graph_stays_acyclic(self):
        issues = manifest_issues()
        indegree = {issue_id: len(issue["depends_on"]) for issue_id, issue in issues.items()}
        dependants = defaultdict(list)
        for issue_id, issue in issues.items():
            for dependency in issue["depends_on"]:
                self.assertIn(dependency, issues)
                dependants[dependency].append(issue_id)
        ready = deque(issue_id for issue_id, count in indegree.items() if count == 0)
        visited = 0
        while ready:
            current = ready.popleft()
            visited += 1
            for dependant in dependants[current]:
                indegree[dependant] -= 1
                if indegree[dependant] == 0:
                    ready.append(dependant)
        self.assertEqual(visited, len(issues))


if __name__ == "__main__":
    unittest.main()
