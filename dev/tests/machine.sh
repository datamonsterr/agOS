# shellcheck shell=bash disable=SC2034,SC2154
# A new machine: it starts, it is made for agents, and a bad change goes back. dev/vm runs this.
builds=(dev-good dev-lockout)

activate() { in_vm sudo systemd-run --quiet --wait --collect --pipe agos-activate "$1"; }
base_is_small() {
  in_vm 'base=$(readlink /run/current-system/base)
    size=$(($(nix path-info -S "$base" | awk "{ print \$2 }") / 1000000)); echo "$size MB. The biggest parts, in MB:"
    nix path-info -rs "$base" | awk "{ printf \"%5d %s\n\", \$2 / 1000000, substr(\$1, 45) }" | sort -rn | sed 15q
    ((size > 500 && size <= 1800))'
}
good_system_stays() { activate "${built[0]}" && in_vm test -e /etc/agos/good; }
undo_works() { undo_within 5 && ! in_vm test -e /etc/agos/good; }
lockout_goes_back() {
  # The caller goes away in the middle, as it does when the new system cuts its connection.
  timeout 1 "$0" ssh sudo agos-activate "${built[1]}" || true
  local start=$SECONDS
  sleep 2
  while ((SECONDS - start < 90)); do
    # The lock is free when agos-activate has finished.
    if ssh_wait=2 in_vm 'sudo flock /run/agos-activate.lock readlink /run/current-system; tail -n 3 /run/agos-activate.log' >"$state/now" 2>/dev/null; then break; fi
    sleep 0.5
  done
  cat "$state/now"
  [[ $(head -n 1 "$state/now") == "$base" ]] && in_vm "sudo grep -q FAIL /run/agos-activate.log"
}
many_checks_in_a_row() { in_vm 'agos-check --all && for i in 1 2 3 4 5; do agos-check || exit; done'; }

