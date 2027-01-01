# shellcheck shell=bash disable=SC2154
# Shells, environment variables, direnv and starship in a real VM. dev/vm runs this.
system() { in_vm readlink /run/current-system; }

check_vm() { # MARKER SCRIPT
  local marker=$1 out
  out=$(in_vm "$2" </dev/null 2>&1) || { printf '%s\n' "$out"; return 1; }
  grep -Fxq "$marker" <<<"$out" || { echo "missing marker $marker in output:"; printf '%s\n' "$out"; return 1; }
}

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
            Script { name: "test-shell-cmd", text: "#!/bin/sh\nprintf '\''CMD_OK:%s'\'' \"$$1\"\n" },
        ]
        start: [
            StartLines { shell: .Bash, text: "export START_MARK=BASH_FIRST" },
            StartLines { shell: .Bash, text: "export START_MARK=\"$${START_MARK}_SECOND\"" },
            StartLines { shell: .Zsh, text: "export START_MARK=ZSH_INTERACTIVE" },
            StartLines { shell: .Fish, text: "set -gx START_MARK FISH_INTERACTIVE" },
        ]
        env: []
        path: []
        projects: []
    }
    h
}' "$shell_pkgs" || return

  # Interactive shells with a real controlling terminal (pty.fork), plus login and -c checks.
  in_vm 'python3 - <<"PY"
import errno, fcntl, os, pty, select, struct, subprocess, termios, time

def run_pty(argv, lines, timeout=8, wait_for=b"__DONE__"):
    pid, fd = pty.fork()
    if pid == 0:
        os.execvp(argv[0], argv)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 120, 0, 0))
    buf = b""
    def drain(secs):
        nonlocal buf
        end = time.time() + secs
        while time.time() < end:
            r, _, _ = select.select([fd], [], [], 0.05)
            if not r:
                continue
            try:
                chunk = os.read(fd, 65536)
            except OSError as e:
                if e.errno == errno.EIO:
                    break
                raise
            if not chunk:
                break
            buf += chunk
            if wait_for and wait_for in buf:
                return True
        return False
    drain(0.5)
    for line in lines:
        os.write(fd, (line + "\n").encode("utf-8"))
        if wait_for and drain(0.35):
            break
    if wait_for and wait_for not in buf:
        drain(timeout)
    os.write(fd, b"exit\n")
    end = time.time() + 2
    status = None
    while time.time() < end:
        got, st = os.waitpid(pid, os.WNOHANG)
        if got == pid:
            status = st
            break
        select.select([fd], [], [], 0.05)
    if status is None:
        os.kill(pid, 9)
        _, status = os.waitpid(pid, 0)
    os.close(fd)
    rc = os.waitstatus_to_exitcode(status)
    return buf.decode("utf-8", errors="replace"), rc

want_tricky = "q \" $VAR $(echo bad) \\ ! % \n café 雪"

# 1. Interactive terminal (real controlling PTY) for Bash, Zsh, Fish
for sh, mark in [
    ("bash", "BASH_FIRST_SECOND"),
    ("zsh", "ZSH_INTERACTIVE"),
    ("fish", "FISH_INTERACTIVE"),
]:
    out, _ = run_pty(
        [sh, "-i"],
        ["echo MARK=$START_MARK; agos-hi; echo; test-shell-cmd arg1; echo; printf '\''__D%s__\\n'\'' ONE"],
    )
    assert "cannot set terminal process group" not in out, f"{sh} lacked controlling tty: {out!r}"
    assert "no job control" not in out, f"{sh} lacked job control: {out!r}"
    assert f"MARK={mark}" in out, f"{sh} missing start mark {mark}: {out!r}"
    assert "AGOS_ALIAS_OK" in out, f"{sh} missing alias: {out!r}"
    assert "CMD_OK:arg1" in out, f"{sh} missing command: {out!r}"

    if sh == "fish":
        probe = "python3 -c \"import json,sys; print('\''__TRICKY__'\''+json.dumps(sys.argv[1]))\" (agos-tricky | string collect); printf '\''__D%s__\\n'\'' ONE"
    else:
        probe = "python3 -c \"import json,sys; print('\''__TRICKY__'\''+json.dumps(sys.argv[1]))\" \"$(agos-tricky)\"; printf '\''__D%s__\\n'\'' ONE"
    out2, _ = run_pty([sh, "-i"], [probe])
    lines2 = [ln.strip("\r") for ln in out2.splitlines() if "__TRICKY__" in ln and "\"q " in ln]
    assert lines2, f"{sh} tricky alias did not print payload: {out2!r}"
    import json
    got_tricky = json.loads(lines2[-1].split("__TRICKY__", 1)[1])
    assert got_tricky == want_tricky, f"{sh} tricky alias mismatch: {got_tricky!r} != {want_tricky!r}"

# 2. Login shell (non-interactive) must run commands and must NOT run start lines or aliases.
for sh in ("bash", "zsh", "fish"):
    if sh == "fish":
        cmd = "printf \"%s|%s\" (test-shell-cmd login) (set -q START_MARK; and echo $START_MARK; or echo UNSET)"
    else:
        cmd = "printf \"%s|%s\" \"$(test-shell-cmd login)\" \"${START_MARK-UNSET}\""
    r = subprocess.run([sh, "-lc", cmd], capture_output=True, text=True)
    assert r.returncode == 0, f"{sh} -lc failed ({r.returncode}): {r.stderr!r}"
    assert r.stdout == "CMD_OK:login|UNSET", f"{sh} -lc got {r.stdout!r} (stderr {r.stderr!r})"

