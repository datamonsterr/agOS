# shellcheck shell=bash disable=SC2034,SC2154
# Shared helpers for Claude Code, Codex and OpenCode VM tests.
builds=(dev-opencode)
system() { in_vm readlink /run/current-system; }

try=$state/try
agent_pkgs='"opencode"'
test_key="FAKE_AGENT_KEY_MARKER_7391"

write_agents() { # BODY [SKILL_DIR_NAME] [SKILL_MD_CONTENT]
  local body=$1 skill_name=${2:-} skill_md=${3:-}
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  printf '%s\n' "$body" >"$try/config/agents_test.blood"
  if [[ -n $skill_name ]]; then
    mkdir -p "$try/config/skills/$skill_name"
    printf '%s' "$skill_md" >"$try/config/skills/$skill_name/SKILL.md"
  fi
  sed -i '0,/open_ports: .*/s//&, home: test_home()/' "$try/config/machines.blood"
  sed -i "s/\"uv\",/\"uv\", $agent_pkgs,/" "$try/config/machines.blood"
}

apply_agents() { write_agents "$@" && apply "$try"; }

setup_fakes() {
  # Like Claude Code and Codex, use the host store instead of downloading in every new VM.
  know "${built[@]}" || return
  in_vm bash -s -- "$test_key" <<'SH'
    set -eu
    test_key=$1
    rm -rf /tmp/agos-agents
    mkdir -p /tmp/agos-agents/req
    printf "%s" "$test_key" >/tmp/agos-agents/secret
    chmod 600 /tmp/agos-agents/secret
    cat >/tmp/agos-agents/model.py <<"PY"
#!/usr/bin/env python3
"""Fake localhost model and HTTP MCP server. Records requests to <work>/req/N.json.

calls.json has the tool calls that it asks for, one after the other. "until" holds back the answer after such a call
until somebody has sent a request with this text: an agent can end while the one that it started has asked nothing yet."""
import glob, gzip, json, os, subprocess, sys, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

work = sys.argv[1]
with open(f"{work}/secret") as f:
    secret = f.read().strip()
os.makedirs(f"{work}/req", exist_ok=True)
count = [0]
lock = threading.Lock()
recorded = threading.Condition()

def was_sent(text):
    for path in glob.glob(f"{work}/req/*.json"):
        with open(path, encoding="utf-8") as f:
            if text in f.read():
                return True
    return False

def calls():
    try:
        with open(f"{work}/calls.json") as f:
            return json.load(f)
    except Exception:
        return []

def tool_names_for_responses(body):
    out = []
    for t in body.get("tools", []) or []:
        if t.get("name"):
            out.append(t["name"])
        for st in t.get("tools", []) or []:
            if st.get("name"):
                out.append(st["name"])
    return out

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *_): pass
    def reply(self, code, body, ct="application/json"):
        data = body.encode("utf-8")
        self.send_response(code)
        self.send_header("content-type", ct)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def do_HEAD(self): self.reply(200, "")
    def do_GET(self):
        self.record(None)
        self.reply(200, json.dumps({"data": [], "object": "list", "models": []}))
    def record(self, body):
        with lock:
            count[0] += 1
            k = count[0]
        headers = {k: ("<hidden>" if k.lower() in ("authorization", "x-api-key", "x-key") else v)
                   for k, v in self.headers.items()}
        # Another thread reads req/, and must not find half of a file. The tests empty it, so the half is not in there.
        part = f"{work}/{k:03}.part"
        with open(part, "w", encoding="utf-8") as f:
            json.dump({"path": self.path, "method": self.command, "headers": headers, "body": body}, f, indent=1, ensure_ascii=False)
        os.replace(part, f"{work}/req/{k:03}.json")
        with recorded:
            recorded.notify_all()
    def handle_mcp(self, body):
        ua = self.headers.get("user-agent", "")[:32]
        auth_ok = "ok" if self.headers.get("authorization") == f"Bearer {secret}" else "bad"
        xkey_ok = "ok" if self.headers.get("x-key") == secret else "bad"
        with open(f"{work}/http.log", "a", encoding="utf-8") as f:
            f.write(f"{ua} bearer={auth_ok} x-key={xkey_ok}\n")
        method = body.get("method")
        if "id" not in body:
            return self.reply(202, "")
        if method == "initialize":
            res = {
                "protocolVersion": body.get("params", {}).get("protocolVersion", "2025-06-18"),
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "web", "version": "1"},
            }
        elif method == "tools/list":
            res = {"tools": [{"name": "ping", "description": "http probe", "inputSchema": {"type": "object", "properties": {}}}]}
        elif method == "tools/call":
            res = {"content": [{"type": "text", "text": "pong"}]}
        else:
            res = {}
        return self.reply(200, json.dumps({"jsonrpc": "2.0", "id": body["id"], "result": res}))
    def do_POST(self):
        length = int(self.headers.get("content-length", 0) or 0)
        raw = self.rfile.read(length)
        enc = self.headers.get("content-encoding", "")
        if enc == "gzip":
            raw = gzip.decompress(raw)
        elif enc == "zstd":
            raw = subprocess.run(["zstd", "-dc"], input=raw, capture_output=True, check=False).stdout
        try:
            body = json.loads(raw)
        except Exception:
            body = {"raw": raw[:200].decode("utf-8", "replace")}
        if self.path.split("?")[0] == "/mcp":
            return self.handle_mcp(body)
        self.record(body)
        if "count_tokens" in self.path:
            return self.reply(200, "{\"input_tokens\":10}")
        if "/messages" in self.path:
            return self.anthropic(body)
        if "/responses" in self.path:
            return self.openai_responses(body)
        if "/chat/completions" in self.path:
            return self.chat(body)
        return self.reply(200, "{}")
    def pick(self, done, names):
        items = [x for x in calls() if x["name"] in names] if names else []
        if 0 < done <= len(items) and "until" in items[done - 1]:
            # Then the test does not find the request, and fails.
            with recorded:
                recorded.wait_for(lambda: was_sent(items[done - 1]["until"]), timeout=20)
        return items[done] if done < len(items) else None
    def sse(self, events, named=True):
        chunks = []
        for ev in events:
            if named:
                ev_type = ev["type"]
                chunks.append(f"event: {ev_type}\n")
            chunks.append("data: " + json.dumps(ev) + "\n\n")
        if not named:
            chunks.append("data: [DONE]\n\n")
        self.reply(200, "".join(chunks), "text/event-stream")
    def anthropic(self, b):
        done = sum(1 for m in b.get("messages", []) if isinstance(m.get("content"), list)
                   for c in m["content"] if c.get("type") == "tool_result")
        c = self.pick(done, [t.get("name") for t in b.get("tools", [])])
        msg = {"id": f"msg_{count[0]}", "type": "message", "role": "assistant", "model": b.get("model"),
               "content": [], "stop_reason": None, "stop_sequence": None, "usage": {"input_tokens": 5, "output_tokens": 1}}
        if c:
            cb = {"type": "tool_use", "id": f"toolu_{count[0]}", "name": c["name"], "input": {}}
            delta = {"type": "input_json_delta", "partial_json": json.dumps(c["input"])}
            reason = "tool_use"
        else:
            cb = {"type": "text", "text": ""}
            delta = {"type": "text_delta", "text": "done"}
            reason = "end_turn"
        if not b.get("stream"):
            cb["input" if c else "text"] = c["input"] if c else "done"
            msg["content"] = [cb]
            msg["stop_reason"] = reason
            return self.reply(200, json.dumps(msg))
        self.sse([
            {"type": "message_start", "message": msg},
            {"type": "content_block_start", "index": 0, "content_block": cb},
            {"type": "content_block_delta", "index": 0, "delta": delta},
            {"type": "content_block_stop", "index": 0},
            {"type": "message_delta", "delta": {"stop_reason": reason, "stop_sequence": None}, "usage": {"output_tokens": 3}},
            {"type": "message_stop"},
        ])
    def openai_responses(self, b):
        done = sum(1 for i in b.get("input", []) if isinstance(i, dict)
                   and i.get("type") in ("function_call_output", "custom_tool_call_output"))
        c = self.pick(done, tool_names_for_responses(b))
        if c:
            item = {"type": "function_call", "id": f"fc_{count[0]}", "call_id": f"call_{count[0]}",
                    "name": c["name"], "arguments": json.dumps(c["input"]), "status": "completed"}
            if c.get("namespace"):
                item["namespace"] = c["namespace"]
        else:
            item = {"type": "message", "id": f"m_{count[0]}", "role": "assistant", "status": "completed",
                    "content": [{"type": "output_text", "text": "done", "annotations": []}]}
        resp = {"id": f"resp_{count[0]}", "object": "response", "created_at": 1, "model": b.get("model"),
                "status": "completed", "output": [item],
                "usage": {"input_tokens": 5, "input_tokens_details": {"cached_tokens": 0},
                          "output_tokens": 1, "output_tokens_details": {"reasoning_tokens": 0}, "total_tokens": 6}}
        self.sse([
            {"type": "response.created", "response": {**resp, "status": "in_progress", "output": []}},
            {"type": "response.output_item.added", "output_index": 0, "item": item},
            {"type": "response.output_item.done", "output_index": 0, "item": item},
            {"type": "response.completed", "response": resp},
        ])
    def chat(self, b):
        done = sum(1 for m in b.get("messages", []) if m.get("role") == "tool")
        c = self.pick(done, [t["function"]["name"] for t in b.get("tools", []) or []])
        base = {"id": "c1", "object": "chat.completion.chunk", "created": 1, "model": b.get("model")}
        if c:
            delta = {"role": "assistant", "tool_calls": [{"index": 0, "id": f"call_{count[0]}", "type": "function",
                     "function": {"name": c["name"], "arguments": json.dumps(c["input"])}}]}
        else:
            delta = {"role": "assistant", "content": "done"}
        self.sse([
            {**base, "choices": [{"index": 0, "delta": delta, "finish_reason": None}]},
            {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls" if c else "stop"}],
             "usage": {"prompt_tokens": 5, "completion_tokens": 1, "total_tokens": 6}},
        ], named=False)

