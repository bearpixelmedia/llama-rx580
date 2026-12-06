#!/usr/bin/env python3
"""Unit tests for llama_client.py's main(): the command line users run.

    python -m unittest discover -s tests -v

The client itself is replaced with a fake, so nothing here needs a server, a key
or a network; only the wiring from argv to output and exit code is under test.
"""

import contextlib
import io
import unittest
from unittest import mock

from llama_client import LlamaError, main


class _FakeClient:
    """Stands in for LlamaClient under main(), recording what it is handed."""

    def __init__(self):
        self.calls = []
        self.pieces = ["Hel", "lo"]
        self.reported_models = ["llama-rx580", "other"]

    def stream_chat(self, messages):
        self.calls.append(("stream_chat", messages))
        return iter(self.pieces)

    def models(self):
        self.calls.append(("models",))
        return list(self.reported_models)


class MainTest(unittest.TestCase):
    """main()'s command-line paths, against a fake client."""

    def _run(self, argv, client=None):
        """Run main(); return (exit code, stdout, stderr, client)."""
        client = client if client is not None else _FakeClient()
        out, err = io.StringIO(), io.StringIO()
        with mock.patch("llama_client.LlamaClient", return_value=client):
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                code = main(argv)
        return code, out.getvalue(), err.getvalue(), client

    def test_prompt_words_join_into_one_user_message(self):
        code, out, err, client = self._run(["explain", "a", "ring", "buffer"])
        self.assertEqual(code, 0)
        self.assertEqual(out, "Hello\n")
        self.assertEqual(err, "")
        self.assertEqual(
            client.calls,
            [("stream_chat", [{"role": "user", "content": "explain a ring buffer"}])],
        )

    def test_system_message_is_sent_before_the_prompt(self):
        code, _, _, client = self._run(["--system", "be terse", "hi"])
        self.assertEqual(code, 0)
        self.assertEqual(
            client.calls[0][1],
            [
                {"role": "system", "content": "be terse"},
                {"role": "user", "content": "hi"},
            ],
        )

    def test_models_prints_one_id_per_line(self):
        code, out, err, client = self._run(["--models"])
        self.assertEqual(code, 0)
        self.assertEqual(out, "llama-rx580\nother\n")
        self.assertEqual(err, "")
        self.assertEqual(client.calls, [("models",)])

    def test_self_check_exit_code_follows_the_check(self):
        for ok, expected in ((True, 0), (False, 1)):
            with self.subTest(ok=ok):
                client = _FakeClient()
                out = io.StringIO()
                with mock.patch("llama_client.LlamaClient", return_value=client):
                    with mock.patch("llama_client.self_check", return_value=ok) as check:
                        with contextlib.redirect_stdout(out):
                            code = main(["--self-check"])
                self.assertEqual(code, expected)
                check.assert_called_once_with(client)
                self.assertEqual(client.calls, [])

    def test_no_prompt_is_a_usage_error(self):
        err = io.StringIO()
        with mock.patch("llama_client.LlamaClient", return_value=_FakeClient()):
            with contextlib.redirect_stderr(err):
                with self.assertRaises(SystemExit) as caught:
                    main([])
        self.assertEqual(caught.exception.code, 2)
        self.assertIn(
            "give a prompt, or pass --models or --self-check", err.getvalue()
        )

    def test_a_llama_error_is_reported_and_exits_one(self):
        client = _FakeClient()

        def refuse(messages):
            raise LlamaError("cannot reach http://127.0.0.1:8080/v1/chat/completions")

        client.stream_chat = refuse
        code, out, err, _ = self._run(["hi"], client)
        self.assertEqual(code, 1)
        self.assertEqual(out, "")
        self.assertEqual(
            err, "error: cannot reach http://127.0.0.1:8080/v1/chat/completions\n"
        )


if __name__ == "__main__":
    unittest.main()