# 3. tools/bin contains the executable command script.
cmd_path = subprocess.check_output(["bash", "-c", "command -v test-shell-cmd"], text=True).strip()
assert "/tools/bin/test-shell-cmd" in cmd_path, f"unexpected command path: {cmd_path!r}"
PY' </dev/null || return

  # SSH command execution sees commands and does NOT run start lines or aliases.
  check_vm __SSH_OK__ '
    set -eu
    got=$(test-shell-cmd ssh) || { echo "test-shell-cmd missing or failed over SSH"; exit 1; }
    [[ $got == "CMD_OK:ssh" ]] || { echo "expected CMD_OK:ssh, got: $got"; exit 1; }
    if [[ -n ${START_MARK:-} ]]; then echo "START_MARK leaked into SSH command: $START_MARK"; exit 1; fi
    if command -v agos-hi >/dev/null 2>&1; then echo "alias agos-hi leaked into SSH command"; exit 1; fi
    echo __SSH_OK__
  ' || return

  # A new box sees commands in tools/bin.
  check_vm __BOX_OK__ '
    set -eu
    agos box --name shell-cmd-test rm >/dev/null 2>&1 || true
    out=$(agos box --name shell-cmd-test run -- test-shell-cmd box </dev/null)
    [[ $out == "CMD_OK:box" ]] || { echo "box got: $out"; exit 1; }
    agos box --name shell-cmd-test rm >/dev/null 2>&1 || true
    echo __BOX_OK__
  '
}

command_in_service() {
  apply_shell 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.shell.commands = [Script { name: "greet", text: "#!/bin/sh\necho hello\n" }]
    h
}' '' 'Service { name: "greeting", run: "greet >message && exec sleep infinity" }' &&
    in_vm 'grep -Fx hello /var/lib/greeting/message'
}

start_exit_does_not_lock_out_ssh() {
  # In Fish, exit stops the sourced file. It must skip the erase, leaving a function
  # that runs the same exit at the interactive prompt, where it exits the shell.
  apply_shell 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.shell = Shell {
        aliases: []
        commands: []
        start: [
            StartLines { shell: .Bash, text: "exit 3" },
            StartLines { shell: .Zsh, text: "exit 3" },
            StartLines { shell: .Fish, text: "function startup_exit\n  exit 3\nend\nexit 3\nfunctions --erase startup_exit" },
        ]
        env: []
        path: []
        projects: []
    }
    h
}' "$shell_pkgs" || return

  # Non-interactive SSH commands must still work.
  check_vm __SSH_OK__ 'true && echo __SSH_OK__' || { echo "SSH true failed"; return 1; }
  check_vm __NONINT_OK__ 'bash -c true && zsh -c true && fish -c true && fish -c "not functions -q startup_exit" && echo __NONINT_OK__' ||
    { echo "non-interactive -c shell failed with exit 3 start line"; return 1; }

  # Each interactive shell with a controlling terminal must actually run its start line and exit 3.
  in_vm 'python3 - <<"PY"
import errno, fcntl, os, pty, select, struct, termios, time

for sh in ("bash", "zsh", "fish"):
    pid, fd = pty.fork()
    if pid == 0:
        os.execvp(sh, [sh, "-i"])
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 120, 0, 0))
    if sh == "fish":
        os.write(fd, b"startup_exit\n")
    buf = b""
    deadline = time.time() + 5
    status = None
    while time.time() < deadline:
        r, _, _ = select.select([fd], [], [], 0.1)
        if r:
            try:
                chunk = os.read(fd, 4096)
                if not chunk:
                    break
                buf += chunk
            except OSError as e:
                if e.errno == errno.EIO:
                    break
                raise
        got, st = os.waitpid(pid, os.WNOHANG)
        if got == pid:
            status = st
            break
    if status is None:
        os.kill(pid, 9)
        _, status = os.waitpid(pid, 0)
    os.close(fd)
    rc = os.waitstatus_to_exitcode(status)
    assert rc == 3, f"{sh} -i exited {rc} instead of 3 (output: {buf.decode(errors='\''replace'\'')!r})"
PY' </dev/null || return

  check_vm __UNDO_OK__ 'agos undo && echo __UNDO_OK__' || { echo "agos undo over SSH failed"; return 1; }
}

broken_start_line_refused() {
  local before
  before=$(system)

  for spec in 'Bash:if then fi' 'Zsh:if true; then' 'Fish:if end extra'; do
    local sh=${spec%%:*} bad=${spec#*:}
    if apply_shell "namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.shell.start = [StartLines { shell: .$sh, text: \"$bad\" }]
    h
}" "$shell_pkgs" >"$state/err" 2>&1; then
      echo "broken $sh start line was accepted (syntax: $bad)"
      return 1
    fi
    [[ $(system) == "$before" ]] || { echo "system changed after broken $sh start line"; cat "$state/err"; return 1; }
    grep -iq "$sh" "$state/err" || { echo "no diagnostic naming $sh"; cat "$state/err"; return 1; }
  done
  # These two fragments together parse. Each start text must stand on its own.
  if apply_shell 'namespace fleet
pub fn test_home() -> Home {
    let h = empty_home()
    h.shell.start = [
        StartLines { shell: .Bash, text: "if true; then" },
        StartLines { shell: .Bash, text: "echo bad; fi" },
    ]
    h
}' >"$state/err" 2>&1; then
    echo "two broken start texts were accepted together"
    return 1
  fi
  if [[ $(system) != "$before" ]] || ! grep -Fq "shell.start[0]" "$state/err" || ! grep -Fq "shell.start[1]" "$state/err"; then
    cat "$state/err"
    return 1
  fi
  check_vm __SSH_OK__ 'true && echo __SSH_OK__'
}

