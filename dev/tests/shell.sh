# shellcheck shell=bash disable=SC2154
# Shells, environment variables, direnv and starship in a real VM. dev/vm runs this.
system() { in_vm readlink /run/current-system; }

try=$state/try
apply_shell() { # BODY [PACKAGES_CSV] [SERVICE]
  local body=$1 pkgs=${2:-} service=${3:-}
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  printf '%s\n' "$body" >"$try/config/shell_test.blood"
  sed -i '0,/open_ports: .*/s//&, home: test_home()/' "$try/config/machines.blood"
  if [[ -n $service ]]; then
    printf '\npub fn reader() -> Service { %s }\n' "$service" >>"$try/config/shell_test.blood"
    sed -i '0,/open_ports: .*/s//&, services: [reader()]/' "$try/config/machines.blood"
  fi
  if [[ -n $pkgs ]]; then
    sed -i "s/\"uv\",/\"uv\", $pkgs,/" "$try/config/machines.blood"
  fi
  apply "$try"
}

shell_pkgs='"zsh", "fish"'

aliases_commands_and_start_roundtrip() {
  apply_shell 'namespace fleet

priv fn tricky() -> str {
    "printf '\''%s'\'' '\''q \" $$VAR $$(echo bad) \\ ! % \n café 雪'\''"
}

pub fn test_home() -> Home {
    let h = empty_home()
    h.shell = Shell {
        aliases: [
            Alias { name: "agos-tricky", command: tricky() },
            Alias { name: "agos-hi", command: "printf AGOS_ALIAS_OK" },
        ]
        commands: [
            Script { name: "agos-test-cmd", text: "#!/bin/sh\nprintf '\''CMD_OK:%s'\'' \"$1\"\n" },
        ]
        start: [
            StartLines { shell: .Bash, text: "export START_MARK=BASH_INTERACTIVE" },
            StartLines { shell: .Zsh, text: "export START_MARK=ZSH_INTERACTIVE" },
            StartLines { shell: .Fish, text: "set -gx START_MARK FISH_INTERACTIVE" },
        ]
        env: []
        path: []
        projects: []
    }
    h
}' "$shell_pkgs" || return

  # Interactive PTY checks for Bash, Zsh, and Fish, plus non-interactive login and SSH checks.
  in_vm 'python3 - <<"PY"
import os, pty, select, subprocess, time

def run_pty(cmd, send):
    master, slave = pty.openpty()
    proc = subprocess.Popen(cmd, stdin=slave, stdout=slave, stderr=slave, close_fds=True)
    os.close(slave)
    time.sleep(0.3)
    os.write(master, (send + "\n").encode("utf-8"))
    out = b""
    deadline = time.time() + 5
    while time.time() < deadline:
        r, _, _ = select.select([master], [], [], 0.2)
        if r:
            try:
                chunk = os.read(master, 65536)
            except OSError:
                break
            if not chunk:
                break
            out += chunk
            if b"__DONE__" in out:
                break
    os.close(master)
    proc.terminate()
    try:
        proc.wait(timeout=2)
    except subprocess.TimeoutExpired:
        proc.kill()
    return out.decode("utf-8", errors="replace")

want_tricky = "q \" $VAR $(echo bad) \\ ! % \n café 雪"

# 1. Interactive terminal (PTY) for Bash, Zsh, Fish
for sh, mark, exit_cmd in [
    ("bash", "BASH_INTERACTIVE", "exit"),
    ("zsh", "ZSH_INTERACTIVE", "exit"),
    ("fish", "FISH_INTERACTIVE", "exit"),
]:
    out = run_pty(
        [sh, "-i"],
        f"echo MARK=$START_MARK; agos-hi; echo; agos-test-cmd arg1; echo; echo __DONE__; {exit_cmd}",
    )
    assert f"MARK={mark}" in out, f"{sh} missing start mark: {out!r}"
    assert "AGOS_ALIAS_OK" in out, f"{sh} missing alias: {out!r}"
    assert "CMD_OK:arg1" in out, f"{sh} missing command: {out!r}"

    # Tricky alias payload arrives byte for byte in interactive shell.
    if sh == "fish":
        probe = "printf \"<%s>\\n\" (agos-tricky); echo __DONE__; exit"
    else:
        probe = "printf \"<%s>\\n\" \"$(agos-tricky)\"; echo __DONE__; exit"
    out2 = run_pty([sh, "-i"], probe)
    assert f"<{want_tricky}>" in out2, f"{sh} tricky alias mismatch: {out2!r}"

# 2. Login shell (non-interactive) must run commands and must NOT run start lines or aliases.
for sh in ("bash", "zsh", "fish"):
    if sh == "fish":
        cmd = "printf \"%s|%s\" (agos-test-cmd login) (set -q START_MARK; and echo $START_MARK; or echo UNSET)"
    else:
        cmd = "printf \"%s|%s\" \"$(agos-test-cmd login)\" \"${START_MARK-UNSET}\""
    r = subprocess.run([sh, "-lc", cmd], capture_output=True, text=True, check=True)
    assert r.stdout == "CMD_OK:login|UNSET", f"{sh} -lc got {r.stdout!r}"

# 3. tools/bin contains the executable command script.
cmd_path = subprocess.check_output(["bash", "-c", "command -v agos-test-cmd"], text=True).strip()
assert "/tools/bin/agos-test-cmd" in cmd_path, cmd_path
PY' || return

  # SSH command execution sees commands and does NOT run start lines or aliases.
  in_vm '
    set -eu
    [[ $(agos-test-cmd ssh) == "CMD_OK:ssh" ]]
    [[ -z ${START_MARK:-} ]]
    ! command -v agos-hi >/dev/null 2>&1 || true
  ' || return

  # A new box sees commands in tools/bin.
  in_vm 'agos box run -- agos-test-cmd box | grep -Fx "CMD_OK:box"' || return
  in_vm 'agos box rm' >/dev/null 2>&1 || true
}

