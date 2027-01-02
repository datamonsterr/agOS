# shellcheck shell=bash disable=SC2034,SC2154
# U39: find the package that has a missing command, library or header.
# shellcheck source=dev/tests/shell.bash
. dev/tests/shell.bash

builds=()
ff_pkgs='"direnv", "nix-direnv", "zsh", "fish"'

base_file_index_size() {
  in_vm 'set -eu
    base=$(readlink /run/current-system/base || readlink /run/current-system)
    if [[ ! -e $base/agos/files ]]; then
      echo "missing $base/agos/files (file index not in base system)"
      exit 1
    fi
    target=$(realpath "$base/agos/files")
    if [[ ! -s $target ]]; then
      echo "$base/agos/files is empty"
      exit 1
    fi
    raw=$(stat -c %s "$target")
    zst=$(zstd -q -c "$target" | wc -c)
    size=$(($(nix path-info -S "$base" | awk "{ print \$2 }") / 1000000))
    echo "--    agos/files: $raw B ($((raw / 1000)) KB), zstd: $zst B ($((zst / 1000)) KB)"
    echo "--    base: $size MB"
    ((size > 500 && size <= 1800))' </dev/null
}

ff_teardown() {
  in_vm 'set -eu
    if [[ -s /tmp/agos-ff/route && -z $(ip route show default) ]]; then
      sudo ip route add $(</tmp/agos-ff/route)
    fi
    base=$(readlink /run/current-system/base || readlink /run/current-system)
    for at in packages files; do
      if [[ -e $base/agos/$at ]]; then
        target=$(realpath "$base/agos/$at")
        if findmnt --mountpoint "$target" >/dev/null 2>&1; then
          sudo umount "$target"
        fi
      fi
    done
    rm -rf /tmp/agos-ff' </dev/null || true
}

find_files_and_shell_handlers() {
  # Install zsh, fish, and enable projects so BASH_ENV=/etc/agos/bash-env is active.
  apply_shell 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.shell.projects = ["~/dev"]
    h
}' "$ff_pkgs" || return

  # Fail cleanly right away when the base lacks the file index.
  in_vm 'set -eu
    base=$(readlink /run/current-system/base || readlink /run/current-system)
    if [[ ! -e $base/agos/files ]]; then
      echo "missing $base/agos/files (file index not in base system)"
      exit 1
    fi' </dev/null || return

  local status=0
  find_files_body || status=1
  ff_teardown
  return "$status"
}