claude_bash_tool_sees_aliases() {
  in_vm 'rm -f ~/.bashrc' </dev/null || return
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
  check_vm __BASHRC_OK__ '
    set -eu
    if [[ ! -f ~/.bashrc ]]; then echo "~/.bashrc was not created"; ls -la ~; exit 1; fi
    if [[ -s ~/.bashrc ]]; then echo "~/.bashrc is not empty:"; cat ~/.bashrc; exit 1; fi
    echo __BASHRC_OK__
  ' || return

  # Run Claude Code Bash tool against the fake local model server.
  in_vm 'cat >/tmp/model.py' <dev/tests/model.py
  check_vm __CLAUDE_OK__ '
    set -eu
    rm -f /tmp/cc-alias-out /tmp/cc-alias-log
    coproc MODEL { exec python3 /tmp/model.py "cc-hi >/tmp/cc-alias-out && test -z \"\${CC_START-}\" || echo failed >>/tmp/cc-alias-out"; }
    read -r port <&"${MODEL[0]}"
    ANTHROPIC_BASE_URL=http://127.0.0.1:$port ANTHROPIC_API_KEY=none timeout 60 claude -p "Run it" </dev/null >/tmp/cc-alias-log 2>&1 || true
    kill "$MODEL_PID"; wait "$MODEL_PID" || true
    if [[ ! -f /tmp/cc-alias-out ]]; then
      echo "Claude Bash tool did not create /tmp/cc-alias-out; claude output:"
      cat /tmp/cc-alias-log
      exit 1
    fi
    [[ $(</tmp/cc-alias-out) == CLAUDE_ALIAS_OK ]] || { echo "unexpected /tmp/cc-alias-out:"; cat /tmp/cc-alias-out; exit 1; }
    rm -f /tmp/cc-alias-out /tmp/cc-alias-log /tmp/model.py
    echo __CLAUDE_OK__
  ' || return

  # An existing ~/.bashrc is never overwritten, and its definitions still work and win.
  in_vm 'printf "%s\n" "alias cc-hi=\"echo USER_BASHRC_WINS\"" "export USER_BASHRC_OK=1" >~/.bashrc' </dev/null || return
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
  check_vm __USER_WINS_OK__ '
    set -eu
    grep -Fq "USER_BASHRC_OK=1" ~/.bashrc || { echo "~/.bashrc was overwritten:"; cat ~/.bashrc; exit 1; }
    got=$(bash -ic "printf \"%s|%s\" \"\${USER_BASHRC_OK:-MISSING}\" \"\$(cc-hi)\"" </dev/null 2>/dev/null)
    [[ $got == "1|USER_BASHRC_WINS" ]] || { echo "expected 1|USER_BASHRC_WINS, got: $got"; exit 1; }
    mv ~/.bashrc ~/.my-bashrc
    ln -s .my-bashrc ~/.bashrc
    agos-home link /run/current-system
    [[ $(readlink ~/.bashrc) == .my-bashrc ]] && grep -Fq "USER_BASHRC_OK=1" ~/.my-bashrc || exit 1
    rm ~/.bashrc ~/.my-bashrc
    echo __USER_WINS_OK__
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
  check_vm __V1_OK__ '
    set -eu
    cmd=$(live-cmd) || { echo "live-cmd missing or failed in v1"; exit 1; }
    [[ $cmd == CMD_V1 ]] || { echo "expected CMD_V1, got: $cmd"; exit 1; }
    got=$(bash -ic "printf \"%s|%s\" \"\$(live-hi)\" \"\${LIVE_START:-UNSET}\"" </dev/null 2>/dev/null)
    [[ $got == "LIVE_V1|v1" ]] || { echo "expected LIVE_V1|v1, got: $got"; exit 1; }
    echo __V1_OK__
  ' || return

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
  check_vm __V2_OK__ '
    set -eu
    cmd=$(live-cmd) || { echo "live-cmd missing or failed in v2"; exit 1; }
    [[ $cmd == CMD_V2 ]] || { echo "expected CMD_V2, got: $cmd"; exit 1; }
    got=$(bash -ic "printf \"%s|%s\" \"\$(live-hi)\" \"\${LIVE_START:-UNSET}\"" </dev/null 2>/dev/null)
    [[ $got == "LIVE_V2|v2" ]] || { echo "expected LIVE_V2|v2, got: $got"; exit 1; }
    echo __V2_OK__
  ' || return

  check_vm __UNDO_OK__ '
    set -eu
    agos undo
    cmd=$(live-cmd) || { echo "live-cmd missing after undo"; exit 1; }
    [[ $cmd == CMD_V1 ]] || { echo "expected CMD_V1 after undo, got: $cmd"; exit 1; }
    got=$(bash -ic "printf \"%s|%s\" \"\$(live-hi)\" \"\${LIVE_START:-UNSET}\"" </dev/null 2>/dev/null)
    [[ $got == "LIVE_V1|v1" ]] || { echo "expected LIVE_V1|v1 after undo, got: $got"; exit 1; }
    echo __UNDO_OK__
  ' || return

  apply_shell 'namespace fleet
pub fn test_home() -> Home { empty_home() }' || return
  check_vm __CLEAR_OK__ '
    set -eu
    if command -v live-cmd >/dev/null 2>&1; then echo "live-cmd still present after clearing profile"; exit 1; fi
    got=$(bash -ic "printf \"%s\" \"\${LIVE_START:-UNSET}\"" </dev/null 2>/dev/null)
    [[ $got == UNSET ]] || { echo "LIVE_START still set after clearing profile: $got"; exit 1; }
    echo __CLEAR_OK__
  '
}