start_exit_does_not_lock_out_ssh() {
  apply_shell 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.shell = Shell {
        aliases: []
        commands: []
        start: [
            StartLines { shell: .Bash, text: "exit 3" },
            StartLines { shell: .Zsh, text: "exit 3" },
            StartLines { shell: .Fish, text: "exit 3" },
        ]
        env: []
        path: []
        projects: []
    }
    h
}' "$shell_pkgs" || return

  # Non-interactive SSH commands and agos undo must still work.
  in_vm true || return
  in_vm 'bash -c true && zsh -c true && fish -c true' || return
  in_vm 'agos undo' || return
}

broken_start_line_refused() {
  local before
  before=$(system)

  for spec in 'Bash:if then fi' 'Zsh:if then fi' 'Fish:if end extra'; do
    local sh=${spec%%:*} bad=${spec#*:}
    ! apply_shell "namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.shell.start = [StartLines { shell: .$sh, text: \"$bad\" }]
    h
}" "$shell_pkgs" >"$state/err" 2>&1 || { echo "broken $sh start line was accepted"; return 1; }
    [[ $(system) == "$before" ]] || return
  done
  in_vm true
}

claude_bash_tool_sees_aliases() {
  in_vm 'rm -f ~/.bashrc' || return
  apply_shell 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.shell = Shell {
        aliases: [Alias { name: "cc-hi", command: "echo CLAUDE_ALIAS_OK" }]
        commands: []
        start: [StartLines { shell: .Bash, text: "export CC_START=yes" }]
        env: []
        path: []
        projects: []
    }
    h
}' || return

  # agos-home link creates an empty ~/.bashrc when there was none.
  in_vm '[[ -f ~/.bashrc && ! -s ~/.bashrc ]]' || return

  # Run Claude Code's Bash tool against the fake local model server.
  in_vm 'cat >/tmp/model.py' <dev/tests/model.py
  in_vm '
    set -eu
    rm -f /tmp/cc-alias-out
    coproc MODEL { exec python3 /tmp/model.py "cc-hi >/tmp/cc-alias-out"; }
    read -r port <&"${MODEL[0]}"
    ANTHROPIC_BASE_URL=http://127.0.0.1:$port ANTHROPIC_API_KEY=none timeout 60 claude -p "Run it" || true
    kill "$MODEL_PID"; wait "$MODEL_PID" || true
    grep -Fx "CLAUDE_ALIAS_OK" /tmp/cc-alias-out
    rm -f /tmp/cc-alias-out /tmp/model.py
  ' || return

  # An existing ~/.bashrc is never overwritten, and its definitions still work and win.
  in_vm 'printf "%s\n" "alias cc-hi=\"echo USER_BASHRC_WINS\"" "export USER_BASHRC_OK=1" >~/.bashrc' || return
  apply_shell 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.shell = Shell {
        aliases: [Alias { name: "cc-hi", command: "echo PROFILE_LOSES" }]
        commands: []
        start: [StartLines { shell: .Bash, text: "export CC_START=v2" }]
        env: []
        path: []
        projects: []
    }
    h
}' || return
  in_vm '
    set -eu
    grep -Fq "USER_BASHRC_OK=1" ~/.bashrc
    bash -ic "[[ \$USER_BASHRC_OK == 1 && \$(cc-hi) == USER_BASHRC_WINS ]]"
  '
}

