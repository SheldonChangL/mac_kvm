"""Build and run the Launcher's interface catalog (M4-NETIF-014) and link status checks."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


HERE = Path(__file__).resolve().parent
SOURCES = HERE.parent / "Sources"


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc"), "needs macOS swiftc")
class LauncherInterfaceCatalogTests(unittest.TestCase):
    def test_catalog_reader_filter_and_labels(self):
        self.run_checks("InterfaceCatalog.swift", "InterfaceCatalogChecks.swift")

    def test_link_status_summary_route_and_stuck_adapter(self):
        self.run_checks("LinkStatus.swift", "LinkStatusChecks.swift")

    def run_checks(self, source, checks):
        with tempfile.TemporaryDirectory() as temp:
            binary = Path(temp) / "launcher-checks"
            build = subprocess.run(
                ["swiftc", "-parse-as-library", "-target", "arm64-apple-macos14.0",
                 "-o", str(binary), str(SOURCES / source), str(HERE / checks)],
                capture_output=True, text=True, timeout=300)
            self.assertEqual(build.returncode, 0, build.stdout + build.stderr)
            run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=60)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertRegex(run.stdout, r"^OK \d+ checks$")


if __name__ == "__main__":
    unittest.main()
