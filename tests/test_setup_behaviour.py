#!/usr/bin/env python3
"""Runs tests/test-setup-behaviour.ps1 under PowerShell, if it is installed.

    python -m unittest discover -s tests -v

The PowerShell script does the real work: it drives the setup script's header
parsing, download checks and keep-or-redownload decision with a fake curl. This
module only puts that script in the suite, so `python -m unittest discover`
covers it wherever PowerShell is available and skips it, loudly, elsewhere.
"""

import pathlib
import shutil
import subprocess
import unittest

POWERSHELL = (
    shutil.which("pwsh")
    or shutil.which("powershell")
    or shutil.which("powershell.exe")
)
SCRIPT = pathlib.Path(__file__).resolve().parent / "test-setup-behaviour.ps1"


@unittest.skipUnless(POWERSHELL, "PowerShell is not installed")
class SetupBehaviourTest(unittest.TestCase):
    def test_the_setup_scripts_download_rules_hold(self):
        result = subprocess.run(
            [POWERSHELL, "-NoProfile", "-File", str(SCRIPT)],
            capture_output=True,
            text=True,
            timeout=300,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("all cases passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