changed_shell_live_and_undo() {
  apply_shell 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.shell = Shell {
        aliases: [Alias { name: "live-hi", command: "printf LIVE_V1" }]
        commands: [Script { name: "live-cmd", text: "#!/bin/sh\nprintf CMD_V1\n" }]
        start: [StartLines { shell: .Bash, text: "export LIVE_START=v1" }]
        env: []
        path: []
        projects: []
    }
    h
}' || return
  in_vm '[[ $(live-cmd) == CMD_V1 ]] && bash -ic "[[ \$(live-hi) == LIVE_V1 && \$LIVE_START == v1 ]]"' || return

  apply_shell 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.shell = Shell {
        aliases: [Alias { name: "live-hi", command: "printf LIVE_V2" }]
        commands: [Script { name: "live-cmd", text: "#!/bin/sh\nprintf CMD_V2\n" }]
        start: [StartLines { shell: .Bash, text: "export LIVE_START=v2" }]
        env: []
        path: []
        projects: []
    }
    h
}' || return
  in_vm '[[ $(live-cmd) == CMD_V2 ]] && bash -ic "[[ \$(live-hi) == LIVE_V2 && \$LIVE_START == v2 ]]"' || return

  in_vm 'agos undo && [[ $(live-cmd) == CMD_V1 ]] && bash -ic "[[ \$(live-hi) == LIVE_V1 && \$LIVE_START == v1 ]]"' || return

  apply_shell 'namespace fleet
pub fn test_home() -> Home { empty_home() }' || return
  in_vm '! command -v live-cmd >/dev/null 2>&1 && bash -ic "[[ -z \${LIVE_START:-} ]]"'
}

empty_profile_shell_speed() {
  apply_shell 'namespace fleet
pub fn test_home() -> Home { empty_home() }' || return
  in_vm 'python3 - <<"PY"
import statistics, subprocess, time

def measure(cmd, n=40):
    for _ in range(5):
        subprocess.run(cmd, check=True)
    samples = []
    for _ in range(n):
        t0 = time.perf_counter_ns()
        subprocess.run(cmd, check=True)
        samples.append((time.perf_counter_ns() - t0) / 1e6)
    return statistics.median(samples)

base = measure(["env", "-u", "BASH_ENV", "bash", "-c", ":"])
with_env = measure(["bash", "-c", ":"])
delta = with_env - base
print(f"bash -c without BASH_ENV: {base:.2f} ms, with BASH_ENV: {with_env:.2f} ms (delta {delta:+.2f} ms)")
assert delta <= 1.0, f"empty profile shell overhead {delta:.2f} ms exceeds 1.0 ms"
PY'
}

