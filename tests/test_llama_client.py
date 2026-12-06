#!/usr/bin/env python3
"""Unit tests for llama_client.py's helpers and request errors.

    python -m unittest discover -s tests -v

No server and no network: base-URL normalisation, tool-call extraction and the
SSE frame splitter are pure functions, and the request error paths run against
a fake opener, so everything here is checked without a llama-server.
"""

import io
import json
import os
import unittest
import urllib.error
from unittest import mock

from llama_client import (
    DEFAULT_BASE_URL,
    RETRY_DELAY_SECONDS,
    LlamaClient,
    LlamaError,
    normalize_base_url,
    stream_pieces,
    tool_calls,
)


class NormalizeBaseUrlTest(unittest.TestCase):
    def test_missing_or_blank_falls_back_to_default(self):
        for raw in (None, "", "   ", "\t"):
            with self.subTest(raw=raw):
                self.assertEqual(normalize_base_url(raw), DEFAULT_BASE_URL)

    def test_bare_host_gets_v1(self):
        self.assertEqual(
            normalize_base_url("http://127.0.0.1:8080"), "http://127.0.0.1:8080/v1"
        )

    def test_trailing_slash_before_v1(self):
        self.assertEqual(
            normalize_base_url("http://127.0.0.1:8080/"), "http://127.0.0.1:8080/v1"
        )

    def test_v1_url_is_left_alone(self):
        self.assertEqual(
            normalize_base_url("http://127.0.0.1:8080/v1"), "http://127.0.0.1:8080/v1"
        )

    def test_v1_with_trailing_slash_drops_the_slash(self):
        self.assertEqual(
            normalize_base_url("http://127.0.0.1:8080/v1/"), "http://127.0.0.1:8080/v1"
        )

    def test_surrounding_whitespace_is_trimmed(self):
        self.assertEqual(normalize_base_url("  https://host/v1  "), "https://host/v1")

    def test_tunnel_root_gets_v1(self):
        self.assertEqual(
            normalize_base_url("https://blue-cat.trycloudflare.com"),
            "https://blue-cat.trycloudflare.com/v1",
        )

    def test_other_path_gets_v1_appended(self):
        self.assertEqual(
            normalize_base_url("https://host/openai"), "https://host/openai/v1"
        )


class ToolCallsTest(unittest.TestCase):
    def test_messages_without_tool_calls(self):
        self.assertEqual(tool_calls({}), [])
        self.assertEqual(tool_calls({"tool_calls": None}), [])
        self.assertEqual(tool_calls({"tool_calls": []}), [])
        self.assertEqual(tool_calls({"role": "assistant", "content": "hi"}), [])

    def test_json_arguments_are_parsed(self):
        message = {
            "tool_calls": [
                {
                    "id": "call_1",
                    "type": "function",
                    "function": {"name": "get_weather", "arguments": '{"city": "Lisbon"}'},
                }
            ]
        }
        self.assertEqual(
            tool_calls(message), [("call_1", "get_weather", {"city": "Lisbon"})]
        )

    def test_unparseable_arguments_stay_text(self):
        message = {
            "tool_calls": [{"id": "c", "function": {"name": "f", "arguments": "{city:"}}]
        }
        self.assertEqual(tool_calls(message), [("c", "f", "{city:")])

    def test_arguments_already_an_object_are_kept(self):
        message = {
            "tool_calls": [{"id": "c", "function": {"name": "f", "arguments": {"a": 1}}}]
        }
        self.assertEqual(tool_calls(message), [("c", "f", {"a": 1})])

    def test_missing_arguments_become_an_empty_dict(self):
        message = {"tool_calls": [{"id": "c", "function": {"name": "f"}}]}
        self.assertEqual(tool_calls(message), [("c", "f", {})])

    def test_missing_fields_come_back_as_none(self):
        message = {"tool_calls": [{"function": {"arguments": "{}"}}]}
        self.assertEqual(tool_calls(message), [(None, None, {})])

    def test_every_call_and_its_order(self):
        message = {
            "tool_calls": [
                {"id": "a", "function": {"name": "f", "arguments": "{}"}},
                {"id": "b", "function": {"name": "g", "arguments": '{"x": 2}'}},
            ]
        }
        calls = tool_calls(message)
        self.assertEqual([call[0] for call in calls], ["a", "b"])
        self.assertEqual([call[1] for call in calls], ["f", "g"])
        self.assertEqual(calls[1][2], {"x": 2})