empty_profile_shell_speed() {
  apply_shell 'namespace fleet
pub fn test_home() -> Home { empty_home() }' || return
  shell_speed empty
}

# Launch the same executable in both cases. An extra "env -u" only in the baseline hides the cost of BASH_ENV.
shell_speed() {
  in_vm "python3 - $1" <<'PYTHON'
import os, statistics, subprocess, sys, time

active = dict(os.environ)
plain = dict(active)
hook = plain.pop("BASH_ENV", None)
assert bool(hook) == (sys.argv[1] == "projects"), f"unexpected BASH_ENV={hook!r}"
cwd = os.path.expanduser("~/noenv" if hook else "~")
samples = [[], []]
for pair in range(46):
    for i in (pair % 2, 1 - pair % 2):
        t0 = time.perf_counter_ns()
        subprocess.run(["bash", "-c", ":"], cwd=cwd, env=(plain, active)[i], check=True, stdin=subprocess.DEVNULL)
        if pair >= 6:
            samples[i].append((time.perf_counter_ns() - t0) / 1e6)
base, profile = map(statistics.median, samples)
delta = profile - base
print(f"--    bash -c ({sys.argv[1]}, no .envrc): {base:.2f} ms without, {profile:.2f} ms with profile ({delta:+.2f} ms)")
assert delta <= 1.0, f"shell overhead {delta:.2f} ms exceeds 1.0 ms"
PYTHON
}

env_and_path_roundtrip() {
  apply_shell 'namespace fleet

priv fn tricky() -> str {
    "q '\'' \" $$VAR $$(echo bad) \\ ! % \n café 雪\t\\n $$PATH\n"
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
            EnvVar { name: "AGOS_BARE_TILDE", value: "~" },
        ]
        path: ["~/agos-p1", "/opt/agos-p2/bin"]
        projects: []
    }
    h
}' "$shell_pkgs" || return

  # Check Bash, Zsh, and Fish as login shells, -c shells, PTY interactive shells, SSH, systemd --user, and a new box.
  in_vm 'python3 - <<"PY"
import errno, fcntl, json, os, pty, select, struct, subprocess, termios, time

home = os.environ["HOME"]
want_tricky = "q '\'' \" $VAR $(echo bad) \\ ! % \n café 雪\t\\n $PATH\n"
want_tilde = f"{home}/sub/dir with space"
want_bare = "~"
want_p1 = f"{home}/agos-p1"
want_p2 = "/opt/agos-p2/bin"

def check_values(label, got_tricky, got_tilde, got_bare, got_path):
    assert got_tricky == want_tricky, f"{label} tricky mismatch: {got_tricky!r} != {want_tricky!r}"
    assert got_tilde == want_tilde, f"{label} tilde mismatch: {got_tilde!r} != {want_tilde!r}"
    assert got_bare == want_bare, f"{label} bare tilde mismatch: {got_bare!r} != {want_bare!r}"
    parts = got_path.split(":")
    assert parts[:2] == [want_p1, want_p2], f"{label} path order wrong: {parts[:4]!r}"
    assert parts.count(want_p1) == parts.count(want_p2) == 1, f"{label} repeated prefix: {parts!r}"

probe_py = "import json, os; print(json.dumps([os.environ[\"AGOS_TRICKY\"], os.environ[\"AGOS_TILDE\"], os.environ[\"AGOS_BARE_TILDE\"], os.environ[\"PATH\"]]))"
for sh in ("bash", "zsh", "fish"):
    for flags in ("-lc", "-c"):
        r = subprocess.run([sh, flags, f"python3 -c '\''{probe_py}'\''"], capture_output=True, text=True, stdin=subprocess.DEVNULL)
        assert r.returncode == 0, f"{sh} {flags} failed ({r.returncode}): {r.stderr!r}"
        t, tl, b, p = json.loads(r.stdout)
        check_values(f"{sh} {flags}", t, tl, b, p)