every_tool_is_checked() {
  # agos-check starts what is in this list.
  [[ $(in_vm cat /run/current-system/agos/tools | wc -l) == $(jq '.[0].packages | length' generated/fleet.json) ]]
}
login_while_memory_is_full() {
  local i status=0 before after
  dead() { in_vm 'grep "^oom_kill " /sys/fs/cgroup/user.slice/memory.events | cut -d" " -f2'; }
  before=$(dead)
  # When the kernel ends one, the next one starts.
  in_vm 'sudo systemd-run --quiet --collect --unit=agos-hungry --slice=user.slice -p OOMPolicy=continue bash -c "while :; do $(type -P tail) /dev/zero; done"'
  for ((i = 1; i <= 100; i++)); do
    timeout 5 "$0" ssh true || { echo "login $i did not work"; status=1; }
    after=$(dead)
    ((after < before + 2)) || break
  done
  echo "$i logins, while the kernel ended $((after - before)) programs"
  in_vm 'systemctl is-active agos-hungry; r=$?; sudo systemctl stop agos-hungry; exit $r' || status=1
  ((after >= before + 2 && status == 0))
}
agents_never_ask() {
  # A new user without settings, and a model that wants to run a command. Each agent must run it at once.
  in_vm 'cat >/tmp/model.py' <dev/tests/model.py
  in_vm 'set -e; export HOME=$(mktemp -d); cd "$HOME"
    for agent in claude codex; do
      coproc MODEL { exec python3 /tmp/model.py "sudo tee /root/$agent </etc/hostname"; }
      read -r port <&"${MODEL[0]}"
      if [[ $agent == claude ]]; then
        ANTHROPIC_BASE_URL=http://127.0.0.1:$port ANTHROPIC_API_KEY=none timeout 60 claude -p "Run it" || true
      else
        KEY=none timeout 60 codex exec --skip-git-repo-check -c model_provider=test \
          -c "model_providers.test={name=\"test\", base_url=\"http://127.0.0.1:$port/v1\", env_key=\"KEY\"}" "Run it" </dev/null || true
      fi
      kill "$MODEL_PID"; wait "$MODEL_PID" || true
    done
    sudo rm /root/claude; sudo rm /root/codex'
}
package_is_found() {
  # A word with more results than one screen has, and one with none.
  in_vm 'agos search rg >found 2>more; cat found more; ! agos search no-such-package 2>/dev/null &&
    [[ $(head -n 1 found) =~ ^ripgrep\ +rg$ && $(wc -l <found) == 20 ]] && grep "and [0-9]* more" more && rm found more'
}
bin_bash_works() {
  in_vm 'set -e; f=$(mktemp); trap "rm -f \"$f\"" EXIT
    printf "#!/bin/bash\necho bash-ok\n" >"$f"
    chmod +x "$f"
    [[ $("$f") == bash-ok ]]'
}
nix_ld_libs_resolve() {
  in_vm 'set -e
    [[ -x $NIX_LD ]]
    [[ :$NIX_LD_LIBRARY_PATH: == *:/run/current-system/agos/more-libs:* ]]
    [[ :$NIX_LD_LIBRARY_PATH: == *:/run/current-system/agos/desktop-libs:* ]]
    [[ :$NIX_LD_LIBRARY_PATH: == *:/run/current-system/sw/share/nix-ld/lib:* ]]
    [[ :$NIX_LD_LIBRARY_PATH: == *:/run/opengl-driver/lib:* ]]
    [[ $NIX_LD_LIBRARY_PATH != */nix/store/* ]]
    python3 - <<'\''PY'\''
import os
base_dir = "/run/current-system/sw/share/nix-ld/lib"
core = [
    "libstdc++.so.6", "libz.so.1", "libssl.so.3", "libexpat.so.1",
    "libsqlite3.so.0", "libxml2.so.16", "libglib-2.0.so.0", "libudev.so.1",
    "libtinfo.so.6", "libncursesw.so.6",
]
missing_core = [lib for lib in core if not os.path.exists(os.path.join(base_dir, lib))]
assert not missing_core, f"missing from {base_dir} alone: {missing_core}"
paths = [p for p in os.environ.get("NIX_LD_LIBRARY_PATH", "").split(":") if p]
desktop = [
    "libnss3.so", "libnspr4.so", "libgbm.so.1", "libEGL.so.1",
    "libGL.so.1", "libasound.so.2", "libcups.so.2",
    "libxkbcommon.so.0", "libX11.so.6",
]
missing_desktop = [lib for lib in desktop if not any(os.path.exists(os.path.join(p, lib)) for p in paths)]
assert not missing_desktop, f"missing from NIX_LD_LIBRARY_PATH: {missing_desktop}"
PY'
}
foreign_native_libs_load() {
  # Patch a tiny C binary to a foreign ELF binary using /lib64/ld-linux-x86-64.so.2
  # (nix-ld) so dlopen resolves these wheel/desktop libs through NIX_LD_LIBRARY_PATH.
  in_vm 'set -e; d=$(mktemp -d); trap "rm -rf \"$d\"" EXIT
    cat >"$d/probe.c" <<'\''C'\''
#include <dlfcn.h>
#include <stdio.h>
int main(void) {
  const char *libs[] = {
    "libsqlite3.so.0", "libexpat.so.1", "libglib-2.0.so.0",
    "libtinfo.so.6", "libncursesw.so.6", "libnss3.so", "libX11.so.6"
  };
  for (int i = 0; i < 7; i++) {
    if (!dlopen(libs[i], RTLD_NOW)) {
      fprintf(stderr, "dlopen %s: %s\n", libs[i], dlerror());
      return 1;
    }
  }
  puts("native-libs-ok");
  return 0;
}
C
    gcc -Wl,--disable-new-dtags "$d/probe.c" -ldl -o "$d/probe"
    python3 - "$d/probe" <<'\''PY'\''
import struct, sys
path = sys.argv[1]
data = bytearray(open(path, "rb").read())
e_phoff, = struct.unpack_from("<Q", data, 32)
e_phentsize, e_phnum = struct.unpack_from("<HH", data, 54)
new_interp = b"/lib64/ld-linux-x86-64.so.2\x00"
patched = False
for i in range(e_phnum):
    off = e_phoff + i * e_phentsize
    p_type, p_flags, p_offset, p_vaddr, p_paddr, p_filesz, p_memsz, p_align = struct.unpack_from("<IIQQQQQQ", data, off)
    if p_type == 3:  # PT_INTERP
        assert len(new_interp) <= p_filesz, f"PT_INTERP too small: {p_filesz}"
        data[p_offset:p_offset + p_filesz] = new_interp.ljust(p_filesz, b"\x00")
        patched = True
assert patched, "no PT_INTERP"
open(path, "wb").write(data)
PY
    LD_LIBRARY_PATH= "$d/probe" | grep -qx native-libs-ok'
}
uv_uses_managed_python() {
  in_vm 'set -e
    for mode in "" "-lc"; do
      if [[ -z $mode ]]; then pref=$(printenv UV_PYTHON_PREFERENCE)
      else pref=$(bash -lc "printenv UV_PYTHON_PREFERENCE")
      fi
      [[ $pref == only-managed ]]
    done
    # Offline-safe: with only-managed set, uv must not pick nixpkgs python3.
    if found=$(uv python find --no-python-downloads 2>/dev/null); then
      [[ $found != /nix/store/* ]]
    fi'
}
playwright_cache_writable() {
  in_vm 'set -e
    for mode in "" "-lc"; do
      if [[ -z $mode ]]; then p=$(printenv PLAYWRIGHT_BROWSERS_PATH)
      else p=$(bash -lc "printenv PLAYWRIGHT_BROWSERS_PATH")
      fi
      [[ -n $p && $p != /nix/store* && $p == "$HOME/.cache/ms-playwright" ]]
    done
    p=$(printenv PLAYWRIGHT_BROWSERS_PATH)
    mkdir -p "$p"
    probe=$(mktemp "$p/.probe.XXXXXX")
    rm -f "$probe"'
}

# The VM lets the server go on by itself, also when this test ends before.
stuck_vm_says_why() {
  local said
  said=$(stuck)
  [[ -z $said ]] || { echo "the VM answers, and this says: $said"; return 1; }
  in_vm 'sudo bash -ec "pid=\$(systemctl show -P MainPID sshd); ((pid > 1))
    setsid bash -c \"sleep 25; kill -CONT \$pid\" </dev/null >/dev/null 2>&1 &
    kill -STOP \$pid"' || return
  said=$(stuck)
  echo "$said"
  for _ in {1..60}; do if in_vm true 2>/dev/null; then break; else sleep 0.5; fi; done
  in_vm true || { echo "the server did not go on"; return 1; }
  grep -E '^ +\.?sshd[^,]*, state T: do_signal_stop' <<<"$said"
}

tests() {
  within S1.1 45 "boot and check a new VM"
  in_vm agos-check --all || failed=1
  timed "check"
  base=$(in_vm readlink /run/current-system)
  know "${built[@]}"
  expect - "a VM that does not answer says what it waits for" stuck_vm_says_why
  expect - "agos-check passes many times in a row" many_checks_in_a_row
  expect S4.2 "agos-check starts every tool of the config" every_tool_is_checked
  expect S4.4 "a login works while a program eats all memory" login_while_memory_is_full
  expect S4.8 "Claude Code and Codex run a command without a question" agents_never_ask
  expect - "#!/bin/bash scripts execute directly on the host" bin_bash_works
  expect - "NIX_LD_LIBRARY_PATH resolves core, wheel, and desktop libraries" nix_ld_libs_resolve
  expect - "foreign binary loads native libraries via nix-ld" foreign_native_libs_load
  expect - "uv uses managed standalone Python instead of nixpkgs python3" uv_uses_managed_python
  expect - "PLAYWRIGHT_BROWSERS_PATH points to writable user cache" playwright_cache_writable
  expect S2.6 "the base system takes 1.8 GB or less" base_is_small
  expect - "agos search finds a package by its program" package_is_found
  # Parts of criteria that are not complete yet. dev/goals counts only an ID.
  expect - "a good system stays (S5.1)" good_system_stays
  expect S3.3 "undo of a new base system takes 5 s or less" undo_works
  expect - "a system that locks you out goes back, also when nobody listens (S5.1)" lockout_goes_back
  timed "activate and undo"
  if edit_to_live; then within S1.2 3 "edit to live"; else echo "FAIL S1.2  edit to live"; failed=1; fi
}
