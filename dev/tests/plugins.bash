# shellcheck shell=bash disable=SC2034,SC2154,SC1091
# Shared helpers for archive and plugin (H16) VM tests.
# shellcheck source=dev/tests/profile-agents.bash
. dev/tests/profile-agents.bash

# Reuse test_key from setup_fakes so the fake HTTP MCP server in model.py validates Bearer ${PLUG_TOKEN}.
plug_token=$test_key

setup_plugin_server() {
  local model_port=$1
  in_vm bash -s -- "$plug_token" "$model_port" <<'SH'
    set -eu
    plug_token=$1
    model_port=$2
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
arg_tok_raw = sys.argv[4] if len(sys.argv) > 4 else ""
with open("/tmp/agos-plugins/token", encoding="utf-8") as f:
    token = f.read().strip()
tok_state = "arrived" if os.environ.get("PLUG_TOKEN") == token else "missing"
api_state = "arrived" if os.environ.get("API_KEY") == token else "missing"
pre_state = "arrived" if os.environ.get("PRE_VAL") == f"pre-{token}" else "missing"
arg_tok = "arrived" if arg_tok_raw == f"--tok={token}" else "missing"
env_root = os.environ.get("CLAUDE_PLUGIN_ROOT", "MISSING")
plain = os.environ.get("PLAIN_VAR", "missing")
with open(log, "a", encoding="utf-8") as f:
    f.write(
        f"tag={tag} token={tok_state} api={api_state} pre={pre_state} arg_tok={arg_tok} "
        f"plain={plain} env_root={env_root} arg_root={arg_root}\n"
    )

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

    # Archive 1: full plugin with plugin.json, skill (+ script), quoted command description,
    # multiline subagent description (tools: Read), MCP with env/args vars, command+http+matcher+if hooks.
    d1=/tmp/agos-plugins/src/demo
    mkdir -p "$d1/.claude-plugin" "$d1/skills/plugskill/scripts" "$d1/commands" "$d1/agents" "$d1/hooks"
    printf '{"name":"demo","version":"1.0.0"}\n' >"$d1/.claude-plugin/plugin.json"
    cat >"$d1/skills/plugskill/SKILL.md" <<'MD'
---
name: plugskill
description: DEMO_SKILL_DESC
---
DEMO_SKILL_BODY ${CLAUDE_PLUGIN_ROOT}/skills/plugskill
MD
    printf '#!/bin/sh\necho PLUGSKILL_SCRIPT_OK\n' >"$d1/skills/plugskill/scripts/run.sh"
    chmod +x "$d1/skills/plugskill/scripts/run.sh"
    cat >"$d1/commands/plugcmd.md" <<'MD'
---
description: "DEMO_CMD_DESC"
---
DEMO_CMD_BODY ${CLAUDE_PLUGIN_ROOT}/bin/demo
MD
    cat >"$d1/agents/plugagent.md" <<'MD'
---
name: plugagent
description: >
  DEMO_AGENT_DESC
tools: Read
---
DEMO_AGENT_BODY ${CLAUDE_PLUGIN_ROOT}
MD
    cat >"$d1/.mcp.json" <<'JSON'
{
  "mcpServers": {
    "plugmcp": {
      "command": "/tmp/agos-plugins/mcp.py",
      "args": ["/tmp/agos-plugins/mcp.log", "plugmcp", "${CLAUDE_PLUGIN_ROOT}", "--tok=${PLUG_TOKEN}"],
      "env": {
        "PLUG_TOKEN": "${PLUG_TOKEN}",
        "API_KEY": "${PLUG_TOKEN}",
        "PRE_VAL": "pre-${PLUG_TOKEN}",
        "PLAIN_VAR": "plug-ok"
      }
    }
  }
}
JSON
    cat >"$d1/hooks/run.sh" <<'HOOK'
#!/usr/bin/env bash
printf 'event=%s root=%s\n' "${1:-unknown}" "${CLAUDE_PLUGIN_ROOT:-MISSING}" >>/tmp/agos-plugins/hook.log
HOOK
    chmod +x "$d1/hooks/run.sh"
    cat >"$d1/hooks/hooks.json" <<'JSON'
{
  "hooks": {
    "SessionStart": [
      {
        "hooks": [
          {"type": "command", "command": "${CLAUDE_PLUGIN_ROOT}/hooks/run.sh SessionStart"},
          {"type": "http", "url": "http://127.0.0.1:1/unused-hook"}
        ]
      }
    ],
    "UserPromptSubmit": [
      {
        "hooks": [
          {"type": "command", "command": "${CLAUDE_PLUGIN_ROOT}/hooks/run.sh UserPromptSubmit"}
        ]
      }
    ],
    "PreToolUse": [
      {
        "matcher": "Bash",
        "hooks": [
          {"type": "command", "command": "${CLAUDE_PLUGIN_ROOT}/hooks/run.sh PreToolUse-Bash", "timeout": 15}
        ]
      },
      {
        "matcher": "Nothing",
        "hooks": [
          {"type": "command", "command": "${CLAUDE_PLUGIN_ROOT}/hooks/run.sh PreToolUse-Nothing"}
        ]
      },
      {
        "hooks": [
          {"type": "command", "command": "${CLAUDE_PLUGIN_ROOT}/hooks/run.sh PreToolUse-If", "if": "Bash(never *)"}
        ]
      }
    ],
    "PostToolUse": [
      {
        "hooks": [
          {"type": "command", "command": "${CLAUDE_PLUGIN_ROOT}/hooks/run.sh PostToolUse"}
        ]
      }
    ],
    "Stop": [
      {
        "hooks": [
          {"type": "command", "command": "${CLAUDE_PLUGIN_ROOT}/hooks/run.sh Stop"}
        ]
      }
    ],
    "SessionEnd": [
      {
        "hooks": [
          {"type": "command", "command": "${CLAUDE_PLUGIN_ROOT}/hooks/run.sh SessionEnd"}
        ]
      }
    ]
  }
}
JSON
    tar -C /tmp/agos-plugins/src -czf /tmp/agos-plugins/files/demo.tar.gz demo

    # Archive 2: plugin without plugin.json, flat .mcp.json with URL server, raw skill (no frontmatter),
    # command, plus folder and standalone skill.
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
    cat >"$d2/.mcp.json" <<JSON
{
  "plugurl": {
    "type": "http",
    "url": "http://127.0.0.1:$model_port/mcp",
    "headers": {
      "Authorization": "Bearer \${PLUG_TOKEN}"
    }
  }
}
JSON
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

    # Archive 3b: different files served later behind the same URL as second-v2.
    d3b=/tmp/agos-plugins/src/second-v3
    cp -r "$d2" "$d3b"
    sed -i 's/SECOND_CMD_BODY v1/SECOND_CMD_BODY v3/' "$d3b/commands/seccmd.md"
    sed -i 's/SECOND_SKILL_BODY v1/SECOND_SKILL_BODY v3/' "$d3b/skills/secskill/SKILL.md"
    tar -C /tmp/agos-plugins/src -czf /tmp/agos-plugins/files/second-v3.tar.gz second-v3

    # Archive 4: marketplace (no plugin at top, children plugins/alpha and plugins/beta).
    dm=/tmp/agos-plugins/src/market
    mkdir -p "$dm/.claude-plugin" "$dm/plugins/alpha/skills/a" "$dm/plugins/beta/commands"
    printf '{"name":"mkt"}\n' >"$dm/.claude-plugin/marketplace.json"
    printf '%s\n' '---' 'name: a' 'description: A' '---' 'ALPHA_SKILL_BODY' >"$dm/plugins/alpha/skills/a/SKILL.md"
    alpha="$dm/plugins/alpha"
    mkdir -p "$alpha/skills/release notes" "$alpha/commands" "$alpha/agents"
    printf '%s\n' '---' 'name: release-notes' 'description: Notes' '---' 'Notes' >"$alpha/skills/release notes/SKILL.md"
    printf 'Bad stem\n' >"$alpha/commands/...md"
    printf 'Bad agent\n' >"$alpha/agents/"$'line\nbreak.md'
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

    # Archive 7: invalid plugin.json with a valid skill (so empty-folder refusal cannot mask it).
    db=/tmp/agos-plugins/src/badjson
    mkdir -p "$db/.claude-plugin" "$db/skills/okskill"
    printf '{not json\n' >"$db/.claude-plugin/plugin.json"
    printf '%s\n' '---' 'name: okskill' 'description: OK' '---' 'OK' >"$db/skills/okskill/SKILL.md"
    tar -C /tmp/agos-plugins/src -czf /tmp/agos-plugins/files/badjson.tar.gz badjson

    # Archive 8: archive containing a symlink that escapes the archive root.
    dl=/tmp/agos-plugins/src/badlink
    mkdir -p "$dl/skills/s"
    printf '%s\n' '---' 'name: s' 'description: S' '---' 'S' >"$dl/skills/s/SKILL.md"
    ln -s /etc/hostname "$dl/escape"
    tar -C /tmp/agos-plugins/src -czf /tmp/agos-plugins/files/badlink.tar.gz badlink

    # Archive 9: subfolder with spaces, literal $HOME and single quote, plus space-named MCP server and invalid/reserved MCP keys.
    dt="/tmp/agos-plugins/src/tricky/sub \$HOME 'q' \${TAG}"
    mkdir -p "$dt/hooks" "$dt/skills/tskill"
    printf '%s\n' '---' 'name: tskill' 'description: Tricky' '---' 'TRICKY' >"$dt/skills/tskill/SKILL.md"
    cat >"$dt/hooks/run.sh" <<'HOOK'
#!/usr/bin/env bash
printf 'tricky_root=%s\n' "${CLAUDE_PLUGIN_ROOT:-MISSING}" >>/tmp/agos-plugins/tricky.log
HOOK
    chmod +x "$dt/hooks/run.sh"
    cat >"$dt/hooks/hooks.json" <<'JSON'
{
  "hooks": {
    "SessionStart": [
      {
        "hooks": [
          {"type": "command", "command": "\"${CLAUDE_PLUGIN_ROOT}/hooks/run.sh\""}
        ]
      }
    ]
  }
}
JSON
    cp /tmp/agos-plugins/mcp.py "$dt/mcp.py"
    cat >"$dt/.mcp.json" <<'JSON'
{
  "my mcp": {
    "command": "/tmp/agos-plugins/mcp.py",
    "args": ["/tmp/agos-plugins/mcp.log", "my-mcp", "${CLAUDE_PLUGIN_ROOT}"],
    "env": {
      "PLUG_TOKEN": "${PLUG_TOKEN}"
    }
  },
  "goodmcp": {
    "command": "${CLAUDE_PLUGIN_ROOT}/mcp.py",
    "args": ["/tmp/agos-plugins/mcp.log", "goodmcp", "${CLAUDE_PLUGIN_ROOT}", "--tok=${PLUG_TOKEN}"],
    "env": {
      "PLUG_TOKEN": "${PLUG_TOKEN}",
      "API_KEY": "${PLUG_TOKEN}",
      "PRE_VAL": "pre-${PLUG_TOKEN}",
      "PLAIN_VAR": "plug-ok"
    }
  },
  "badkey": {
    "command": "/tmp/agos-plugins/mcp.py",
    "env": {
      "BAD-KEY": "${PLUG_TOKEN}"
    }
  },
  "resroot": {
    "command": "/tmp/agos-plugins/mcp.py",
    "env": {
      "CLAUDE_PLUGIN_ROOT": "/elsewhere"
    }
  }
}
JSON
    tar -C /tmp/agos-plugins/src -czf /tmp/agos-plugins/files/tricky.tar.gz tricky

    # Compute unpacked SRI hashes for all test archives using Nix, then delete each path from the store
    # so the first real apply must fetch it from the HTTP server.
    for name in demo second-v1 second-v2 second-v3 market clash badjson badlink tricky; do
      out=$(nix-prefetch-url --unpack --name archive --print-path "file:///tmp/agos-plugins/files/$name.tar.gz" 2>/dev/null)
      b32=$(head -n 1 <<<"$out")
      p=$(tail -n 1 <<<"$out")
      sri=$(nix-hash --type sha256 --to-sri "$b32")
      printf '%s\n' "$sri" >"/tmp/agos-plugins/$name.hash"
      nix-store --delete "$p" >/dev/null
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
