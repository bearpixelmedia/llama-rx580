#!/usr/bin/env python3
"""Unit tests for the pure helpers in llama_client.py.

    python -m unittest discover -s tests -v

No server and no network: base-URL normalisation, tool-call extraction and the
SSE frame splitter are all pure functions, so they can be checked directly.
"""

import unittest

from llama_client import (
    DEFAULT_BASE_URL,
    LlamaClient,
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


if __name__ == "__main__":
    unittest.main()
