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

`WiringTest` guards the wiring rather than the script, in both directions: a
behaviour file that no runner names would pass here if it were listed, or be
skipped everywhere if it were not, and a run line left behind by a deleted or
renamed file keeps pointing at a test that is gone. It only counts a real run
line, so an entry someone commented out does not hide a test that no longer
runs, and an entry the README lists but the directory no longer holds counts as
stale too.
"""

import pathlib
import re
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

def code_lines(text):
    """The shell or YAML lines of `text` that are not comments or blank."""
    lines = []
    for line in text.splitlines():
        for index, char in enumerate(line):
            if char == "#" and (index == 0 or line[index - 1] in " \t"):
                line = line[:index]
                break
        if line.strip():
            lines.append(line)
    return "\n".join(lines)


# The two other places a behaviour file has to be run, and the run line each
# one uses for it, with the file name captured. SCRIPTS is the third and is
# checked directly. Matching the invocation, on a line that is not a comment,
# keeps a commented-out entry from counting as wired.
RUNNERS = (
    (
        "the pre-push hook",
        REPO / ".githooks" / "pre-push",
        r"-File\s+tests/(test-setup-[\w.-]+\.ps1)(?:\s|$)",
    ),
    (
        "the Windows PowerShell 5.1 job",
        REPO / ".github" / "workflows" / "check-examples.yml",
        r"^\s*\./tests/(test-setup-[\w.-]+\.ps1)\s*$",
    ),
)

# The README lists the behaviour files without running them, so a rename that
# misses the docs would leave them naming a test that is gone.
MENTIONS = (
    (
        "the README's checks list",
        REPO / "README.md",
        r"`tests/(test-setup-[\w.-]+\.ps1)`",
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
    def wiring(self):
        """The files on disk, the ones SCRIPTS lists, and what each list names."""
        files = {path.name for path in HERE.glob("test-setup-*.ps1")}
        self.assertTrue(files, "found no tests/test-setup-*.ps1 files to check")
        listed = {path.name for path in SCRIPTS}
        named = {
            label: set(
                re.findall(
                    pattern,
                    code_lines(path.read_text(encoding="utf-8")),
                    re.MULTILINE,
                )
            )
            for label, path, pattern in RUNNERS
        }
        mentioned = {
            label: set(
                re.findall(pattern, path.read_text(encoding="utf-8"))
            )
            for label, path, pattern in MENTIONS
        }
        return files, listed, named, mentioned

    def test_every_behaviour_file_is_run_by_all_three_runners(self):
        files, listed, named, _ = self.wiring()

        unrun = []
        for name in sorted(files):
            missing = []
            if name not in listed:
                missing.append("SCRIPTS in tests/test_setup_behaviour.py")
            for label, path, _ in RUNNERS:
                if name not in named[label]:
                    missing.append(f"{label} ({path.relative_to(REPO)})")
            if missing:
                unrun.append(f"{name} is not run by " + ", ".join(missing))

        if unrun:
            self.fail(
                "these behaviour test files have a runner that would never run "
                "them:\n  " + "\n  ".join(unrun)
            )

    def test_no_runner_names_a_behaviour_file_that_is_gone(self):
        files, listed, named, mentioned = self.wiring()

        stale = []
        for label, path, _ in RUNNERS:
            for name in sorted(named[label] - files):
                stale.append(f"{name} ({label}, {path.relative_to(REPO)})")
        for label, path, _ in MENTIONS:
            for name in sorted(mentioned[label] - files):
                stale.append(f"{name} ({label}, {path.relative_to(REPO)})")
        for name in sorted(listed - files):
            stale.append(f"{name} (SCRIPTS in tests/test_setup_behaviour.py)")

        if stale:
            self.fail(
                "these behaviour test files are named but do not exist in "
                "tests/:\n  " + "\n  ".join(stale)
            )


if __name__ == "__main__":
    unittest.main()