for sh in ("bash", "zsh", "fish"):
    pid, fd = pty.fork()
    if pid == 0:
        os.execvp(sh, [sh, "-i"])
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 120, 0, 0))
    time.sleep(0.4)
    cmd = f"python3 -c \"import json,os; print('\''__ENV__'\''+json.dumps([os.environ['\''AGOS_TRICKY'\''],os.environ['\''AGOS_TILDE'\''],os.environ['\''AGOS_BARE_TILDE'\''],os.environ['\''PATH'\'']]))\"; exit\n"
    os.write(fd, cmd.encode("utf-8"))
    raw = b""
    deadline = time.time() + 5
    while time.time() < deadline:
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
            raw += chunk
    os.close(fd)
    _, status = os.waitpid(pid, 0)
    text = raw.decode("utf-8", errors="replace")
    assert "cannot set terminal process group" not in text, f"{sh} lacked controlling tty: {text!r}"
    marker = [line for line in text.splitlines() if "__ENV__[" in line]
    assert marker, f"{sh} -i did not print env: {text!r}"
    payload = marker[-1].split("__ENV__", 1)[1]
    t, tl, b, p = json.loads(payload)
    check_values(f"{sh} -i", t, tl, b, p)

# 3. Direct SSH process environment
check_values("ssh", os.environ["AGOS_TRICKY"], os.environ["AGOS_TILDE"], os.environ["AGOS_BARE_TILDE"], os.environ["PATH"])

# 4. Systemd user service sees the exact same values
svc_out = subprocess.check_output(
    ["systemd-run", "--user", "--quiet", "--wait", "--collect", "--pipe", "python3", "-c", probe_py],
    text=True,
    stdin=subprocess.DEVNULL,
)
t, tl, b, p = json.loads(svc_out)
check_values("systemd --user", t, tl, b, p)

# 5. A new box sees the exact same values
subprocess.run(["agos", "box", "--name", "shell-env-rt", "rm"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL)
box_out = subprocess.check_output(
    ["agos", "box", "--name", "shell-env-rt", "run", "--", "python3", "-c", probe_py],
    text=True,
    stdin=subprocess.DEVNULL,
)
subprocess.run(["agos", "box", "--name", "shell-env-rt", "rm"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL)
t, tl, b, p = json.loads(box_out)
check_values("box", t, tl, b, p)
PY' </dev/null || return

  # User's own ~/.bashrc override still wins in interactive Bash.
  check_vm __USER_ENV_OK__ '
    set -eu
    printf "%s\n" "export AGOS_TILDE=from-bashrc" >~/.bashrc
    got=$(bash -ic "printf %s \"\$AGOS_TILDE\"" </dev/null 2>/dev/null)
    rm -f ~/.bashrc
    [[ $got == "from-bashrc" ]] || { echo "expected from-bashrc, got: $got"; exit 1; }
    echo __USER_ENV_OK__
  '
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

  # Use --name so agos box works outside a Git worktree.
  check_vm __BOX_V1_OK__ '
    set -eu
    agos box --name shell-env-test rm >/dev/null 2>&1 || true
    agos box --name shell-env-test run --detach -- sleep 300 </dev/null
    got=$(agos box --name shell-env-test run -- printenv AGOS_GEN </dev/null || echo UNSET)
    [[ $got == v1 ]] || { echo "running box expected v1, got: $got"; exit 1; }
    echo __BOX_V1_OK__
  ' || return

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

  # Running box keeps v1; restarted user service sees v2; new box sees v2.
  check_vm __RELOAD_OK__ '
    set -eu
    got_old=$(agos box --name shell-env-test run -- printenv AGOS_GEN </dev/null || echo UNSET)
    [[ $got_old == v1 ]] || { echo "running box should keep v1, got: $got_old"; exit 1; }
    got_svc=$(systemd-run --user --quiet --wait --collect --pipe printenv AGOS_GEN </dev/null || echo UNSET)
    [[ $got_svc == v2 ]] || { echo "user service expected v2, got: $got_svc"; exit 1; }
    got_path=$(systemd-run --user --quiet --wait --collect --pipe printenv PATH </dev/null || echo UNSET)
    [[ $got_path == "$HOME/bin-v2:"* ]] || { echo "user service PATH expected ~/bin-v2 prefix, got: $got_path"; exit 1; }
    agos box --name shell-env-test rm >/dev/null
    got_new=$(agos box --name shell-env-test run -- printenv AGOS_GEN </dev/null || echo UNSET)
    [[ $got_new == v2 ]] || { echo "new box expected v2, got: $got_new"; exit 1; }
    agos box --name shell-env-test rm >/dev/null
    echo __RELOAD_OK__
  ' || return

  # A child cannot change its parent shell. Check the next SSH session.
  undo_within 1 || return
  check_vm __UNDO_OK__ '
    set -eu
    got_sh=$(printenv AGOS_GEN || echo UNSET)
    [[ $got_sh == v1 ]] || { echo "shell after undo expected v1, got: $got_sh"; exit 1; }
    got_svc=$(systemd-run --user --quiet --wait --collect --pipe printenv AGOS_GEN </dev/null || echo UNSET)
    [[ $got_svc == v1 ]] || { echo "user service after undo expected v1, got: $got_svc"; exit 1; }
    echo __UNDO_OK__
  ' || return

  apply_shell 'namespace fleet
pub fn test_home() -> Home { empty_home() }' || return
  check_vm __EMPTY_OK__ '
    set -eu
    [[ ! -v AGOS_GEN && $PATH != *bin-v1* ]]
    systemd-run --user --quiet --wait --collect --pipe bash -c '\''[[ ! -v AGOS_GEN && $PATH != *bin-v1* ]]'\''
    echo __EMPTY_OK__
  '
}

direnv_pkgs='"direnv", "nix-direnv", "zsh", "fish"'

direnv_bash_env_and_modes() {
  apply_shell 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.shell.projects = ["~/dev"]
    h
}' "$direnv_pkgs" || return

  check_vm __MODES_OK__ '
    set -eu
    if [[ -z ${BASH_ENV:-} ]]; then echo "BASH_ENV is unset"; exit 1; fi
    if [[ ! -r $BASH_ENV ]]; then echo "BASH_ENV is not readable: $BASH_ENV"; exit 1; fi
    rm -rf ~/dev/proj ~/noenv
    mkdir -p ~/dev/proj/sub ~/noenv
    printf "echo hit >>loads\nexport FROM_ENVRC=loaded_ok\nbash -c true\n" >~/dev/proj/.envrc
    printf "#!/usr/bin/env bash\nprintf %%s \"\${FROM_ENVRC:-MISSING}\"\n" >~/dev/proj/check.sh
    chmod +x ~/dev/proj/check.sh

    got=$(cd ~/dev/proj && bash -c "printf %s \"\${FROM_ENVRC:-MISSING}\"" </dev/null)
    [[ $got == loaded_ok ]] || { echo "bash -c got: $got"; exit 1; }
    got=$(cd ~/dev/proj && bash -lc "printf %s \"\${FROM_ENVRC:-MISSING}\"" </dev/null)
    [[ $got == loaded_ok ]] || { echo "bash -lc got: $got"; exit 1; }
    got=$(cd ~/dev/proj/sub && bash -c "printf %s \"\${FROM_ENVRC:-MISSING}\"" </dev/null)
    [[ $got == loaded_ok ]] || { echo "subfolder bash -c got: $got"; exit 1; }
    got=$(cd ~/dev/proj && ./check.sh </dev/null)
    [[ $got == loaded_ok ]] || { echo "script got: $got"; exit 1; }
    [[ $(wc -l <~/dev/proj/loads) -eq 4 ]] || { echo ".envrc loaded more than once per shell"; exit 1; }
    echo __MODES_OK__
  ' || return

  # Claude Code Bash tool sees .envrc via BASH_ENV.
  in_vm 'cat >/tmp/model.py' <dev/tests/model.py
  check_vm __CLAUDE_DIRENV_OK__ '
    set -eu
    rm -f /tmp/cc-direnv-out /tmp/cc-direnv-log
    cd ~/dev/proj
    coproc MODEL { exec python3 /tmp/model.py "printf %s \"\${FROM_ENVRC:-MISSING}\" >/tmp/cc-direnv-out"; }
    read -r port <&"${MODEL[0]}"
    ANTHROPIC_BASE_URL=http://127.0.0.1:$port ANTHROPIC_API_KEY=none timeout 60 claude -p "Run it" </dev/null >/tmp/cc-direnv-log 2>&1 || true
    kill "$MODEL_PID"; wait "$MODEL_PID" || true
    if [[ ! -f /tmp/cc-direnv-out ]]; then
      echo "Claude Bash tool did not create /tmp/cc-direnv-out; claude output:"
      cat /tmp/cc-direnv-log
      exit 1
    fi
    got=$(cat /tmp/cc-direnv-out)
    [[ $got == loaded_ok ]] || { echo "Claude Bash tool got: $got"; cat /tmp/cc-direnv-log; exit 1; }
    rm -f /tmp/cc-direnv-out /tmp/cc-direnv-log /tmp/model.py
    echo __CLAUDE_DIRENV_OK__
  ' || return

  shell_speed projects
}