server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
print(server.server_port, flush=True)
server.serve_forever()
PY
    cat >/tmp/agos-agents/mcp.py <<"PY"
#!/usr/bin/env python3
"""Small stdio MCP server. Records whether env vars arrived without writing their values."""
import json, os, sys

log = sys.argv[1]
tag = sys.argv[2]
with open(f"{os.path.dirname(log)}/secret") as f:
    secret = f.read().strip()
same = "arrived" if os.environ.get("SAME_KEY") == secret else "missing"
renamed = "arrived" if os.environ.get("MCP_KEY") == secret else "missing"
prefixed = "arrived" if os.environ.get("PRE_VAL") == f'pre"$X {secret}' else "missing"
plain = os.environ.get("PLAIN_ENV", "missing")
with open(log, "a", encoding="utf-8") as f:
    f.write(f"tag={tag} same={same} renamed={renamed} prefixed={prefixed} plain={plain}\n")

for line in sys.stdin:
    try:
        msg = json.loads(line)
    except Exception:
        continue
    if "id" not in msg:
        continue
    method = msg.get("method")
    res = {
        "initialize": {"protocolVersion": msg.get("params", {}).get("protocolVersion", "2025-06-18"),
                       "capabilities": {"tools": {}}, "serverInfo": {"name": tag, "version": "1"}},
        "tools/list": {"tools": [{"name": "ping", "description": "probe tool",
                                  "inputSchema": {"type": "object", "properties": {}}}]},
        "tools/call": {"content": [{"type": "text", "text": "pong"}]},
    }.get(method, {})
    print(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": res}), flush=True)
PY
    cat >/tmp/agos-agents/pty_check.py <<"PY"
#!/usr/bin/env python3
"""Run an interactive CLI in a 120x40 PTY answering ESC[6n until a condition matches."""
import errno, fcntl, os, pty, re, select, struct, sys, termios, time

mode = sys.argv[1]
cwd = sys.argv[2]
secs = float(sys.argv[3])
out_path = sys.argv[4]
cmd = sys.argv[5:]

pid, fd = pty.fork()
if pid == 0:
    os.chdir(cwd)
    os.environ["TERM"] = "xterm-256color"
    os.execvp(cmd[0], cmd)
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
buf = b""

def terminal_text():
    txt = buf.decode("utf-8", "replace")
    clean = re.sub(r"\x1b\[[0-?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[=>]", " ", txt)
    return " ".join(clean.split())

end = time.time() + secs
while time.time() < end:
    r, _, _ = select.select([fd], [], [], 0.1)
    if r:
        try:
            chunk = os.read(fd, 65536)
        except OSError as e:
            if e.errno == errno.EIO:
                break
            raise
        if not chunk:
            break
        buf += chunk
        if b"\x1b[6n" in chunk:
            os.write(fd, b"\x1b[1;1R")
    if mode == "file" and os.path.exists(out_path):
        break
    if mode == "text" and out_path in terminal_text():
        break
try:
    os.kill(pid, 15)
except OSError:
    pass
try:
    os.waitpid(pid, 0)
except OSError:
    pass
os.close(fd)
if mode == "text":
    print(terminal_text())
PY
    chmod +x /tmp/agos-agents/model.py /tmp/agos-agents/mcp.py /tmp/agos-agents/pty_check.py
SH
}

