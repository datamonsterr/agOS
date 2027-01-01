"""Answers like the APIs of Claude and of OpenAI, for a test of the agents without an account.

    python3 model.py COMMAND [NEXT_CLAUDE_COMMAND ...]

Each answer runs one command, then says that it is done. It prints its port."""
import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

command = sys.argv[1]


def claude(request):
    """https://platform.claude.com/docs/en/build-with-claude/streaming"""
    # Claude Code also asks for small things such as a title. Those requests have no tools.
    parts = [part for message in request["messages"] if isinstance(message["content"], list) for part in message["content"]]
    done = sum(part["type"] == "tool_result" for part in parts)
    commands = sys.argv[1:]
    run = done < len(commands) and any(tool["name"] == "Bash" for tool in request.get("tools", []))
    block = {"type": "tool_use", "id": f"toolu_{done + 1}", "name": "Bash", "input": {}} if run else {"type": "text", "text": ""}
    part = json.dumps({"command": commands[done], "description": "Test"}) if run else ""
    delta = {"type": "input_json_delta", "partial_json": part} if run else {"type": "text_delta", "text": "Done."}
    message = {"id": "msg_1", "type": "message", "role": "assistant", "model": request["model"], "content": [],
               "stop_reason": None, "stop_sequence": None, "usage": {"input_tokens": 1, "output_tokens": 1}}
    stop = {"stop_reason": "tool_use" if run else "end_turn", "stop_sequence": None}
    return [
        {"type": "message_start", "message": message},
        {"type": "content_block_start", "index": 0, "content_block": block},
        {"type": "content_block_delta", "index": 0, "delta": delta},
        {"type": "content_block_stop", "index": 0},
        {"type": "message_delta", "delta": stop, "usage": {"output_tokens": 1}},
        {"type": "message_stop"},
    ]


def openai(request):
    """https://platform.openai.com/docs/api-reference/responses-streaming"""
    if any(item["type"] == "custom_tool_call_output" for item in request["input"]):
        item = {"type": "message", "id": "msg_1", "role": "assistant", "content": [{"type": "output_text", "text": "Done."}]}
    else:
        # Codex gives its models one tool, which runs JavaScript, and that has a function for a command.
        code = f"text(await tools.exec_command({json.dumps({'cmd': command})}))"
        item = {"type": "custom_tool_call", "id": "ctc_1", "call_id": "call_1", "namespace": "functions", "name": "exec", "input": code}
    usage = {"input_tokens": 1, "output_tokens": 1, "total_tokens": 2}
    return [
        {"type": "response.created", "response": {"id": "resp_1"}},
        {"type": "response.output_item.done", "output_index": 0, "item": item},
        {"type": "response.completed", "response": {"id": "resp_1", "usage": usage}},
    ]


def openai_chat(request):
    """https://platform.openai.com/docs/api-reference/chat-streaming"""
    has_result = any(m.get("role") == "tool" for m in request.get("messages", []))
    tools = [t.get("function", t).get("name") for t in request.get("tools", [])]
    if not tools or has_result:
        return [
            {"id": "c1", "object": "chat.completion.chunk", "choices": [{"index": 0, "delta": {"role": "assistant", "content": "Done."}, "finish_reason": None}]},
            {"id": "c1", "object": "chat.completion.chunk", "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
        ]
    tool = next((name for name in tools if name in ("shell", "bash")), tools[0])
    call = {"index": 0, "id": "call_1", "type": "function", "function": {"name": tool, "arguments": json.dumps({"command": command})}}
    return [
        {"id": "c1", "object": "chat.completion.chunk", "choices": [{"index": 0, "delta": {"role": "assistant", "tool_calls": [call]}, "finish_reason": None}]},
        {"id": "c1", "object": "chat.completion.chunk", "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
    ]


class Model(BaseHTTPRequestHandler):
    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        path = self.path.split("?")[0]
        if path == "/v1/chat/completions":
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            for chunk in openai_chat(request):
                self.wfile.write(f"data: {json.dumps(chunk)}\n\n".encode())
            self.wfile.write(b"data: [DONE]\n\n")
            return
        answer = {"/v1/messages": claude, "/v1/responses": openai}.get(path)
        self.send_response(200 if answer else 404)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for event in answer(request) if answer else []:
            self.wfile.write(f"event: {event['type']}\ndata: {json.dumps(event)}\n\n".encode())

    def log_message(self, *_):
        pass


server = ThreadingHTTPServer(("127.0.0.1", 0), Model)
print(server.server_port, flush=True)
server.serve_forever()
