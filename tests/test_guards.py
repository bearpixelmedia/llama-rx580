#!/usr/bin/env python3
"""Unit tests for the two scripts that guard this repo's docs.

    python -m unittest discover -s tests -v

Each guard must exit 1 when a document shows a flag nothing declares; a control
case with a good flag proves the failure comes from the flag, not from a broken
harness. The PowerShell test is skipped where PowerShell is not installed.
"""

import contextlib
import io
import pathlib
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock

import check_examples

POWERSHELL = (
    shutil.which("pwsh")
    or shutil.which("powershell")
    or shutil.which("powershell.exe")
)
CHECK_SETUP = pathlib.Path(__file__).resolve().parent.parent / "scripts" / "check-setup.ps1"


class CheckExamplesTest(unittest.TestCase):
    """check_examples.py's exit code, against a README written per test."""

    def _run(self, readme):
        """Check one temp README; return (exit code, everything printed)."""
        with tempfile.TemporaryDirectory() as folder:
            root = pathlib.Path(folder)
            (root / "README.md").write_text(readme, encoding="utf-8")
            out = io.StringIO()
            with mock.patch.object(check_examples, "ROOT", root):
                with mock.patch.object(check_examples, "SOURCES", ("README.md",)):
                    with contextlib.redirect_stdout(out):
                        code = check_examples.main()
        return code, out.getvalue()

    def test_a_declared_flag_passes(self):
        code, out = self._run('python llama_client.py --models\n')
        self.assertEqual(code, 0)
        self.assertIn("ok   README.md: 1 example(s)", out)

    def test_a_flag_the_client_does_not_declare_exits_one(self):
        code, out = self._run('python llama_client.py --no-such-flag "hi"\n')
        self.assertEqual(code, 1)
        self.assertIn("FAIL README.md:1:", out)
        self.assertIn("--no-such-flag", out)
        self.assertIn("1 example(s) rejected", out)


@unittest.skipUnless(POWERSHELL, "PowerShell is not installed")
class CheckSetupTest(unittest.TestCase):
    """check-setup.ps1's exit code, against a script and README written per test."""

    def _run(self, script, readme):
        """Check one temp script and README; return the finished process."""
        with tempfile.TemporaryDirectory() as folder:
            root = pathlib.Path(folder)
            (root / "llama-rx580.ps1").write_text(script, encoding="utf-8")
            (root / "README.md").write_text(readme, encoding="utf-8")
            return subprocess.run(
                [
                    POWERSHELL,
                    "-NoProfile",
                    "-File",
                    str(CHECK_SETUP),
                    "-ScriptPath",
                    str(root / "llama-rx580.ps1"),
                    "-ReadmePath",
                    str(root / "README.md"),
                ],
                capture_output=True,
                text=True,
                timeout=120,
            )

    def test_a_declared_flag_passes(self):
        result = self._run(
            "param(\n  [string] $Port\n)\n",
            ".\\scripts\\llama-rx580.ps1 -Port 8081\n",
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(".EXAMPLE: 1 documented line(s), all flags declared", result.stdout)

    def test_a_documented_flag_the_script_does_not_declare_exits_one(self):
        result = self._run(
            "param(\n  [string] $Port\n)\n",
            ".\\scripts\\llama-rx580.ps1 -Bogus\n",
        )
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("documents -Bogus", result.stdout)
        self.assertIn("documented flag(s) are not parameters", result.stdout)


if __name__ == "__main__":
    unittest.main()
