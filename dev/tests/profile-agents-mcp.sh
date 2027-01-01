# shellcheck shell=bash disable=SC2154
# H12: program and URL MCP servers, keys, shell-quoted before, leak check, and missing keys. dev/vm runs this.
# shellcheck source=dev/tests/profile-agents.bash
. dev/tests/profile-agents.bash

h12_mcp_all_three_and_no_secret_on_disk() {
  local model_port
  model_port=$(start_server) || return
  in_vm '
    set -eu
    mkdir -p ~/.codex ~/.config/opencode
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
    h.shell.env = [EnvVar { name: \"SHELL_ONLY_VAR\", value: \"plain-not-a-secret\" }]
    h.agents = Agents {
        mcp: [
            Mcp {
                name: \"prof-same\"
                kind: .Program { command: \"/tmp/agos-agents/mcp.py\", args: [\"/tmp/agos-agents/mcp.log\", \"same\"] }
                env: [EnvVar { name: \"PLAIN_ENV\", value: \"info\" }]
                keys: [
                    Key { name: \"SAME_KEY\", from: \"SAME_KEY\", before: \"\" },
                    Key { name: \"SHELL_ONLY_VAR\", from: \"SHELL_ONLY_VAR\", before: \"\" },
                ]
            },
            Mcp {
                name: \"prof-ren\"
                kind: .Program { command: \"/tmp/agos-agents/mcp.py\", args: [\"/tmp/agos-agents/mcp.log\", \"ren\"] }
                env: []
                keys: [
                    Key { name: \"MCP_KEY\", from: \"MY_KEY\", before: \"\" },
                    Key { name: \"PRE_VAL\", from: \"MY_KEY\", before: \"pre\\\"\$\$X \" },
                    Key { name: \"OTHER_KEY\", from: \"variable\" },
                ]
            },
            Mcp {
                name: \"prof-web\"
                kind: .Url { url: \"http://127.0.0.1:$model_port/mcp\" }
                env: []
                keys: [
                    Key { name: \"Authorization\", from: \"MY_KEY\", before: \"Bearer \" },
                    Key { name: \"X-Key\", from: \"MY_KEY\", before: \"\" },
                ]
            },
        ]
        codex: j(\"{\\\"model\\\":\\\"gpt-prof\\\",\\\"model_provider\\\":\\\"fake\\\",\\\"model_providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"base_url\\\":\\\"http://127.0.0.1:$model_port/v1\\\",\\\"wire_api\\\":\\\"responses\\\"}}}\")
        opencode: j(\"{\\\"model\\\":\\\"fake/prof-model\\\",\\\"providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"package\\\":\\\"aisdk:@ai-sdk/openai-compatible\\\",\\\"settings\\\":{\\\"baseURL\\\":\\\"http://127.0.0.1:$model_port/v1\\\",\\\"apiKey\\\":\\\"x\\\"},\\\"models\\\":{\\\"prof-model\\\":{\\\"name\\\":\\\"p\\\"}}}}}\")
    }
    h
}" || return

  in_vm "
    set -eu
    export MY_KEY=$test_key SAME_KEY=$test_key variable=present

    check_mcp_log() {
      local who=\$1
      grep -q 'tag=same same=arrived .* plain=info' /tmp/agos-agents/mcp.log || { echo \"\$who: same MCP key/plain env missing\"; cat /tmp/agos-agents/mcp.log; exit 1; }
      grep -q 'tag=ren .* renamed=arrived prefixed=arrived ' /tmp/agos-agents/mcp.log || { echo \"\$who: renamed/prefixed MCP key missing\"; cat /tmp/agos-agents/mcp.log; exit 1; }
    }

    # 1. Claude Code
    rm -f /tmp/agos-agents/mcp.log /tmp/agos-agents/http.log
    ANTHROPIC_BASE_URL=http://127.0.0.1:$model_port ANTHROPIC_API_KEY=fake \
      timeout 45 claude -p --output-format stream-json --verbose 'hello' </dev/null >/tmp/agos-agents/cl-mcp.jsonl || { echo 'claude mcp exited nonzero'; tail -n 3 /tmp/agos-agents/cl-mcp.jsonl; exit 1; }
    python3 - <<'PY'
import json
init = json.loads(open('/tmp/agos-agents/cl-mcp.jsonl', encoding='utf-8').readline())
names = {s['name']: s['status'] for s in init.get('mcp_servers', [])}
for want in ('user-mcp', 'plugin:agos:prof-same', 'plugin:agos:prof-ren', 'plugin:agos:prof-web'):
    assert names.get(want) == 'connected', f'claude mcp missing/unconnected {want}: {names}'
assert 'mcp__plugin_agos_prof-same__ping' in init.get('tools', []), init.get('tools')
PY
    check_mcp_log claude
    grep -q 'claude-code.* bearer=ok x-key=ok' /tmp/agos-agents/http.log || { echo 'claude HTTP MCP auth missing'; cat /tmp/agos-agents/http.log; exit 1; }

    # 2. Codex: clear logs before Codex so its /bin/sh wrapper is proved independently.
    rm -f /tmp/agos-agents/mcp.log /tmp/agos-agents/http.log /tmp/agos-agents/req/*
    codex mcp list --json </dev/null >/tmp/agos-agents/cx-mcp.json
    for want in box user-mcp prof-same prof-ren prof-web; do
      jq -e --arg n \"\$want\" 'any(.[]; .name == \$n and .enabled == true and .disabled_reason == null)' /tmp/agos-agents/cx-mcp.json >/dev/null || {
        echo \"codex mcp missing/disabled \$want\"; cat /tmp/agos-agents/cx-mcp.json; exit 1;
      }
    done
    timeout 45 codex exec --skip-git-repo-check 'hello' </dev/null >/tmp/agos-agents/cx-run.txt 2>&1
    python3 - <<'PY'
import glob, json
tools = set()
for p in sorted(glob.glob('/tmp/agos-agents/req/*.json')):
    for t in json.load(open(p, encoding='utf-8')).get('body', {}).get('tools', []) or []:
        if t.get('name'):
            tools.add(t['name'])
for want in ('mcp__prof_same', 'mcp__prof_ren', 'mcp__prof_web', 'mcp__user_mcp'):
    assert any(t.startswith(want) for t in tools), f'codex request missing connected MCP tool {want}: {sorted(tools)}'
PY
    check_mcp_log codex
    grep -q 'codex-mcp-client.* bearer=ok x-key=ok' /tmp/agos-agents/http.log || { echo 'codex HTTP MCP auth missing'; cat /tmp/agos-agents/http.log; exit 1; }

    # 3. OpenCode: clear logs before reload and wait until all four servers report connected.
    rm -f /tmp/agos-agents/mcp.log /tmp/agos-agents/http.log
    opencode reload </dev/null >/dev/null 2>&1 || true
    for _ in {1..20}; do
      opencode mcp list </dev/null >/tmp/agos-agents/oc-mcp.txt 2>&1 || true
      all_ok=1
      for want in user-mcp prof-same prof-ren prof-web; do
        grep -qE \"[[:space:]]\${want}[[:space:]]+connected\" /tmp/agos-agents/oc-mcp.txt || all_ok=0
      done
      ((all_ok == 1)) && break
      sleep 0.5
    done
    for want in user-mcp prof-same prof-ren prof-web; do
      grep -qE \"[[:space:]]\${want}[[:space:]]+connected\" /tmp/agos-agents/oc-mcp.txt || {
        echo \"opencode mcp not connected: \$want\"; cat /tmp/agos-agents/oc-mcp.txt; exit 1;
      }
    done
    timeout 45 opencode run 'hello' </dev/null >/tmp/agos-agents/oc-run.txt 2>&1
    check_mcp_log opencode
    grep -q 'opencode.* bearer=ok x-key=ok' /tmp/agos-agents/http.log || { echo 'opencode HTTP MCP auth missing'; cat /tmp/agos-agents/http.log; exit 1; }

    # Secret must not appear in any config, cache, state, request log, or journal.
    checked=0
    for p in /run/current-system/home/agents /etc/claude-code /etc/codex /etc/opencode \
      ~/.claude ~/.claude.json ~/.codex ~/.config/opencode ~/.local/share ~/.local/state/agos ~/.cache \
      /tmp/agos-agents/req /tmp/agos-agents/mcp.log /tmp/agos-agents/http.log; do
      [[ -e \$p ]] || continue
      checked=\$((checked + 1))
      rc=0
      if [[ -d \$p ]]; then
        grep -rqF -- \"$test_key\" \"\$p\" || rc=\$?
      else
        grep -qF -- \"$test_key\" \"\$p\" || rc=\$?
      fi
      if ((rc == 0)); then echo \"secret leaked in \$p\"; exit 1; fi
      if ((rc != 1)); then echo \"grep failed (\$rc) checking \$p\"; exit 1; fi
    done
    ((checked >= 8)) || { echo \"too few paths checked for secret leak: \$checked\"; exit 1; }
    jrc=0
    sudo journalctl -q --no-pager | grep -qF -- \"$test_key\" || jrc=\$?
    if ((jrc == 0)); then echo 'secret leaked in journal'; exit 1; fi
    if ((jrc != 1)); then echo \"journal grep failed (\$jrc)\"; exit 1; fi
    echo H12_OK
  "
}

h12_missing_key_variable_isolated() {
  local model_port
  model_port=$(in_vm cat /tmp/agos-agents/port) || return
  in_vm "
    set -eu
    unset MY_KEY SAME_KEY variable
    # Reload keeps the environment of the running OpenCode server. Start a new one without the keys.
    opencode service stop </dev/null
    rm -f /tmp/agos-agents/mcp.log /tmp/agos-agents/http.log

    # agos check reports missing keys on a line that does not fail the check, and sees shell.env.
    chk=\$(agos check </dev/null 2>&1) || { echo \"agos check failed on missing key: \$chk\"; exit 1; }
    for want in SAME_KEY prof-same MY_KEY prof-ren prof-web; do
      grep -q \"\$want\" <<<\"\$chk\" || { echo \"agos check missing \$want: \$chk\"; exit 1; }
    done
    # The checker must not mistake its own shell variables for a key.
    grep -q 'prof-ren.*variable' <<<\"\$chk\" || { echo \"agos check missed a lowercase variable: \$chk\"; exit 1; }
    if grep -q 'SHELL_ONLY_VAR' <<<\"\$chk\"; then echo \"agos check reported shell.env var SHELL_ONLY_VAR as missing: \$chk\"; exit 1; fi

    # All three sessions and the user MCP server still work with MY_KEY/SAME_KEY unset.
    ANTHROPIC_BASE_URL=http://127.0.0.1:$model_port ANTHROPIC_API_KEY=fake \
      timeout 45 claude -p --output-format stream-json --verbose 'hello' </dev/null >/tmp/agos-agents/cl-miss.jsonl
    python3 - <<'PY'
import json
init = json.loads(open('/tmp/agos-agents/cl-miss.jsonl', encoding='utf-8').readline())
names = {s['name']: s['status'] for s in init.get('mcp_servers', [])}
assert names.get('user-mcp') == 'connected', f'claude user-mcp failed with missing key: {names}'
PY

    timeout 45 codex exec --skip-git-repo-check 'hello' </dev/null >/tmp/agos-agents/cx-miss.txt 2>&1
    grep -q 'done' /tmp/agos-agents/cx-miss.txt || { echo 'codex did not finish with missing key'; cat /tmp/agos-agents/cx-miss.txt; exit 1; }

    opencode reload </dev/null >/dev/null 2>&1 || true
    timeout 45 opencode run 'hello' </dev/null >/tmp/agos-agents/oc-miss.txt 2>&1
    grep -q 'done' /tmp/agos-agents/oc-miss.txt || { echo 'opencode did not finish with missing key'; cat /tmp/agos-agents/oc-miss.txt; exit 1; }

    grep -q 'tag=claude-user' /tmp/agos-agents/mcp.log || { echo 'claude user-mcp did not start'; exit 1; }
    grep -q 'tag=codex-user' /tmp/agos-agents/mcp.log || { echo 'codex user-mcp did not start'; exit 1; }
    grep -q 'tag=opencode-user' /tmp/agos-agents/mcp.log || { echo 'opencode user-mcp did not start'; exit 1; }
    if grep -q 'same=arrived' /tmp/agos-agents/mcp.log; then echo 'unexpected SAME_KEY arrived'; exit 1; fi
    if grep -q 'renamed=arrived' /tmp/agos-agents/mcp.log; then echo 'unexpected MY_KEY arrived'; exit 1; fi
    if [[ -f /tmp/agos-agents/http.log ]] && grep -q 'bearer=ok' /tmp/agos-agents/http.log; then echo 'unexpected Bearer arrived'; exit 1; fi
    echo H12_MISS_OK
  "
}

tests() {
  setup_fakes || return
  expect H12 "program and URL MCP servers connect in all three with key, plain env and quoted before, and key is in no file" h12_mcp_all_three_and_no_secret_on_disk
  expect H12 "a missing key variable is named without failing agos check, shell.env is ignored, and sessions still work" h12_missing_key_variable_isolated
  stop_server
  timed "profile agents mcp"
}
