#!/usr/bin/env python3
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team
"""Exercise the bundled model pipe. Default is loopback only. --live requires explicit opt-in."""
import argparse
import concurrent.futures
import json
import os
import pathlib
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PROFILES = {
    "openai_responses": ("OPENAI", "https://api.openai.com/v1"),
    "deepseek_responses": ("DEEPSEEK", "https://api.deepseek.com"),
    "deepseek_chat": ("DEEPSEEK", "https://api.deepseek.com"),
    "kimi_responses": ("KIMI", "https://api.moonshot.cn/v1"),
    "glm_responses": ("GLM", "https://open.bigmodel.cn/api/v1"),
    "kimi_chat": ("KIMI", "https://api.moonshot.cn/v1"),
    "glm_chat": ("GLM", "https://open.bigmodel.cn/api/paas/v4"),
    "anthropic_messages": ("ANTHROPIC", "https://api.anthropic.com/v1"),
    "gemini_generate_content": ("GEMINI", "https://generativelanguage.googleapis.com/v1beta"),
}
LOCAL = [*PROFILES, "auto_responses", "responses_compatible", "chat_compatible", "gpt"]


def invoke(host, provider, url, key, model, items, tools, live=False, window=0):
    header = dict(provider=provider, base_url=url, api_key=key, revision="smoke",
                  window=window, reserve=0,
                  estimator="json", timeout_ms=45000)
    body = dict(model=model, input=items, tools=tools, stream=True)
    if provider == "anthropic_messages":
        body["max_output_tokens"] = 12_345  # Published by the test provider, mandatory for Messages.
    if live:
        # A paid smoke check explicitly asks for a short reply.
        body["max_output_tokens"] = 256
    env = {k: v for k, v in os.environ.items() if not k.endswith("_API_KEY")}
    result = subprocess.run([host, "--model-request-stdio"], timeout=55, check=True,
                            input=json.dumps(header) + "\n" + json.dumps(body),
                            env=env, capture_output=True, text=True)
    events = [json.loads(line) for line in result.stdout.splitlines()]
    if not events or events[-1].get("status") != "completed":
        raise RuntimeError(f"{provider} failed: {events[-1].get('error') if events else 'no output'}")
    if not live:
        assert key not in result.stdout and key not in result.stderr
    return events[-1], "".join(e.get("delta", "") for e in events)


