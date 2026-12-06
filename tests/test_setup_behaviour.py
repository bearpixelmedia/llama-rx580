#!/usr/bin/env python3
"""Runs the setup script's behaviour tests under PowerShell, if it is installed.

    python -m unittest discover -s tests -v

The PowerShell scripts do the real work: one drives the setup script's header
parsing, download checks and keep-or-redownload decision with a fake curl,
another its do-nothing decision for a server that is already healthy, the
third which llama.cpp release it installs, with the GitHub API mocked, the fourth whether that install is kept or replaced, with the download mocked,
the fifth Save-File's resume and hash-check failure paths, with curl mocked, and
the sixth the refusals and failures of starting a llama-server. This module
only puts the scripts in the suite, so `python -m unittest discover` covers them
wherever PowerShell is available and skips them, loudly, elsewhere.

`WiringTest` guards the wiring rather than the script, in both directions: a
behaviour file that no runner names would pass here if it were listed, or be
skipped everywhere if it were not, and a run line left behind by a deleted or
renamed file keeps pointing at a test that is gone. It only counts a real run
line, so an entry someone commented out does not hide a test that no longer
runs, an entry the README lists but the directory no longer holds counts as
stale too, and the workflow line only counts inside the PowerShell 5.1 job.

`WiringRulesTest` checks those rules themselves against files in a temporary
directory, so a change to a pattern or to the comment handling fails here
instead of quietly widening what counts as wired.
"""

import pathlib
import re
import shutil
import subprocess
import tempfile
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
        "test-setup-savefile.ps1",
        "test-setup-start.ps1",
    )
]

HOOK = REPO / ".githooks" / "pre-push"
WORKFLOW = REPO / ".github" / "workflows" / "check-examples.yml"
README = REPO / "README.md"
POWERSHELL_JOB = "check-setup-windows-powershell-5"

HOOK_PATTERN = r'-File\s+"?tests/(test-setup-[\w.-]+\.ps1)"?(?:\s|$)'
WORKFLOW_PATTERN = r"^\s*\./tests/(test-setup-[\w.-]+\.ps1)\s*$"
README_PATTERN = r"`tests/(test-setup-[\w.-]+\.ps1)`"

# The two other places a behaviour file has to be run, and the run line each
# one uses for it, with the file name captured. The 5.1 pattern only looks
# inside that job, so a line moved to another job does not stand in for it.
# SCRIPTS is the third and is checked directly. Matching the invocation, on a
# line that is not a comment, keeps a commented-out entry from counting.
RUNNERS = (
    ("the pre-push hook (.githooks/pre-push)", HOOK, HOOK_PATTERN, None),
    (
        "the Windows PowerShell 5.1 job "
        "(.github/workflows/check-examples.yml)",
        WORKFLOW,
        WORKFLOW_PATTERN,
        POWERSHELL_JOB,
    ),
)

# The README lists the behaviour files without running them, so a rename that
# misses the docs would leave them naming a test that is gone.
MENTIONS = (("the README's checks list (README.md)", README, README_PATTERN),)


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


def job_lines(text, job):
    """The lines of one job in a workflow file, without the job's header."""
    lines = text.splitlines()
    start = None
    for index, line in enumerate(lines):
        if start is None:
            if line.rstrip() == f"  {job}:":
                start = index + 1
        elif re.match(r"^  \S", line):
            return lines[start:index]
    return [] if start is None else lines[start:]


def run_names(path, pattern, job=None):
    """The file names a runner actually runs, ignoring its comments."""
    text = path.read_text(encoding="utf-8")
    if job is not None:
        text = "\n".join(job_lines(text, job))
    return set(re.findall(pattern, code_lines(text), re.MULTILINE))


def mentioned_names(path, pattern):
    """The file names a document lists without running them."""
    return set(re.findall(pattern, path.read_text(encoding="utf-8")))


def files_in(directory):
    """The behaviour test files present in `directory`."""
    return {path.name for path in directory.glob("test-setup-*.ps1")}


def unrun(files, listed, named):
    """`(name, [source, ...])` for each file that some source does not run."""
    problems = []
    for name in sorted(files):
        missing = []
        if name not in listed:
            missing.append("SCRIPTS in tests/test_setup_behaviour.py")
        for label in named:
            if name not in named[label]:
                missing.append(label)
        if missing:
            problems.append((name, missing))
    return problems


