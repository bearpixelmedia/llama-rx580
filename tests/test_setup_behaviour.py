#!/usr/bin/env python3
"""Runs the setup script's behaviour tests under PowerShell, if it is installed.

    python -m unittest discover -s tests -v

The PowerShell scripts do the real work: one drives the setup script's header
parsing, download checks and keep-or-redownload decision with a fake curl,
another its do-nothing decision for a server that is already healthy, the
third which llama.cpp release it installs, with the GitHub API mocked, the
fourth whether that install is kept or replaced, with the download mocked, and
the fifth the refusals and failures of starting a llama-server. This module
only puts the scripts in the suite, so `python -m unittest discover` covers them
wherever PowerShell is available and skips them, loudly, elsewhere.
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
SCRIPTS = [
    pathlib.Path(__file__).resolve().parent / name
    for name in (
        "test-setup-behaviour.ps1",
        "test-setup-healthy.ps1",
        "test-setup-release.ps1",
        "test-setup-install.ps1",
        "test-setup-start.ps1",
    )
]


@unittest.skipUnless(POWERSHELL, "PowerShell is not installed")
class SetupBehaviourTest(unittest.TestCase):
    def test_the_setup_scripts_download_rules_hold(self):
        for script in SCRIPTS:
            with self.subTest(script=script.name):
                result = subprocess.run(
                    [POWERSHELL, "-NoProfile", "-File", str(script)],
                    capture_output=True,
                    text=True,
                    timeout=300,
                )
                self.assertEqual(
                    result.returncode, 0, result.stdout + result.stderr
                )
                self.assertIn("all cases passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