env_and_path_roundtrip() {
  apply_shell 'namespace fleet

priv fn tricky() -> str {
    "q '\'' \" $$VAR $$(echo bad) \\ ! % \n café 雪"
}

pub fn test_home() -> Home {
    let h = empty_home()
    h.shell = Shell {
        aliases: []
        commands: []
        start: []
        env: [
            EnvVar { name: "AGOS_TRICKY", value: tricky() },
            EnvVar { name: "AGOS_TILDE", value: "~/sub/dir with space" },
        ]
        path: ["~/agos-p1", "/opt/agos-p2/bin"]
        projects: []
    }
    h
}' "$shell_pkgs" || return

  # Check Bash, Zsh, and Fish as login shells, SSH commands, and PTY interactive shells.
  in_vm 'python3 - <<"PY"
import json, os, pty, select, subprocess, time

home = os.environ["HOME"]
want_tricky = "q '\'' \" $VAR $(echo bad) \\ ! % \n café 雪"
want_tilde = f"{home}/sub/dir with space"
want_p1 = f"{home}/agos-p1"
want_p2 = "/opt/agos-p2/bin"

def check_values(label, got_tricky, got_tilde, got_path):
    assert got_tricky == want_tricky, f"{label} tricky mismatch: {got_tricky!r} != {want_tricky!r}"
    assert got_tilde == want_tilde, f"{label} tilde mismatch: {got_tilde!r} != {want_tilde!r}"
    parts = got_path.split(":")
    assert parts[:2] == [want_p1, want_p2], f"{label} path order wrong: {parts[:4]!r}"

# 1. Login shells and non-interactive -c shells
probe_py = "import json, os; print(json.dumps([os.environ[\"AGOS_TRICKY\"], os.environ[\"AGOS_TILDE\"], os.environ[\"PATH\"]]))"
for sh in ("bash", "zsh", "fish"):
    for flags in ("-lc", "-c"):
        out = subprocess.check_output([sh, flags, f"python3 -c '\''{probe_py}'\''"], text=True)
        t, tl, p = json.loads(out)
        check_values(f"{sh} {flags}", t, tl, p)

# 2. PTY interactive shells
for sh in ("bash", "zsh", "fish"):
    master, slave = pty.openpty()
    proc = subprocess.Popen([sh, "-i"], stdin=slave, stdout=slave, stderr=slave, close_fds=True)
    os.close(slave)
    time.sleep(0.3)
    cmd = f"python3 -c \"import json,os; print('\''__ENV__'\''+json.dumps([os.environ['\''AGOS_TRICKY'\''],os.environ['\''AGOS_TILDE'\''],os.environ['\''PATH'\'']]))\"; exit\n"
    os.write(master, cmd.encode("utf-8"))
    raw = b""
    deadline = time.time() + 5
    while time.time() < deadline:
        r, _, _ = select.select([master], [], [], 0.2)
        if r:
            try:
                chunk = os.read(master, 65536)
            except OSError:
                break
            if not chunk:
                break
            raw += chunk
    os.close(master)
    proc.wait(timeout=5)
    text = raw.decode("utf-8", errors="replace")
    marker = [line for line in text.splitlines() if "__ENV__[" in line]
    assert marker, f"{sh} -i did not print env: {text!r}"
    payload = marker[-1].split("__ENV__", 1)[1]
    t, tl, p = json.loads(payload)
    check_values(f"{sh} -i", t, tl, p)

# 3. Direct SSH process environment (without spawning another shell)
check_values("ssh", os.environ["AGOS_TRICKY"], os.environ["AGOS_TILDE"], os.environ["PATH"])

# 4. Systemd user service sees the exact same values
svc_out = subprocess.check_output(
    ["systemd-run", "--user", "--quiet", "--wait", "--collect", "--pipe", "python3", "-c", probe_py],
    text=True,
)
t, tl, p = json.loads(svc_out)
check_values("systemd --user", t, tl, p)

# 5. A new box sees the exact same values
box_out = subprocess.check_output(
    ["agos", "box", "run", "--", "python3", "-c", probe_py],
    text=True,
)
t, tl, p = json.loads(box_out)
check_values("box", t, tl, p)
PY' || return

  # User's own ~/.bashrc override still wins in interactive Bash.
  in_vm 'printf "%s\n" "export AGOS_TILDE=from-bashrc" >~/.bashrc &&
    [[ $(bash -ic "printf %s \"\$AGOS_TILDE\"") == "from-bashrc" ]] &&
    rm -f ~/.bashrc'
}