find_files_body() {
  # Build a small real-format packages + files index, bind-mount both, and drop the default route.
  in_vm 'set -eu
    for cmd in mtr psql agos-no-such-cmd-9371; do
      if command -v "$cmd" >/dev/null 2>&1; then
        echo "fixture command $cmd is already installed"
        exit 1
      fi
    done
    mkdir -p /tmp/agos-ff
    cat <<'\''PKGS'\'' | LC_ALL=C sort -t $'\''\t'\'' -k1,1 >/tmp/agos-ff/packages
aa	/nix/store/00000000000000000000000000000001-aa	
mtr	/nix/store/00000000000000000000000000000002-mtr	mtr
openssl	/nix/store/00000000000000000000000000000003-openssl	openssl
openssl-legacy	/nix/store/00000000000000000000000000000004-openssl-legacy	
postgresql	/nix/store/00000000000000000000000000000005-postgresql	psql
psql	/nix/store/00000000000000000000000000000006-psql	
psql-alt	/nix/store/00000000000000000000000000000007-psql-alt	psql-alt
zzz-psql	/nix/store/00000000000000000000000000000008-zzz-psql	
PKGS
    cat <<'\''FILES'\'' | LC_ALL=C sort -u >/tmp/agos-ff/files
bin/mtr	mtr
bin/psql	aa
bin/psql	postgresql
bin/psql	psql
bin/psql	psql-alt
bin/psql	zzz-psql
bin/xmtr	zzz-psql
include/myopenssl/ssl.h	zzz-psql
include/openssl/ssl.h	openssl
include/openssl/ssl.h.bak	zzz-psql
lib/libssl.so.3	openssl
lib/libssl.so.3	openssl-legacy
lib/libssl.so.30	zzz-psql
lib/libsslXsoX3	zzz-psql
lib/xlibssl.so.3	zzz-psql
FILES
    base=$(readlink /run/current-system/base || readlink /run/current-system)
    sudo mount --bind /tmp/agos-ff/packages "$(realpath "$base/agos/packages")"
    sudo mount --bind /tmp/agos-ff/files "$(realpath "$base/agos/files")"
    ip route show default >/tmp/agos-ff/route
    sudo ip route del default
    if ip route get 1.1.1.1 >/dev/null 2>&1; then
      echo "default route was not removed"
      exit 1
    fi' </dev/null || return

  # Part A: agos search --file (offline, <= 1 s) and Part B: shell unknown-command handlers.
  in_vm 'python3 - <<"PY"
import os, socket, stat, subprocess, time

def timed(argv, env=None, stdin=subprocess.DEVNULL):
    t0 = time.perf_counter_ns()
    r = subprocess.run(argv, env=env, stdin=stdin, capture_output=True, text=True)
    ms = (time.perf_counter_ns() - t0) / 1e6
    return r, ms

# Part A: agos search --file
cases = [
    ("libssl.so.3", ["nix-shell -p openssl", "nix-shell -p openssl-legacy"]),
    ("openssl/ssl.h", ["nix-shell -p openssl"]),
    ("mtr", ["packages: [\"mtr\"]"]),
    ("psql", ["packages: [\"postgresql\"]", "packages: [\"psql\"]", "packages: [\"aa\"]"]),
]
for query, want in cases:
    r, ms = timed(["agos", "search", "--file", query])
    print(f"--    search --file {query}: {ms:.1f} ms")
    assert r.returncode == 0, f"agos search --file {query} exited {r.returncode}: out={r.stdout!r} err={r.stderr!r}"
    got = r.stdout.splitlines()
    assert got == want, f"agos search --file {query}: got {got!r}, want {want!r}"
    assert ms <= 1000.0, f"agos search --file {query} took {ms:.1f} ms (> 1000 ms)"

r, ms = timed(["agos", "search", "--file", "no-such-file-9371"])
print(f"--    search --file missing: {ms:.1f} ms")
assert r.returncode != 0, f"missing file returned 0: out={r.stdout!r} err={r.stderr!r}"
assert r.stdout == "", f"missing file wrote stdout: {r.stdout!r}"
assert r.stderr.strip() != "", "missing file wrote empty stderr"

# Part B: unknown command handlers
base_env = dict(os.environ)
assert base_env.get("BASH_ENV") == "/etc/agos/bash-env", f"unexpected BASH_ENV={base_env.get('\''BASH_ENV'\'')!r}"

no_bash_env = dict(base_env)
no_bash_env.pop("BASH_ENV", None)

bare_bash_env = dict(base_env)
bare_bash_env["BASH_ENV"] = "/etc/agos/bash-env"
bare_bash_env.pop("DIRENV_DIR", None)
bare_bash_env.pop("DIRENV_WATCHES", None)

want_mtr_line = "mtr: command not found; add packages: [\"mtr\"]"

def check_found(label, argv, env=None, allow_extra_shell_lines=False, socket_stdin=False):
    if socket_stdin:
        s1, s2 = socket.socketpair()
        try:
            s1.close()
            assert stat.S_ISSOCK(os.fstat(s2.fileno()).st_mode), "stdin is not a socket"
            r, ms = timed(argv, env=env, stdin=s2)
        finally:
            s2.close()
    else:
        r, ms = timed(argv, env=env)
    print(f"--    unknown cmd ({label}): {ms:.1f} ms")
    assert r.returncode == 127, f"{label}: exited {r.returncode} instead of 127 (out={r.stdout!r} err={r.stderr!r})"
    assert r.stdout == "", f"{label}: expected empty stdout, got {r.stdout!r}"
    lines = r.stderr.splitlines()
    if allow_extra_shell_lines:
        ours = [ln for ln in lines if "packages: [\"mtr\"]" in ln]
        assert ours == [want_mtr_line], f"{label}: expected single line {want_mtr_line!r}, got {lines!r}"
    else:
        assert lines == [want_mtr_line], f"{label}: expected [{want_mtr_line!r}], got {lines!r}"
    assert ms <= 1000.0, f"{label}: took {ms:.1f} ms (> 1000 ms)"

def check_missing(label, argv, env=None, socket_stdin=False):
    if socket_stdin:
        s1, s2 = socket.socketpair()
        try:
            s1.close()
            r, ms = timed(argv, env=env, stdin=s2)
        finally:
            s2.close()
    else:
        r, ms = timed(argv, env=env)
    print(f"--    unknown cmd missing ({label}): {ms:.1f} ms")
    assert r.returncode == 127, f"{label} missing: exited {r.returncode} instead of 127 (out={r.stdout!r} err={r.stderr!r})"
    assert r.stdout == "", f"{label} missing: expected empty stdout, got {r.stdout!r}"
    assert "packages:" not in r.stderr and "nix-shell" not in r.stderr, f"{label} missing: printed suggestion: {r.stderr!r}"
    assert r.stderr.strip() != "", f"{label} missing: empty stderr"
    assert ms <= 1000.0, f"{label} missing: took {ms:.1f} ms (> 1000 ms)"

check_found("bash -c", ["bash", "-c", "mtr"], env=bare_bash_env)
check_found("bash -lc", ["bash", "-lc", "mtr"], env=no_bash_env)
check_found("zsh -c", ["zsh", "-c", "mtr"], env=base_env)
check_found("fish -c", ["fish", "-c", "mtr"], env=base_env, allow_extra_shell_lines=True)

sock_env = dict(base_env)
sock_env.pop("SHLVL", None)
check_found("bash -c socket no SHLVL", ["bash", "-c", "mtr"], env=sock_env, socket_stdin=True)

check_missing("bash -c", ["bash", "-c", "agos-no-such-cmd-9371"], env=bare_bash_env)
check_missing("bash -lc", ["bash", "-lc", "agos-no-such-cmd-9371"], env=no_bash_env)
check_missing("zsh -c", ["zsh", "-c", "agos-no-such-cmd-9371"], env=base_env)
check_missing("fish -c", ["fish", "-c", "agos-no-such-cmd-9371"], env=base_env)
check_missing("bash -c socket no SHLVL", ["bash", "-c", "agos-no-such-cmd-9371"], env=sock_env, socket_stdin=True)

# Confirm nothing was downloaded or installed into PATH.
for cmd in ("mtr", "psql"):
    r = subprocess.run(["bash", "-c", f"command -v {cmd}"], capture_output=True, text=True, stdin=subprocess.DEVNULL)
    assert r.returncode != 0, f"{cmd} appeared in PATH: {r.stdout!r}"
PY' </dev/null || return

  # SSH remote command mode (from host).
  local rc=0 s0 ms err
  s0=${EPOCHREALTIME/./}
  in_vm 'mtr' >"$state/ssh.out" 2>"$state/ssh.err" </dev/null || rc=$?
  ms=$(((${EPOCHREALTIME/./} - s0) / 1000))
  echo "--    unknown cmd (ssh): $ms ms"
  [[ $rc == 127 ]] || { echo "ssh mtr exited $rc instead of 127"; cat "$state/ssh.out" "$state/ssh.err"; return 1; }
  [[ ! -s $state/ssh.out ]] || { echo "ssh mtr wrote stdout:"; cat "$state/ssh.out"; return 1; }
  err=$(<"$state/ssh.err")
  [[ $err == 'mtr: command not found; add packages: ["mtr"]' ]] || { echo "ssh mtr stderr: $err"; return 1; }

  rc=0
  s0=${EPOCHREALTIME/./}
  in_vm 'agos-no-such-cmd-9371' >"$state/ssh.out" 2>"$state/ssh.err" </dev/null || rc=$?
  ms=$(((${EPOCHREALTIME/./} - s0) / 1000))
  echo "--    unknown cmd missing (ssh): $ms ms"
  [[ $rc == 127 ]] || { echo "ssh missing exited $rc instead of 127"; cat "$state/ssh.out" "$state/ssh.err"; return 1; }
  [[ ! -s $state/ssh.out ]] || { echo "ssh missing wrote stdout:"; cat "$state/ssh.out"; return 1; }
  if grep -Eq 'packages:|nix-shell' "$state/ssh.err"; then
    echo "ssh missing printed a suggestion:"; cat "$state/ssh.err"; return 1
  fi
  [[ -s $state/ssh.err ]] || { echo "ssh missing wrote empty stderr"; return 1; }
}

tests() {
  expect S2.6 "the file index is in the base and the base stays 1.8 GB or less" base_file_index_size
  expect U39 "agos search --file and unknown command handlers find commands, libraries and headers offline in 1 s" find_files_and_shell_handlers
  timed "find files"
}