direnv_trusted_neighbour_and_leave() {
  check_vm __SETUP_OK__ '
    set -eu
    rm -rf ~/dev/app ~/dev/linked ~/dev/escape ~/dev-other/app ~/untrusted ~/outside-target
    mkdir -p ~/dev/app ~/dev/linked ~/dev/escape ~/dev-other/app ~/untrusted ~/outside-target
    printf "export TRUSTED=yes\n" >~/dev/app/.envrc
    printf "export NEIGHBOUR=evil\n" >~/dev-other/app/.envrc
    printf "export UNTRUSTED=evil\n" >~/untrusted/.envrc
    printf "export ESCAPED=evil\n" >~/outside-target/.envrc
    ln -s ~/outside-target/.envrc ~/dev/escape/.envrc
    ln -s ~/dev/app/.envrc ~/dev/linked/.envrc
    echo __SETUP_OK__
  ' || return

  # Non-interactive bash -c in neighbour and untrusted folders must not load and must stay quiet.
  check_vm __QUIET_OK__ '
    set -eu
    out=$(cd ~/dev-other/app && bash -c "printf %s \"\${NEIGHBOUR:-OFF}\"" </dev/null 2>~/err)
    [[ $out == OFF && ! -s err ]] || { echo "neighbour got out=$out err=$(cat err)"; exit 1; }
    out=$(cd ~/untrusted && bash -c "printf %s \"\${UNTRUSTED:-OFF}\"" </dev/null 2>~/err)
    [[ $out == OFF && ! -s err ]] || { echo "untrusted got out=$out err=$(cat err)"; exit 1; }
    rm -f err
    echo __QUIET_OK__
  ' || return

  # Symlinked .envrc inside trusted tree pointing outside must not load.
  check_vm __SYMLINK_OK__ '
    set -eu
    out=$(cd ~/dev/escape && bash -c "printf %s \"\${ESCAPED:-OFF}\"" </dev/null 2>&1)
    [[ $out == OFF ]] || { echo "escaping symlink .envrc loaded or noisy: $out"; exit 1; }
    [[ $(cd ~/dev/linked && bash -c "printenv TRUSTED" </dev/null) == yes ]]
    echo __SYMLINK_OK__
  ' || return

  # Each cd must return to the prompt before the probe. A child Bash here could load the project itself.
  # A pty has no terminal emulator to answer Fish's device queries.
  in_vm 'fish_features=no-query-term python3 -' <<'PY'
import errno, fcntl, os, pty, select, struct, termios, time

def visit(shell):
    pid, fd = pty.fork()
    if pid == 0:
        os.environ["TERM"] = "xterm-256color"
        os.execvp(shell, [shell, "-i"])
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 120, 0, 0))

    def step(folder, variable, value):
        probe = f"""python3 -c 'import os; print("VALUE", os.getenv("{variable}", "OFF"), sep="=")'"""
        os.write(fd, f"cd {folder}\n{probe}\n".encode())
        out = b""
        end = time.monotonic() + 8
        while not any(word in out for word in (b"VALUE=yes", b"VALUE=OFF", b"VALUE=evil")) and time.monotonic() < end:
            if select.select([fd], [], [], 0.1)[0]:
                try:
                    chunk = os.read(fd, 65536)
                except OSError as e:
                    if e.errno == errno.EIO:
                        break
                    raise
                if not chunk:
                    break
                out += chunk
        assert b"cannot set terminal process group" not in out, f"{shell} lacked a controlling tty: {out!r}"
        assert f"VALUE={value}".encode() in out, f"{shell} in {folder}: {out!r}"
        if folder in ("~/dev-other/app", "~/untrusted"):
            assert b"direnv allow" in out, f"{shell} did not say how to trust {folder}: {out!r}"

    try:
        step("~/dev/app", "TRUSTED", "yes")
        step("~", "TRUSTED", "OFF")
        step("~/dev/escape", "ESCAPED", "OFF")
        step("~/dev-other/app", "NEIGHBOUR", "OFF")
        step("~/untrusted", "UNTRUSTED", "OFF")
    finally:
        os.close(fd)
        os.waitpid(pid, 0)

