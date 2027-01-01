# shellcheck shell=bash disable=SC2154
# H11: instructions, skills (inline and from folder), commands and subagents from one source. dev/vm runs this.
# shellcheck source=dev/tests/profile-agents.bash
. dev/tests/profile-agents.bash

h11_one_source_all_three() {
  local model_port
  model_port=$(start_server) || return
  setup_user_items || return
  apply_agents "namespace fleet

priv fn j(text: str) -> std.json.Value { std.json.Value.parse(text) ?? .Null }

pub fn test_home() -> Home {
    let h = empty_home()
    h.agents = Agents {
        instructions: \"PROF_INSTR_MARK café\"
        skills: [
            Skill { name: \"prof-skill\", text: \"---\\nname: prof-skill\\ndescription:\\n  PROF_SKILL_DESC\\n---\\nPROF_SKILL_BODY\\n\" },
            Skill { name: \"ext-skill\", from: \"skills/ext-skill\" },
        ]
        commands: [Prompt { name: \"prof-cmd\", description: \"PROF_CMD_DESC\", text: \"PROF_CMD_BODY\" }]
        subagents: [Prompt { name: \"prof-agent\", description: \"PROF_AGENT_DESC\", text: \"PROF_AGENT_BODY\", opencode: j(\"{\\\"mode\\\":\\\"subagent\\\"}\") }]
        codex: j(\"{\\\"model\\\":\\\"gpt-prof\\\",\\\"model_provider\\\":\\\"fake\\\",\\\"model_providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"base_url\\\":\\\"http://127.0.0.1:$model_port/v1\\\",\\\"wire_api\\\":\\\"responses\\\"}}}\")
        opencode: j(\"{\\\"model\\\":\\\"fake/prof-model\\\",\\\"providers\\\":{\\\"fake\\\":{\\\"name\\\":\\\"fake\\\",\\\"package\\\":\\\"aisdk:@ai-sdk/openai-compatible\\\",\\\"settings\\\":{\\\"baseURL\\\":\\\"http://127.0.0.1:$model_port/v1\\\",\\\"apiKey\\\":\\\"x\\\"},\\\"models\\\":{\\\"prof-model\\\":{\\\"name\\\":\\\"p\\\"}}}}}\")
    }
    h
}" "ext-skill" $'---\nname: ext-skill\ndescription: "EXT_SKILL_DESC\n  from a folder"\n---\nEXT_SKILL_BODY\n' || return

  in_vm "
    set -eu
    # Claude Code: instructions, inline/from skills, profile/user commands and subagents.
    rm -rf /tmp/agos-agents/req/*
    mkdir -p /tmp/agos-agents/req /tmp/agos-agents/proj
    cd /tmp/agos-agents/proj
    ANTHROPIC_BASE_URL=http://127.0.0.1:$model_port ANTHROPIC_API_KEY=fake \
      timeout 45 claude -p --output-format stream-json --verbose 'hello' </dev/null >/tmp/agos-agents/claude.jsonl || { echo 'claude exited nonzero'; tail -n 3 /tmp/agos-agents/claude.jsonl; exit 1; }
    python3 - <<'PY'
import glob, json
joined = '\n'.join(open(p, encoding='utf-8').read() for p in sorted(glob.glob('/tmp/agos-agents/req/*.json')))
init = json.loads(open('/tmp/agos-agents/claude.jsonl', encoding='utf-8').readline())
for needle in ('PROF_INSTR_MARK', 'café', 'PROF_SKILL_DESC', 'EXT_SKILL_DESC', 'PROF_CMD_DESC', 'USER_CMD_DESC', 'PROF_AGENT_DESC', 'USER_AGENT_DESC', 'USER_SKILL_DESC'):
    assert needle in joined, f'claude request missing {needle}'
for s in ('prof-skill', 'ext-skill', 'user-skill'):
    assert s in init.get('skills', []), f'claude init missing skill {s}: {init.get(\"skills\")}'
for c in ('prof-cmd', 'user-cmd'):
    assert c in init.get('slash_commands', []), f'claude init missing command {c}: {init.get(\"slash_commands\")}'
for a in ('prof-agent', 'user-agent'):
    assert a in init.get('agents', []), f'claude init missing agent {a}: {init.get(\"agents\")}'
PY

    # Codex: skills listed by name; commands have allow_implicit_invocation: false so absent initially, body arrives on \$cmd.
    rm -rf /tmp/agos-agents/req/*
    timeout 45 codex exec --skip-git-repo-check 'hello' </dev/null >/tmp/agos-agents/codex.out 2>&1
    python3 - <<'PY'
import glob
joined = '\n'.join(open(p, encoding='utf-8').read() for p in sorted(glob.glob('/tmp/agos-agents/req/*.json')))
for needle in ('PROF_INSTR_MARK', 'café', 'prof-skill', 'ext-skill', 'PROF_AGENT_DESC', 'user-skill', 'USER_AGENTS_MD', 'USER_AGENT_DESC'):
    assert needle in joined, f'codex request missing {needle}'
for absent in ('PROF_CMD_DESC', 'USER_CMD_DESC'):
    assert absent not in joined, f'codex implicit request unexpectedly included {absent}'
PY
    rm -rf /tmp/agos-agents/req/*
    timeout 45 codex exec --skip-git-repo-check '\$prof-cmd \$user-cmd' </dev/null >/tmp/agos-agents/codex-cmd.out 2>&1
    python3 - <<'PY'
import glob
joined = '\n'.join(open(p, encoding='utf-8').read() for p in sorted(glob.glob('/tmp/agos-agents/req/*.json')))
for needle in ('PROF_CMD_BODY', 'USER_CMD_BODY'):
    assert needle in joined, f'codex command invocation missing {needle}'
PY

    # OpenCode: reload background server, verify session request, live /api/command, and debug agents.
    opencode reload </dev/null >/dev/null 2>&1 || true
    rm -rf /tmp/agos-agents/req/*
    timeout 45 opencode run 'hello' </dev/null >/tmp/agos-agents/opencode.out 2>&1
    python3 - <<'PY'
import glob
joined = '\n'.join(open(p, encoding='utf-8').read() for p in sorted(glob.glob('/tmp/agos-agents/req/*.json')))
for needle in ('PROF_INSTR_MARK', 'café', 'PROF_SKILL_DESC', 'EXT_SKILL_DESC', 'PROF_AGENT_DESC', 'USER_SKILL_DESC', 'USER_AGENTS_MD', 'USER_AGENT_DESC'):
    assert needle in joined, f'opencode request missing {needle}'
PY
    oc_cmds=''
    for _ in {1..10}; do
      oc_cmds=\$(opencode api GET /api/command </dev/null)
      if jq -e '.data | any(.name == \"prof-cmd\" and (.description | contains(\"PROF_CMD_DESC\"))) and any(.name == \"user-cmd\" and (.description | contains(\"USER_CMD_DESC\")))' <<<\"\$oc_cmds\" >/dev/null 2>&1; then
        break
      fi
      sleep 0.5
    done
    jq -e '.data | any(.name == \"prof-cmd\" and (.description | contains(\"PROF_CMD_DESC\")))' <<<\"\$oc_cmds\" >/dev/null || { echo \"opencode missing prof-cmd: \$oc_cmds\"; exit 1; }
    jq -e '.data | any(.name == \"user-cmd\" and (.description | contains(\"USER_CMD_DESC\")))' <<<\"\$oc_cmds\" >/dev/null || { echo \"opencode missing user-cmd: \$oc_cmds\"; exit 1; }
    oc_agents=\$(opencode debug agents </dev/null)
    jq -e 'any(.[]; .id == \"prof-agent\" and .description == \"PROF_AGENT_DESC\")' <<<\"\$oc_agents\" >/dev/null || { echo \"opencode missing prof-agent: \$oc_agents\"; exit 1; }
    jq -e 'any(.[]; .id == \"user-agent\" and .description == \"USER_AGENT_DESC\")' <<<\"\$oc_agents\" >/dev/null || { echo \"opencode missing user-agent: \$oc_agents\"; exit 1; }

    if [[ -e /etc/claude-code/managed-mcp.json ]]; then echo 'unexpected /etc/claude-code/managed-mcp.json'; exit 1; fi
    test \"\$(cat ~/.codex/AGENTS.md)\" = USER_AGENTS_MD || { echo '~/.codex/AGENTS.md changed'; exit 1; }
    echo H11_OK
  "
}

h11_bad_skill_from_refused() {
  local before
  before=$(system)
  if apply_agents 'namespace fleet
pub fn test_home() -> Home {
    let h = empty_home()
    h.agents.skills = [Skill { name: "bad-ext", from: "skills/bad-ext" }]
    h
}' "bad-ext" $'---\nname: wrong-name\ndescription: Mismatch\n---\nBody\n' >"$state/err" 2>&1; then
    echo "expected apply_agents to refuse Skill.from with mismatched name in SKILL.md"
    return 1
  fi
  cat "$state/err"
  grep -q 'bad-ext.*SKILL.md' "$state/err" || { echo "error did not name bad-ext and SKILL.md"; return 1; }
  [[ $(system) == "$before" ]] || { echo "system changed after bad Skill.from"; return 1; }

  if apply_agents 'namespace fleet
pub fn test_home() -> Home {
    let h = empty_home()
    h.agents.skills = [Skill { name: "missing-ext", from: "skills/missing-ext" }]
    h
}' >"$state/err" 2>&1; then
    echo "expected apply_agents to refuse missing Skill.from folder"
    return 1
  fi
  cat "$state/err"
  grep -q 'missing-ext.*SKILL.md' "$state/err" || { echo "error did not name missing-ext and SKILL.md"; return 1; }
  [[ $(system) == "$before" ]] || { echo "system changed after missing Skill.from"; return 1; }
}

h11_private_skill_refused() {
  local before kind token
  before=$(system) || return
  for kind in gho ghs ghu ghr; do
    token=$kind"_1234567890abcdefghijklmnopqrstuvwxyz"
    if apply_agents 'namespace fleet
pub fn test_home() -> Home {
    let h = empty_home()
    h.agents.skills = [Skill { name: "deploy", from: "skills/deploy" }]
    h
}' deploy $'---\nname: deploy\ndescription: Deploy\n---\n'"$token" >"$state/err" 2>&1; then
      echo "accepted a $kind token in a folder skill"
      return 1
    fi
    grep -q 'private key or token.*deploy/SKILL.md' "$state/err" || return 1
    if grep -qF "$token" "$state/err"; then echo "printed the token"; return 1; fi
    [[ $(system) == "$before" ]] || return 1
  done
}

h11_empty_keeps_base_and_undo() {
  apply_agents 'namespace fleet
pub fn test_home() -> Home { empty_home() }' || return
  in_vm '
    set -eu
    grep -q "approval_policy = \"never\"" /etc/codex/config.toml || { echo "missing approval_policy in /etc/codex/config.toml"; exit 1; }
    grep -q "sandbox_mode = \"danger-full-access\"" /etc/codex/config.toml || { echo "missing sandbox_mode in /etc/codex/config.toml"; exit 1; }
    codex mcp list --json </dev/null | jq -e "any(.[]; .name == \"box\" and .enabled == true)" >/dev/null || { echo "box MCP missing from codex mcp list"; exit 1; }
    if grep -q "PROF_INSTR_MARK" /etc/codex/config.toml; then echo "PROF_INSTR_MARK stayed in /etc/codex/config.toml"; exit 1; fi
    if [[ -e /etc/claude-code/.claude/rules/profile.md ]]; then echo "profile.md stayed in /etc/claude-code"; exit 1; fi
    if [[ -e /etc/opencode/AGENTS.md ]]; then echo "AGENTS.md stayed in /etc/opencode"; exit 1; fi
    test -f ~/.claude/skills/user-skill/SKILL.md || { echo "user claude skill missing"; exit 1; }
    test -f ~/.claude/commands/user-cmd.md || { echo "user claude cmd missing"; exit 1; }
    test -f ~/.claude/agents/user-agent.md || { echo "user claude agent missing"; exit 1; }
    test -f ~/.codex/skills/user-skill/SKILL.md || { echo "user codex skill missing"; exit 1; }
    test -f ~/.codex/skills/user-cmd/SKILL.md || { echo "user codex cmd missing"; exit 1; }
    test -f ~/.codex/AGENTS.md || { echo "user codex AGENTS.md missing"; exit 1; }
    test -f ~/.config/opencode/skills/user-skill/SKILL.md || { echo "user opencode skill missing"; exit 1; }
    test -f ~/.config/opencode/commands/user-cmd.md || { echo "user opencode cmd missing"; exit 1; }
    test -f ~/.config/opencode/agents/user-agent.md || { echo "user opencode agent missing"; exit 1; }
    test -f ~/.config/opencode/AGENTS.md || { echo "user opencode AGENTS.md missing"; exit 1; }
    agos undo </dev/null
    grep -q "PROF_INSTR_MARK" /etc/codex/config.toml || { echo "undo did not restore codex instructions"; exit 1; }
    grep -q "PROF_INSTR_MARK" /etc/claude-code/.claude/rules/profile.md || { echo "undo did not restore claude instructions"; exit 1; }
    grep -q "PROF_INSTR_MARK" /etc/opencode/AGENTS.md || { echo "undo did not restore opencode instructions"; exit 1; }
    echo H11_EMPTY_OK
  '
}

h11_after_restart() {
  local before boot
  before=$(system) && boot=$(in_vm cat /proc/sys/kernel/random/boot_id) || return
  halt && up "$(<"$state/vm")" && [[ $(system) == "$before" ]] &&
    [[ $(in_vm cat /proc/sys/kernel/random/boot_id) != "$boot" ]] &&
    in_vm '
      set -eu
      for dir in /etc/claude-code/.claude /etc/codex /etc/opencode; do
        grep -q EXT_SKILL_BODY "$dir/skills/ext-skill/SKILL.md" || { echo "lost folder skill under $dir" >&2; exit 1; }
      done
      for dir in ~/.claude ~/.codex ~/.config/opencode; do
        grep -q USER_SKILL_DESC "$dir/skills/user-skill/SKILL.md" || { echo "lost user skill under $dir" >&2; exit 1; }
      done
      # As on update, the profile has only the saved Blood files and the stored folders.
      agos apply /run/current-system/agos/config
      echo H11_BOOT_OK
    ' | grep -Fx H11_BOOT_OK && [[ $(system) == "$before" ]]
}

h11_profile_conflicts() {
  local before path
  before=$(system) || return
  write_agents 'namespace fleet
pub fn test_home() -> Home {
    let h = empty_home()
    h.agents.instructions = "Shared"
    h
}
pub fn extra() -> Vec<File> {
    [
        File { path: "/etc/codex/config.toml", text: "# owner" },
        File { path: "/etc/opencode/AGENTS.md", text: "owner" },
        File { path: "/etc/opencode/opencode.json", text: "{}" },
    ]
}' || return
  sed -i 's/home: test_home()/home: test_home(), files: extra()/' "$try/config/machines.blood"
  if apply "$try" >"$state/err" 2>&1; then echo "an /etc file replaced the profile"; return 1; fi
  for path in codex/config.toml opencode/AGENTS.md opencode/opencode.json; do
    grep -F "/etc/$path" "$state/err" | grep -F home.agents || { cat "$state/err"; return 1; }
  done
  [[ $(system) == "$before" ]]
}

h11_files_beside_profile() {
  write_agents 'namespace fleet
pub fn test_home() -> Home {
    let h = empty_home()
    h.agents.codex_rules = "# profile"
    h.agents.claude = std.json.Value.parse("{\"env\":{\"SHARED\":\"yes\"}}") ?? .Null
    h.agents.subagents = [Prompt { name: "reader", description: "Reads", text: "Read" }]
    h.agents.skills = [Skill { name: "guide", from: "skills/guide" }]
    h
}
pub fn extra() -> Vec<File> {
    [
        File { path: "/etc/codex/config.toml", text: "# owner" },
        File { path: "/etc/codex/rules/owner.rules", text: "# owner" },
        File { path: "/etc/claude-code/managed-settings.d/owner.json", text: "{}" },
        File { path: "/etc/opencode/agents/owner.md", text: "Own agent" },
        File { path: "/etc/codex/skills/guide/extra.txt", text: "Extra", mode: "0640", owner: "agent" },
    ]
}' guide $'---\nname: guide\ndescription: Guide\n---\nNotes\n' || return
  sed -i 's/home: test_home()/home: test_home(), files: extra()/' "$try/config/machines.blood"
  apply "$try" || return
  local check='set -eu
    grep -q owner /etc/codex/config.toml
    grep -q owner /etc/codex/rules/owner.rules
    grep -q "{}" /etc/claude-code/managed-settings.d/owner.json
    grep -q "Own agent" /etc/opencode/agents/owner.md
    grep -q Extra /etc/codex/skills/guide/extra.txt
    stat -c %U:%a /etc/codex/skills/guide/extra.txt | grep -qx agent:640'
  local profile='grep -q profile /etc/codex/rules/profile.rules
    grep -q SHARED /etc/claude-code/managed-settings.d/profile.json
    grep -q Reads /etc/opencode/agents/reader.md
    grep -q Notes /etc/codex/skills/guide/SKILL.md'
  in_vm "$check; $profile" || return
  sed -i 's/home: test_home()/home: empty_home()/' "$try/config/machines.blood"
  apply "$try" || return
  in_vm "$check
    test ! -e /etc/codex/rules/profile.rules
    test ! -e /etc/claude-code/managed-settings.d/profile.json
    test ! -e /etc/opencode/agents/reader.md
    test ! -e /etc/codex/skills/guide/SKILL.md
    TIMEFORMAT='--    undo: %3R s'
    time agos undo
    $check; $profile" || return
  # The opposite change used to put a link in the way of the old copies.
  sed -i 's/home: empty_home()/home: test_home()/' "$try/config/machines.blood"
  sed -i '\@path: "/etc/codex/skills/guide/extra.txt"@d' "$try/config/agents_test.blood"
  apply "$try" || return
  in_vm "set -eu
    $profile
    test ! -e /etc/codex/skills/guide/extra.txt
    agos undo
    $check; $profile"
}

tests() {
  setup_fakes || return
  expect H11 "instructions, inline and folder skills, commands and subagents reach all three next to user items" h11_one_source_all_three
  expect H11 "Skill.from with wrong SKILL.md name or missing folder is refused before switching" h11_bad_skill_from_refused
  expect H11 "empty agent profile keeps base Codex config and undo restores profile items" h11_empty_keeps_base_and_undo
  stop_server
  timed "profile agents"
  expect - "the folder skill and user skills survive a restart after undo" h11_after_restart
  expect H11 "a GitHub token in a folder skill is refused without printing it" h11_private_skill_refused
  expect - "a File cannot hide the profile or its instructions" h11_profile_conflicts
  expect - "other files share agent directories across removal and undo" h11_files_beside_profile
}
