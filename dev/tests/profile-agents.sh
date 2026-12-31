# shellcheck shell=bash disable=SC2154
# Claude Code, Codex and OpenCode configured from one source in a real VM. dev/vm runs this.
system() { in_vm readlink /run/current-system; }

try=$state/try
agent_pkgs='"opencode"'
test_key="FAKE_AGENT_KEY_MARKER_7391"

apply_agents() { # BODY
  local body=$1
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  printf '%s\n' "$body" >"$try/config/agents_test.blood"
  sed -i '0,/open_ports: .*/s//&, home: test_home()/' "$try/config/machines.blood"
  sed -i "s/\"uv\",/\"uv\", $agent_pkgs,/" "$try/config/machines.blood"
  apply "$try"
}

setup_fakes() {
  in_vm '
    set -eu
    rm -rf /tmp/agos-agents
    mkdir -p /tmp/agos-agents/req
    printf "%s" "$test_key" >/tmp/agos-agents/secret
    chmod 600 /tmp/agos-agents/secret
    cat >/tmp/agos-agents/model.py <<"PY"
#!/usr/bin/env python3
"""Fake localhost model and HTTP MCP server. Records requests to <work>/req/N.json."""
import gzip, json, os, subprocess, sys, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

work = sys.argv[1]
with open(f"{work}/secret") as f:
    secret = f.read().strip()
os.makedirs(f"{work}/req", exist_ok=True)
count = [0]
lock = threading.Lock()

def calls():
    try:
        with open(f"{work}/calls.json") as f:
            return json.load(f)
    except Exception:
        return []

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
        with open(f"{work}/req/{k:03}.json", "w") as f:
            json.dump({"path": self.path, "method": self.command, "headers": headers, "body": body}, f, indent=1)
    def mcp(self, body):
        ua = self.headers.get("user-agent", "")[:32]
        auth_ok = "ok" if self.headers.get("authorization") == f"Bearer {secret}" else "bad"
        xkey_ok = "ok" if self.headers.get("x-key") == secret else "bad"
        with open(f"{work}/http.log", "a") as f:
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
            return self.mcp(body)
        self.record(body)
        if "count_tokens" in self.path:
            return self.reply(200, "{\"input_tokens\":10}")
        if "/messages" in self.path:
            return self.anthropic(body)
        if "/responses" in self.path:
            return self.responses(body)
        if "/chat/completions" in self.path:
            return self.chat(body)
        return self.reply(200, "{}")
    def pick(self, done, names):
        items = [x for x in calls() if x["name"] in names] if names else []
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
    def responses(self, b):
        done = sum(1 for i in b.get("input", []) if isinstance(i, dict)
                   and i.get("type") in ("function_call_output", "custom_tool_call_output"))
        c = self.pick(done, [t.get("name") for t in b.get("tools", [])])
        if c:
            item = {"type": "function_call", "id": f"fc_{count[0]}", "call_id": f"call_{count[0]}",
                    "name": c["name"], "arguments": json.dumps(c["input"]), "status": "completed"}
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
plain = os.environ.get("PLAIN_ENV", "missing")
with open(log, "a") as f:
    f.write(f"tag={tag} same={same} renamed={renamed} plain={plain}\n")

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
    chmod +x /tmp/agos-agents/model.py /tmp/agos-agents/mcp.py
  '
}

start_server() {
  in_vm "
    set -eu
    if [[ -f /tmp/agos-agents/server.pid ]]; then kill \"\$(cat /tmp/agos-agents/server.pid)\" 2>/dev/null || true; fi
    rm -rf /tmp/agos-agents/req /tmp/agos-agents/http.log /tmp/agos-agents/mcp.log /tmp/agos-agents/calls.json
    mkdir -p /tmp/agos-agents/req
    python3 /tmp/agos-agents/model.py /tmp/agos-agents >/tmp/agos-agents/port 2>/tmp/agos-agents/server.err &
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
    mkdir -p ~/.claude/skills/user-skill ~/.codex/skills/user-skill ~/.codex/agents ~/.config/opencode/skills/user-skill
    printf "%s\n" "---" "name: user-skill" "description: USER_SKILL_DESC" "---" "user skill body" >~/.claude/skills/user-skill/SKILL.md
    printf "%s\n" "---" "name: user-skill" "description: USER_SKILL_DESC" "---" "user skill body" >~/.codex/skills/user-skill/SKILL.md
    printf "%s\n" "---" "name: user-skill" "description: USER_SKILL_DESC" "---" "user skill body" >~/.config/opencode/skills/user-skill/SKILL.md
    printf "USER_AGENTS_MD\n" >~/.codex/AGENTS.md
    printf "USER_AGENTS_MD\n" >~/.config/opencode/AGENTS.md
    printf "%s\n" "name = \"user-agent\"" "description = \"USER_AGENT_DESC\"" "developer_instructions = \"user agent body\"" >~/.codex/agents/user-agent.toml
  '
}

