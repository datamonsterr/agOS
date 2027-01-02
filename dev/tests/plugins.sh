# shellcheck shell=bash disable=SC2154
# Archive downloads and H16 plugins/archive folders/skills in a real VM.
# shellcheck source=dev/tests/plugins.bash
. dev/tests/plugins.bash

live_v2_body() {
  local model_port=$1 srv_port=$2 h1=$3 h3=$4
  cat <<BLOOD
namespace fleet
priv fn j(text: str) -> std.json.Value { std.json.Value.parse(text) ?? .Null }
pub fn test_home() -> Home {
    let h = empty_home()
    h.agents = Agents {
        plugins: [
            Plugin { name: "demo", archive: .Some(Archive { url: "http://127.0.0.1:$srv_port/demo.tar.gz", hash: "$h1" }) },
            Plugin { name: "second", archive: .Some(Archive { url: "http://127.0.0.1:$srv_port/second-v2.tar.gz", hash: "$h3" }) },
        ]
        codex: j("{\"model\":\"gpt-prof\",\"model_provider\":\"fake\",\"model_providers\":{\"fake\":{\"name\":\"fake\",\"base_url\":\"http://127.0.0.1:$model_port/v1\",\"wire_api\":\"responses\"}}}")
    }
    h
}
BLOOD
}