class Provider(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, obj, status=200, retry_after=None):
        if isinstance(obj, bytes):
            data, mime = obj, "text/html"
        elif isinstance(obj, list):
            data = "".join(f"data: {json.dumps(e)}\n\n" for e in obj).encode()
            mime = "text/event-stream"
        else:
            data = json.dumps(obj).encode()
            mime = "application/json"
        self.send_response(status)
        if retry_after is not None:
            self.send_header("Retry-After", str(retry_after))
        self.send_header("content-type", mime)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        profile = self.path.split("/")[1]
        endpoint = self.path[len(profile)+1:]
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        if profile in {"slow-tool", "silent-tool", "silent-headers"}:
            assert endpoint == "/responses" and body["stream"]
            if profile == "silent-headers":
                time.sleep(2)
                return
            self.send_response(200)
            self.send_header("content-type", "text/event-stream")
            self.end_headers()
            def send_event(kind, **fields):
                event = dict(type="response." + kind, **fields)
                self.wfile.write(f"data: {json.dumps(event)}\n\n".encode())
                self.wfile.flush()
            item = dict(type="function_call", id="fc", name="work", call_id="call", arguments="")
            send_event("output_item.added", output_index=0, item=item)
            if profile == "silent-tool":
                time.sleep(2)
                return
            # Only tool arguments arrive, for longer than the inactivity window.
            for piece in '{"step":1}':
                time.sleep(0.16)
                item["arguments"] += piece
                send_event("function_call_arguments.delta", output_index=0, item_id="fc", delta=piece)
            send_event("completed", response=dict(id="resp", status="completed", output=[item]))
            return
        if profile == "error-520":
            return self.send(dict(error=dict(message="<html><head>private-provider-detail</head></html>")), 520)
        if profile == "rate-page":
            return self.send(b"<html>private-provider-detail</html>", 429)
        if profile == "auth-timeout":
            return self.send(dict(error=dict(message="timeout private-provider-detail")), 401, 45)
        if profile == "quota":
            return self.send(dict(error=dict(code="insufficient_quota", message="<html>private-provider-detail</html>")), 503, 45)
        if profile == "cooldown":
            return self.send(dict(error=dict(code="auth_unavailable", message="private-provider-detail")), 503, 45)
        if profile in {"error-429", "error-500", "error-503", "error-529"}:
            status = int(profile[-3:])
            code = "rate_limit_exceeded" if status == 429 else "upstream"
            return self.send(dict(error=dict(message="private-provider-detail", code=code)), status)
        key = "mock-secret-" + profile
        wire = json.dumps(body)
        assert "_meta" not in wire and "chatos_native" not in wire
        for field in ("context_management", "compact_threshold", "context_window_tokens",
                      "output_reserve_tokens", "tool_choice", "prompt_cache_key", "reasoning", "reasoning_effort"):
            assert field not in body, (profile, field)
        # No output limit was configured. Test the final wire body, including
        # auxiliary summaries and the second turn after a tool result.
        assert "max_output_tokens" not in body and "max_completion_tokens" not in body
        assert "maxOutputTokens" not in body.get("generationConfig", {})
        assert "temperature" not in body
        if profile == "anthropic_messages":
            assert body["max_tokens"] == 12_345
        else:
            assert "max_tokens" not in body
        tool = "read" in wire and "file-result" not in wire
        if profile == "anthropic_messages":
            assert endpoint == "/messages" and self.headers["x-api-key"] == key
            assert self.headers["anthropic-version"] and "authorization" not in self.headers
            assert "anthropic-beta" not in self.headers
            if not body["stream"]:
                assert "tools" not in body
                return self.send(dict(type="message", id="summary", stop_reason="end_turn",
                                      content=[dict(type="text", text="earlier notes")]))
            events = [dict(type="message_start", message=dict(id="m", usage=dict(
                input_tokens=10, cache_read_input_tokens=2, cache_creation_input_tokens=3)))]
            if tool:
                blocks = [(dict(type="thinking", thinking=""), [
                    dict(type="thinking_delta", thinking="state"),
                    dict(type="signature_delta", signature="signed-claude")]),
                    (dict(type="tool_use", id="r", name="read", input={}), [
                        dict(type="input_json_delta", partial_json='{"file":'),
                        dict(type="input_json_delta", partial_json='"a"}')])]
            else:
                assert 'signed-claude' in wire and 'tool_result' in wire
                blocks = [(dict(type="text", text=""), [dict(type="text_delta", text="ok")])]
            for index, (block, deltas) in enumerate(blocks):
                events.append(dict(type="content_block_start", index=index, content_block=block))
                events.extend(dict(type="content_block_delta", index=index, delta=d) for d in deltas)
                events.append(dict(type="content_block_stop", index=index))
            events.append(dict(type="message_delta", delta=dict(stop_reason="tool_use" if tool else "end_turn"),
                               usage=dict(output_tokens=7)))
            events.append(dict(type="message_stop"))
            return self.send(events)
        if profile == "gemini_generate_content":
            assert self.headers["x-goog-api-key"] == key and "authorization" not in self.headers
            assert "model" not in body
            if endpoint == "/models/demo:generateContent":
                assert "tools" not in body
                return self.send(dict(candidates=[dict(content=dict(parts=[dict(text="earlier notes")]), finishReason="STOP")]))
            assert endpoint == "/models/demo:streamGenerateContent?alt=sse"
            if tool:
                part = dict(functionCall=dict(name="read", args={"file": "a"}), thoughtSignature="signed-gemini")
            else:
                assert "signed-gemini" in wire
                result = body["contents"][-1]["parts"][0]["functionResponse"]
                assert result["name"] == "read" and "id" not in result
                part = dict(text="ok")
            return self.send([dict(candidates=[dict(content=dict(parts=[part]), finishReason="STOP")],
                                   usageMetadata=dict(promptTokenCount=15, candidatesTokenCount=5, thoughtsTokenCount=2))])
        assert self.headers["authorization"] == "Bearer " + key
        if profile.endswith("_chat") or profile == "chat_compatible":
            assert endpoint == "/chat/completions" and "input" not in body
            if not body["stream"]:
                return self.send(dict(choices=[dict(message=dict(content="earlier notes"), finish_reason="stop")]))
            if tool:
                delta = dict(tool_calls=[dict(index=0, id="r", type="function",
                    function=dict(name="read", arguments='{"file":"a"}'))])
            else:
                assert '"tool_call_id": "r"' in wire
                delta = dict(content="ok")
            return self.send([dict(choices=[dict(delta=delta, finish_reason="tool_calls" if tool else "stop")]),
                              dict(choices=[], usage=dict(prompt_tokens=15, completion_tokens=7))])
        assert endpoint == "/responses"
        if profile in ("kimi_responses", "deepseek_responses"):
            assert "store" not in body
        if profile in ("glm_responses", "kimi_responses"):
            assert "include" not in body and "prompt_cache_retention" not in body
        text = "ok" if body["stream"] else "earlier notes"
        if tool and body["stream"]:
            item = dict(type="function_call", name="read", call_id="r", arguments='{"file":"a"}')
        else:
            item = dict(type="message", role="assistant", content=[dict(type="output_text", text=text)])
        return self.send(dict(id="resp", status="completed", output=[item], usage=dict(input_tokens=15, output_tokens=7)))


