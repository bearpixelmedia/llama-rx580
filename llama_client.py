#!/usr/bin/env python3
"""Client for a locally hosted llama.cpp ``llama-server``.

Configuration comes from the environment, so the same code works against
``http://127.0.0.1:8080/v1`` or a tunnel URL:

    LLAMA_BASE_URL   OpenAI-compatible base URL (default http://127.0.0.1:8080/v1)
    LLAMA_API_KEY    the key llama-server was started with (required)
    LLAMA_MODEL      model id to send (optional; llama-server serves what it loaded)

A 502/503 from a tunnel that is still starting, or a server that is still
loading, is retried once after a short delay before it is reported.

Standard library only, so there is nothing to install:

    python llama_client.py "explain what a ring buffer is"
    python llama_client.py --no-stream "count to five"
    python llama_client.py --models
    python llama_client.py --self-check

To let the model call tools (llama-server needs --jinja, and the model needs a
tool-capable chat template, as Qwen3 and Llama 3.1 have):

    tools = [function_tool(
        "get_weather",
        "Current weather for a city.",
        {"type": "object",
         "properties": {"city": {"type": "string"}},
         "required": ["city"]})]

    message = client.chat_message(
        [{"role": "user", "content": "Weather in Lisbon?"}], tools=tools)

    for call_id, name, arguments in tool_calls(message):
        result = run_my_tool(name, arguments)          # your code
        messages.append(tool_result_message(call_id, result))

From another script:

    from llama_client import LlamaClient
    print(LlamaClient().chat([{"role": "user", "content": "hi"}]))
"""

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.request
from typing import Any, Dict, Iterable, Iterator, List, Optional, Tuple

DEFAULT_BASE_URL = "http://127.0.0.1:8080/v1"
DEFAULT_TIMEOUT = 600.0

# A tunnel that is starting answers 502, and a server that is still loading the
# model answers 503, so both are worth one more try.
RETRY_STATUS_CODES = (502, 503)
RETRY_DELAY_SECONDS = 2.0

DEFAULT_TOOL_CHOICE = "auto"


class LlamaError(RuntimeError):
    """The server is unreachable, rejected the key, or returned an error."""


def normalize_base_url(raw: Optional[str]) -> str:
    """Accept a bare host, a tunnel root, or a full /v1 URL."""
    url = (raw or "").strip() or DEFAULT_BASE_URL
    url = url.rstrip("/")
    if not url.endswith("/v1"):
        url += "/v1"
    return url


def function_tool(
    name: str,
    description: str,
    parameters: Dict[str, Any],
    strict: bool = False,
) -> Dict[str, Any]:
    """An OpenAI-style tool definition for ``chat_message(tools=...)``."""
    function: Dict[str, Any] = {
        "name": name,
        "description": description,
        "parameters": parameters,
    }
    if strict:
        function["strict"] = True
    return {"type": "function", "function": function}


def tool_result_message(call_id: Optional[str], content: str) -> Dict[str, Any]:
    """The ``tool`` message that answers one entry of ``tool_calls``."""
    return {"role": "tool", "tool_call_id": call_id, "content": content}


def tool_calls(
    message: Dict[str, Any],
) -> List[Tuple[Optional[str], Optional[str], Any]]:
    """``(id, name, arguments)`` per call; arguments stays text if it will not parse."""
    calls: List[Tuple[Optional[str], Optional[str], Any]] = []
    for call in message.get("tool_calls") or []:
        function = call.get("function") or {}
        raw = function.get("arguments")
        arguments: Any = {}
        if isinstance(raw, str):
            try:
                arguments = json.loads(raw)
            except ValueError:
                arguments = raw
        elif raw is not None:
            arguments = raw
        calls.append((call.get("id"), function.get("name"), arguments))
    return calls


def stream_pieces(lines: Iterable[Any]) -> Iterator[str]:
    """The text pieces in a streamed reply's ``data:`` lines.

    Blank lines and comments are ignored, ``[DONE]`` ends the reply, and a frame
    that is not JSON is skipped rather than failing the whole stream.
    """
    for raw_line in lines:
        if isinstance(raw_line, bytes):
            line = raw_line.decode("utf-8", "replace")
        else:
            line = str(raw_line)
        line = line.strip()
        if not line.startswith("data:"):
            continue
        chunk = line[len("data:"):].strip()
        if chunk == "[DONE]":
            return
        try:
            event = json.loads(chunk)
        except ValueError:
            continue
        for choice in event.get("choices") or []:
            piece = (choice.get("delta") or {}).get("content")
            if piece:
                yield piece


def _json_body(response, path: str) -> Any:
    """Parse a reply body, explaining it when it is not JSON at all.

    A tunnel that is still starting, a proxy landing page or a cut connection
    can answer 200 with HTML or with half a reply, and ``json.loads`` would
    raise a bare ``JSONDecodeError`` there. Report it as a server error instead.
    """
    body = response.read().decode("utf-8", "replace")
    try:
        return json.loads(body)
    except ValueError:
        preview = body.strip().replace("\n", " ")[:200] or "(empty body)"
        raise LlamaError(
            "server returned something that is not JSON for {}: {} "
            "(a tunnel or proxy that is still starting can do this; check "
            "LLAMA_BASE_URL, and that llama-server has finished loading)".format(
                path, preview
            )
        ) from None