def stale(files, listed, named, mentioned):
    """`(name, where)` for each name a source gives that has no file."""
    problems = []
    for label in named:
        for name in sorted(named[label] - files):
            problems.append((name, label))
    for label in mentioned:
        for name in sorted(mentioned[label] - files):
            problems.append((name, label))
    for name in sorted(listed - files):
        problems.append((name, "SCRIPTS in tests/test_setup_behaviour.py"))
    return problems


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
        files = files_in(HERE)
        self.assertTrue(files, "found no tests/test-setup-*.ps1 files to check")
        listed = {path.name for path in SCRIPTS}
        named = {
            label: run_names(path, pattern, job)
            for label, path, pattern, job in RUNNERS
        }
        mentioned = {
            label: mentioned_names(path, pattern)
            for label, path, pattern in MENTIONS
        }
        return files, listed, named, mentioned

    def test_every_behaviour_file_is_run_by_all_three_runners(self):
        files, listed, named, _ = self.wiring()

        problems = [
            f"{name} is not run by " + ", ".join(where)
            for name, where in unrun(files, listed, named)
        ]

        if problems:
            self.fail(
                "these behaviour test files have a runner that would never run "
                "them:\n  " + "\n  ".join(problems)
            )

    def test_no_runner_names_a_behaviour_file_that_is_gone(self):
        files, listed, named, mentioned = self.wiring()

        problems = [
            f"{name} ({where})"
            for name, where in stale(files, listed, named, mentioned)
        ]

        if problems:
            self.fail(
                "these behaviour test files are named but do not exist in "
                "tests/:\n  " + "\n  ".join(problems)
            )


class WiringRulesTest(unittest.TestCase):
    """The wiring rules themselves, against files in a temporary directory."""

    def setUp(self):
        self.root = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)

    def write(self, name, text):
        path = self.root / name
        path.write_text(text, encoding="utf-8")
        return path

    def add(self, name):
        return self.write(name, "Write-Host 'ok   1 case(s), all cases passed'\n")

    def test_a_commented_out_line_does_not_wire_a_file(self):
        hook = self.write(
            "pre-push",
            '  "$ps" -File tests/test-setup-a.ps1 || exit $?\n'
            '  # "$ps" -File tests/test-setup-b.ps1 || exit $?\n',
        )
        self.add("test-setup-a.ps1")
        self.add("test-setup-b.ps1")

        named = {"hook": run_names(hook, HOOK_PATTERN)}
        listed = {"test-setup-a.ps1", "test-setup-b.ps1"}

        self.assertEqual(
            [name for name, _ in unrun(files_in(self.root), listed, named)],
            ["test-setup-b.ps1"],
        )

    def test_a_quoted_path_still_counts_as_the_run_line(self):
        hook = self.write(
            "pre-push",
            '  "$ps" -NoProfile -File "tests/test-setup-a.ps1" || exit $?\n',
        )

        self.assertEqual(run_names(hook, HOOK_PATTERN), {"test-setup-a.ps1"})

    def test_a_run_line_for_a_missing_file_is_stale(self):
        hook = self.write(
            "pre-push",
            '  "$ps" -File tests/test-setup-gone.ps1 || exit $?\n',
        )
        self.add("test-setup-a.ps1")

        problems = stale(
            files_in(self.root),
            set(),
            {"hook": run_names(hook, HOOK_PATTERN)},
            {},
        )

        self.assertEqual(problems, [("test-setup-gone.ps1", "hook")])

    def test_a_readme_mention_is_not_a_runner(self):
        readme = self.write(
            "README.md",
            "- `tests/test-setup-a.ps1` drives the ready check\n"
            "- `tests/test-setup-gone.ps1` drove the old check\n",
        )
        self.add("test-setup-a.ps1")

        files = files_in(self.root)
        mentioned = {"README": mentioned_names(readme, README_PATTERN)}

        self.assertEqual(
            mentioned, {"README": {"test-setup-a.ps1", "test-setup-gone.ps1"}}
        )
        # A mention is not a run, and the mention of the deleted file is stale.
        self.assertEqual(
            [name for name, _ in unrun(files, {"test-setup-a.ps1"}, {"hook": set()})],
            ["test-setup-a.ps1"],
        )
        self.assertEqual(
            stale(files, {"test-setup-a.ps1"}, {}, mentioned),
            [("test-setup-gone.ps1", "README")],
        )

    def test_the_workflow_line_only_counts_inside_the_powershell_job(self):
        workflow = self.write(
            "check-examples.yml",
            "jobs:\n"
            "  check:\n"
            "    steps:\n"
            "      - name: Run\n"
            "        run: |\n"
            "          ./tests/test-setup-a.ps1\n"
            f"  {POWERSHELL_JOB}:\n"
            "    steps:\n"
            "      - name: Run\n"
            "        run: |\n"
            "          ./tests/test-setup-b.ps1\n",
        )
        self.add("test-setup-a.ps1")
        self.add("test-setup-b.ps1")

        self.assertEqual(
            run_names(workflow, WORKFLOW_PATTERN),
            {"test-setup-a.ps1", "test-setup-b.ps1"},
        )
        self.assertEqual(
            run_names(workflow, WORKFLOW_PATTERN, POWERSHELL_JOB),
            {"test-setup-b.ps1"},
        )


if __name__ == "__main__":
    unittest.main()