env_reload_undo_and_running_box() {
  apply_shell 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.shell = Shell {
        aliases: []
        commands: []
        start: []
        env: [EnvVar { name: "AGOS_GEN", value: "v1" }]
        path: ["~/bin-v1"]
        projects: []
    }
    h
}' || return

  # Start a box that stays alive across the switch.
  in_vm 'agos box rm >/dev/null 2>&1 || true; agos box run --detach -- sleep 300' || return
  in_vm '[[ $(agos box run -- printenv AGOS_GEN) == v1 ]]' || return

  apply_shell 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.shell = Shell {
        aliases: []
        commands: []
        start: []
        env: [EnvVar { name: "AGOS_GEN", value: "v2" }]
        path: ["~/bin-v2"]
        projects: []
    }
    h
}' || return

  # Running box keeps v1; new user service sees v2 after daemon-reload; new box sees v2.
  in_vm '
    set -eu
    [[ $(agos box run -- printenv AGOS_GEN) == v1 ]]
    [[ $(systemd-run --user --quiet --wait --collect --pipe printenv AGOS_GEN) == v2 ]]
    [[ $(systemd-run --user --quiet --wait --collect --pipe printenv PATH) == "$HOME/bin-v2:"* ]]
    agos box rm >/dev/null
    [[ $(agos box run -- printenv AGOS_GEN) == v2 ]]
    agos box rm >/dev/null
  ' || return

  # Undo restores v1 in shells and restarted user services.
  in_vm '
    set -eu
    agos undo
    [[ $(printenv AGOS_GEN) == v1 ]]
    [[ $(systemd-run --user --quiet --wait --collect --pipe printenv AGOS_GEN) == v1 ]]
  '
}

direnv_pkgs='"direnv", "nix-direnv"'

direnv_bash_env_and_modes() {
  apply_shell 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.shell.projects = ["~/dev"]
    h
}' "$direnv_pkgs" || return

  in_vm '
    set -eu
    [[ -n ${BASH_ENV:-} && -r $BASH_ENV ]]
    rm -rf ~/dev/proj ~/noenv
    mkdir -p ~/dev/proj/sub ~/noenv
    printf "export FROM_ENVRC=loaded_ok\n" >~/dev/proj/.envrc
    printf "#!/usr/bin/env bash\nprintf %s \"\${FROM_ENVRC:-MISSING}\"\n" >~/dev/proj/check.sh
    chmod +x ~/dev/proj/check.sh

    # bash -c, bash -lc, nested subfolder, and standalone script all load .envrc without recursion.
    [[ $(cd ~/dev/proj && bash -c "printf %s \"\$FROM_ENVRC\"") == loaded_ok ]]
    [[ $(cd ~/dev/proj && bash -lc "printf %s \"\$FROM_ENVRC\"") == loaded_ok ]]
    [[ $(cd ~/dev/proj/sub && bash -c "printf %s \"\$FROM_ENVRC\"") == loaded_ok ]]
    [[ $(cd ~/dev/proj && ./check.sh) == loaded_ok ]]
  ' || return

  # Claude Code's Bash tool sees .envrc via BASH_ENV.
  in_vm 'cat >/tmp/model.py' <dev/tests/model.py
  in_vm '
    set -eu
    rm -f /tmp/cc-direnv-out
    cd ~/dev/proj
    coproc MODEL { exec python3 /tmp/model.py "printf %s \"\$FROM_ENVRC\" >/tmp/cc-direnv-out"; }
    read -r port <&"${MODEL[0]}"
    ANTHROPIC_BASE_URL=http://127.0.0.1:$port ANTHROPIC_API_KEY=none timeout 60 claude -p "Run it" || true
    kill "$MODEL_PID"; wait "$MODEL_PID" || true
    [[ $(cat /tmp/cc-direnv-out) == loaded_ok ]]
    rm -f /tmp/cc-direnv-out /tmp/model.py
  ' || return

  # Without an .envrc, BASH_ENV costs at most 1 ms for bash -c.
  in_vm 'python3 - <<"PY"
import os, statistics, subprocess, time

