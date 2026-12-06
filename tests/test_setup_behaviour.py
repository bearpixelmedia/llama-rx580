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

`WiringTest` guards the wiring rather than the script: a behaviour file that
no runner names would pass here if it were listed, or be skipped everywhere if
it were not, so it fails when a `tests/test-setup-*.ps1` file is missing from
any one of the three runners.
"""

import pathlib
import shutil
import subprocess
import unittest

HERE = pathlib.Path(__file__).resolve().parent
REPO = HERE.parent
POWERSHELL = (
    shutil.which("pwsh")
    or shutil.which("powershell")
    or shutil.which("powershell.exe")
)
SCRIPTS = [
    HERE / name
    for name in (
        "test-setup-behaviour.ps1",
        "test-setup-healthy.ps1",
        "test-setup-release.ps1",
        "test-setup-install.ps1",
        "test-setup-start.ps1",
    )
]

# The two other places a behaviour file has to be named, and the prefix each
# one uses before the file name. SCRIPTS is the third and is checked directly.
RUNNERS = (
    (
        "the pre-push hook",
        REPO / ".githooks" / "pre-push",
        "tests/",
    ),
    (
        "the Windows PowerShell 5.1 job",
        REPO / ".github" / "workflows" / "check-examples.yml",
        "./tests/",
    ),
)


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


class WiringTest(unittest.TestCase):
    def test_every_behaviour_file_is_named_by_all_three_runners(self):
        files = sorted(path.name for path in HERE.glob("test-setup-*.ps1"))
        self.assertTrue(files, "found no tests/test-setup-*.ps1 files to check")

        listed = {path.name for path in SCRIPTS}
        runner_text = {
            label: path.read_text(encoding="utf-8")
            for label, path, _ in RUNNERS
        }

        unrun = []
        for name in files:
            missing = []
            if name not in listed:
                missing.append("SCRIPTS in tests/test_setup_behaviour.py")
            for label, path, prefix in RUNNERS:
                if f"{prefix}{name}" not in runner_text[label]:
                    missing.append(f"{label} ({path.relative_to(REPO)})")
            if missing:
                unrun.append(f"{name} is not run by " + ", ".join(missing))

        if unrun:
            self.fail(
                "these behaviour test files have a runner that would never run "
                "them:\n  " + "\n  ".join(unrun)
            )


if __name__ == "__main__":
    unittest.main()