class LlamaClient:
    def __init__(
        self,
        base_url: Optional[str] = None,
        api_key: Optional[str] = None,
        model: Optional[str] = None,
        timeout: float = DEFAULT_TIMEOUT,
    ) -> None:
        self.base_url = normalize_base_url(
            base_url if base_url is not None else os.environ.get("LLAMA_BASE_URL")
        )
        key = api_key if api_key is not None else os.environ.get("LLAMA_API_KEY")
        if not key or not key.strip():
            raise LlamaError(
                "LLAMA_API_KEY is not set. Export the key llama-server was started "
                "with (it is stored in api-key.txt in the install folder)."
            )
        self.api_key = key.strip()
        resolved_model = model if model is not None else os.environ.get("LLAMA_MODEL")
        self.model = (resolved_model or "").strip() or None
        self.timeout = timeout

    # -- HTTP ------------------------------------------------------------

    def _open(self, path: str, payload: Optional[Dict[str, Any]], stream: bool):
        url = self.base_url + path
        data = json.dumps(payload).encode("utf-8") if payload is not None else None
        request = urllib.request.Request(
            url, data=data, method="POST" if data is not None else "GET"
        )
        request.add_header("Authorization", "Bearer " + self.api_key)
        request.add_header("Content-Type", "application/json")
        if stream:
            request.add_header("Accept", "text/event-stream")

        for attempt in (1, 2):
            try:
                return urllib.request.urlopen(request, timeout=self.timeout)
            except urllib.error.HTTPError as error:
                body = error.read().decode("utf-8", "replace").strip()

                if error.code in RETRY_STATUS_CODES and attempt == 1:
                    time.sleep(RETRY_DELAY_SECONDS)
                    continue

                hint = " (check LLAMA_API_KEY)" if error.code in (401, 403) else ""
                suffix = ""
                if error.code in RETRY_STATUS_CODES:
                    suffix = (
                        " (retried once after {:g} s; a tunnel that is "
                        "starting looks like this)"
                    ).format(RETRY_DELAY_SECONDS)

                raise LlamaError("{} {}{}: {}{}".format(error.code, url, hint, body, suffix)) from None
            except urllib.error.URLError as error:
                raise LlamaError(
                    "cannot reach {} ({}). Is llama-server running, and is "
                    "LLAMA_BASE_URL correct?".format(url, error.reason)
                ) from None

    def _body(
        self,
        messages: List[Dict[str, str]],
        temperature: float,
        max_tokens: Optional[int],
        model: Optional[str],
        stream: bool,
    ) -> Dict[str, Any]:
        payload: Dict[str, Any] = {
            "messages": list(messages),
            "temperature": temperature,
            "stream": stream,
        }
        resolved = (model or self.model or "").strip()
        if resolved:
            payload["model"] = resolved
        if max_tokens is not None:
            payload["max_tokens"] = max_tokens
        return payload

    # -- API -------------------------------------------------------------

    def models(self) -> List[str]:
        """Model ids the server reports."""
        with self._open("/models", None, False) as response:
            payload = _json_body(response, "/models")
        return [item.get("id") for item in payload.get("data", []) if item.get("id")]

    def chat_message(
        self,
        messages: List[Dict[str, Any]],
        temperature: float = 0.7,
        max_tokens: Optional[int] = None,
        model: Optional[str] = None,
        tools: Optional[List[Dict[str, Any]]] = None,
        tool_choice: Optional[str] = None,
    ) -> Dict[str, Any]:
        """The raw assistant message, including any ``tool_calls``.

        Pass ``tools`` (see ``function_tool``) to let the model call them, then
        answer each call with ``tool_result_message`` and ask again.
        """
        payload = self._body(messages, temperature, max_tokens, model, stream=False)
        if tools:
            payload["tools"] = list(tools)
            payload["tool_choice"] = tool_choice or DEFAULT_TOOL_CHOICE

        with self._open("/chat/completions", payload, False) as response:
            data = _json_body(response, "/chat/completions")

        choices = data.get("choices") or []
        if not choices:
            raise LlamaError(
                "server returned no choices: " + json.dumps(data)[:500]
            )

        message = choices[0].get("message") or {}
        if not isinstance(message, dict):
            raise LlamaError(
                "server returned an unexpected message: " + json.dumps(message)[:500]
            )
        return message

    def chat(
        self,
        messages: List[Dict[str, Any]],
        temperature: float = 0.7,
        max_tokens: Optional[int] = None,
        model: Optional[str] = None,
        tools: Optional[List[Dict[str, Any]]] = None,
        tool_choice: Optional[str] = None,
    ) -> str:
        """One complete reply as text.

        With ``tools`` this is the text only; use ``chat_message`` when you need
        the ``tool_calls`` as well.
        """
        message = self.chat_message(
            messages, temperature, max_tokens, model, tools, tool_choice
        )
        content = message.get("content")
        return content if isinstance(content, str) else ""

    def stream_chat(
        self,
        messages: List[Dict[str, str]],
        temperature: float = 0.7,
        max_tokens: Optional[int] = None,
        model: Optional[str] = None,
    ) -> Iterator[str]:
        """Yield the reply in pieces as the server produces it."""
        payload = self._body(messages, temperature, max_tokens, model, stream=True)
        response = self._open("/chat/completions", payload, True)
        try:
            for piece in stream_pieces(response):
                yield piece
        finally:
            response.close()


