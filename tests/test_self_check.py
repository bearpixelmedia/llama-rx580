#!/usr/bin/env python3
"""Unit tests for llama_client.py's self_check(): every branch it can report.

    python -m unittest discover -s tests -v

These are the messages a user reads when setup is wrong, so each one is checked
against a fake client: no server, no key and no network are involved.
"""

import contextlib
import io
import unittest

from llama_client import (
    SELF_CHECK_RESULT,
    SELF_CHECK_TOOLS,
    LlamaError,
    self_check,
)


def _call_message(name="get_weather", arguments='{"city": "Lisbon"}', call_id="call_1"):
    """One assistant message asking for a tool call."""
    return {
        "role": "assistant",
        "content": None,
        "tool_calls": [
            {
                "id": call_id,
                "type": "function",
                "function": {"name": name, "arguments": arguments},
            }
        ],
    }


def _answer_message(content="It is 21 C and sunny in Lisbon."):
    return {"role": "assistant", "content": content}


class _FakeClient:
    """Stands in for LlamaClient: canned replies, and a record of the calls."""

    def __init__(self, models=("llama-rx580",), replies=()):
        self.base_url = "http://127.0.0.1:8080/v1"
        self._models = models
        self._replies = list(replies)
        self.calls = []

    def models(self):
        self.calls.append(("models",))
        if isinstance(self._models, Exception):
            raise self._models
        return list(self._models)

    def chat_message(self, messages, tools=None, temperature=None):
        self.calls.append(("chat_message", list(messages), tools, temperature))
        reply = self._replies.pop(0)
        if isinstance(reply, Exception):
            raise reply
        return reply


class SelfCheckTest(unittest.TestCase):
    """self_check()'s branches, each through the fake client."""

    def _run(self, client):
        """Run self_check(); return (result, everything it printed)."""
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            result = self_check(client)
        return result, out.getvalue()

    def test_tool_call_then_answer_reports_ok(self):
        client = _FakeClient(replies=[_call_message(), _answer_message()])
        result, out = self._run(client)

        self.assertTrue(result)
        self.assertIn("base URL : http://127.0.0.1:8080/v1", out)
        self.assertIn("models   : llama-rx580", out)
        self.assertIn('call     : get_weather({"city": "Lisbon"})', out)
        self.assertIn("call id  : call_1", out)
        self.assertIn("feeding  : " + SELF_CHECK_RESULT, out)
        self.assertIn("answered : It is 21 C and sunny in Lisbon.", out)
        self.assertIn(
            "result   : ok, the model called the tool and answered with the result",
            out,
        )

        self.assertEqual(client.calls[0], ("models",))
        _, messages, tools, temperature = client.calls[1]
        self.assertIs(tools, SELF_CHECK_TOOLS)
        self.assertEqual(temperature, 0.0)
        self.assertEqual(messages[-1]["role"], "user")

        _, follow_up, tools, temperature = client.calls[2]
        self.assertIs(tools, SELF_CHECK_TOOLS)
        self.assertEqual(temperature, 0.0)
        self.assertEqual(
            follow_up[2],
            {"role": "tool", "tool_call_id": "call_1", "content": SELF_CHECK_RESULT},
        )

    def test_no_tool_call_points_at_jinja_and_returns_false(self):
        client = _FakeClient(replies=[_answer_message("I cannot use tools.")])
        result, out = self._run(client)

        self.assertFalse(result)
        self.assertIn("result   : no tool call", out)
        self.assertIn("answered : I cannot use tools.", out)
        self.assertIn("hint     : start llama-server with --jinja", out)
        self.assertIn("Qwen3 and Llama 3.1 do", out)
        self.assertEqual(len(client.calls), 2)

    def test_wrong_tool_is_named(self):
        client = _FakeClient(replies=[_call_message(name="get_time")])
        result, out = self._run(client)

        self.assertFalse(result)
        self.assertIn("call     : get_time(", out)
        self.assertIn("result   : called something other than get_weather", out)
        self.assertEqual(len(client.calls), 2)

    def test_get_weather_without_a_city_is_called_unusable(self):
        client = _FakeClient(replies=[_call_message(arguments='{"town": "Lisbon"}')])
        result, out = self._run(client)

        self.assertFalse(result)
        self.assertIn(
            "result   : get_weather was called without a usable city argument", out
        )
        self.assertEqual(len(client.calls), 2)

    def test_second_tool_call_instead_of_an_answer_is_noted(self):
        client = _FakeClient(
            replies=[_call_message(), _call_message(call_id="call_2")]
        )
        result, out = self._run(client)

        self.assertFalse(result)
        self.assertIn("result   : no text answer after the tool result", out)
        self.assertIn("note     : it called a tool again instead of answering", out)
        self.assertEqual(len(client.calls), 3)

    def test_empty_answer_without_another_call_has_no_note(self):
        client = _FakeClient(replies=[_call_message(), {"tool_calls": []}])
        result, out = self._run(client)

        self.assertFalse(result)
        self.assertIn("result   : no text answer after the tool result", out)
        self.assertNotIn("note     :", out)

    def test_models_error_is_reported_and_chat_is_skipped(self):
        client = _FakeClient(models=LlamaError("401 (check LLAMA_API_KEY)"))
        result, out = self._run(client)

        self.assertFalse(result)
        self.assertIn("error    : 401 (check LLAMA_API_KEY)", out)
        self.assertEqual(client.calls, [("models",)])

    def test_chat_error_is_reported(self):
        client = _FakeClient(replies=[LlamaError("cannot reach the server")])
        result, out = self._run(client)

        self.assertFalse(result)
        self.assertIn("error    : cannot reach the server", out)
        self.assertNotIn("result   :", out)
        self.assertEqual(len(client.calls), 2)

    def test_follow_up_error_is_reported(self):
        client = _FakeClient(replies=[_call_message(), LlamaError("502 loading")])
        result, out = self._run(client)

        self.assertFalse(result)
        self.assertIn("error    : 502 loading", out)
        self.assertNotIn("result   : ok", out)
        self.assertEqual(len(client.calls), 3)


if __name__ == "__main__":
    unittest.main()
