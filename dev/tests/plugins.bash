# shellcheck shell=bash disable=SC2034,SC2154,SC1091
# Shared helpers for archive and plugin (H16) VM tests.
# shellcheck source=dev/tests/profile-agents.bash
. dev/tests/profile-agents.bash

plug_token="FAKE_PLUG_TOKEN_9182"

setup_plugin_server() {
  in_vm bash -s -- "$plug_token" <<'SH'
    set -eu
    plug_token=$1
    rm -rf /tmp/agos-plugins
    mkdir -p /tmp/agos-plugins/files /tmp/agos-plugins/src
    printf '%s' "$plug_token" >/tmp/agos-plugins/token
    chmod 600 /tmp/agos-plugins/token

    cat >/tmp/agos-plugins/mcp.py <<'PY'
#!/usr/bin/env python3
import json, os, sys

log = sys.argv[1]
tag = sys.argv[2]
arg_root = sys.argv[3] if len(sys.argv) > 3 else ""
with open("/tmp/agos-plugins/token", encoding="utf-8") as f:
    token = f.read().strip()
tok_state = "arrived" if os.environ.get("PLUG_TOKEN") == token else "missing"
env_root = os.environ.get("CLAUDE_PLUGIN_ROOT", "MISSING")
plain = os.environ.get("PLAIN_VAR", "missing")
with open(log, "a", encoding="utf-8") as f:
    f.write(f"tag={tag} token={tok_state} plain={plain} env_root={env_root} arg_root={arg_root}\n")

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
        "tools/list": {"tools": [{"name": "ping", "description": "plugin probe",
                                  "inputSchema": {"type": "object", "properties": {}}}]},
        "tools/call": {"content": [{"type": "text", "text": "pong"}]},
    }.get(method, {})
    print(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": res}), flush=True)
PY
    chmod +x /tmp/agos-plugins/mcp.py

    # Archive 1: full plugin with plugin.json, skill, command, subagent (tools: Read), MCP, command+http hooks.
    d1=/tmp/agos-plugins/src/demo
    mkdir -p "$d1/.claude-plugin" "$d1/skills/plugskill" "$d1/commands" "$d1/agents" "$d1/hooks"
    printf '{"name":"demo","version":"1.0.0"}\n' >"$d1/.claude-plugin/plugin.json"
    cat >"$d1/skills/plugskill/SKILL.md" <<'MD'
---
name: plugskill
description: DEMO_SKILL_DESC
---
DEMO_SKILL_BODY ${CLAUDE_PLUGIN_ROOT}/skills/plugskill
MD
    cat >"$d1/commands/plugcmd.md" <<'MD'
---
description: DEMO_CMD_DESC
---
DEMO_CMD_BODY ${CLAUDE_PLUGIN_ROOT}/bin/demo
MD
    cat >"$d1/agents/plugagent.md" <<'MD'
---
name: plugagent
description: DEMO_AGENT_DESC
tools: Read
---
DEMO_AGENT_BODY ${CLAUDE_PLUGIN_ROOT}
MD
    cat >"$d1/.mcp.json" <<'JSON'
{
  "mcpServers": {
    "plugmcp": {
      "command": "/tmp/agos-plugins/mcp.py",
      "args": ["/tmp/agos-plugins/mcp.log", "plugmcp", "${CLAUDE_PLUGIN_ROOT}"],
      "env": {
        "PLUG_TOKEN": "${PLUG_TOKEN}",
        "PLAIN_VAR": "plug-ok"
      }
    }
  }
}
JSON
    cat >"$d1/hooks/run.sh" <<'HOOK'
#!/usr/bin/env bash
printf 'root=%s\n' "${CLAUDE_PLUGIN_ROOT:-MISSING}" >>/tmp/agos-plugins/hook.log
HOOK
    chmod +x "$d1/hooks/run.sh"
    cat >"$d1/hooks/hooks.json" <<'JSON'
{
  "hooks": {
    "SessionStart": [
      {
        "hooks": [
          {"type": "command", "command": "${CLAUDE_PLUGIN_ROOT}/hooks/run.sh"},
          {"type": "http", "url": "http://127.0.0.1:1/unused-hook"}
        ]
      }
    ]
  }
}
JSON
    tar -C /tmp/agos-plugins/src -czf /tmp/agos-plugins/files/demo.tar.gz demo

    # Archive 2: plugin without plugin.json, raw skill (no frontmatter), command, plus folder and standalone skill.
    d2=/tmp/agos-plugins/src/second-v1
    mkdir -p "$d2/skills/secskill" "$d2/skills/rawskill" "$d2/commands" "$d2/assets" "$d2/standalone-skills/archskill"
    cat >"$d2/skills/secskill/SKILL.md" <<'MD'
---
name: secskill
description: SECOND_SKILL_DESC
---
SECOND_SKILL_BODY v1
MD
    printf 'raw skill without frontmatter\n' >"$d2/skills/rawskill/SKILL.md"
    cat >"$d2/commands/seccmd.md" <<'MD'
---
description: SECOND_CMD_DESC
---
SECOND_CMD_BODY v1
MD
    printf 'ARCH_FOLDER_VAL\n' >"$d2/assets/note.txt"
    cat >"$d2/standalone-skills/archskill/SKILL.md" <<'MD'
---
name: archskill
description: ARCH_SKILL_DESC
---
ARCH_SKILL_BODY
MD
    tar -C /tmp/agos-plugins/src -czf /tmp/agos-plugins/files/second-v1.tar.gz second-v1

    # Archive 3: new revision of second (still no plugin.json) to prove name stays stable.
    d3=/tmp/agos-plugins/src/second-v2
    cp -r "$d2" "$d3"
    sed -i 's/SECOND_CMD_BODY v1/SECOND_CMD_BODY v2/' "$d3/commands/seccmd.md"
    sed -i 's/SECOND_SKILL_BODY v1/SECOND_SKILL_BODY v2/' "$d3/skills/secskill/SKILL.md"
    tar -C /tmp/agos-plugins/src -czf /tmp/agos-plugins/files/second-v2.tar.gz second-v2

    # Archive 4: marketplace (no plugin at top, children alpha and beta).
    dm=/tmp/agos-plugins/src/market
    mkdir -p "$dm/.claude-plugin" "$dm/plugins/alpha/skills/a" "$dm/plugins/beta/commands"
    printf '{"name":"mkt"}\n' >"$dm/.claude-plugin/marketplace.json"
    printf '%s\n' '---' 'name: a' 'description: A' '---' 'A' >"$dm/plugins/alpha/skills/a/SKILL.md"
    printf '%s\n' '---' 'description: B' '---' 'B' >"$dm/plugins/beta/commands/b.md"
    tar -C /tmp/agos-plugins/src -czf /tmp/agos-plugins/files/market.tar.gz market

    # Archive 5: plugin with same skill name as demo (plugskill) for duplicate-name check.
    dc=/tmp/agos-plugins/src/clash
    mkdir -p "$dc/skills/plugskill"
    printf '%s\n' '---' 'name: plugskill' 'description: CLASH' '---' 'CLASH' >"$dc/skills/plugskill/SKILL.md"
    tar -C /tmp/agos-plugins/src -czf /tmp/agos-plugins/files/clash.tar.gz clash

    # Archive 6: small archive used only when server is off (never prefetched).
    du=/tmp/agos-plugins/src/unfetched
    mkdir -p "$du/skills/unfetch"
    printf '%s\n' '---' 'name: unfetch' 'description: U' '---' 'U' >"$du/skills/unfetch/SKILL.md"
    tar -C /tmp/agos-plugins/src -czf /tmp/agos-plugins/files/unfetched.tar.gz unfetched

    # Archive 7: invalid plugin.json.
    db=/tmp/agos-plugins/src/badjson
    mkdir -p "$db/.claude-plugin"
    printf '{not json\n' >"$db/.claude-plugin/plugin.json"
    tar -C /tmp/agos-plugins/src -czf /tmp/agos-plugins/files/badjson.tar.gz badjson

    # Compute unpacked SRI hashes for all test archives using Nix.
    for name in demo second-v1 second-v2 market clash badjson; do
      b32=$(nix-prefetch-url --unpack "file:///tmp/agos-plugins/files/$name.tar.gz" 2>/dev/null)
      sri=$(nix-hash --type sha256 --to-sri "$b32")
      printf '%s\n' "$sri" >"/tmp/agos-plugins/$name.hash"
    done

    # Delete the unpacked paths added above so the first real apply actually downloads from the HTTP server.
    for name in demo second-v1 second-v2 market clash badjson; do
      p=$(nix-prefetch-url --unpack --print-path "file:///tmp/agos-plugins/files/$name.tar.gz" 2>/dev/null | tail -n 1)
      nix-store --delete "$p" >/dev/null 2>&1 || true
    done

    cat >/tmp/agos-plugins/srv.py <<'PY'
#!/usr/bin/env python3
import os, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

files_dir = sys.argv[1]
log_path = sys.argv[2]

class H(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass
    def do_GET(self):
        with open(log_path, "a", encoding="utf-8") as f:
            f.write(self.path + "\n")
            f.flush()
        if self.path == "/hang":
            time.sleep(120)
            return
        name = self.path.lstrip("/")
        path = os.path.join(files_dir, name)
        if not name or "/" in name or not os.path.isfile(path):
            self.send_response(404)
            self.end_headers()
            return
        with open(path, "rb") as f:
            data = f.read()
        self.send_response(200)
        self.send_header("Content-Type", "application/gzip")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

server = ThreadingHTTPServer(("127.0.0.1", 0), H)
print(server.server_port, flush=True)
server.serve_forever()
PY
    chmod +x /tmp/agos-plugins/srv.py
SH
}

start_plugin_server() {
  in_vm '
    set -eu
    if [[ -f /tmp/agos-plugins/srv.pid ]]; then kill "$(cat /tmp/agos-plugins/srv.pid)" 2>/dev/null || true; fi
    rm -f /tmp/agos-plugins/port /tmp/agos-plugins/req.log /tmp/agos-plugins/srv.err
    python3 /tmp/agos-plugins/srv.py /tmp/agos-plugins/files /tmp/agos-plugins/req.log </dev/null >/tmp/agos-plugins/port 2>/tmp/agos-plugins/srv.err &
    echo $! >/tmp/agos-plugins/srv.pid
    for _ in {1..50}; do [[ -s /tmp/agos-plugins/port ]] && break; sleep 0.05; done
    cat /tmp/agos-plugins/port
  '
}

stop_plugin_server() {
  in_vm '
    if [[ -f /tmp/agos-plugins/srv.pid ]]; then
      kill "$(cat /tmp/agos-plugins/srv.pid)" 2>/dev/null || true
      rm -f /tmp/agos-plugins/srv.pid
    fi
  '
}

plug_hash() { in_vm "cat /tmp/agos-plugins/$1.hash"; }