for sh in ("bash", "zsh", "fish"):
    visit(sh)
PY
}

direnv_socket_without_shlvl() {
  # Bash skips BASH_ENV when stdin is a socket and SHLVL is unset; /etc/bashrc.local must load it.
  check_vm __SOCKET_OK__ '
    set -eu
    rm -rf ~/dev/socket-proj
    mkdir -p ~/dev/socket-proj
    printf "export FROM_SOCKET_ENVRC=socket_ok\n" >~/dev/socket-proj/.envrc
    python3 - <<"PY"
import os, socket, subprocess

cwd = os.path.expanduser("~/dev/socket-proj")
env = dict(os.environ)
env.pop("SHLVL", None)
s1, s2 = socket.socketpair()
try:
    s1.close()
    r = subprocess.run(
        ["bash", "-c", "python3 -c '\''import os,stat; print(\"SOCK=\"+str(stat.S_ISSOCK(os.fstat(0).st_mode)))'\''; printf '\''VAL=%s\\n'\'' \"${FROM_SOCKET_ENVRC:-MISSING}\"; printf '\''SHLVL=%s\\n'\'' \"${SHLVL:-UNSET}\""],
        cwd=cwd,
        env=env,
        stdin=s2,
        capture_output=True,
        text=True,
    )
finally:
    s2.close()
assert r.returncode == 0, f"bash -c with socket stdin failed ({r.returncode}): {r.stderr!r}"
assert "SOCK=True" in r.stdout, f"stdin was not a socket: {r.stdout!r}"
assert "VAL=socket_ok" in r.stdout, f"trusted .envrc did not load with socket stdin and no SHLVL: {r.stdout!r} (stderr: {r.stderr!r})"
PY
    echo __SOCKET_OK__
  '
}

