#!/usr/bin/env python3
"""Check that every documented ``python llama_client.py ...`` example parses.

    python check_examples.py

Reads README.md and the client's module docstring, pulls out each command line
that starts with ``python llama_client.py``, and runs the arguments through the
client's real parser. A doc that shows a flag the client rejects then fails here,
instead of in someone's terminal. Standard library only; exit code 0 means every
example parses.
"""

import contextlib
import io
import pathlib
import shlex
import sys

from llama_client import build_parser

ROOT = pathlib.Path(__file__).resolve().parent
SOURCES = ("README.md", "llama_client.py")
PREFIX = "python llama_client.py"


def check(path):
    """Report each example in ``path``; return how many the parser rejects."""
    try:
        text = (ROOT / path).read_text(encoding="utf-8")
    except OSError as error:
        print("FAIL {0}: {1}".format(path, error))
        return 1

    examples = [
        (number, line.strip())
        for number, line in enumerate(text.splitlines(), 1)
        if line.strip().startswith(PREFIX)
    ]
    if not examples:
        print("FAIL {0}: no '{1}' examples found".format(path, PREFIX))
        return 1

    parser = build_parser()
    failures = 0
    for number, command in examples:
        arguments = shlex.split(command[len(PREFIX):], comments=True)
        if not arguments:
            failures += 1
            print("FAIL {0}:{1}: no arguments: {2}".format(path, number, command))
            continue

        stderr = io.StringIO()
        rejected = False
        with contextlib.redirect_stderr(stderr):
            try:
                parser.parse_args(arguments)
            except SystemExit as exit_error:
                rejected = exit_error.code != 0
        if rejected:
            failures += 1
            print("FAIL {0}:{1}: {2}".format(path, number, command))
            print(stderr.getvalue().strip())

    if not failures:
        print("ok   {0}: {1} example(s)".format(path, len(examples)))
    return failures


def main():
    failures = 0
    for path in SOURCES:
        failures += check(path)
    if failures:
        print("{0} example(s) rejected".format(failures))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
