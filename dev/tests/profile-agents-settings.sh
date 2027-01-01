# shellcheck shell=bash disable=SC2154
# H13: hooks, status line, model, denied command, subagent tools, user edits, project override, bad codex revert.
# shellcheck source=dev/tests/profile-agents.bash
. dev/tests/profile-agents.bash

h13_hooks_status_model_deny_and_subagent_tools() {
  local model_port
  model_port=$(start_server) || return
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
                codex: j(\"{\\\"features\\\":{\\\"shell_tool\\\":false}}\")
                opencode: j(\"{\\\"mode\\\":\\\"subagent\\\",\\\"permission\\\":{\\\"edit\\\":\\\"deny\\\"}}\")
            },
        ]
        claude: j(\"{\\\"model\\\":\\\"claude-sonnet-5-5\\\",\\\"statusLine\\\":{\\\"type\\\":\\\"command\\\",\\\"command\\\":\\\"sh -c 'echo ran >>/tmp/agos-agents/claude-status.log; echo STATUS_PROF'\\\"},\\\"permissions\\\":{\\\"deny\\\":[\\\"Bash(touch /tmp/agos-agents/denied-claude*)\\\"]},\\\"hooks\\\":{\\\"SessionStart\\\":[{\\\"hooks\\\":[{\\\"type\\\":\\\"command\\\",\\\"command\\\":\\\"echo claude-hook >> /tmp/agos-agents/hook-claude.log\\\"}]}]}}\")
        codex: j(\"{\\\"model\\\":\\\"gpt-prof\\\",\\\"model_provider\\\":\\\"fake\\\",\\\"model_providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"base_url\\\":\\\"http://127.0.0.1:$model_port/v1\\\",\\\"wire_api\\\":\\\"responses\\\"}},\\\"tui\\\":{\\\"status_line\\\":[\\\"model-name\\\",\\\"current-dir\\\"]},\\\"hooks\\\":{\\\"SessionStart\\\":[{\\\"hooks\\\":[{\\\"type\\\":\\\"command\\\",\\\"command\\\":\\\"echo codex-hook >> /tmp/agos-agents/hook-codex.log\\\"}]}]}}\")
        codex_rules: \"prefix_rule(pattern=[\\\"touch\\\",\\\"/tmp/agos-agents/denied-codex\\\"], decision=\\\"forbidden\\\", justification=\\\"NO\\\")\\n\"
        opencode: j(\"{\\\"model\\\":\\\"fake/prof-model\\\",\\\"providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"package\\\":\\\"aisdk:@ai-sdk/openai-compatible\\\",\\\"settings\\\":{\\\"baseURL\\\":\\\"http://127.0.0.1:$model_port/v1\\\",\\\"apiKey\\\":\\\"x\\\"},\\\"models\\\":{\\\"prof-model\\\":{\\\"name\\\":\\\"p\\\"}}}},\\\"permissions\\\":[{\\\"action\\\":\\\"shell\\\",\\\"resource\\\":\\\"touch /tmp/agos-agents/denied-opencode*\\\",\\\"effect\\\":\\\"deny\\\"}]}\")
    }
    h
}" || return

  in_vm "
    set -eu
    rm -f /tmp/agos-agents/allowed-* /tmp/agos-agents/denied-* /tmp/agos-agents/hook-*.log /tmp/agos-agents/claude-status.log
    mkdir -p /tmp/agos-agents/agos-status-dir

    check_req_model() {
      local who=\$1 want=\$2
      python3 - \"\$who\" \"\$want\" <<'PY'
import glob, json, sys
who, want = sys.argv[1], sys.argv[2]
files = sorted(glob.glob('/tmp/agos-agents/req/*.json'))
assert files, f'{who}: no model requests recorded'
models = [json.load(open(p, encoding='utf-8')).get('body', {}).get('model') for p in files if isinstance(json.load(open(p, encoding='utf-8')).get('body'), dict)]
assert want in models, f'{who}: model mismatch, wanted {want!r}, got {models!r}'
PY
    }

    # Claude: allowed command runs, denied command is blocked, SessionStart hook runs, model matches.
    cat >/tmp/agos-agents/calls.json <<'JSON'
[{\"name\":\"Bash\",\"input\":{\"command\":\"touch /tmp/agos-agents/allowed-claude\"}},
 {\"name\":\"Bash\",\"input\":{\"command\":\"touch /tmp/agos-agents/denied-claude\"}}]
JSON
    rm -rf /tmp/agos-agents/req/*
    ANTHROPIC_BASE_URL=http://127.0.0.1:$model_port ANTHROPIC_API_KEY=fake \
      timeout 45 claude -p --output-format stream-json --verbose 'go' </dev/null >/tmp/agos-agents/cl13.jsonl || { echo 'claude h13 exited nonzero'; tail -n 3 /tmp/agos-agents/cl13.jsonl; exit 1; }
    test -e /tmp/agos-agents/allowed-claude || { echo 'claude allowed command did not run'; exit 1; }
    if [[ -e /tmp/agos-agents/denied-claude ]]; then echo 'claude denied command ran'; exit 1; fi
    grep -q 'claude-hook' /tmp/agos-agents/hook-claude.log || { echo 'claude hook did not run'; exit 1; }
    check_req_model claude claude-sonnet-5-5

    # Claude subagent reader must not receive Bash when invoked via Agent. \"claude -p\" stays until reader has finished.
    cat >/tmp/agos-agents/calls.json <<'JSON'
[{\"name\":\"Agent\",\"input\":{\"description\":\"read\",\"prompt\":\"check\",\"subagent_type\":\"reader\"}}]
JSON
    rm -rf /tmp/agos-agents/req/*
    ANTHROPIC_BASE_URL=http://127.0.0.1:$model_port ANTHROPIC_API_KEY=fake \
      timeout 45 claude -p --output-format stream-json --verbose 'go' </dev/null >/dev/null
    python3 - <<'PY'
import glob, json
found = False
for p in sorted(glob.glob('/tmp/agos-agents/req/*.json')):
    b = json.load(open(p, encoding='utf-8')).get('body', {})
    if 'Only read files.' in json.dumps(b.get('system', '')):
        found = True
        tools = [t.get('name') for t in b.get('tools', [])]
        assert 'Bash' not in tools, f'claude reader subagent still has Bash: {tools}'
        assert 'Read' in tools, f'claude reader subagent missing Read: {tools}'
assert found, 'claude reader subagent request not seen'
PY

    # Real 120x40 PTY for Claude Code status line (onboarding/trust pre-seeded in test harness only).
    rm -f /tmp/agos-agents/claude-status.log
    printf '{\"hasCompletedOnboarding\":true,\"customApiKeyResponses\":{\"approved\":[\"fake\"],\"rejected\":[]},\"projects\":{\"/tmp/agos-agents/agos-status-dir\":{\"hasTrustDialogAccepted\":true}}}\n' >~/.claude.json
    printf '[]\n' >/tmp/agos-agents/calls.json
    env ANTHROPIC_BASE_URL=http://127.0.0.1:$model_port ANTHROPIC_API_KEY=fake \
      python3 /tmp/agos-agents/pty_check.py file /tmp/agos-agents/agos-status-dir 12 /tmp/agos-agents/claude-status.log claude
    grep -q 'ran' /tmp/agos-agents/claude-status.log || { echo 'claude status line command did not run in terminal'; exit 1; }

    # Codex: SessionStart hook runs, exec_command allowed runs, rules block denied, model matches.
    cat >/tmp/agos-agents/calls.json <<'JSON'
[{\"name\":\"exec_command\",\"input\":{\"cmd\":\"touch /tmp/agos-agents/allowed-codex\"}},
 {\"name\":\"exec_command\",\"input\":{\"cmd\":\"touch /tmp/agos-agents/denied-codex\"}}]
JSON
    rm -rf /tmp/agos-agents/req/*
    timeout 45 codex exec --skip-git-repo-check 'go' </dev/null >/tmp/agos-agents/cx13.out 2>&1
    test -e /tmp/agos-agents/allowed-codex || { echo 'codex allowed command did not run'; cat /tmp/agos-agents/cx13.out; exit 1; }
    if [[ -e /tmp/agos-agents/denied-codex ]]; then echo 'codex denied command ran'; exit 1; fi
    grep -q 'codex-hook' /tmp/agos-agents/hook-codex.log || { echo 'codex hook did not run'; exit 1; }
    check_req_model codex gpt-prof

    # Codex subagent reader must not receive exec_command when spawned. \"codex exec\" ends with its own turn, and not
    # with the one of reader, so the model waits for the request of reader.
    cat >/tmp/agos-agents/calls.json <<'JSON'
[{\"name\":\"spawn_agent\",\"namespace\":\"multi_agent_v1\",\"input\":{\"agent_type\":\"reader\",\"message\":\"check\"},\"until\":\"Only read files.\"}]
JSON
    rm -rf /tmp/agos-agents/req/*
    timeout 45 codex exec --skip-git-repo-check 'go' </dev/null >/tmp/agos-agents/cx13-sub.out 2>&1
    python3 - <<'PY'
import glob, json
found = False
for p in sorted(glob.glob('/tmp/agos-agents/req/*.json')):
    b = json.load(open(p, encoding='utf-8')).get('body', {})
    if 'Only read files.' in json.dumps(b, ensure_ascii=False):
        found = True
        tools = [t.get('name') for t in b.get('tools', []) or []]
        assert 'exec_command' not in tools, f'codex reader subagent still has exec_command: {tools}'
assert found, 'codex reader subagent request not seen'
PY

    # Real 120x40 PTY for Codex status line.
    printf '[projects.\"/tmp/agos-agents/agos-status-dir\"]\ntrust_level = \"trusted\"\n' >~/.codex/config.toml
    footer='gpt-prof · /tmp/agos-agents/agos-status-dir'
    cx_tty=\$(env OPENAI_API_KEY=fake python3 /tmp/agos-agents/pty_check.py text /tmp/agos-agents/agos-status-dir 12 \"\$footer\" codex -c check_for_update_on_startup=false)
    grep -qF \"\$footer\" <<<\"\$cx_tty\" || { echo \"codex status line missing \$footer: \$cx_tty\"; exit 1; }

    # OpenCode: permissions in /etc/opencode/opencode.json; allowed runs, denied blocked, model has no fake/ prefix.
    opencode reload </dev/null >/dev/null 2>&1 || true
    grep -q 'denied-opencode' /etc/opencode/opencode.json || { echo 'opencode permissions missing from /etc/opencode/opencode.json'; exit 1; }
    cat >/tmp/agos-agents/calls.json <<'JSON'
[{\"name\":\"shell\",\"input\":{\"command\":\"touch /tmp/agos-agents/allowed-opencode\"}},
 {\"name\":\"shell\",\"input\":{\"command\":\"touch /tmp/agos-agents/denied-opencode\"}}]
JSON
    rm -rf /tmp/agos-agents/req/*
    timeout 45 opencode run 'go' </dev/null >/tmp/agos-agents/oc13.out 2>&1
    test -e /tmp/agos-agents/allowed-opencode || { echo 'opencode allowed command did not run'; cat /tmp/agos-agents/oc13.out; exit 1; }
    if [[ -e /tmp/agos-agents/denied-opencode ]]; then echo 'opencode denied command ran'; exit 1; fi
    check_req_model opencode prof-model

    # OpenCode reader subagent: verify via jq and by running as reader (edit removed and target unchanged).
    oc_agents=\$(opencode debug agents </dev/null)
    jq -e 'any(.[]; .id == \"reader\" and any(.permissions[]; .action == \"edit\" and .effect == \"deny\"))' <<<\"\$oc_agents\" >/dev/null || {
      echo \"opencode reader missing edit deny: \$oc_agents\"; exit 1;
    }
    printf 'ORIGINAL\n' >/tmp/agos-agents/oc-target.txt
    cat >/tmp/agos-agents/calls.json <<'JSON'
[{\"name\":\"edit\",\"input\":{\"filePath\":\"/tmp/agos-agents/oc-target.txt\",\"oldString\":\"ORIGINAL\",\"newString\":\"CHANGED\"}}]
JSON
    rm -rf /tmp/agos-agents/req/*
    timeout 45 opencode run --agent reader 'go' </dev/null >/tmp/agos-agents/oc13-sub.out 2>&1
    test \"\$(cat /tmp/agos-agents/oc-target.txt)\" = ORIGINAL || { echo 'opencode reader subagent edited target file'; exit 1; }
    python3 - <<'PY'
import glob, json
saw_tools = False
for p in sorted(glob.glob('/tmp/agos-agents/req/*.json')):
    tools = [t.get('function', {}).get('name') for t in (json.load(open(p, encoding='utf-8')).get('body', {}).get('tools') or [])]
    if tools:
        saw_tools = True
        assert 'edit' not in tools, f'opencode reader subagent still has edit tool: {tools}'
assert saw_tools, 'opencode reader subagent sent no tool list'
PY
    echo H13_OK
  "
}

h13_user_edits_project_model_and_undo() {
  local model_port
  model_port=$(in_vm cat /tmp/agos-agents/port) || return
  # Start from an empty profile so user keys exist before our profile overrides them.
  apply_agents 'namespace fleet
pub fn test_home() -> Home { empty_home() }' || return
  in_vm '
    set -eu
    mkdir -p ~/.claude ~/.codex ~/.config/opencode /tmp/agos-agents/proj-override/.claude /tmp/agos-agents/proj-override/.codex
    printf "{\"userKey\":\"before\",\"model\":\"claude-old-user\"}\n" >~/.claude/settings.json
    printf "hide_agent_reasoning = false\n" >~/.codex/config.toml
    printf "{\"userKey\":\"before\",\"model\":\"fake/opencode-old-user\"}\n" >~/.config/opencode/opencode.json
  ' || return

  # Apply profile settings for all three.
  apply_agents "namespace fleet
priv fn j(text: str) -> std.json.Value { std.json.Value.parse(text) ?? .Null }
pub fn test_home() -> Home {
    let h = empty_home()
    h.agents = Agents {
        claude: j(\"{\\\"model\\\":\\\"claude-profile-model\\\"}\")
        codex: j(\"{\\\"model\\\":\\\"gpt-profile-model\\\",\\\"model_provider\\\":\\\"fake\\\",\\\"model_providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"base_url\\\":\\\"http://127.0.0.1:$model_port/v1\\\",\\\"wire_api\\\":\\\"responses\\\"}}}\")
        opencode: j(\"{\\\"model\\\":\\\"fake/profile-model\\\",\\\"providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"package\\\":\\\"aisdk:@ai-sdk/openai-compatible\\\",\\\"settings\\\":{\\\"baseURL\\\":\\\"http://127.0.0.1:$model_port/v1\\\",\\\"apiKey\\\":\\\"x\\\"},\\\"models\\\":{\\\"profile-model\\\":{\\\"name\\\":\\\"p\\\"},\\\"project-model\\\":{\\\"name\\\":\\\"proj\\\"}}}}}\")
    }
    h
}" || return

  # Let each agent edit its own settings file via a tool call.
  in_vm bash -s -- "$model_port" <<'SH' || return
    set -eu
    model_port=$1
    cat >/tmp/agos-agents/calls.json <<'JSON'
[{"name":"Bash","input":{"command":"jq '. + {\"agentAdded\":true}' ~/.claude/settings.json >~/.claude/settings.json.tmp && mv ~/.claude/settings.json.tmp ~/.claude/settings.json"}}]
JSON
    ANTHROPIC_BASE_URL=http://127.0.0.1:$model_port ANTHROPIC_API_KEY=fake \
      timeout 45 claude -p --output-format stream-json --verbose 'edit' </dev/null >/dev/null
    jq -e '.model == "claude-profile-model" and .agentAdded == true and .userKey == "before"' ~/.claude/settings.json >/dev/null || { echo 'claude missing profile model or agentAdded'; cat ~/.claude/settings.json; exit 1; }

    cat >/tmp/agos-agents/calls.json <<'JSON'
[{"name":"exec_command","input":{"cmd":"printf '\nhide_agent_reasoning = true\n[projects.\"/tmp/agos-agents/proj-override\"]\ntrust_level = \"trusted\"\n' >~/.codex/config.toml"}}]
JSON
    timeout 45 codex exec --skip-git-repo-check 'edit' </dev/null >/dev/null 2>&1
    grep -q 'hide_agent_reasoning = true' ~/.codex/config.toml || { echo 'codex agent edit missing'; exit 1; }
    grep -q 'model = "gpt-profile-model"' /etc/codex/config.toml || { echo 'codex profile model missing'; exit 1; }

    opencode reload </dev/null >/dev/null 2>&1 || true
    cat >/tmp/agos-agents/calls.json <<'JSON'
[{"name":"shell","input":{"command":"jq '. + {\"agentAdded\":true}' ~/.config/opencode/opencode.json >~/.config/opencode/opencode.json.tmp && mv ~/.config/opencode/opencode.json.tmp ~/.config/opencode/opencode.json"}}]
JSON
    timeout 45 opencode run 'edit' </dev/null >/dev/null 2>&1
    jq -e '.model == "fake/profile-model" and .agentAdded == true and .userKey == "before"' ~/.config/opencode/opencode.json >/dev/null || { echo 'opencode missing profile model or agentAdded'; cat ~/.config/opencode/opencode.json; exit 1; }
SH

  # Re-apply a changed profile (adding instructions) and confirm agent edits all stay.
  apply_agents "namespace fleet
priv fn j(text: str) -> std.json.Value { std.json.Value.parse(text) ?? .Null }
pub fn test_home() -> Home {
    let h = empty_home()
    h.agents = Agents {
        instructions: \"REAPPLIED\"
        claude: j(\"{\\\"model\\\":\\\"claude-profile-model\\\"}\")
        codex: j(\"{\\\"model\\\":\\\"gpt-profile-model\\\",\\\"model_provider\\\":\\\"fake\\\",\\\"model_providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"base_url\\\":\\\"http://127.0.0.1:$model_port/v1\\\",\\\"wire_api\\\":\\\"responses\\\"}}}\")
        opencode: j(\"{\\\"model\\\":\\\"fake/profile-model\\\",\\\"providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"package\\\":\\\"aisdk:@ai-sdk/openai-compatible\\\",\\\"settings\\\":{\\\"baseURL\\\":\\\"http://127.0.0.1:$model_port/v1\\\",\\\"apiKey\\\":\\\"x\\\"},\\\"models\\\":{\\\"profile-model\\\":{\\\"name\\\":\\\"p\\\"},\\\"project-model\\\":{\\\"name\\\":\\\"proj\\\"}}}}}\")
    }
    h
}" || return

  in_vm "
    set -eu
    printf '[]\n' >/tmp/agos-agents/calls.json
    jq -e '.model == \"claude-profile-model\" and .agentAdded == true and .userKey == \"before\"' ~/.claude/settings.json >/dev/null || { echo 'reapply dropped claude agentAdded'; cat ~/.claude/settings.json; exit 1; }
    grep -q 'hide_agent_reasoning = true' ~/.codex/config.toml || { echo 'reapply dropped codex agent edit'; exit 1; }
    jq -e '.model == \"fake/profile-model\" and .agentAdded == true and .userKey == \"before\"' ~/.config/opencode/opencode.json >/dev/null || { echo 'reapply dropped opencode agentAdded'; cat ~/.config/opencode/opencode.json; exit 1; }

    # Project settings override profile model for all three (Codex project is trusted above).
    cd /tmp/agos-agents/proj-override
    printf '{\"model\":\"claude-project-model\"}\n' >.claude/settings.json
    printf 'model = \"gpt-project-model\"\n' >.codex/config.toml
    printf '{\"model\":\"fake/project-model\"}\n' >opencode.json

    check_req_model() {
      local who=\$1 want=\$2
      python3 - \"\$who\" \"\$want\" <<'PY'
import glob, json, sys
who, want = sys.argv[1], sys.argv[2]
files = sorted(glob.glob('/tmp/agos-agents/req/*.json'))
assert files, f'{who}: no model requests recorded'
models = [json.load(open(p, encoding='utf-8')).get('body', {}).get('model') for p in files if isinstance(json.load(open(p, encoding='utf-8')).get('body'), dict)]
assert want in models, f'{who}: project model mismatch, wanted {want!r}, got {models!r}'
PY
    }

    rm -rf /tmp/agos-agents/req/*
    ANTHROPIC_BASE_URL=http://127.0.0.1:$model_port ANTHROPIC_API_KEY=fake \
      timeout 45 claude -p --output-format stream-json --verbose 'hi' </dev/null >/dev/null
    check_req_model claude claude-project-model

    rm -rf /tmp/agos-agents/req/*
    timeout 45 codex exec --skip-git-repo-check 'hi' </dev/null >/dev/null 2>&1
    check_req_model codex gpt-project-model

    rm -rf /tmp/agos-agents/req/*
    opencode reload </dev/null >/dev/null 2>&1 || true
    timeout 45 opencode run 'hi' </dev/null >/dev/null 2>&1
    check_req_model opencode project-model

    # Undo back to first apply, then undo back to empty profile: user's old models return and agent edits stay.
    agos undo </dev/null
    agos undo </dev/null
    jq -e '.model == \"claude-old-user\" and .agentAdded == true and .userKey == \"before\"' ~/.claude/settings.json >/dev/null || { echo 'claude undo failed'; cat ~/.claude/settings.json; exit 1; }
    grep -q 'hide_agent_reasoning = true' ~/.codex/config.toml || { echo 'codex undo dropped agent edit'; exit 1; }
    jq -e '.model == \"fake/opencode-old-user\" and .agentAdded == true and .userKey == \"before\"' ~/.config/opencode/opencode.json >/dev/null || { echo 'opencode undo failed'; cat ~/.config/opencode/opencode.json; exit 1; }
    echo H13_UNDO_OK
  "
}

user_codex_only_warns() {
  in_vm 'bash -se' <<'SH'
set -eu
mkdir -p ~/.codex
test ! -e ~/.codex/config.toml
trap 'rm -f ~/.codex/config.toml' EXIT
echo 'model = PRIVATE_USER_LINE' >~/.codex/config.toml
! type -P hello || exit 1
sed -i 's/"uv",/"uv", "hello",/' agos/config/machines.blood
agos apply agos/config >/tmp/agos-agents/change 2>&1 || { echo "a user typo stopped the tool change"; exit 1; }
hello
agos check >/tmp/agos-agents/check 2>&1
for log in /run/agos-activate.log /tmp/agos-agents/check; do
  [[ $(sudo grep -Fc '~/.codex/config.toml' "$log") == 1 ]]
  if sudo grep -q PRIVATE_USER_LINE "$log"; then echo "the check printed the user file"; exit 1; fi
done
grep -q PRIVATE_USER_LINE ~/.codex/config.toml
SH
}

codex_check_stays_offline() {
  # A server that accepts connections without answering costs five seconds with mcp list.
  in_vm python3 - <<'PY'
from pathlib import Path
import select, socket, subprocess
config = Path.home() / ".codex/config.toml"
config.parent.mkdir(exist_ok=True)
with socket.socket() as server:
    server.bind(("127.0.0.1", 0))
    server.listen()
    with config.open("x") as f:
        f.write(f'[mcp_servers.idle]\nurl="http://127.0.0.1:{server.getsockname()[1]}/mcp"\n')
    try:
        subprocess.run(["agos", "check"], check=True, stdout=subprocess.DEVNULL)
        assert not select.select([server], [], [], 0)[0], "agos check connected to an MCP server"
    finally:
        config.unlink()
PY
}

bad_codex_reverts_system() {
  local before setting=$1 command=$2 problem=$3
  before=$(system) || return
  if apply_agents "namespace fleet
pub fn test_home() -> Home {
    let h = empty_home()
    h.agents.$setting
    h
}" >"$state/err" 2>&1; then
    echo "expected $command to refuse $problem"
    return 1
  fi
  cat "$state/err"
  grep -qF "$command" "$state/err" && grep -qF "$problem" "$state/err" &&
    grep -qF "so this machine is back on $before" "$state/err" || return 1
  [[ $(system) == "$before" ]] || { echo "system did not revert to $before"; return 1; }
}

tests() {
  setup_fakes || return
  expect - "a broken user Codex config warns once without quoting it or blocking another tool" user_codex_only_warns
  expect - "checking the Codex config never calls an MCP server" codex_check_stays_offline
  expect H13 "hooks run, status line runs in a terminal, model and refused command work, and subagent tools are limited" h13_hooks_status_model_deny_and_subagent_tools
  expect H13 "agent edits survive reapply and undo, and a project model overrides ours for all three" h13_user_edits_project_model_and_undo
  expect H13 "a bad Codex value is refused by codex features list and restores the previous system" bad_codex_reverts_system \
    'codex = std.json.Value.parse("{\"model_reasoning_summary\":\"nonsense\"}") ?? .Null' 'codex features list' nonsense
  expect H13 "a bad profile rule is refused by codex execpolicy check and restores the previous system" bad_codex_reverts_system \
    'codex_rules = "prefix_rule(pattern=[\"touch\"], decision=\"forbiden\")"' 'codex execpolicy check' forbiden
  stop_server
  timed "profile agents settings"
}