h16_plugins_all_three() {
  local model_port srv_port h1 h2 out
  model_port=$(in_vm cat /tmp/agos-agents/port </dev/null) || return
  srv_port=$(start_plugin_server) || return
  h1=$(plug_hash demo) || return
  h2=$(plug_hash second-v1) || return

  apply_agents "namespace fleet

priv fn j(text: str) -> std.json.Value { std.json.Value.parse(text) ?? .Null }

pub fn test_home() -> Home {
    let h = empty_home()
    h.folders = [
        Folder {
            path: \".config/agos-test/arch-dir\"
            from: \"assets\"
            archive: .Some(Archive { url: \"http://127.0.0.1:$srv_port/second-v1.tar.gz\", hash: \"$h2\" })
        },
    ]
    h.agents = Agents {
        skills: [
            Skill {
                name: \"archskill\"
                from: \"standalone-skills/archskill\"
                archive: .Some(Archive { url: \"http://127.0.0.1:$srv_port/second-v1.tar.gz\", hash: \"$h2\" })
            },
        ]
        plugins: [
            Plugin {
                name: \"demo\"
                archive: .Some(Archive { url: \"http://127.0.0.1:$srv_port/demo.tar.gz\", hash: \"$h1\" })
            },
            Plugin {
                name: \"second\"
                archive: .Some(Archive { url: \"http://127.0.0.1:$srv_port/second-v1.tar.gz\", hash: \"$h2\" })
            },
        ]
        codex: j(\"{\\\"model\\\":\\\"gpt-prof\\\",\\\"model_provider\\\":\\\"fake\\\",\\\"model_providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"base_url\\\":\\\"http://127.0.0.1:$model_port/v1\\\",\\\"wire_api\\\":\\\"responses\\\"}},\\\"hooks\\\":{\\\"SessionStart\\\":[{\\\"hooks\\\":[{\\\"type\\\":\\\"command\\\",\\\"command\\\":\\\"printf 'event=cfg-hook\\\\n' >>/tmp/agos-plugins/cfg-hook.log\\\"}]}]}}\")
        opencode: j(\"{\\\"model\\\":\\\"fake/prof-model\\\",\\\"providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"package\\\":\\\"aisdk:@ai-sdk/openai-compatible\\\",\\\"settings\\\":{\\\"baseURL\\\":\\\"http://127.0.0.1:$model_port/v1\\\",\\\"apiKey\\\":\\\"x\\\"},\\\"models\\\":{\\\"prof-model\\\":{\\\"name\\\":\\\"p\\\"}}}}}\")
    }
    h
}" >"$state/apply-h16" 2>&1 || { cat "$state/apply-h16"; return 1; }
  cat "$state/apply-h16"
  # Apply must actually have fetched from the HTTP server.
  in_vm 'grep -qxF /demo.tar.gz /tmp/agos-plugins/req.log' </dev/null || { echo "server was not asked for /demo.tar.gz"; return 1; }
  # Apply must name what Codex/OpenCode cannot take on one line per item.
  grep -i 'demo' "$state/apply-h16" | grep -i 'hook' | grep -qi 'http' || { echo "apply did not name demo http hook"; return 1; }
  grep -i 'second' "$state/apply-h16" | grep -qi 'rawskill' || { echo "apply did not name second rawskill"; return 1; }

  out=$(in_vm bash -s -- "$model_port" "$plug_token" <<'SH'
    set -eu
    model_port=$1
    export PLUG_TOKEN=$2

    # Archive folder, archive skill, and companion skill files are present.
    grep -Fxq ARCH_FOLDER_VAL ~/.config/agos-test/arch-dir/note.txt
    grep -q ARCH_SKILL_BODY /etc/claude-code/.claude/skills/archskill/SKILL.md
    grep -q ARCH_SKILL_BODY /etc/codex/skills/archskill/SKILL.md
    grep -q ARCH_SKILL_BODY /etc/opencode/skills/archskill/SKILL.md
    grep -q PLUGSKILL_SCRIPT_OK /etc/codex/skills/plugskill/scripts/run.sh
    grep -q PLUGSKILL_SCRIPT_OK /etc/opencode/skills/plugskill/scripts/run.sh

    # 1. Claude Code: both plugins loaded, skills, commands, subagent, stdio+url MCP with TOKEN + CLAUDE_PLUGIN_ROOT, hook ran.
    rm -rf /tmp/agos-agents/req/* /tmp/agos-agents/http.log /tmp/agos-plugins/mcp.log /tmp/agos-plugins/hook.log
    printf '[]\n' >/tmp/agos-agents/calls.json
    mkdir -p /tmp/agos-agents/req /tmp/agos-plugins/proj
    cd /tmp/agos-plugins/proj
    ANTHROPIC_BASE_URL="http://127.0.0.1:$model_port" ANTHROPIC_API_KEY=fake \
      timeout 45 claude -p --output-format stream-json --verbose 'hello' </dev/null >/tmp/agos-plugins/claude.jsonl || {
        echo "claude exited nonzero"; tail -n 5 /tmp/agos-plugins/claude.jsonl; exit 1
      }
    python3 - <<'PY'
import glob, json
lines = [json.loads(line) for line in open("/tmp/agos-plugins/claude.jsonl", encoding="utf-8") if line.strip()]
init = next(o for o in lines if o.get("type") == "system" and o.get("subtype") == "init")
pnames = {p.get("name") for p in init.get("plugins", [])}
for want in ("demo", "second"):
    assert want in pnames, f"claude missing plugin {want}: {init.get('plugins')}"
cmds = set(init.get("slash_commands", []))
for want in ("demo:plugcmd", "second:seccmd", "demo:plugskill", "second:secskill", "archskill"):
    assert want in cmds, f"claude missing command/skill {want}: {sorted(cmds)}"
agents = set(init.get("agents", []))
assert "demo:plugagent" in agents, f"claude missing agent demo:plugagent: {sorted(agents)}"
mcps = {m["name"]: m["status"] for m in init.get("mcp_servers", [])}
assert mcps.get("plugin:demo:plugmcp") == "connected", f"claude plugin mcp not connected: {mcps}"
assert mcps.get("plugin:second:plugurl") == "connected", f"claude url plugin mcp not connected: {mcps}"
joined = "\n".join(open(p, encoding="utf-8").read() for p in sorted(glob.glob("/tmp/agos-agents/req/*.json")))
for needle in ("DEMO_SKILL_DESC", "SECOND_SKILL_DESC", "ARCH_SKILL_DESC", "DEMO_AGENT_DESC"):
    assert needle in joined, f"claude request missing {needle}"
PY
    grep -q 'tag=plugmcp token=arrived api=arrived pre=arrived arg_tok=arrived plain=plug-ok ' /tmp/agos-plugins/mcp.log || { echo "claude mcp log bad:"; cat /tmp/agos-plugins/mcp.log; exit 1; }
    cl_arg_root=$(sed -nE 's/.*arg_root=([^ ]+).*/\1/p' /tmp/agos-plugins/mcp.log | head -n 1)
    [[ -n $cl_arg_root && -x $cl_arg_root/hooks/run.sh ]] || { echo "claude mcp arg_root bad: $cl_arg_root"; cat /tmp/agos-plugins/mcp.log; exit 1; }
    grep -q 'bearer=ok' /tmp/agos-agents/http.log || { echo "claude url mcp missing bearer=ok:"; cat /tmp/agos-agents/http.log 2>/dev/null || true; exit 1; }
    cl_hook_root=$(sed -nE 's/^event=SessionStart root=(.*)$/\1/p' /tmp/agos-plugins/hook.log | head -n 1)
    [[ -n $cl_hook_root && $cl_hook_root != MISSING && -x $cl_hook_root/hooks/run.sh ]] || { echo "claude hook root bad:"; cat /tmp/agos-plugins/hook.log; exit 1; }
    if grep -q 'MISSING' /tmp/agos-plugins/hook.log; then echo "claude hook missed CLAUDE_PLUGIN_ROOT"; exit 1; fi

    # Interactive Claude Code in a PTY asks no plugin review question and runs SessionStart hook.
    rm -f /tmp/agos-plugins/hook.log
    printf '{"hasCompletedOnboarding":true,"customApiKeyResponses":{"approved":["fake"],"rejected":[]},"projects":{"/tmp/agos-plugins/proj":{"hasTrustDialogAccepted":true}}}\n' >~/.claude.json
    env ANTHROPIC_BASE_URL="http://127.0.0.1:$model_port" ANTHROPIC_API_KEY=fake \
      python3 /tmp/agos-agents/pty_check.py file /tmp/agos-plugins/proj 12 /tmp/agos-plugins/hook.log claude
    grep -q 'event=SessionStart ' /tmp/agos-plugins/hook.log || { echo "claude PTY did not run SessionStart hook"; exit 1; }

    # 2. Codex: starts despite http hook; config+plugin hooks both run; matcher filters PreToolUse;
    # all 6 events run; stdio+url MCP with TOKEN; skill, subagent, command work.
    rm -rf /tmp/agos-agents/req/* /tmp/agos-agents/http.log /tmp/agos-plugins/mcp.log /tmp/agos-plugins/hook.log /tmp/agos-plugins/cfg-hook.log
    codex mcp list --json </dev/null >/tmp/agos-plugins/cx-mcp.json
    jq -e 'any(.[]; .name == "plugmcp" and .enabled == true and .disabled_reason == null)' /tmp/agos-plugins/cx-mcp.json >/dev/null || {
      echo "codex missing plugmcp:"; cat /tmp/agos-plugins/cx-mcp.json; exit 1
    }
    jq -e 'any(.[]; .name == "plugurl" and .enabled == true and .disabled_reason == null)' /tmp/agos-plugins/cx-mcp.json >/dev/null || {
      echo "codex missing plugurl:"; cat /tmp/agos-plugins/cx-mcp.json; exit 1
    }
    cat >/tmp/agos-agents/calls.json <<'JSON'
[{"name":"exec_command","input":{"cmd":"true"}}]
JSON
    timeout 45 codex exec --skip-git-repo-check 'hello' </dev/null >/tmp/agos-plugins/cx.out 2>&1 || {
      echo "codex exec failed:"; cat /tmp/agos-plugins/cx.out; exit 1
    }
    python3 - <<'PY'
import glob
joined = "\n".join(open(p, encoding="utf-8").read() for p in sorted(glob.glob("/tmp/agos-agents/req/*.json")))
for needle in ("plugskill", "secskill", "archskill", "DEMO_AGENT_DESC"):
    assert needle in joined, f"codex request missing {needle}"
for absent in ("DEMO_CMD_DESC", "SECOND_CMD_DESC"):
    assert absent not in joined, f"codex implicit request unexpectedly included {absent}"
PY
    grep -q 'tag=plugmcp token=arrived api=arrived pre=arrived arg_tok=arrived plain=plug-ok env_root=/nix/store/' /tmp/agos-plugins/mcp.log || { echo "codex mcp log bad:"; cat /tmp/agos-plugins/mcp.log; exit 1; }
    cx_arg_root=$(sed -nE 's/.*arg_root=([^ ]+).*/\1/p' /tmp/agos-plugins/mcp.log | head -n 1)
    [[ $cx_arg_root == /nix/store/* && -x $cx_arg_root/hooks/run.sh ]] || { echo "codex mcp arg_root bad: $cx_arg_root"; cat /tmp/agos-plugins/mcp.log; exit 1; }
    grep -q 'bearer=ok' /tmp/agos-agents/http.log || { echo "codex url mcp missing bearer=ok:"; cat /tmp/agos-agents/http.log 2>/dev/null || true; exit 1; }
    grep -qx 'event=cfg-hook' /tmp/agos-plugins/cfg-hook.log || { echo "codex config hook missing:"; cat /tmp/agos-plugins/cfg-hook.log 2>/dev/null || true; exit 1; }
    for ev in SessionStart UserPromptSubmit PreToolUse-Bash PostToolUse Stop SessionEnd; do
      grep -qE "^event=$ev root=/nix/store/" /tmp/agos-plugins/hook.log || { echo "codex hook missing $ev:"; cat /tmp/agos-plugins/hook.log; exit 1; }
    done
    if grep -qE 'PreToolUse-Nothing|PreToolUse-If|MISSING' /tmp/agos-plugins/hook.log; then
      echo "codex hook ran unmatched/unsupported hook or missed root:"; cat /tmp/agos-plugins/hook.log; exit 1
    fi

    # Interactive Codex in a PTY asks no hook review question and runs SessionStart hook.
    rm -f /tmp/agos-plugins/hook.log /tmp/agos-plugins/cfg-hook.log
    printf '[]\n' >/tmp/agos-agents/calls.json
    mkdir -p ~/.codex
    printf '[projects."/tmp/agos-plugins/proj"]\ntrust_level = "trusted"\n' >~/.codex/config.toml
    env OPENAI_API_KEY=fake python3 /tmp/agos-agents/pty_check.py file /tmp/agos-plugins/proj 15 /tmp/agos-plugins/hook.log codex -c check_for_update_on_startup=false hello
    grep -q 'event=SessionStart ' /tmp/agos-plugins/hook.log || { echo "codex PTY did not run SessionStart hook"; exit 1; }

    rm -rf /tmp/agos-agents/req/*
    timeout 45 codex exec --skip-git-repo-check '$plugcmd $seccmd' </dev/null >/tmp/agos-plugins/cx-cmd.out 2>&1
    python3 - <<'PY'
import glob
joined = "\n".join(open(p, encoding="utf-8").read() for p in sorted(glob.glob("/tmp/agos-agents/req/*.json")))
for needle in ("DEMO_CMD_BODY /nix/store/", "SECOND_CMD_BODY v1"):
    assert needle in joined, f"codex command invocation missing {needle}"
PY

    # 3. OpenCode: skill, command, subagent with tools: Read rewritten cleanly, stdio+url MCP connected with TOKEN, no hooks.
    rm -rf /tmp/agos-agents/req/* /tmp/agos-agents/http.log /tmp/agos-plugins/mcp.log
    opencode service stop </dev/null >/dev/null 2>&1 || true
    timeout 45 opencode run 'hello' </dev/null >/tmp/agos-plugins/oc.out 2>&1 || {
      echo "opencode run failed:"; cat /tmp/agos-plugins/oc.out; exit 1
    }
    python3 - <<'PY'
import glob
joined = "\n".join(open(p, encoding="utf-8").read() for p in sorted(glob.glob("/tmp/agos-agents/req/*.json")))
for needle in ("DEMO_SKILL_DESC", "SECOND_SKILL_DESC", "ARCH_SKILL_DESC", "DEMO_AGENT_DESC"):
    assert needle in joined, f"opencode request missing {needle}"
PY
    oc_cmds=''
    for _ in {1..10}; do
      oc_cmds=$(opencode api GET /api/command </dev/null)
      if jq -e '.data | any(.name == "plugcmd" and (.description | contains("DEMO_CMD_DESC"))) and any(.name == "seccmd" and (.description | contains("SECOND_CMD_DESC")))' <<<"$oc_cmds" >/dev/null 2>&1; then
        break
      fi
      sleep 0.5
    done
    jq -e '.data | any(.name == "plugcmd" and (.description | contains("DEMO_CMD_DESC")))' <<<"$oc_cmds" >/dev/null || { echo "opencode missing plugcmd: $oc_cmds"; exit 1; }
    jq -e '.data | any(.name == "seccmd" and (.description | contains("SECOND_CMD_DESC")))' <<<"$oc_cmds" >/dev/null || { echo "opencode missing seccmd: $oc_cmds"; exit 1; }
    oc_agents=$(opencode debug agents </dev/null)
    jq -e 'any(.[]; .id == "plugagent" and (.description | contains("DEMO_AGENT_DESC")))' <<<"$oc_agents" >/dev/null || { echo "opencode missing plugagent: $oc_agents"; exit 1; }
    opencode mcp list </dev/null >/tmp/agos-plugins/oc-mcp.txt 2>&1 || true
    grep -qE 'plugmcp[[:space:]]+connected' /tmp/agos-plugins/oc-mcp.txt || { echo "opencode plugmcp not connected:"; cat /tmp/agos-plugins/oc-mcp.txt; exit 1; }
    grep -qE 'plugurl[[:space:]]+connected' /tmp/agos-plugins/oc-mcp.txt || { echo "opencode plugurl not connected:"; cat /tmp/agos-plugins/oc-mcp.txt; exit 1; }
    grep -q 'tag=plugmcp token=arrived api=arrived pre=arrived arg_tok=arrived plain=plug-ok env_root=/nix/store/' /tmp/agos-plugins/mcp.log || { echo "opencode mcp log bad:"; cat /tmp/agos-plugins/mcp.log; exit 1; }
    oc_arg_root=$(sed -nE 's/.*arg_root=([^ ]+).*/\1/p' /tmp/agos-plugins/mcp.log | head -n 1)
    [[ $oc_arg_root == /nix/store/* && -x $oc_arg_root/hooks/run.sh ]] || { echo "opencode mcp arg_root bad: $oc_arg_root"; cat /tmp/agos-plugins/mcp.log; exit 1; }
    grep -q 'bearer=ok' /tmp/agos-agents/http.log || { echo "opencode url mcp missing bearer=ok:"; cat /tmp/agos-agents/http.log 2>/dev/null || true; exit 1; }

    # Secret never appears on disk.
    for p in /run/current-system/home/agents /etc/claude-code /etc/codex /etc/opencode /tmp/agos-plugins/mcp.log /tmp/agos-plugins/hook.log /tmp/agos-agents/http.log; do
      rc=0
      if [[ -d $p ]]; then
        grep -rqF -- "$PLUG_TOKEN" "$p" || rc=$?
      else
        grep -qF -- "$PLUG_TOKEN" "$p" || rc=$?
      fi
      if ((rc == 0)); then echo "token leaked in $p"; exit 1; fi
      if ((rc != 1)); then echo "grep failed ($rc) checking $p"; exit 1; fi
    done
    echo H16_ALL_OK
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx H16_ALL_OK <<<"$out" || { echo "h16_plugins_all_three ended early"; return 1; }
}

h16_no_manifest_new_rev() {
  local model_port srv_port h1 h3 h3_new out
  model_port=$(in_vm cat /tmp/agos-agents/port </dev/null) || return
  srv_port=$(in_vm cat /tmp/agos-plugins/port </dev/null) || return
  h1=$(plug_hash demo) || return
  h3=$(plug_hash second-v2) || return
  h3_new=$(plug_hash second-v3) || return

  apply_agents "$(live_v2_body "$model_port" "$srv_port" "$h1" "$h3")" || return

  out=$(in_vm bash -s -- "$model_port" <<'SH'
    set -eu
    model_port=$1
    ANTHROPIC_BASE_URL="http://127.0.0.1:$model_port" ANTHROPIC_API_KEY=fake \
      timeout 45 claude -p --output-format stream-json --verbose 'hello' </dev/null >/tmp/agos-plugins/claude-v2.jsonl
    python3 - <<'PY'
import json
lines = [json.loads(line) for line in open("/tmp/agos-plugins/claude-v2.jsonl", encoding="utf-8") if line.strip()]
init = next(o for o in lines if o.get("type") == "system" and o.get("subtype") == "init")
pnames = {p.get("name") for p in init.get("plugins", [])}
assert "second" in pnames, f"plugin lost name after new rev: {init.get('plugins')}"
cmds = set(init.get("slash_commands", []))
assert "second:seccmd" in cmds, f"missing second:seccmd after new rev: {sorted(cmds)}"
PY
    grep -q 'SECOND_CMD_BODY v2' /etc/codex/skills/seccmd/SKILL.md
    echo H16_REV_OK
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx H16_REV_OK <<<"$out" || { echo "h16_no_manifest_new_rev ended early"; return 1; }

  # Replace the archive behind the same URL (/second-v2.tar.gz) with new files and apply with the new hash.
  in_vm 'cp /tmp/agos-plugins/files/second-v2.tar.gz /tmp/agos-plugins/files/second-v2.bak && cp /tmp/agos-plugins/files/second-v3.tar.gz /tmp/agos-plugins/files/second-v2.tar.gz' </dev/null || return
  apply_agents "$(live_v2_body "$model_port" "$srv_port" "$h1" "$h3_new")" || {
    in_vm 'mv /tmp/agos-plugins/files/second-v2.bak /tmp/agos-plugins/files/second-v2.tar.gz' </dev/null || true
    return 1
  }
  in_vm 'grep -q "SECOND_CMD_BODY v3" /etc/codex/skills/seccmd/SKILL.md && mv /tmp/agos-plugins/files/second-v2.bak /tmp/agos-plugins/files/second-v2.tar.gz' </dev/null || return
  # Restore v2 as live so later offline tests start from v2.
  apply_agents "$(live_v2_body "$model_port" "$srv_port" "$h1" "$h3")" || return
}

h16_plugin_refusals() {
  local before srv_port h_mkt h_bad h_link h1 h_clash
  before=$(system) || return
  srv_port=$(in_vm cat /tmp/agos-plugins/port </dev/null) || return
  h_mkt=$(plug_hash market) || return
  h_bad=$(plug_hash badjson) || return
  h_link=$(plug_hash badlink) || return
  h1=$(plug_hash demo) || return
  h_clash=$(plug_hash clash) || return

  # Marketplace folder refused and names its child plugin folders.
  if apply_agents "namespace fleet
pub fn test_home() -> Home {
    let h = empty_home()
    h.agents.plugins = [Plugin { name: \"mkt\", archive: .Some(Archive { url: \"http://127.0.0.1:$srv_port/market.tar.gz\", hash: \"$h_mkt\" }) }]
    h
}" >"$state/err-mkt" 2>&1; then
    echo "expected marketplace plugin to be refused"; return 1
  fi
  cat "$state/err-mkt"
  grep -q 'plugins/alpha' "$state/err-mkt" && grep -q 'plugins/beta' "$state/err-mkt" || return 1
  [[ $(system) == "$before" ]] || return 1

  # The same marketplace archive with from: "plugins/alpha" works.
  apply_agents "namespace fleet
pub fn test_home() -> Home {
    let h = empty_home()
    h.agents.plugins = [Plugin { name: \"alpha\", from: \"plugins/alpha\", archive: .Some(Archive { url: \"http://127.0.0.1:$srv_port/market.tar.gz\", hash: \"$h_mkt\" }) }]
    h
}" || return
  in_vm 'grep -q ALPHA_SKILL_BODY /etc/codex/skills/a/SKILL.md && agos check && agos undo </dev/null' </dev/null || return
  [[ $(system) == "$before" ]] || return 1

  # Link out of archive is refused without changing the system.
  if apply_agents "namespace fleet
pub fn test_home() -> Home {
    let h = empty_home()
    h.agents.plugins = [Plugin { name: \"badlink\", archive: .Some(Archive { url: \"http://127.0.0.1:$srv_port/badlink.tar.gz\", hash: \"$h_link\" }) }]
    h
}" >"$state/err-link" 2>&1; then
    echo "expected archive with escaping link to be refused"; return 1
  fi
  cat "$state/err-link"
  grep -qi 'link' "$state/err-link" || return 1
  [[ $(system) == "$before" ]] || return 1

  # Missing from inside an archive is refused without changing the system.
  if apply_agents "namespace fleet
pub fn test_home() -> Home {
    let h = empty_home()
    h.agents.plugins = [Plugin { name: \"miss\", from: \"no-such-folder\", archive: .Some(Archive { url: \"http://127.0.0.1:$srv_port/demo.tar.gz\", hash: \"$h1\" }) }]
    h
}" >"$state/err-miss" 2>&1; then
    echo "expected missing from inside archive to be refused"; return 1
  fi
  cat "$state/err-miss"
  [[ $(system) == "$before" ]] || return 1

  # Broken plugin.json refused (even with a valid skill inside).
  if apply_agents "namespace fleet
pub fn test_home() -> Home {
    let h = empty_home()
    h.agents.plugins = [Plugin { name: \"badj\", archive: .Some(Archive { url: \"http://127.0.0.1:$srv_port/badjson.tar.gz\", hash: \"$h_bad\" }) }]
    h
}" >"$state/err-badj" 2>&1; then
    echo "expected broken plugin.json to be refused"; return 1
  fi
  cat "$state/err-badj"
  grep -q 'plugin.json' "$state/err-badj" || return 1
  [[ $(system) == "$before" ]] || return 1

  # Duplicate skill name across two plugins refused with advice to leave out program in agents.
  if apply_agents "namespace fleet
pub fn test_home() -> Home {
    let h = empty_home()
    h.agents.plugins = [
        Plugin { name: \"demo\", archive: .Some(Archive { url: \"http://127.0.0.1:$srv_port/demo.tar.gz\", hash: \"$h1\" }) },
        Plugin { name: \"clash\", archive: .Some(Archive { url: \"http://127.0.0.1:$srv_port/clash.tar.gz\", hash: \"$h_clash\" }) },
    ]
    h
}" >"$state/err-clash" 2>&1; then
    echo "expected duplicate plugin skill name to be refused"; return 1
  fi
  cat "$state/err-clash"
  grep -q 'plugskill' "$state/err-clash" && grep -qi 'leave' "$state/err-clash" && grep -q 'agents' "$state/err-clash" || return 1
  [[ $(system) == "$before" ]] || return 1

  # Each refusal must stand on its own, before fetching even a cold archive.
  local cred_mark="CREDMARK_4419" tok_p="ghp_" tok_n tok_f field setting f
  tok_n="${tok_p}name1234567890abcdefghijklmnop"
  tok_f="${tok_p}from1234567890abcdefghijklmnop"
  in_vm 'rm -f /tmp/agos-plugins/req.log' </dev/null || return
  for setting in \
    "agents.plugins = [Plugin { name: \"cred\", archive: .Some(Archive { url: \"http://alice:$cred_mark@127.0.0.1:$srv_port/demo.tar.gz\", hash: \"\" }) }]" \
    "agents.plugins = [Plugin { name: \"mixed\", archive: .Some(Archive { url: \"HtTpS://alice:$cred_mark@127.0.0.1:$srv_port/demo.tar.gz\", hash: \"\" }) }]" \
    "agents.plugins = [Plugin { name: \"other\", archive: .Some(Archive { url: \"ftp://alice:$cred_mark@127.0.0.1:$srv_port/demo.tar.gz\", hash: \"\" }) }]" \
    "agents.plugins = [Plugin { name: \"$tok_n\", from: \"plugins/a\" }, Plugin { name: \"fromtok\", from: \"plugins/$tok_f\" }]" \
    "folders = [Folder { path: \".config/$tok_f\", from: \"\", archive: .Some(Archive { url: \"http://127.0.0.1:$srv_port/demo.tar.gz\", hash: \"\" }) }]"; do
    field=agents.plugins
    [[ $setting != folders* ]] || field="home path"
    [[ $setting != *"$tok_n"* ]] || field=agents.plugin.name
    write_agents "namespace fleet
pub fn test_home() -> Home {
    let h = empty_home()
    h.$setting
    h
}" || return
    in_vm "rm -rf /tmp/agos-secret-try && mkdir -p /tmp/agos-secret-try" </dev/null || return
    tar -C "$try" -cf - . | in_vm "tar -C /tmp/agos-secret-try -xf -" || return
    if in_vm "agos evaluate /tmp/agos-secret-try/config" >"$state/err-eval-sec" 2>&1; then
      echo "expected agos evaluate to refuse $field"; return 1
    fi
    if apply "$try" >"$state/err-apply-sec" 2>&1; then
      echo "expected agos apply to refuse $field"; return 1
    fi
    for f in "$state/err-eval-sec" "$state/err-apply-sec"; do
      grep -qF "$field" "$f" || { echo "missing field name in $f"; return 1; }
      if grep -qE "alice|$cred_mark|$tok_n|$tok_f" "$f"; then
        echo "secret marker leaked in $f"; return 1
      fi
    done
    in_vm 'test ! -s /tmp/agos-plugins/req.log' </dev/null || { echo "secret config made requests"; return 1; }
    [[ $(system) == "$before" ]] || return 1
  done
}

archive_wrong_and_empty_hashes() {
  local before srv_port h1 h2 bad_sri
  before=$(system) || return
  srv_port=$(in_vm cat /tmp/agos-plugins/port </dev/null) || return
  h1=$(plug_hash demo) || return
  h2=$(plug_hash second-v1) || return

  if apply_agents "namespace fleet
pub fn test_home() -> Home {
    let h = empty_home()
    h.agents.plugins = [
        Plugin { name: \"wrong-one\", archive: .Some(Archive { url: \"http://127.0.0.1:$srv_port/demo.tar.gz\", hash: \"sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\" }) },
        Plugin { name: \"empty-two\", archive: .Some(Archive { url: \"http://127.0.0.1:$srv_port/second-v1.tar.gz\", hash: \"\" }) },
    ]
    h
}" >"$state/err-hash" 2>&1; then
    echo "expected wrong and empty archive hashes to be refused"; return 1
  fi
  cat "$state/err-hash"
  grep -q 'wrong-one' "$state/err-hash" && grep -q "http://127.0.0.1:$srv_port/demo.tar.gz" "$state/err-hash" && grep -qF "$h1" "$state/err-hash" || return 1
  grep -q 'empty-two' "$state/err-hash" && grep -q "http://127.0.0.1:$srv_port/second-v1.tar.gz" "$state/err-hash" && grep -qF "$h2" "$state/err-hash" || return 1
  [[ $(system) == "$before" ]] || return 1

  # Must fix 4: non-canonical Base64 spelling on a warm store is still refused and prints the canonical hash.
  bad_sri=$(python3 -c 'import sys; a="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"; s=sys.argv[1]; print(s[:-2]+a[a.index(s[-2])^1]+"=")' "$h1")
  if apply_agents "namespace fleet
pub fn test_home() -> Home {
    let h = empty_home()
    h.agents.plugins = [
        Plugin { name: \"noncanon\", archive: .Some(Archive { url: \"http://127.0.0.1:$srv_port/demo.tar.gz\", hash: \"$bad_sri\" }) },
    ]
    h
}" >"$state/err-noncanon" 2>&1; then
    echo "expected non-canonical hash spelling to be refused on warm store"; return 1
  fi
  cat "$state/err-noncanon"
  grep -qF "$h1" "$state/err-noncanon" || return 1
  [[ $(system) == "$before" ]] || return 1
}

warm_apply() {
  local out ms
  out=$(apply "$try" 2>&1) || { echo "$out"; return 1; }
  ms=$(sed -nE 's/^--    agos apply: ([0-9]+) ms$/\1/p' <<<"$out")
  [[ $ms =~ ^[0-9]+$ && $out == *"this config is live already"* ]] || { echo "$out"; return 1; }
  echo "--    warm no-op apply $1 plugins: $ms ms"
  ((ms <= 20 * ${AGOS_TIME_PERCENT:-100}))
}

h16_tricky_removal_and_timing() {
  local model_port srv_port h_tricky h1 h3
  model_port=$(in_vm cat /tmp/agos-agents/port </dev/null) || return
  srv_port=$(in_vm cat /tmp/agos-plugins/port </dev/null) || return
  h_tricky=$(plug_hash tricky) || return
  h1=$(plug_hash demo) || return
  h3=$(plug_hash second-v2) || return

  # Must fix 5, 8, 9: subfolder with space, $HOME and single quote; space-named MCP server; invalid/reserved MCP keys.
  apply_agents "namespace fleet
priv fn j(text: str) -> std.json.Value { std.json.Value.parse(text) ?? .Null }
pub fn test_home() -> Home {
    let h = empty_home()
    h.agents = Agents {
        plugins: [
            Plugin { name: \"tricky\", from: \"sub \$\$HOME 'q' \$\${TAG}\", archive: .Some(Archive { url: \"http://127.0.0.1:$srv_port/tricky.tar.gz\", hash: \"$h_tricky\" }) },
        ]
        codex: j(\"{\\\"model\\\":\\\"gpt-prof\\\",\\\"model_provider\\\":\\\"fake\\\",\\\"model_providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"base_url\\\":\\\"http://127.0.0.1:$model_port/v1\\\",\\\"wire_api\\\":\\\"responses\\\"}}}\")
    }
    h
}" >"$state/apply-tricky" 2>&1 || { cat "$state/apply-tricky"; return 1; }
  cat "$state/apply-tricky"
  grep -q 'BAD-KEY' "$state/apply-tricky" && grep -q 'CLAUDE_PLUGIN_ROOT' "$state/apply-tricky" || return 1
  grep -q 'tricky.*my mcp.*skipped for Codex' "$state/apply-tricky" || { echo "missing Codex skip warning"; return 1; }

  in_vm bash -s -- "$plug_token" <<'SH' || return 1
    set -eu
    export PLUG_TOKEN=$1 TAG=unexpected
    rm -f /tmp/agos-plugins/tricky.log /tmp/agos-plugins/mcp.log
    printf '[]\n' >/tmp/agos-agents/calls.json
    # agos check must succeed with space-named MCP server in mcp-keys and still check the second server.
    agos check >/tmp/agos-plugins/check-tricky.out 2>&1 || { cat /tmp/agos-plugins/check-tricky.out; exit 1; }
    grep -q 'my%20mcp needs PLUG_TOKEN' /tmp/agos-plugins/check-tricky.out || { cat /tmp/agos-plugins/check-tricky.out; exit 1; }
    grep -q 'goodmcp needs PLUG_TOKEN' /tmp/agos-plugins/check-tricky.out || { cat /tmp/agos-plugins/check-tricky.out; exit 1; }
    codex mcp list --json </dev/null >/tmp/agos-plugins/cx-tricky.json
    jq -e 'any(.[]; .name == "goodmcp") and all(.[]; .name != "my mcp")' /tmp/agos-plugins/cx-tricky.json >/dev/null
    timeout 45 codex exec --skip-git-repo-check 'hi' </dev/null >/tmp/agos-plugins/cx-tricky.out 2>&1 || { cat /tmp/agos-plugins/cx-tricky.out; exit 1; }
    root=$(readlink /run/current-system/home/agents/plugins/tricky)
    [[ $root == /nix/store/*"/sub \$HOME 'q' \${TAG}" ]]
    grep -qxF "tricky_root=$root" /tmp/agos-plugins/tricky.log || {
      echo "tricky hook root wrong:"; cat /tmp/agos-plugins/tricky.log 2>/dev/null || true; exit 1
    }
    expected="tag=goodmcp token=arrived api=arrived pre=arrived arg_tok=arrived plain=plug-ok env_root=$root arg_root=$root"
    grep -qxF "$expected" /tmp/agos-plugins/mcp.log || { echo "wrong Codex MCP root"; exit 1; }
    opencode service stop </dev/null >/dev/null 2>&1 || true
    rm -f /tmp/agos-plugins/mcp.log
    # The first listing after a start can come before the servers have answered.
    for _ in {1..20}; do
      timeout 30 opencode mcp list </dev/null >/tmp/agos-plugins/oc-tricky.txt 2>&1 || true
      ! grep -qE 'my mcp[[:space:]]+connected' /tmp/agos-plugins/oc-tricky.txt || break
      sleep 0.5
    done
    grep -qE 'my mcp[[:space:]]+connected' /tmp/agos-plugins/oc-tricky.txt || {
      echo "missing original OpenCode MCP name:"; cat /tmp/agos-plugins/oc-tricky.txt; exit 1
    }
    grep -qxF "$expected" /tmp/agos-plugins/mcp.log || { echo "wrong OpenCode MCP root"; exit 1; }
    # Seed untouched manual user skill before removal test.
    mkdir -p ~/.claude/skills/manual-keep
    printf '%s\n' '---' 'name: manual-keep' 'description: Manual' '---' 'MANUAL_OK' >~/.claude/skills/manual-keep/SKILL.md
SH

  # Restore v2 and time a warm no-op apply with plugins.
  apply_agents "$(live_v2_body "$model_port" "$srv_port" "$h1" "$h3")" || return
  warm_apply with || return

  # Remove plugins to empty profile, verify cleanup & manual preservation, time empty no-op, then undo back.
  apply_agents 'namespace fleet
pub fn test_home() -> Home { empty_home() }' || return
  in_vm bash -s <<'SH' || return 1
    set -eu
    for gone in \
      /etc/codex/skills/plugskill/SKILL.md \
      /etc/codex/skills/plugskill/scripts/run.sh \
      /etc/codex/agents/plugagent.toml \
      /etc/opencode/skills/plugskill/SKILL.md \
      /etc/opencode/skills/plugskill/scripts/run.sh \
      /run/current-system/home/agents/plugins \
      /run/current-system/home/agents/mcp-keys; do
      if [[ -e $gone || -L $gone ]]; then echo "expected $gone to be removed"; exit 1; fi
    done
    grep -q MANUAL_OK ~/.claude/skills/manual-keep/SKILL.md || { echo "manual skill lost"; exit 1; }
    server_removed() {
      local list
      list=$("$@" </dev/null) || return 1
      jq -se 'length == 1 and (.[0] | type == "array" and all(.[]; .name != "plugmcp"))' <<<"$list" >/dev/null
    }
    if server_removed false; then echo "failed client accepted as removal"; exit 1; fi
    if server_removed echo 'bad json' 2>/dev/null; then echo "bad JSON accepted as removal"; exit 1; fi
    if server_removed echo '[{"name":"plugmcp"}]'; then echo "retained server accepted as removal"; exit 1; fi
    server_removed codex mcp list --json || { echo "could not verify removal of plugmcp in Codex"; exit 1; }
SH
  warm_apply without || return

  in_vm 'agos undo </dev/null && test -e /etc/codex/skills/plugskill/SKILL.md && grep -q MANUAL_OK ~/.claude/skills/manual-keep/SKILL.md' </dev/null || return
}

archive_offline_reapply_and_undo() {
  local model_port srv_port h1 h3 before prev
  model_port=$(in_vm cat /tmp/agos-agents/port </dev/null) || return
  srv_port=$(in_vm cat /tmp/agos-plugins/port </dev/null) || return
  h1=$(plug_hash demo) || return
  h3=$(plug_hash second-v2) || return
  before=$(system) || return
  stop_plugin_server || return
  in_vm 'rm -f /tmp/agos-plugins/req.log' </dev/null || return

  # Re-apply the exact live v2 config with server off: must succeed with zero requests.
  apply_agents "$(live_v2_body "$model_port" "$srv_port" "$h1" "$h3")" || return
  in_vm 'if [[ -s /tmp/agos-plugins/req.log ]]; then echo "unexpected requests:"; cat /tmp/agos-plugins/req.log; exit 1; fi' </dev/null || return

  # Undo back to the previous system with server off: must succeed with zero requests.
  undo_within 1 </dev/null || return
  prev=$(system) || return
  [[ $prev != "$before" ]] || { echo "undo did not change system"; return 1; }
  in_vm 'if [[ -s /tmp/agos-plugins/req.log ]]; then echo "undo made requests:"; cat /tmp/agos-plugins/req.log; exit 1; fi' </dev/null || return

  # Apply v2 once more after undo while server is still off: store already has the archives.
  apply_agents "$(live_v2_body "$model_port" "$srv_port" "$h1" "$h3")" || return
  [[ $(system) == "$before" ]] || { echo "offline re-apply after undo did not reach v2"; return 1; }
  in_vm 'if [[ -s /tmp/agos-plugins/req.log ]]; then echo "reapply after undo made requests:"; cat /tmp/agos-plugins/req.log; exit 1; fi' </dev/null || return

  # Opposite: a brand new archive while server is off must fail with exit 3.
  local status=0
  write_agents "namespace fleet
pub fn test_home() -> Home {
    let h = empty_home()
    h.agents.plugins = [Plugin { name: \"offline\", archive: .Some(Archive { url: \"http://127.0.0.1:$srv_port/unfetched.tar.gz\", hash: \"\" }) }]
    h
}" || return
  apply "$try" >"$state/err-off" 2>&1 || status=$?
  cat "$state/err-off"
  [[ $status == 3 ]] || { echo "expected exit 3 when server is off, got $status"; return 1; }
  [[ $(system) == "$before" ]] || return 1
}

archive_hang_exits_3() {
  local srv_port before start elapsed status=0
  srv_port=$(start_plugin_server) || return
  before=$(system) || return
  write_agents "namespace fleet
pub fn test_home() -> Home {
    let h = empty_home()
    h.agents.plugins = [Plugin { name: \"hanging\", archive: .Some(Archive { url: \"http://127.0.0.1:$srv_port/hang\", hash: \"\" }) }]
    h
}" || return
  start=$SECONDS
  apply "$try" >"$state/err-hang" 2>&1 || status=$?
  elapsed=$((SECONDS - start))
  stop_plugin_server || true
  cat "$state/err-hang"
  echo "--    hang apply: ${elapsed} s, exit $status"
  [[ $status == 3 ]] || { echo "expected exit 3 for hanging server, got $status"; return 1; }
  ((elapsed <= 30)) || { echo "hanging apply took ${elapsed} s (limit 30 s)"; return 1; }
  [[ $(system) == "$before" ]] || return 1
}

tests() {
  local model_port
  setup_fakes || return
  model_port=$(start_server) || return
  setup_plugin_server "$model_port" || return
  expect H16 "plugins, skills and folders from archives work in all three agents with hooks, matcher, CLAUDE_PLUGIN_ROOT, TOKEN, url MCP and notices" h16_plugins_all_three
  expect - "a plugin without plugin.json keeps its name after a new rev and updates on new files at the same URL" h16_no_manifest_new_rev
  expect - "marketplace, from in archive, escaping link, missing from, broken plugin.json and duplicate plugin skill name behave as specified" h16_plugin_refusals
  expect - "Archive: wrong, empty and non-canonical hashes are reported with right hash without changing the system" archive_wrong_and_empty_hashes
  expect - "tricky subfolder hook, space MCP server in agos check, removal and warm no-op timing work" h16_tricky_removal_and_timing
  expect - "Archive: server off allows re-apply, undo, and re-apply after undo, and exits 3 for a new archive" archive_offline_reapply_and_undo
  expect - "Archive: server that accepts and never answers ends apply in 30 s with exit 3" archive_hang_exits_3
  stop_plugin_server
  stop_server
  timed "plugins"
}
