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
  model_port=$(start_server) || return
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
        codex: j(\"{\\\"model\\\":\\\"gpt-prof\\\",\\\"model_provider\\\":\\\"fake\\\",\\\"model_providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"base_url\\\":\\\"http://127.0.0.1:$model_port/v1\\\",\\\"wire_api\\\":\\\"responses\\\"}}}\")
        opencode: j(\"{\\\"model\\\":\\\"fake/prof-model\\\",\\\"providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"package\\\":\\\"aisdk:@ai-sdk/openai-compatible\\\",\\\"settings\\\":{\\\"baseURL\\\":\\\"http://127.0.0.1:$model_port/v1\\\",\\\"apiKey\\\":\\\"x\\\"},\\\"models\\\":{\\\"prof-model\\\":{\\\"name\\\":\\\"p\\\"}}}}}\")
    }
    h
}" >"$state/apply-h16" 2>&1 || { cat "$state/apply-h16"; return 1; }
  cat "$state/apply-h16"
  # Apply must name what Codex/OpenCode cannot take: the http hook and the raw skill without frontmatter.
  grep -qi 'http' "$state/apply-h16" || { echo "apply did not name the http hook"; return 1; }
  grep -qi 'rawskill' "$state/apply-h16" || { echo "apply did not name rawskill without frontmatter"; return 1; }

  out=$(in_vm bash -s -- "$model_port" "$plug_token" <<'SH'
    set -eu
    model_port=$1
    export PLUG_TOKEN=$2

    # Archive folder and archive skill are present.
    grep -Fxq ARCH_FOLDER_VAL ~/.config/agos-test/arch-dir/note.txt
    grep -q ARCH_SKILL_BODY /etc/claude-code/.claude/skills/archskill/SKILL.md
    grep -q ARCH_SKILL_BODY /etc/codex/skills/archskill/SKILL.md
    grep -q ARCH_SKILL_BODY /etc/opencode/skills/archskill/SKILL.md

    # 1. Claude Code: both plugins loaded, skills, commands, subagent, MCP with TOKEN + CLAUDE_PLUGIN_ROOT, hook ran.
    rm -rf /tmp/agos-agents/req/* /tmp/agos-plugins/mcp.log /tmp/agos-plugins/hook.log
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
joined = "\n".join(open(p, encoding="utf-8").read() for p in sorted(glob.glob("/tmp/agos-agents/req/*.json")))
for needle in ("DEMO_SKILL_DESC", "SECOND_SKILL_DESC", "ARCH_SKILL_DESC", "DEMO_AGENT_DESC"):
    assert needle in joined, f"claude request missing {needle}"
PY
    grep -q 'tag=plugmcp token=arrived plain=plug-ok ' /tmp/agos-plugins/mcp.log || { echo "claude mcp log bad:"; cat /tmp/agos-plugins/mcp.log; exit 1; }
    grep -qE 'root=/(nix/store/|run/current-system/).*demo' /tmp/agos-plugins/hook.log || { echo "claude hook root bad:"; cat /tmp/agos-plugins/hook.log; exit 1; }
    if grep -q 'MISSING' /tmp/agos-plugins/hook.log; then echo "claude hook missed CLAUDE_PLUGIN_ROOT"; exit 1; fi

    # 2. Codex: starts despite http hook; lists skill, subagent, MCP with TOKEN; command works on $cmd; hook reads CLAUDE_PLUGIN_ROOT.
    rm -rf /tmp/agos-agents/req/* /tmp/agos-plugins/mcp.log /tmp/agos-plugins/hook.log
    codex mcp list --json </dev/null >/tmp/agos-plugins/cx-mcp.json
    jq -e 'any(.[]; .name == "plugmcp" and .enabled == true and .disabled_reason == null)' /tmp/agos-plugins/cx-mcp.json >/dev/null || {
      echo "codex missing plugmcp:"; cat /tmp/agos-plugins/cx-mcp.json; exit 1
    }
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
    grep -q 'tag=plugmcp token=arrived plain=plug-ok env_root=/nix/store/' /tmp/agos-plugins/mcp.log || { echo "codex mcp log bad:"; cat /tmp/agos-plugins/mcp.log; exit 1; }
    grep -qE '^root=/nix/store/' /tmp/agos-plugins/hook.log || { echo "codex hook root bad:"; cat /tmp/agos-plugins/hook.log; exit 1; }
    rm -rf /tmp/agos-agents/req/*
    timeout 45 codex exec --skip-git-repo-check '$plugcmd $seccmd' </dev/null >/tmp/agos-plugins/cx-cmd.out 2>&1
    python3 - <<'PY'
import glob
joined = "\n".join(open(p, encoding="utf-8").read() for p in sorted(glob.glob("/tmp/agos-agents/req/*.json")))
for needle in ("DEMO_CMD_BODY /nix/store/", "SECOND_CMD_BODY v1"):
    assert needle in joined, f"codex command invocation missing {needle}"
PY

    # 3. OpenCode: skill, command, subagent with tools: Read rewritten cleanly, MCP connected with TOKEN, no hooks.
    rm -rf /tmp/agos-agents/req/* /tmp/agos-plugins/mcp.log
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
    jq -e 'any(.[]; .id == "plugagent" and .description == "DEMO_AGENT_DESC")' <<<"$oc_agents" >/dev/null || { echo "opencode missing plugagent: $oc_agents"; exit 1; }
    opencode mcp list </dev/null >/tmp/agos-plugins/oc-mcp.txt 2>&1 || true
    grep -qE 'plugmcp[[:space:]]+connected' /tmp/agos-plugins/oc-mcp.txt || { echo "opencode plugmcp not connected:"; cat /tmp/agos-plugins/oc-mcp.txt; exit 1; }
    grep -q 'tag=plugmcp token=arrived plain=plug-ok env_root=/nix/store/' /tmp/agos-plugins/mcp.log || { echo "opencode mcp log bad:"; cat /tmp/agos-plugins/mcp.log; exit 1; }

    # Secret never appears on disk.
    for p in /run/current-system/home/agents /etc/claude-code /etc/codex /etc/opencode /tmp/agos-plugins/mcp.log /tmp/agos-plugins/hook.log; do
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
  local model_port srv_port h1 h3 out
  model_port=$(in_vm cat /tmp/agos-agents/port </dev/null) || return
  srv_port=$(in_vm cat /tmp/agos-plugins/port </dev/null) || return
  h1=$(plug_hash demo) || return
  h3=$(plug_hash second-v2) || return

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
}

h16_plugin_refusals() {
  local before srv_port h_mkt h_bad h1 h_clash
  before=$(system) || return
  srv_port=$(in_vm cat /tmp/agos-plugins/port </dev/null) || return
  h_mkt=$(plug_hash market) || return
  h_bad=$(plug_hash badjson) || return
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

  # Broken plugin.json refused.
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
  grep -q 'plugskill' "$state/err-clash" && grep -q 'agents' "$state/err-clash" || return 1
  [[ $(system) == "$before" ]] || return 1
}

archive_wrong_and_empty_hashes() {
  local before srv_port h1 h2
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
  in_vm 'agos undo </dev/null' </dev/null || return
  prev=$(system) || return
  [[ $prev != "$before" ]] || { echo "undo did not change system"; return 1; }
  in_vm 'if [[ -s /tmp/agos-plugins/req.log ]]; then echo "undo made requests:"; cat /tmp/agos-plugins/req.log; exit 1; fi' </dev/null || return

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
  [[ $(system) == "$prev" ]] || return 1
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
  setup_fakes || return
  setup_plugin_server || return
  expect H16 "plugins, skills and folders from archives work in all three agents with hooks, CLAUDE_PLUGIN_ROOT, TOKEN and http hook notice" h16_plugins_all_three
  expect - "a plugin without plugin.json keeps its name after a new rev" h16_no_manifest_new_rev
  expect - "marketplace, broken plugin.json and duplicate plugin skill name are refused without changing the system" h16_plugin_refusals
  expect - "Archive: wrong and empty hashes are both reported with name, URL and right hash without changing the system" archive_wrong_and_empty_hashes
  expect - "Archive: server off allows re-apply of same config and undo, and exits 3 for a new archive" archive_offline_reapply_and_undo
  expect - "Archive: server that accepts and never answers ends apply in 30 s with exit 3" archive_hang_exits_3
  stop_plugin_server
  stop_server
  timed "plugins"
}