def offline(host, port, profile, window):
    items = [dict(role="user", content="old"), dict(role="assistant", content="x"*9000),
             dict(role="user", content="inspect")]
    tools = [dict(type="function", name="read", parameters={"type":"object"})]
    def call():
        return invoke(host, profile, f"http://127.0.0.1:{port}/{profile}",
                      "mock-secret-"+profile, "demo", items, tools, window=window)
    response, _ = call()
    output = response["output"]
    if window:
        assert output[0]["type"] == "chatos_compacted_input"
        items = output.pop(0)["items"]
        assert "earlier notes" in json.dumps(items)
    else:
        assert all(item["type"] != "chatos_compacted_input" for item in output)
    calls = [i for i in output if i["type"] == "function_call"]
    assert len(calls) == 1 and json.loads(calls[0]["arguments"]) == {"file": "a"}
    items.extend(output)
    items.append(dict(type="function_call_output", call_id=calls[0]["call_id"], output="file-result"))
    # Each invocation launches a new process. No in-memory history can survive.
    final, text = call()
    assert text == "ok" and final["usage"]["input_tokens"] == 15 and final["usage"]["output_tokens"] == 7
    print(profile, "passed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", type=pathlib.Path, default=pathlib.Path("target-shared/debug/chatos_local_agent_host"))
    parser.add_argument("--swift", action="store_true", help="also exercise the macOS Worker bridge")
    parser.add_argument("--live", choices=PROFILES, help="one paid request, reads <VENDOR>_API_KEY and <VENDOR>_MODEL")
    args = parser.parse_args()
    if args.live:
        vendor, url = PROFILES[args.live]
        final, text = invoke(args.host, args.live, url, os.environ[vendor+"_API_KEY"],
                             os.environ[vendor+"_MODEL"], [dict(role="user", content="Reply with OK")], [], True)
        if not text.strip():
            raise RuntimeError("No text received")
        print(args.live, "completed", final.get("usage"))
        return
    with ThreadingHTTPServer(("127.0.0.1", 0), Provider) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
                for window in (0, 3_000):
                    list(pool.map(lambda p: offline(args.host, server.server_port, p, window), LOCAL))
            if args.swift:
                env = dict(os.environ, CHATOS_LOCAL_AGENT_HOST_PATH=str(args.host.resolve()),
                           CHATOS_TEST_MODEL_PORT=str(server.server_port))
                # Intel Python under Rosetta would launch x86_64 XCTest against arm64 bundles.
                apple_silicon = subprocess.run(["sysctl", "-n", "hw.optional.arm64"],
                                               capture_output=True, text=True).stdout.strip() == "1"
                launcher = ["arch", "-arm64"] if apple_silicon else []
                subprocess.run([*launcher, "swift", "test", "--disable-automatic-resolution", "--filter",
                                "AgentChatModelClientTests.testNative"],
                               cwd="clients/macos", env=env, check=True)
        finally:
            server.shutdown()


if __name__ == "__main__":
    main()