class StreamPiecesTest(unittest.TestCase):
    def test_pieces_come_back_in_order(self):
        lines = [
            'data: {"choices": [{"delta": {"role": "assistant"}}]}\n',
            "\n",
            'data: {"choices": [{"delta": {"content": "Hel"}}]}\n',
            'data: {"choices": [{"delta": {"content": "lo"}}]}\n',
            "data: [DONE]\n",
        ]
        self.assertEqual(list(stream_pieces(lines)), ["Hel", "lo"])

    def test_anything_after_done_is_ignored(self):
        lines = [
            'data: {"choices": [{"delta": {"content": "a"}}]}',
            "data: [DONE]",
            'data: {"choices": [{"delta": {"content": "b"}}]}',
        ]
        self.assertEqual(list(stream_pieces(lines)), ["a"])

    def test_comments_and_other_events_are_skipped(self):
        lines = [
            ": ping",
            "event: message",
            "",
            "id: 7",
            'data: {"choices": [{"delta": {"content": "x"}}]}',
        ]
        self.assertEqual(list(stream_pieces(lines)), ["x"])

    def test_malformed_frame_is_skipped(self):
        lines = [
            'data: {"choices": [}',
            'data: {"choices": [{"delta": {"content": "x"}}]}',
        ]
        self.assertEqual(list(stream_pieces(lines)), ["x"])

    def test_bytes_and_text_lines_are_both_accepted(self):
        lines = [
            b'data: {"choices": [{"delta": {"content": "a"}}]}\n',
            'data: {"choices": [{"delta": {"content": "b"}}]}\n',
        ]
        self.assertEqual(list(stream_pieces(lines)), ["a", "b"])

    def test_space_after_data_is_ignored(self):
        lines = ['data:   {"choices": [{"delta": {"content": "x"}}]}']
        self.assertEqual(list(stream_pieces(lines)), ["x"])

    def test_frames_without_text_contribute_nothing(self):
        lines = [
            'data: {"id": "x"}',
            'data: {"choices": []}',
            'data: {"choices": [{"delta": {}}]}',
            'data: {"choices": [{"delta": {"content": ""}}]}',
        ]
        self.assertEqual(list(stream_pieces(lines)), [])

    def test_every_choice_in_one_frame_is_used(self):
        lines = [
            'data: {"choices": [{"delta": {"content": "a"}},'
            ' {"delta": {"content": "b"}}]}'
        ]
        self.assertEqual(list(stream_pieces(lines)), ["a", "b"])


class _FakeResponse:
    def __init__(self, lines):
        self._lines = lines
        self.closed = False

    def __iter__(self):
        return iter(self._lines)

    def close(self):
        self.closed = True


class StreamChatTest(unittest.TestCase):
    def test_stream_chat_uses_the_splitter_and_closes_the_response(self):
        client = LlamaClient(api_key="test-key", base_url="http://127.0.0.1:8080")
        response = _FakeResponse(
            [b'data: {"choices": [{"delta": {"content": "hi"}}]}\n', b"data: [DONE]\n"]
        )
        seen = {}

        def fake_open(path, payload, stream):
            seen["path"] = path
            seen["payload"] = payload
            seen["stream"] = stream
            return response

        client._open = fake_open
        pieces = list(client.stream_chat([{"role": "user", "content": "hello"}]))

        self.assertEqual(pieces, ["hi"])
        self.assertEqual(seen["path"], "/chat/completions")
        self.assertIs(seen["stream"], True)
        self.assertIs(seen["payload"]["stream"], True)
        self.assertTrue(response.closed)


def _http_error(code, body=""):
    """An HTTPError carrying a readable body, as urlopen raises it."""
    return urllib.error.HTTPError(
        "http://127.0.0.1:8080/v1/chat/completions",
        code,
        "error",
        None,
        io.BytesIO(body.encode("utf-8")),
    )