h11_one_source_all_three() {
  local port
  port=$(start_server) || return
  setup_user_items || return
  apply_agents "namespace fleet

priv fn j(text: str) -> std.json.Value { std.json.Value.parse(text) ?? .Null }

pub fn test_home() -> Home {
    let h = empty_home()
    h.agents = Agents {
        instructions: \"PROF_INSTR_MARK café\"
        skills: [Skill { name: \"prof-skill\", text: \"---\\nname: prof-skill\\ndescription: PROF_SKILL_DESC\\n---\\nPROF_SKILL_BODY\\n\" }]
        commands: [Prompt { name: \"prof-cmd\", description: \"PROF_CMD_DESC\", text: \"PROF_CMD_BODY\" }]
        subagents: [Prompt { name: \"prof-agent\", description: \"PROF_AGENT_DESC\", text: \"PROF_AGENT_BODY\" }]
        codex: j(\"{\\\"model\\\":\\\"gpt-prof\\\",\\\"model_provider\\\":\\\"fake\\\",\\\"model_providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"base_url\\\":\\\"http://127.0.0.1:$port/v1\\\",\\\"wire_api\\\":\\\"responses\\\"}}}\")
        opencode: j(\"{\\\"model\\\":\\\"fake/prof-model\\\",\\\"providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"package\\\":\\\"aisdk:@ai-sdk/openai-compatible\\\",\\\"settings\\\":{\\\"baseURL\\\":\\\"http://127.0.0.1:$port/v1\\\",\\\"apiKey\\\":\\\"x\\\"},\\\"models\\\":{\\\"prof-model\\\":{\\\"name\\\":\\\"p\\\"}}}}}\")
    }
    h
}" || return

  in_vm "
    set -eu
    rm -rf /tmp/agos-agents/req/*
    mkdir -p /tmp/agos-agents/req /tmp/agos-agents/proj
    cd /tmp/agos-agents/proj
    ANTHROPIC_BASE_URL=http://127.0.0.1:$port ANTHROPIC_API_KEY=fake \
      timeout 45 claude -p --output-format stream-json --verbose 'hello' >/tmp/agos-agents/claude.jsonl
    python3 - <<'PY'
import glob, json
texts = [open(p).read() for p in sorted(glob.glob('/tmp/agos-agents/req/*.json'))]
joined = '\n'.join(texts)
init = json.loads(open('/tmp/agos-agents/claude.jsonl').readline())
for needle in ('PROF_INSTR_MARK', 'café', 'PROF_SKILL_DESC', 'PROF_CMD_DESC', 'PROF_AGENT_DESC', 'USER_SKILL_DESC'):
    assert needle in joined, f'claude request missing {needle}'
assert 'prof-skill' in init.get('skills', []), f'claude init missing prof-skill: {init.get(\"skills\")}'
assert 'user-skill' in init.get('skills', []), f'claude init missing user-skill: {init.get(\"skills\")}'
PY

    rm -rf /tmp/agos-agents/req/*
    timeout 45 codex exec --skip-git-repo-check 'hello' </dev/null >/tmp/agos-agents/codex.out 2>&1
    python3 - <<'PY'
import glob
joined = '\n'.join(open(p).read() for p in sorted(glob.glob('/tmp/agos-agents/req/*.json')))
for needle in ('PROF_INSTR_MARK', 'café', 'PROF_SKILL_DESC', 'PROF_CMD_DESC', 'PROF_AGENT_DESC', 'USER_SKILL_DESC', 'USER_AGENTS_MD', 'USER_AGENT_DESC'):
    assert needle in joined, f'codex request missing {needle}'
PY

    rm -rf /tmp/agos-agents/req/*
    timeout 45 opencode run 'hello' </dev/null >/tmp/agos-agents/opencode.out 2>&1
    python3 - <<'PY'
import glob
joined = '\n'.join(open(p).read() for p in sorted(glob.glob('/tmp/agos-agents/req/*.json')))
for needle in ('PROF_INSTR_MARK', 'café', 'PROF_SKILL_DESC', 'PROF_AGENT_DESC', 'USER_SKILL_DESC', 'USER_AGENTS_MD'):
    assert needle in joined, f'opencode request missing {needle}'
PY
    grep -q 'PROF_CMD_DESC' /etc/opencode/commands/prof-cmd.md
    test ! -e /etc/claude-code/managed-mcp.json
    test \"\$(cat ~/.codex/AGENTS.md)\" = USER_AGENTS_MD
  "
}

h11_empty_keeps_base_and_undo() {
  local port
  port=$(in_vm cat /tmp/agos-agents/port) || return
  apply_agents 'namespace fleet
pub fn test_home() -> Home { empty_home() }' || return
  in_vm "
    set -eu
    grep -q 'approval_policy = \"never\"' /etc/codex/config.toml
    grep -q 'sandbox_mode = \"danger-full-access\"' /etc/codex/config.toml
    codex mcp list | grep -qw box
    ! grep -q 'PROF_INSTR_MARK' /etc/codex/config.toml
    test ! -e /etc/claude-code/.claude/rules/profile.md
    test ! -e /etc/opencode/AGENTS.md
    test -f ~/.claude/skills/user-skill/SKILL.md
    test -f ~/.codex/skills/user-skill/SKILL.md
    test -f ~/.codex/AGENTS.md
    test -f ~/.config/opencode/skills/user-skill/SKILL.md
    test -f ~/.config/opencode/AGENTS.md
    agos undo
    grep -q 'PROF_INSTR_MARK' /etc/codex/config.toml
    grep -q 'PROF_INSTR_MARK' /etc/claude-code/.claude/rules/profile.md
    grep -q 'PROF_INSTR_MARK' /etc/opencode/AGENTS.md
  "
}

h12_mcp_all_three_and_no_secret_on_disk() {
  local port
  port=$(start_server) || return
  in_vm '
    set -eu
    printf "{\"mcpServers\":{\"user-mcp\":{\"command\":\"/tmp/agos-agents/mcp.py\",\"args\":[\"/tmp/agos-agents/mcp.log\",\"claude-user\"]}}}\n" >~/.claude.json
    cat >~/.codex/config.toml <<TOML
[mcp_servers.user-mcp]
command = "/tmp/agos-agents/mcp.py"
args = ["/tmp/agos-agents/mcp.log", "codex-user"]
TOML
    cat >~/.config/opencode/opencode.json <<JSON
{"mcp":{"servers":{"user-mcp":{"type":"local","command":["/tmp/agos-agents/mcp.py","/tmp/agos-agents/mcp.log","opencode-user"]}}}}
JSON
  ' || return

  apply_agents "namespace fleet

priv fn j(text: str) -> std.json.Value { std.json.Value.parse(text) ?? .Null }

pub fn test_home() -> Home {
    let h = empty_home()
    h.agents = Agents {
        mcp: [
            Mcp {
                name: \"prof-same\"
                kind: .Program { command: \"/tmp/agos-agents/mcp.py\", args: [\"/tmp/agos-agents/mcp.log\", \"same\"] }
                env: [EnvVar { name: \"PLAIN_ENV\", value: \"info\" }]
                keys: [Key { name: \"SAME_KEY\", from: \"SAME_KEY\", before: \"\" }]
            },
            Mcp {
                name: \"prof-ren\"
                kind: .Program { command: \"/tmp/agos-agents/mcp.py\", args: [\"/tmp/agos-agents/mcp.log\", \"ren\"] }
                env: []
                keys: [Key { name: \"MCP_KEY\", from: \"MY_KEY\", before: \"\" }]
            },
            Mcp {
                name: \"prof-web\"
                kind: .Url { url: \"http://127.0.0.1:$port/mcp\" }
                env: []
                keys: [
                    Key { name: \"Authorization\", from: \"MY_KEY\", before: \"Bearer \" },
                    Key { name: \"X-Key\", from: \"MY_KEY\", before: \"\" },
                ]
            },
        ]
        codex: j(\"{\\\"model\\\":\\\"gpt-prof\\\",\\\"model_provider\\\":\\\"fake\\\",\\\"model_providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"base_url\\\":\\\"http://127.0.0.1:$port/v1\\\",\\\"wire_api\\\":\\\"responses\\\"}}}\")
        opencode: j(\"{\\\"model\\\":\\\"fake/prof-model\\\",\\\"providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"package\\\":\\\"aisdk:@ai-sdk/openai-compatible\\\",\\\"settings\\\":{\\\"baseURL\\\":\\\"http://127.0.0.1:$port/v1\\\",\\\"apiKey\\\":\\\"x\\\"},\\\"models\\\":{\\\"prof-model\\\":{\\\"name\\\":\\\"p\\\"}}}}}\")
    }
    h
}" || return

  in_vm "
    set -eu
    export MY_KEY=$test_key SAME_KEY=$test_key
    rm -f /tmp/agos-agents/mcp.log /tmp/agos-agents/http.log
    ANTHROPIC_BASE_URL=http://127.0.0.1:$port ANTHROPIC_API_KEY=fake \
      timeout 45 claude -p --output-format stream-json --verbose 'hello' >/tmp/agos-agents/cl-mcp.jsonl
    python3 - <<'PY'
import json
init = json.loads(open('/tmp/agos-agents/cl-mcp.jsonl').readline())
names = {s['name']: s['status'] for s in init.get('mcp_servers', [])}
for want in ('user-mcp', 'plugin:agos:prof-same', 'plugin:agos:prof-ren', 'plugin:agos:prof-web'):
    assert names.get(want) == 'connected', f'claude mcp missing/unconnected {want}: {names}'
assert 'mcp__plugin_agos_prof-same__ping' in init.get('tools', []), init.get('tools')
PY

    codex mcp list >/tmp/agos-agents/cx-mcp.txt
    for want in box user-mcp prof-same prof-ren prof-web; do
      grep -qw \"\$want\" /tmp/agos-agents/cx-mcp.txt
    done
    timeout 45 codex exec --skip-git-repo-check 'hello' </dev/null >/tmp/agos-agents/cx-run.txt 2>&1

    for _ in 1 2 3; do
      opencode mcp list >/tmp/agos-agents/oc-mcp.txt 2>&1 || true
      grep -qw prof-web /tmp/agos-agents/oc-mcp.txt && break
      sleep 0.5
    done
    for want in user-mcp prof-same prof-ren prof-web; do
      grep -qw \"\$want\" /tmp/agos-agents/oc-mcp.txt
    done
    timeout 45 opencode run 'hello' </dev/null >/tmp/agos-agents/oc-run.txt 2>&1

    grep -q 'tag=same same=arrived .* plain=info' /tmp/agos-agents/mcp.log
    grep -q 'tag=ren .* renamed=arrived ' /tmp/agos-agents/mcp.log
    grep -q 'claude-code.* bearer=ok x-key=ok' /tmp/agos-agents/http.log
    grep -q 'codex-mcp-client.* bearer=ok x-key=ok' /tmp/agos-agents/http.log
    grep -q 'opencode.* bearer=ok x-key=ok' /tmp/agos-agents/http.log

    ! grep -rF \"$test_key\" /run/current-system/home/agents /etc/claude-code /etc/codex /etc/opencode \
      ~/.claude ~/.claude.json ~/.codex ~/.config/opencode ~/.local/state/agos \
      /tmp/agos-agents/req /tmp/agos-agents/mcp.log /tmp/agos-agents/http.log 2>/dev/null
  "
}

h12_missing_key_variable_isolated() {
  local port
  port=$(in_vm cat /tmp/agos-agents/port) || return
  in_vm "
    set -eu
    unset MY_KEY SAME_KEY
    rm -f /tmp/agos-agents/mcp.log /tmp/agos-agents/http.log
    out=\$(ANTHROPIC_BASE_URL=http://127.0.0.1:$port ANTHROPIC_API_KEY=fake \
      timeout 45 claude -p --output-format stream-json --verbose 'hello' 2>&1)
    grep -q 'MY_KEY' <<<\"\$out\" || grep -q 'SAME_KEY' <<<\"\$out\"
    grep -q 'result' <<<\"\$out\"
    grep -q 'tag=same same=missing ' /tmp/agos-agents/mcp.log
    grep -q 'tag=ren .* renamed=missing ' /tmp/agos-agents/mcp.log
    ! grep -q 'bearer=ok' /tmp/agos-agents/http.log
  "
}

h13_hooks_status_model_deny_and_subagent_tools() {
  local port
  port=$(start_server) || return
  apply_agents "namespace fleet

priv fn j(text: str) -> std.json.Value { std.json.Value.parse(text) ?? .Null }

pub fn test_home() -> Home {
    let h = empty_home()
    h.agents = Agents {
        subagents: [
            Prompt {
                name: \"reader\"
                description: \"Read only helper\"
                text: \"Only read files.\"
                claude: j(\"{\\\"tools\\\":\\\"Read\\\"}\")
                codex: j(\"{\\\"sandbox_mode\\\":\\\"read-only\\\"}\")
                opencode: j(\"{\\\"permission\\\":{\\\"edit\\\":\\\"deny\\\"}}\")
            },
        ]
        claude: j(\"{\\\"model\\\":\\\"claude-sonnet-5-5\\\",\\\"statusLine\\\":{\\\"type\\\":\\\"command\\\",\\\"command\\\":\\\"echo STATUS_PROF\\\"},\\\"permissions\\\":{\\\"deny\\\":[\\\"Bash(touch /tmp/agos-agents/denied-claude*)\\\"]},\\\"hooks\\\":{\\\"SessionStart\\\":[{\\\"hooks\\\":[{\\\"type\\\":\\\"command\\\",\\\"command\\\":\\\"echo claude-hook >> /tmp/agos-agents/hook-claude.log\\\"}]}]}}\")
        codex: j(\"{\\\"model\\\":\\\"gpt-prof\\\",\\\"model_provider\\\":\\\"fake\\\",\\\"model_providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"base_url\\\":\\\"http://127.0.0.1:$port/v1\\\",\\\"wire_api\\\":\\\"responses\\\"}},\\\"tui\\\":{\\\"status_line\\\":[\\\"model-name\\\",\\\"current-dir\\\"]},\\\"hooks\\\":{\\\"SessionStart\\\":[{\\\"hooks\\\":[{\\\"type\\\":\\\"command\\\",\\\"command\\\":\\\"echo codex-hook >> /tmp/agos-agents/hook-codex.log\\\"}]}]}}\")
        codex_rules: \"prefix_rule(pattern=[\\\"touch\\\",\\\"/tmp/agos-agents/denied-codex\\\"], decision=\\\"forbidden\\\", justification=\\\"NO\\\")\\n\"
        opencode: j(\"{\\\"model\\\":\\\"fake/prof-model\\\",\\\"providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"package\\\":\\\"aisdk:@ai-sdk/openai-compatible\\\",\\\"settings\\\":{\\\"baseURL\\\":\\\"http://127.0.0.1:$port/v1\\\",\\\"apiKey\\\":\\\"x\\\"},\\\"models\\\":{\\\"prof-model\\\":{\\\"name\\\":\\\"p\\\"}}}},\\\"permissions\\\":[{\\\"action\\\":\\\"shell\\\",\\\"resource\\\":\\\"touch /tmp/agos-agents/denied-opencode*\\\",\\\"effect\\\":\\\"deny\\\"}]}\")
    }
    h
}" || return

  in_vm "
    set -eu
    rm -f /tmp/agos-agents/allowed-* /tmp/agos-agents/denied-* /tmp/agos-agents/hook-*.log
    # Claude: allowed command runs, denied command is blocked, SessionStart hook runs, model matches.
    cat >/tmp/agos-agents/calls.json <<'JSON'
[{\"name\":\"Bash\",\"input\":{\"command\":\"touch /tmp/agos-agents/allowed-claude\"}},
 {\"name\":\"Bash\",\"input\":{\"command\":\"touch /tmp/agos-agents/denied-claude\"}}]
JSON
    rm -rf /tmp/agos-agents/req/*
    ANTHROPIC_BASE_URL=http://127.0.0.1:$port ANTHROPIC_API_KEY=fake \
      timeout 45 claude -p --output-format stream-json --verbose 'go' >/tmp/agos-agents/cl13.jsonl
    test -e /tmp/agos-agents/allowed-claude
    test ! -e /tmp/agos-agents/denied-claude
    grep -q 'claude-hook' /tmp/agos-agents/hook-claude.log
    grep -q '\"model\": \"claude-sonnet-5-5\"' /tmp/agos-agents/req/001.json
    jq -e '.statusLine.command == \"echo STATUS_PROF\"' ~/.claude/settings.json >/dev/null
    grep -q 'tools: Read' /etc/claude-code/.claude/agents/reader.md
    ! grep -q 'Bash' /etc/claude-code/.claude/agents/reader.md

    # Codex: SessionStart hook runs, rules block denied command, status line configured, subagent sandbox read-only.
    cat >/tmp/agos-agents/calls.json <<'JSON'
[{\"name\":\"shell\",\"input\":{\"command\":[\"touch\",\"/tmp/agos-agents/allowed-codex\"]}},
 {\"name\":\"shell\",\"input\":{\"command\":[\"touch\",\"/tmp/agos-agents/denied-codex\"]}}]
JSON
    rm -rf /tmp/agos-agents/req/*
    timeout 45 codex exec --skip-git-repo-check 'go' </dev/null >/tmp/agos-agents/cx13.out 2>&1
    test -e /tmp/agos-agents/allowed-codex
    test ! -e /tmp/agos-agents/denied-codex
    grep -q 'codex-hook' /tmp/agos-agents/hook-codex.log
    grep -q '\"model\": \"gpt-prof\"' /tmp/agos-agents/req/001.json
    grep -q 'status_line = \[\"model-name\", \"current-dir\"\]' /etc/codex/config.toml
    grep -q 'sandbox_mode = \"read-only\"' /etc/codex/agents/reader.toml

    # OpenCode: allowed command runs, denied command is blocked, model matches, subagent edit denied.
    cat >/tmp/agos-agents/calls.json <<'JSON'
[{\"name\":\"shell\",\"input\":{\"command\":\"touch /tmp/agos-agents/allowed-opencode\"}},
 {\"name\":\"shell\",\"input\":{\"command\":\"touch /tmp/agos-agents/denied-opencode\"}}]
JSON
    rm -rf /tmp/agos-agents/req/*
    timeout 45 opencode run 'go' </dev/null >/tmp/agos-agents/oc13.out 2>&1
    test -e /tmp/agos-agents/allowed-opencode
    test ! -e /tmp/agos-agents/denied-opencode
    grep -q '\"model\": \"fake/prof-model\"' /tmp/agos-agents/req/001.json
    opencode debug agents | grep -A 8 'reader' | grep -q 'deny'
  "
}

h13_user_edits_project_model_and_undo() {
  local port
  port=$(in_vm cat /tmp/agos-agents/port) || return
  # Start from an empty profile so the user's keys exist before our profile overrides them.
  apply_agents 'namespace fleet
pub fn test_home() -> Home { empty_home() }' || return
  in_vm '
    set -eu
    mkdir -p ~/.claude ~/.config/opencode /tmp/agos-agents/proj-override/.claude /tmp/agos-agents/proj-override/.codex
    [[ -f ~/.claude/settings.json ]] || printf "{}\n" >~/.claude/settings.json
    [[ -f ~/.config/opencode/opencode.json ]] || printf "{}\n" >~/.config/opencode/opencode.json
    jq ". + {\"userKey\":\"before\",\"model\":\"claude-old-user\"}" ~/.claude/settings.json >~/.claude/settings.json.tmp
    mv ~/.claude/settings.json.tmp ~/.claude/settings.json
    jq ". + {\"userKey\":\"before\",\"model\":\"fake/opencode-old-user\"}" ~/.config/opencode/opencode.json >~/.config/opencode/opencode.json.tmp
    mv ~/.config/opencode/opencode.json.tmp ~/.config/opencode/opencode.json
  ' || return

  # Re-apply so H7 records user's previous keys before switching back.
  apply_agents "namespace fleet
priv fn j(text: str) -> std.json.Value { std.json.Value.parse(text) ?? .Null }
pub fn test_home() -> Home {
    let h = empty_home()
    h.agents = Agents {
        claude: j(\"{\\\"model\\\":\\\"claude-profile-model\\\"}\")
        codex: j(\"{\\\"model\\\":\\\"gpt-profile-model\\\",\\\"model_provider\\\":\\\"fake\\\",\\\"model_providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"base_url\\\":\\\"http://127.0.0.1:$port/v1\\\",\\\"wire_api\\\":\\\"responses\\\"}}}\")
        opencode: j(\"{\\\"model\\\":\\\"fake/profile-model\\\",\\\"providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"package\\\":\\\"aisdk:@ai-sdk/openai-compatible\\\",\\\"settings\\\":{\\\"baseURL\\\":\\\"http://127.0.0.1:$port/v1\\\",\\\"apiKey\\\":\\\"x\\\"},\\\"models\\\":{\\\"profile-model\\\":{\\\"name\\\":\\\"p\\\"},\\\"project-model\\\":{\\\"name\\\":\\\"proj\\\"}}}}}\")
    }
    h
}" || return

  in_vm "
    set -eu
    # Agent edits another key; both profile and agent keys stay.
    jq '. + {\"agentAdded\":true}' ~/.claude/settings.json >~/.claude/settings.json.tmp
    mv ~/.claude/settings.json.tmp ~/.claude/settings.json
    jq -e '.model == \"claude-profile-model\" and .agentAdded == true and .userKey == \"before\"' ~/.claude/settings.json >/dev/null
    jq '. + {\"agentAdded\":true}' ~/.config/opencode/opencode.json >~/.config/opencode/opencode.json.tmp
    mv ~/.config/opencode/opencode.json.tmp ~/.config/opencode/opencode.json
    jq -e '.model == \"fake/profile-model\" and .agentAdded == true and .userKey == \"before\"' ~/.config/opencode/opencode.json >/dev/null

    # Project settings override profile model for all three.
    cd /tmp/agos-agents/proj-override
    printf '{\"model\":\"claude-project-model\"}\n' >.claude/settings.json
    printf 'model = \"gpt-project-model\"\n' >.codex/config.toml
    printf '{\"model\":\"fake/project-model\"}\n' >opencode.json

    rm -rf /tmp/agos-agents/req/*
    ANTHROPIC_BASE_URL=http://127.0.0.1:$port ANTHROPIC_API_KEY=fake \
      timeout 45 claude -p --output-format stream-json --verbose 'hi' >/dev/null
    grep -q '\"model\": \"claude-project-model\"' /tmp/agos-agents/req/001.json

    rm -rf /tmp/agos-agents/req/*
    timeout 45 codex exec --skip-git-repo-check 'hi' </dev/null >/dev/null 2>&1
    grep -q '\"model\": \"gpt-project-model\"' /tmp/agos-agents/req/001.json

    rm -rf /tmp/agos-agents/req/*
    timeout 45 opencode run 'hi' </dev/null >/dev/null 2>&1
    grep -q '\"model\": \"fake/project-model\"' /tmp/agos-agents/req/001.json

    # Undo restores user's previous model and keeps agentAdded.
    agos undo
    jq -e '.model == \"claude-old-user\" and .agentAdded == true and .userKey == \"before\"' ~/.claude/settings.json >/dev/null
    jq -e '.model == \"fake/opencode-old-user\" and .agentAdded == true and .userKey == \"before\"' ~/.config/opencode/opencode.json >/dev/null
  "
}

bad_codex_reverts_system() {
  local before
  before=$(system)
  ! apply_agents 'namespace fleet
priv fn j(text: str) -> std.json.Value { std.json.Value.parse(text) ?? .Null }
pub fn test_home() -> Home {
    let h = empty_home()
    h.agents.codex = j("{\"model_reasoning_effort\":\"nonsense\"}")
    h
}' >"$state/err" 2>&1 || return
  cat "$state/err"
  grep -qi 'codex' "$state/err" || return
  [[ $(system) == "$before" ]]
}

tests() {
  setup_fakes || return
  expect H11 "instructions, skill, command and subagent reach Claude Code, Codex and OpenCode from one source" h11_one_source_all_three
  expect H11 "empty agent profile keeps base Codex config and undo restores profile items" h11_empty_keeps_base_and_undo
  expect H12 "program and URL MCP servers connect in all three with key, plain env and Bearer, and the key is in no file" h12_mcp_all_three_and_no_secret_on_disk
  expect H12 "a missing key variable is named and stops nothing else" h12_missing_key_variable_isolated
  expect H13 "hooks run, status line is configured, model and refused command work, and subagent tools are limited" h13_hooks_status_model_deny_and_subagent_tools
  expect H13 "agent edits stay, a project model overrides ours, and undo restores what was there" h13_user_edits_project_model_and_undo
  expect H13 "a bad codex value is refused by agos check and restores the previous system" bad_codex_reverts_system
  stop_server
  timed "profile agents"
}