cwd = os.path.expanduser("~/noenv")
def measure(cmd, n=40):
    for _ in range(5):
        subprocess.run(cmd, cwd=cwd, check=True)
    samples = []
    for _ in range(n):
        t0 = time.perf_counter_ns()
        subprocess.run(cmd, cwd=cwd, check=True)
        samples.append((time.perf_counter_ns() - t0) / 1e6)
    return statistics.median(samples)

base = measure(["env", "-u", "BASH_ENV", "bash", "-c", ":"])
with_env = measure(["bash", "-c", ":"])
delta = with_env - base
print(f"bash -c without .envrc: base {base:.2f} ms, BASH_ENV {with_env:.2f} ms (delta {delta:+.2f} ms)")
assert delta <= 1.0, f"BASH_ENV overhead {delta:.2f} ms exceeds 1.0 ms"
PY'
}

direnv_trusted_neighbour_and_leave() {
  in_vm '
    set -eu
    rm -rf ~/dev/app ~/dev-other/app ~/untrusted ~/outside-target
    mkdir -p ~/dev/app ~/dev-other/app ~/untrusted ~/outside-target
    printf "export TRUSTED=yes\n" >~/dev/app/.envrc
    printf "export NEIGHBOUR=evil\n" >~/dev-other/app/.envrc
    printf "export UNTRUSTED=evil\n" >~/untrusted/.envrc
    printf "export ESCAPED=evil\n" >~/outside-target/.envrc
    ln -s ~/outside-target/.envrc ~/dev/app/linked-envrc
  ' || return

  # Non-interactive bash -c in neighbour and untrusted folders must not load and must stay quiet.
  in_vm '
    set -eu
    out=$(cd ~/dev-other/app && bash -c "printf %s \"\${NEIGHBOUR:-OFF}\"" 2>err)
    [[ $out == OFF && ! -s err ]]
    out=$(cd ~/untrusted && bash -c "printf %s \"\${UNTRUSTED:-OFF}\"" 2>err)
    [[ $out == OFF && ! -s err ]]
    rm -f err
  ' || return

  # Symlinked .envrc inside trusted tree pointing outside must not load.
  in_vm '
    set -eu
    mv ~/dev/app/.envrc ~/dev/app/.envrc.real
    mv ~/dev/app/linked-envrc ~/dev/app/.envrc
    out=$(cd ~/dev/app && bash -c "printf %s \"\${ESCAPED:-OFF}\"" 2>/dev/null)
    [[ $out == OFF ]]
    rm -f ~/dev/app/.envrc
    mv ~/dev/app/.envrc.real ~/dev/app/.envrc
  ' || return

  # Interactive shell: entering loads, leaving unloads, outside warns what to do without asking.
  in_vm 'python3 - <<"PY"
import os, pty, select, subprocess, time

master, slave = pty.openpty()
proc = subprocess.Popen(["bash", "-i"], stdin=slave, stdout=slave, stderr=slave, close_fds=True)
os.close(slave)
time.sleep(0.3)
script = """
cd ~/dev/app; sleep 0.3; echo "IN=${TRUSTED:-OFF}"
cd ~; sleep 0.3; echo "LEFT=${TRUSTED:-OFF}"
cd ~/dev-other/app; sleep 0.3; echo "NEIGH=${NEIGHBOUR:-OFF}"
cd ~/untrusted; sleep 0.3; echo "OUT=${UNTRUSTED:-OFF}"
echo __DONE__
exit
"""
os.write(master, script.encode("utf-8"))
buf = b""
deadline = time.time() + 10
while time.time() < deadline:
    r, _, _ = select.select([master], [], [], 0.2)
    if r:
        try:
            chunk = os.read(master, 65536)
        except OSError:
            break
        if not chunk:
            break
        buf += chunk
        if b"__DONE__" in buf:
            break
os.close(master)
proc.wait(timeout=5)
text = buf.decode("utf-8", errors="replace")
assert "IN=yes" in text, text
assert "LEFT=OFF" in text, text
assert "NEIGH=OFF" in text, text
assert "OUT=OFF" in text, text
assert "direnv" in text.lower(), f"expected guidance outside trusted folders: {text!r}"
PY'
}