class OpenErrorTest(unittest.TestCase):
    """_open's messages and its single retry, with no server involved."""

    def _call(self, side_effect, stream=False):
        """Call _open against a faked urlopen; (result or error, opener, sleeper)."""
        client = LlamaClient(api_key="test-key", base_url="http://127.0.0.1:8080")
        with mock.patch(
            "llama_client.urllib.request.urlopen", side_effect=side_effect
        ) as opener:
            with mock.patch("llama_client.time.sleep") as sleeper:
                try:
                    result = client._open("/chat/completions", {"messages": []}, stream)
                except LlamaError as error:
                    result = error
        return result, opener, sleeper

    def test_401_tells_you_to_check_the_key(self):
        error, opener, sleeper = self._call([_http_error(401, "unauthorized")])
        self.assertEqual(
            str(error),
            "401 http://127.0.0.1:8080/v1/chat/completions "
            "(check LLAMA_API_KEY): unauthorized",
        )
        self.assertEqual(opener.call_count, 1)
        sleeper.assert_not_called()

    def test_403_gets_the_same_hint(self):
        error, opener, sleeper = self._call([_http_error(403, "forbidden")])
        self.assertIn("(check LLAMA_API_KEY)", str(error))
        self.assertEqual(opener.call_count, 1)
        sleeper.assert_not_called()

    def test_other_errors_have_no_hint_and_no_retry(self):
        error, opener, sleeper = self._call([_http_error(500, "boom")])
        self.assertEqual(
            str(error), "500 http://127.0.0.1:8080/v1/chat/completions: boom"
        )
        self.assertEqual(opener.call_count, 1)
        sleeper.assert_not_called()

    def test_502_is_retried_once_then_the_second_reply_is_used(self):
        response = object()
        result, opener, sleeper = self._call([_http_error(502, "starting"), response])
        self.assertIs(result, response)
        self.assertEqual(opener.call_count, 2)
        sleeper.assert_called_once_with(RETRY_DELAY_SECONDS)

    def test_503_is_retried_once_too(self):
        response = object()
        result, opener, sleeper = self._call([_http_error(503, "loading"), response])
        self.assertIs(result, response)
        self.assertEqual(opener.call_count, 2)
        sleeper.assert_called_once_with(RETRY_DELAY_SECONDS)

    def test_502_twice_reports_the_retry_and_gives_up(self):
        error, opener, sleeper = self._call(
            [_http_error(502, "a"), _http_error(502, "b")]
        )
        self.assertEqual(
            str(error),
            "502 http://127.0.0.1:8080/v1/chat/completions: b "
            "(retried once after 2 s; a tunnel that is starting looks like this)",
        )
        self.assertEqual(opener.call_count, 2)
        sleeper.assert_called_once_with(RETRY_DELAY_SECONDS)

    def test_unreachable_server_is_explained(self):
        error, opener, _ = self._call([urllib.error.URLError("connection refused")])
        self.assertEqual(
            str(error),
            "cannot reach http://127.0.0.1:8080/v1/chat/completions "
            "(connection refused). Is llama-server running, and is "
            "LLAMA_BASE_URL correct?",
        )
        self.assertEqual(opener.call_count, 1)


class MissingKeyTest(unittest.TestCase):
    """The constructor refuses to build a client with no key."""

    def test_blank_or_missing_key_is_refused(self):
        for key in ("", "   ", "\t", None):
            with self.subTest(key=key):
                with mock.patch.dict(os.environ, {}, clear=True):
                    with self.assertRaises(LlamaError) as caught:
                        LlamaClient(api_key=key, base_url="http://127.0.0.1:8080")
                self.assertIn("LLAMA_API_KEY is not set", str(caught.exception))

    def test_key_from_the_environment_is_stripped(self):
        with mock.patch.dict(os.environ, {"LLAMA_API_KEY": "  env-key  "}, clear=True):
            client = LlamaClient(base_url="http://127.0.0.1:8080")
        self.assertEqual(client.api_key, "env-key")


class _FakeBody:
    """What urlopen returns for a non-streaming call."""

    def __init__(self, payload):
        self._payload = json.dumps(payload).encode("utf-8")

    def read(self):
        return self._payload

    def __enter__(self):
        return self

    def __exit__(self, *exc_info):
        return False


class ChatMessageTest(unittest.TestCase):
    """chat_message's reply handling, good and bad, through the fake opener."""

    def _message(self, payload):
        client = LlamaClient(api_key="test-key", base_url="http://127.0.0.1:8080")
        with mock.patch(
            "llama_client.urllib.request.urlopen", return_value=_FakeBody(payload)
        ):
            return client.chat_message([{"role": "user", "content": "hi"}])

    def test_well_formed_reply_returns_the_assistant_message(self):
        message = {"role": "assistant", "content": "hi there", "tool_calls": []}
        self.assertEqual(self._message({"choices": [{"message": message}]}), message)

    def test_reply_without_choices_is_an_error(self):
        for payload in ({"choices": []}, {"id": "x"}):
            with self.subTest(payload=payload):
                with self.assertRaises(LlamaError) as caught:
                    self._message(payload)
                self.assertTrue(
                    str(caught.exception).startswith("server returned no choices: ")
                )
                self.assertIn(json.dumps(payload), str(caught.exception))

    def test_non_object_message_is_an_error(self):
        with self.assertRaises(LlamaError) as caught:
            self._message({"choices": [{"message": "not an object"}]})
        self.assertEqual(
            str(caught.exception),
            'server returned an unexpected message: "not an object"',
        )


if __name__ == "__main__":
    unittest.main()