start_server() {
  in_vm "
    set -eu
    if [[ -f /tmp/agos-agents/server.pid ]]; then kill \"\$(cat /tmp/agos-agents/server.pid)\" 2>/dev/null || true; fi
    rm -rf /tmp/agos-agents/req /tmp/agos-agents/http.log /tmp/agos-agents/mcp.log /tmp/agos-agents/calls.json /tmp/agos-agents/port
    mkdir -p /tmp/agos-agents/req
    python3 /tmp/agos-agents/model.py /tmp/agos-agents </dev/null >/tmp/agos-agents/port 2>/tmp/agos-agents/server.err &
    echo \$! >/tmp/agos-agents/server.pid
    for _ in {1..50}; do [[ -s /tmp/agos-agents/port ]] && break; sleep 0.05; done
    cat /tmp/agos-agents/port
  "
}

stop_server() {
  in_vm 'if [[ -f /tmp/agos-agents/server.pid ]]; then kill "$(cat /tmp/agos-agents/server.pid)" 2>/dev/null || true; rm -f /tmp/agos-agents/server.pid; fi'
}

setup_user_items() {
  in_vm '
    set -eu
    mkdir -p ~/.claude/skills/user-skill ~/.claude/commands ~/.claude/agents \
      ~/.codex/skills/user-skill ~/.codex/skills/user-cmd/agents ~/.codex/agents \
      ~/.config/opencode/skills/user-skill ~/.config/opencode/commands ~/.config/opencode/agents
    printf "%s\n" "---" "name: user-skill" "description: USER_SKILL_DESC" "---" "user skill body" >~/.claude/skills/user-skill/SKILL.md
    printf "%s\n" "---" "description: USER_CMD_DESC" "---" "USER_CMD_BODY" >~/.claude/commands/user-cmd.md
    printf "%s\n" "---" "name: user-agent" "description: USER_AGENT_DESC" "---" "USER_AGENT_BODY" >~/.claude/agents/user-agent.md
    printf "%s\n" "---" "name: user-skill" "description: USER_SKILL_DESC" "---" "user skill body" >~/.codex/skills/user-skill/SKILL.md
    printf "%s\n" "---" "name: user-cmd" "description: USER_CMD_DESC" "---" "USER_CMD_BODY" >~/.codex/skills/user-cmd/SKILL.md
    printf "%s\n" "policy:" "  allow_implicit_invocation: false" >~/.codex/skills/user-cmd/agents/openai.yaml
    printf "USER_AGENTS_MD\n" >~/.codex/AGENTS.md
    printf "%s\n" "name = \"user-agent\"" "description = \"USER_AGENT_DESC\"" "developer_instructions = \"user agent body\"" >~/.codex/agents/user-agent.toml
    printf "%s\n" "---" "name: user-skill" "description: USER_SKILL_DESC" "---" "user skill body" >~/.config/opencode/skills/user-skill/SKILL.md
    printf "%s\n" "---" "description: USER_CMD_DESC" "---" "USER_CMD_BODY" >~/.config/opencode/commands/user-cmd.md
    printf "%s\n" "---" "description: USER_AGENT_DESC" "mode: subagent" "---" "USER_AGENT_BODY" >~/.config/opencode/agents/user-agent.md
    printf "USER_AGENTS_MD\n" >~/.config/opencode/AGENTS.md
    # These pre-existing user files must be on disk before agOS starts its own writes.
    sync -f "$HOME"
  '
}
