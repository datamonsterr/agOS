# shellcheck shell=bash disable=SC2154
# Real direnv projects and the shell example across a restart. dev/vm runs this.
# shellcheck source=dev/tests/shell.bash
. dev/tests/shell.bash

direnv_pkgs='"direnv", "nix-direnv", "zsh", "fish"'

direnv_bash_env_and_modes() {
  apply_shell 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.shell.projects = ["~/dev"]
    h.shell.env = [EnvVar { name: "STAGE", value: "profile" }]
    h.shell.path = ["~/bin"]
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

  shell_speed projects
}

direnv_claude() {
  in_vm 'cat >/tmp/model.py' <dev/tests/model.py || return
  check_vm __CLAUDE_DIRENV_OK__ '
    set -eu
    mkdir -p ~/dev/{proj,second}/tools
    echo "PATH_add tools" >>~/dev/proj/.envrc
    printf "export FROM_ENVRC=second\nPATH_add tools\n" >~/dev/second/.envrc
    for project in proj second; do
      printf "#!/bin/sh\necho %s\n" "$project" >~/dev/$project/tools/project-tool
      chmod +x ~/dev/$project/tools/project-tool
    done
    cd ~/dev/proj
    probe="echo \${FROM_ENVRC:-MISSING} \$(project-tool) >>/tmp/cc-direnv-out"
    coproc MODEL { exec python3 /tmp/model.py "$probe && cd ../second" "$probe"; }
    read -r port <&"${MODEL[0]}"
    export ANTHROPIC_BASE_URL=http://127.0.0.1:$port ANTHROPIC_API_KEY=none
    trap '\''kill "$MODEL_PID"; wait "$MODEL_PID" || true'\'' EXIT
    failed=0
    for start in plain loaded; do
      if [[ $start == loaded ]]; then . "$BASH_ENV"; fi
      : >/tmp/cc-direnv-out
      timeout 60 claude --add-dir ~/dev/second -p "Run it" </dev/null >/tmp/cc-direnv-log 2>&1 || cat /tmp/cc-direnv-log
      got=$(</tmp/cc-direnv-out)
      if [[ $got != $'\''loaded_ok proj\nsecond second'\'' ]]; then
        echo "Claude Bash tool ($start) expected each project variable and tool, got: $got"
        failed=1
      fi
    done
    rm -f /tmp/cc-direnv-out /tmp/cc-direnv-log /tmp/model.py
    ((failed == 0))
    echo __CLAUDE_DIRENV_OK__
  '
}

direnv_child_shells() {
  check_vm __CHILD_OK__ '
    set -eu
    [[ $STAGE == profile && $PATH == "$HOME/bin:"* ]]
    mkdir -p ~/dev/child/tools
    cd ~/dev/child
    printf "export STAGE=project\nPATH_add tools\n" >.envrc
    . "$BASH_ENV"
    [[ $STAGE == project && $PATH == "$PWD/tools:$HOME/bin:"* ]]
    failed=0
    # After a switch the parent agent still has the old profile stamp.
    for stamp in "$__AGOS_ENV" old; do
      export __AGOS_ENV=$stamp
      for cmd in "bash -c" "bash -lc" "bash -ic" "zsh -c" "fish -c"; do
        read -r sh mode <<<"$cmd"
        got=$("$sh" "$mode" "printenv STAGE PATH" </dev/null)
        if [[ $got != "project"$'\''\n'\''"$PWD/tools:$HOME/bin:"* ]]; then
          echo "$cmd lost the project environment with stamp $stamp: $got"
          failed=1
        fi
      done
    done
    ((failed == 0))
    echo __CHILD_OK__
  '
}

direnv_background() {
  check_vm __BACKGROUND_OK__ '
    set -eu
    mkdir -p ~/dev/background
    cd ~/dev/background
    printf "sleep 15 &\necho \$! >pid\nexport STARTED=yes\n" >.envrc
    trap '\''[[ ! -s pid ]] || kill "$(<pid)" 2>/dev/null || true'\'' EXIT
    timeout 3 bash -c "printenv STARTED" </dev/null >result 2>err || {
      echo "bash -c failed or waited for the background process"
      cat err
      exit 1
    }
    [[ $(<result) == yes ]] && kill -0 "$(<pid)" || exit 1
    kill "$(<pid)"
    : >pid

    # Claude Code waits for EOF on both outputs. A foreground diagnostic must still arrive.
    echo "echo project-warning >&2" >>.envrc
    set -o pipefail
    bash -c "printenv STARTED" </dev/null 2>&1 | timeout 3 cat >captured || {
      echo "the output pipe stayed open after bash -c finished"
      cat captured
      exit 1
    }
    grep -Fxq yes captured && grep -Fxq project-warning captured && kill -0 "$(<pid)" || {
      cat captured
      exit 1
    }
    echo __BACKGROUND_OK__
  '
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
  expect H9 "BASH_ENV loads .envrc for bash -c, -lc and scripts with at most 1 ms overhead" direnv_bash_env_and_modes
  expect H9 "Claude Code uses each project’s variables and tools after changing directories" direnv_claude
  expect H9 "child Bash, Zsh and Fish keep project overrides even with an old profile stamp" direnv_child_shells
  expect H9 "bash -c and its output pipe finish while a program started by .envrc still runs" direnv_background
  expect H9 "bash -c with socket stdin and no SHLVL loads a trusted .envrc" direnv_socket_without_shlvl
  expect H9 "trusted project loads and unloads while neighbour, untrusted and escaping .envrc stay blocked" direnv_trusted_neighbour_and_leave
  expect H9 "use flake loads a project devShell with nix-direnv" direnv_use_flake
  expect - "after a restart aliases, the user service environment and trusted projects return" shell_after_restart
  timed "project environments"
}
