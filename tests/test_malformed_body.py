#!/usr/bin/env python3
"""Unit tests for a reply that arrives as 200 but is not JSON.

    python -m unittest discover -s tests -v

A tunnel that is still starting, a proxy landing page or a cut connection can
answer with HTML or with half a reply. That must be reported as a LlamaError a
user can act on, not raised as a bare JSONDecodeError, so both parsing calls
are exercised here against a raw body.
"""

import unittest
from unittest import mock

from llama_client import LlamaClient, LlamaError


class _RawBody:
    """A 200 response whose body is not JSON, as a tunnel's error page is."""

    def __init__(self, text):
        self._payload = text.encode("utf-8")

    def read(self):
        return self._payload

    def __enter__(self):
        return self

    def __exit__(self, *exc_info):
        return False


class MalformedBodyTest(unittest.TestCase):
    """A 200 that is not JSON is reported as a server error, not a traceback."""

    def _error(self, body, call):
        """Call ``call`` against a 200 body; return the LlamaError message."""
        client = LlamaClient(api_key="test-key", base_url="http://127.0.0.1:8080")
        with mock.patch(
            "llama_client.urllib.request.urlopen", return_value=_RawBody(body)
        ):
            with self.assertRaises(LlamaError) as caught:
                call(client)
        return str(caught.exception)

    def test_models_reports_a_tunnel_html_page(self):
        message = self._error(
            "<html><body>502 Bad Gateway</body></html>", lambda client: client.models()
        )
        self.assertIn("not JSON for /models", message)
        self.assertIn("502 Bad Gateway", message)
        self.assertIn("llama-server has finished loading", message)

    def test_chat_message_reports_a_cut_reply(self):
        message = self._error(
            '{"choices": [{"mess',
            lambda client: client.chat_message([{"role": "user", "content": "hi"}]),
        )
        self.assertIn("not JSON for /chat/completions", message)
        self.assertIn('{"choices": [{"mess', message)
        self.assertIn("llama-server has finished loading", message)


if __name__ == "__main__":
    unittest.main()