direnv_use_flake() {
  in_vm '
    set -eu
    rm -rf ~/dev/flake-proj
    mkdir -p ~/dev/flake-proj
    cat >~/dev/flake-proj/flake.nix <<'\''NIX'\''
{
  description = "direnv test";
  outputs = { self }: {
    devShells.x86_64-linux.default = derivation {
      name = "agos-direnv-shell";
      system = "x86_64-linux";
      builder = "/bin/sh";
      args = ["-c" "mkdir -p $out; echo FLAKE_SHELL_OK >$out/marker"];
      FLAKE_OK = "from-flake";
    };
  };
}
NIX
    printf "use flake\n" >~/dev/flake-proj/.envrc
    (cd ~/dev/flake-proj && timeout 120 bash -c "[[ \$FLAKE_OK == from-flake ]]")
  '
}

starship_prompt_all_shells() {
  apply_shell 'namespace fleet

priv fn j(text: str) -> std.json.Value { std.json.Value.parse(text) ?? .Null }

pub fn test_home() -> Home {
    let h = empty_home()
    h.settings = [
        Settings {
            path: ".config/starship.toml"
            format: .Toml
            keep: false
            value: j("{\"format\":\"AGOS_STARSHIP> \",\"add_newline\":false}")
        },
    ]
    h.shell.start = [
        StartLines { shell: .Bash, text: "eval \"$(starship init bash)\"" },
        StartLines { shell: .Zsh, text: "eval \"$(starship init zsh)\"" },
        StartLines { shell: .Fish, text: "starship init fish | source" },
    ]
    h
}' '"zsh", "fish", "starship"' || return

  in_vm 'python3 - <<"PY"
import os, pty, select, subprocess, time

for sh in ("bash", "zsh", "fish"):
    master, slave = pty.openpty()
    proc = subprocess.Popen([sh, "-i"], stdin=slave, stdout=slave, stderr=slave, close_fds=True)
    os.close(slave)
    out = b""
    deadline = time.time() + 5
    while time.time() < deadline:
        r, _, _ = select.select([master], [], [], 0.2)
        if r:
            try:
                chunk = os.read(master, 65536)
            except OSError:
                break
            if not chunk:
                break
            out += chunk
            if b"AGOS_STARSHIP>" in out:
                break
    os.write(master, b"exit\n")
    os.close(master)
    proc.wait(timeout=5)
    text = out.decode("utf-8", errors="replace")
    assert "AGOS_STARSHIP>" in text, f"{sh} did not render starship prompt: {text!r}"
PY'
}

tests() {
  expect H4 "aliases, commands and start lines work in Bash, Zsh and Fish" aliases_commands_and_start_roundtrip
  expect H4 "exit 3 in start lines does not lock out SSH or agos undo" start_exit_does_not_lock_out_ssh
  expect H4 "broken start line syntax for Bash, Zsh and Fish is refused before switch" broken_start_line_refused
  expect H4 "Claude Code Bash tool sees aliases with no pre-existing ~/.bashrc and user ~/.bashrc wins" claude_bash_tool_sees_aliases
  expect H4 "changed shell text is live in the next shell and undo takes it away" changed_shell_live_and_undo
  expect H4 "empty profile shell startup adds at most 1 ms" empty_profile_shell_speed
  expect H5 "env and PATH arrive byte for byte in order in Bash, Zsh, Fish, SSH, user services and new boxes" env_and_path_roundtrip
  expect H5 "env reload updates restarted services and new boxes while running boxes keep old values" env_reload_undo_and_running_box
  expect H9 "BASH_ENV loads .envrc for bash -c, -lc, scripts and Claude Code with at most 1 ms overhead" direnv_bash_env_and_modes
  expect H9 "trusted project loads and unloads while neighbour, untrusted and escaping .envrc stay blocked" direnv_trusted_neighbour_and_leave
  expect H9 "use flake loads a project devShell with nix-direnv" direnv_use_flake
  expect H6 "starship with profile settings draws the prompt in Bash, Zsh and Fish" starship_prompt_all_shells
  timed "shell profiles"
}