SELF_CHECK_PROMPT = "What is the weather in Lisbon right now? Use the get_weather tool."

SELF_CHECK_RESULT = '{"city": "Lisbon", "temperature_c": 21, "conditions": "sunny"}'

SELF_CHECK_TOOLS = [
    function_tool(
        "get_weather",
        "Current weather for a city.",
        {
            "type": "object",
            "properties": {"city": {"type": "string", "description": "City name"}},
            "required": ["city"],
        },
    )
]


def self_check(client: Optional[LlamaClient] = None) -> bool:
    """Ask the model to call a tool and report whether it actually did."""
    client = client or LlamaClient()
    print("base URL : {}".format(client.base_url))

    try:
        names = client.models()
    except LlamaError as error:
        print("error    : {}".format(error))
        return False
    print("models   : {}".format(", ".join(names) or "(none reported)"))

    print("asking   : {}".format(SELF_CHECK_PROMPT))
    try:
        message = client.chat_message(
            [{"role": "user", "content": SELF_CHECK_PROMPT}],
            tools=SELF_CHECK_TOOLS,
            temperature=0.0,
        )
    except LlamaError as error:
        print("error    : {}".format(error))
        return False

    parsed = tool_calls(message)
    if not parsed:
        answered = (message.get("content") or "").strip().replace("\n", " ")
        print("result   : no tool call")
        if answered:
            print("answered : {}".format(answered[:200]))
        print(
            "hint     : start llama-server with --jinja, and use a model whose "
            "chat template supports tools (Qwen3 and Llama 3.1 do)"
        )
        return False

    for call_id, name, arguments in parsed:
        shown = arguments if isinstance(arguments, str) else json.dumps(arguments)
        print("call     : {}({})".format(name, shown))
        print("call id  : {}".format(call_id))

    if any(name != "get_weather" for _, name, _ in parsed):
        print("result   : called something other than get_weather")
        return False

    if not any(
        isinstance(arguments, dict) and "city" in arguments
        for _, _, arguments in parsed
    ):
        print("result   : get_weather was called without a usable city argument")
        return False

    print("result   : the model called the tool")
    print("feeding  : {}".format(SELF_CHECK_RESULT))

    follow_up_messages: List[Dict[str, Any]] = [
        {"role": "user", "content": SELF_CHECK_PROMPT},
        message,
    ]
    for call_id, _, _ in parsed:
        follow_up_messages.append(tool_result_message(call_id, SELF_CHECK_RESULT))

    try:
        follow_up = client.chat_message(
            follow_up_messages, tools=SELF_CHECK_TOOLS, temperature=0.0
        )
    except LlamaError as error:
        print("error    : {}".format(error))
        return False

    answer = (follow_up.get("content") or "").strip()
    if not answer:
        print("result   : no text answer after the tool result")
        if follow_up.get("tool_calls"):
            print("note     : it called a tool again instead of answering")
        return False

    print("answered : {}".format(answer[:200].replace("\n", " ")))
    print("result   : ok, the model called the tool and answered with the result")
    return True


def build_parser() -> argparse.ArgumentParser:
    """The command-line parser; check_examples.py checks the docs against it."""
    parser = argparse.ArgumentParser(
        prog="llama_client.py",
        description="Ask the local llama-server a question.",
    )
    parser.add_argument("prompt", nargs="*", help="text to send as one user message")
    parser.add_argument("--system", default=None, help="optional system message")
    parser.add_argument("--model", default=None, help="override LLAMA_MODEL")
    parser.add_argument(
        "--no-stream", dest="stream", action="store_false", help="wait for the whole reply"
    )
    parser.add_argument(
        "--models", action="store_true", help="list the models the server reports"
    )
    parser.add_argument(
        "--self-check",
        action="store_true",
        help="check that the model calls a tool and then answers with its result",
    )
    return parser


def main(argv: Optional[List[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    try:
        client = LlamaClient(model=args.model)

        if args.self_check:
            return 0 if self_check(client) else 1

        if args.models:
            for name in client.models():
                print(name)
            return 0

        prompt = " ".join(args.prompt).strip()
        if not prompt:
            parser.error("give a prompt, or pass --models or --self-check")

        messages: List[Dict[str, str]] = []
        if args.system:
            messages.append({"role": "system", "content": args.system})
        messages.append({"role": "user", "content": prompt})

        if args.stream:
            for piece in client.stream_chat(messages):
                sys.stdout.write(piece)
                sys.stdout.flush()
            sys.stdout.write("\n")
        else:
            print(client.chat(messages))
        return 0
    except LlamaError as error:
        print("error: {}".format(error), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