direnv_use_flake() {
  # No flake inputs, so this evaluates offline with zero downloads from GitHub.
  check_vm __FLAKE_OK__ '
    set -eu
    rm -rf ~/dev/flake-proj
    mkdir -p ~/dev/flake-proj
    cat >~/dev/flake-proj/flake.nix <<'\''NIX'\''
{
  description = "offline direnv test";
  outputs = { self }: {
    devShells.x86_64-linux.default = derivation {
      name = "agos-direnv-shell";
      system = "x86_64-linux";
      builder = "${builtins.storePath (builtins.getEnv "TEST_BASH")}/bin/bash";
      outputs = [ "out" ];
      FLAKE_OK = "from-flake";
    };
  };
}
NIX
    cat >~/dev/flake-proj/.envrc <<'\''RC'\''
nix_direnv_version 3.0.0 || exit 1
bash=$(realpath /run/current-system/sw/bin/bash)
export TEST_BASH=${bash%/bin/bash}
use flake . --impure
RC
    # The first load builds the shell and reports that on stderr. The cached load must be quiet.
    out=$(cd ~/dev/flake-proj && timeout 60 bash -c "printenv FLAKE_OK" </dev/null)
    [[ $out == from-flake ]] || { echo "first use flake returned: $out"; exit 1; }
    out=$(cd ~/dev/flake-proj && timeout 120 bash -c "printf %s \"\${FLAKE_OK:-MISSING}\"" </dev/null 2>&1) || {
      echo "use flake command failed: $out"
      exit 1
    }
    [[ $out == from-flake ]] || { echo "use flake expected from-flake, got: $out"; exit 1; }
    [[ -x ~/dev/flake-proj/.direnv/bin/nix-direnv-reload ]] || { echo "nix-direnv did not prepare the project"; exit 1; }
    echo __FLAKE_OK__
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
        StartLines { shell: .Bash, text: "eval \"$$(starship init bash)\"" },
        StartLines { shell: .Zsh, text: "eval \"$$(starship init zsh)\"" },
        StartLines { shell: .Fish, text: "starship init fish | source" },
    ]
    h
}' '"zsh", "fish", "starship"' || return

  in_vm 'TERM=xterm-256color fish_features=no-query-term python3 - <<"PY"
import errno, fcntl, os, pty, select, struct, termios, time

for sh in ("bash", "zsh", "fish"):
    pid, fd = pty.fork()
    if pid == 0:
        os.execvp(sh, [sh, "-i"])
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 120, 0, 0))
    out = b""
    deadline = time.time() + 5
    while time.time() < deadline:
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
            out += chunk
            if b"AGOS_STARSHIP>" in out:
                break
    os.write(fd, b"exit\n")
    os.close(fd)
    os.waitpid(pid, 0)
    text = out.decode("utf-8", errors="replace")
    assert "cannot set terminal process group" not in text, f"{sh} lacked controlling tty: {text!r}"
    assert "AGOS_STARSHIP>" in text, f"{sh} did not render starship prompt: {text!r}"
PY' </dev/null
}

shell_after_restart() {
  local before example
  # shellcheck disable=SC2034 # up and timed use this clock. Keep the suite's start time.
  local lap=${EPOCHREALTIME/./}
  example=$(sed -n '/^### Shell$/,/^```$/p' docs/src/content/docs/reference/config-schema.md |
    sed '1,/^```blood$/d; $d') || return
  apply_shell "$example
pub fn test_home() -> Home { shell_home() }" "$direnv_pkgs" || return
  before=$(system)
  in_vm '[[ -f ~/.bashrc && ! -s ~/.bashrc ]] && rm ~/.bashrc &&
    mkdir -p ~/dev/restart && echo "export PROJECT=restored" >~/dev/restart/.envrc && sync -f ~/dev/restart' || return
  timed "prepare to restart"
  halt
  up "$(<"$state/vm")" && [[ $(system) == "$before" ]] &&
    check_vm __RESTORED__ '
      set -eu
      [[ -f ~/.bashrc && ! -s ~/.bashrc && $WORK == "$HOME/dev" && $PATH == "$HOME/bin:"* ]]
      [[ $(bash -ic "cdw && shopt -q histappend && pwd" </dev/null 2>/dev/null) == "$WORK" ]]
      [[ $(work-root) == "$WORK" ]]
      [[ $(systemd-run --user --quiet --wait --collect --pipe printenv WORK) == "$WORK" ]]
      [[ $(cd ~/dev/restart && bash -c "printenv PROJECT" </dev/null) == restored ]]
      echo __RESTORED__
    '
}

tests() {
  expect H4 "aliases, commands and start lines work in Bash, Zsh and Fish" aliases_commands_and_start_roundtrip
  expect H4 "a configured service can run a profile command" command_in_service
  expect H4 "exit 3 in start lines does not lock out SSH or agos undo" start_exit_does_not_lock_out_ssh
  expect H4 "broken start line syntax for Bash, Zsh and Fish is refused before switch" broken_start_line_refused
  expect H4 "Claude Code Bash tool sees aliases with no pre-existing ~/.bashrc and user ~/.bashrc wins" claude_bash_tool_sees_aliases
  expect H4 "changed shell text is live in the next shell and undo takes it away" changed_shell_live_and_undo
  expect H4 "empty profile shell startup adds at most 1 ms" empty_profile_shell_speed
  expect H5 "env and PATH arrive byte for byte in order in Bash, Zsh, Fish, SSH, user services and new boxes" env_and_path_roundtrip
  expect H5 "env reload updates restarted services and new boxes while running boxes keep old values" env_reload_undo_and_running_box
  expect H9 "BASH_ENV loads .envrc for bash -c, -lc, scripts and Claude Code with at most 1 ms overhead" direnv_bash_env_and_modes
  expect H9 "bash -c with socket stdin and no SHLVL loads a trusted .envrc" direnv_socket_without_shlvl
  expect H9 "trusted project loads and unloads while neighbour, untrusted and escaping .envrc stay blocked" direnv_trusted_neighbour_and_leave
  expect H9 "use flake loads a project devShell with nix-direnv" direnv_use_flake
  expect H6 "starship with profile settings draws the prompt in Bash, Zsh and Fish" starship_prompt_all_shells
  expect - "after a restart aliases, the user service environment and trusted projects return" shell_after_restart
  timed "shell profiles"
}
