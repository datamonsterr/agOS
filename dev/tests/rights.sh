# shellcheck shell=bash disable=SC2034,SC2154
# More rights for one program (U26): capabilities and setuid root via the base's static wrapper,
# env sanitization, child inheritance, symlink/hardlink/argv0 defenses, single writer with
# suid-sgid-wrappers.service, cuts and sudo during swap, refusals, base update, undo, and reboot.
builds=(dev-next dev-tcpdump dev-rights-probe)

try=$state/try
next_base=''
tcpdump_pkg=''
probe_pkg=''
bad_dir=/var/tmp/agos-rights-bad

system() { in_vm readlink /run/current-system </dev/null; }
all_passed() { ((failed == 0)); }

remote_bash() { # [ARGS...] ; script on stdin runs from a temp file so no command can eat it
  local qargs='' arg
  for arg in "$@"; do printf -v qargs '%s %q' "$qargs" "$arg"; done
  in_vm "f=\$(mktemp /tmp/agos-rights-test.XXXXXX); cat >\"\$f\"; r=0; bash -euo pipefail \"\$f\"$qargs </dev/null || r=\$?; rm -f \"\$f\"; exit \"\$r\""
}

write_rights_config() { # PACKAGES_BLOOD PARTS_BLOOD
  local pkgs=$1 parts=$2
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  PKGS=$pkgs PARTS=$parts awk '
    !dp && /packages: / { sub(/packages: .*/, "packages: "); print $0 ENVIRON["PKGS"]; dp=1; next }
    !do_ && /open_ports: / { print $0 ", parts: [" ENVIRON["PARTS"] "]"; do_=1; next }
    { print }
  ' "$try/config/machines.blood" >"$try/config/machines.blood.new"
  mv "$try/config/machines.blood.new" "$try/config/machines.blood"
}

apply_rights() { # PACKAGES_BLOOD PARTS_BLOOD [BASE_SYSTEM]
  local pkgs=$1 parts=$2 base_arg=${3:-}
  write_rights_config "$pkgs" "$parts" || return
  if [[ -n $base_arg ]]; then
    apply "$try" --base "$base_arg"
  else
    apply "$try"
  fi
}

refuse_rights() { # LABEL PARTS_BLOOD PATTERN [FORBIDDEN_PATTERN]
  local label=$1 parts=$2 pattern=$3 forbidden=${4:-}
  local before after rc=0
  before=$(in_vm 'readlink /run/current-system && cat /run/agos-live && realpath /nix/var/nix/profiles/system && sudo -n id -u' </dev/null) || return
  apply_rights '["hello", "git"]' "$parts" >"$state/rights-refused" 2>&1 || rc=$?
  if ((rc == 0)); then
    echo "$label was accepted instead of refused" >&2
    return 1
  fi
  if grep -q 'so this machine is back on' "$state/rights-refused"; then
    cat "$state/rights-refused" >&2
    echo "$label switched and rolled back instead of refusing before the switch" >&2
    return 1
  fi
  if ! grep -Eqi "$pattern" "$state/rights-refused"; then
    cat "$state/rights-refused" >&2
    echo "$label did not match expected pattern: $pattern" >&2
    return 1
  fi
  if [[ -n $forbidden ]] && grep -Eqi "$forbidden" "$state/rights-refused"; then
    cat "$state/rights-refused" >&2
    echo "$label unexpectedly contained: $forbidden" >&2
    return 1
  fi
  after=$(in_vm 'readlink /run/current-system && cat /run/agos-live && realpath /nix/var/nix/profiles/system && sudo -n id -u' </dev/null) || return
  if [[ $after != "$before" ]]; then
    echo "$label changed the system state" >&2
    diff -u <(echo "$before") <(echo "$after") >&2
    return 1
  fi
  echo "--    refused $label"
}

setup_fixtures() {
  next_base=${built[0]}
  tcpdump_pkg=${built[1]}
  probe_pkg=${built[2]}
  [[ -n $next_base && -n $tcpdump_pkg && -n $probe_pkg ]] || { echo "missing built outputs" >&2; return 1; }
  know "${built[@]}" || return
  local out
  out=$(remote_bash "$tcpdump_pkg" "$probe_pkg" "$bad_dir" <<'SH'
tcpdump_pkg=$1 probe_pkg=$2 bad_dir=$3
sudo rm -rf "$bad_dir" /tmp/agos-rights-writable
sudo mkdir -p "$bad_dir/bin" /tmp/agos-rights-writable
sudo chmod 0777 /tmp/agos-rights-writable

# Make small store paths in the VM for non-ELF, script, linked-script, disguised-interpreter, and escape tests.
bash_bin=$(readlink -f "$(command -v bash)")
mk_bad_pkg() { # NAME BODY_CMD
  local name=$1 body=$2
  bash_pkg=${bash_bin%/bin/*}
  coreutils_bin=$(readlink -f "$(command -v mkdir)")
  coreutils_pkg=${coreutils_bin%/bin/*}
  nix-build --no-out-link --option substitute false -E "let
    bash = builtins.storePath $bash_pkg;
    coreutils = builtins.storePath $coreutils_pkg;
  in derivation {
    name = \"$name\";
    system = \"x86_64-linux\";
    builder = \"\${bash}/bin/bash\";
    args = [\"-c\" \"export PATH=\${coreutils}/bin; mkdir -p \$out/bin; $body\"];
  }"
}

script_pkg=$(mk_bad_pkg agos-bad-script "printf '#!/bin/sh\necho script-42\n' >\$out/bin/myscript; chmod 0755 \$out/bin/myscript; ln -s myscript \$out/bin/linked-script; printf 'not-an-elf\n' >\$out/bin/textprog; chmod 0755 \$out/bin/textprog")
disguise_pkg=$(mk_bad_pkg agos-bad-disguise "ln -s $bash_bin \$out/bin/myhelper")
cp -f "$probe_pkg/bin/agos-rights-probe" /tmp/agos-rights-writable/probe
chmod 0755 /tmp/agos-rights-writable/probe
outside_pkg=$(mk_bad_pkg agos-bad-outside "ln -s /tmp/agos-rights-writable/probe \$out/bin/outside")

printf '%s\n' "$script_pkg" | sudo tee "$bad_dir/script_pkg" >/dev/null
printf '%s\n' "$disguise_pkg" | sudo tee "$bad_dir/disguise_pkg" >/dev/null
printf '%s\n' "$outside_pkg" | sudo tee "$bad_dir/outside_pkg" >/dev/null
sudo chmod 0644 "$bad_dir/script_pkg" "$bad_dir/disguise_pkg" "$bad_dir/outside_pkg"
echo agos-rights-setup-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-rights-setup-ok <<<"$out" || { echo "setup ended early" >&2; return 1; }
}

baseline_denied() {
  local out
  out=$(remote_bash "$tcpdump_pkg" "$probe_pkg" <<'SH'
tcpdump_pkg=$1 probe_pkg=$2
if test -e /run/wrappers/bin/tcpdump; then
  echo "expected no /run/wrappers/bin/tcpdump before applying rights" >&2
  exit 1
fi
if sudo -u nobody "$tcpdump_pkg/bin/tcpdump" -n -p -i lo -c 1 >/tmp/agos-td-base 2>&1; then
  cat /tmp/agos-td-base >&2
  echo "expected unwrapped tcpdump to fail as nobody" >&2
  exit 1
fi
if sudo -u nobody "$probe_pkg/bin/agos-rights-probe" raw >/dev/null 2>&1; then
  echo "expected unwrapped probe raw socket to fail as nobody" >&2
  exit 1
fi
status=$(sudo -u nobody "$probe_pkg/bin/agos-rights-probe" status)
grep -Fx 'raw_socket=fail:1' <<<"$status" || grep -Fx 'raw_socket=fail:13' <<<"$status" || {
  echo "$status" >&2
  exit 1
}
uid=$(id -u nobody)
grep -Fx "uid=$uid euid=$uid" <<<"$status" || { echo "$status" >&2; exit 1; }

# Confirm our LD_PRELOAD trap actually fires on the unwrapped binary.
# Use a non-sticky 0777 dir so Linux fs.protected_regular does not block O_CREAT by nobody.
mdir=$(mktemp -d /tmp/agos-evil-base.XXXXXX)
chmod 0777 "$mdir"
mark="$mdir/hit"
errf="$mdir/err"
sudo -u nobody env LD_PRELOAD="$probe_pkg/lib/libagos-evil.so" AGOS_EVIL_MARK="$mark" "$probe_pkg/bin/agos-rights-probe" status >/dev/null 2>"$errf"
if ! grep -qx PRELOADED "$mark" 2>/dev/null || ! grep -qx EVIL_PRELOAD_RAN "$errf" 2>/dev/null; then
  echo "expected LD_PRELOAD trap to fire on unwrapped binary" >&2
  cat "$errf" >&2 || true
  rm -rf "$mdir"
  exit 1
fi
rm -rf "$mdir"
echo agos-rights-baseline-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-rights-baseline-ok <<<"$out" || { echo "baseline check ended early" >&2; return 1; }
}

refuses_unsafe_rights() {
  local script_pkg disguise_pkg outside_pkg
  script_pkg=$(in_vm "cat $bad_dir/script_pkg" </dev/null) || return
  disguise_pkg=$(in_vm "cat $bad_dir/disguise_pkg" </dev/null) || return
  outside_pkg=$(in_vm "cat $bad_dir/outside_pkg" </dev/null) || return
  [[ -n $script_pkg && -n $disguise_pkg && -n $outside_pkg ]] || return 1

  refuse_rights "shell script" "rights(\"$script_pkg\", \"myscript\", [\"cap_net_raw\"])" 'myscript.*script|script.*myscript' || return
  refuse_rights "symlink to script" "rights(\"$script_pkg\", \"linked-script\", [\"cap_net_raw\"])" 'myscript' || return
  refuse_rights "non-ELF text file" "rights(\"$script_pkg\", \"textprog\", [\"cap_net_raw\"])" 'textprog' || return
  refuse_rights "bash interpreter" 'rights("bash", "bash", [])' 'bash' || return
  refuse_rights "sh shell" 'rights("bash", "sh", [])' 'sh' || return
  refuse_rights "python3 interpreter" 'rights("python3", "python3", ["cap_net_raw"])' 'python3' || return
  refuse_rights "disguised symlink to bash" "rights(\"$disguise_pkg\", \"myhelper\", [\"cap_net_raw\"])" 'myhelper.*bash|bash.*myhelper' || return
  refuse_rights "symlink outside /nix/store" "rights(\"$outside_pkg\", \"outside\", [\"cap_net_raw\"])" 'outside' || return
  refuse_rights "base wrapper sudo" 'rights("tcpdump", "sudo", ["cap_net_raw"])' 'sudo.*base|base.*sudo' || return
  refuse_rights "base wrapper mount" 'rights("tcpdump", "mount", [])' 'mount.*base|base.*mount' || return
  refuse_rights ".real suffix" 'rights("tcpdump", "tcpdump.real", ["cap_net_raw"])' 'tcpdump\.real' || return
  refuse_rights "duplicate program name" 'rights("tcpdump", "tcpdump", ["cap_net_raw"]), rights("tcpdump", "tcpdump", [])' 'tcpdump' || return
  refuse_rights "duplicate capability" 'rights("tcpdump", "tcpdump", ["cap_net_raw", "cap_net_raw"])' 'cap_net_raw' || return
  refuse_rights "capability with +ep" 'rights("tcpdump", "tcpdump", ["cap_net_raw+ep"])' 'cap_net_raw\+ep' || return
}

valid_rights() {
  printf 'rights("tcpdump", "tcpdump", ["cap_net_raw"]), rights("%s", "agos-rights-probe", ["cap_net_raw"]), rights("%s", "agos-setuid-probe", [])' \
    "$probe_pkg" "$probe_pkg"
}

apply_and_verify_wrappers() {
  apply_rights '["hello", "git"]' "$(valid_rights)" || return
  local out
  out=$(remote_bash "$tcpdump_pkg" "$probe_pkg" <<'SH'
tcpdump_pkg=$1 probe_pkg=$2
uid=$(id -u nobody)

# 1. tcpdump works through the wrapper as nobody, and still fails directly via its store path.
if sudo -u nobody "$tcpdump_pkg/bin/tcpdump" -n -p -i lo -c 1 >/dev/null 2>&1; then
  echo "expected unwrapped tcpdump to remain denied as nobody" >&2
  exit 1
fi
td_out=$(mktemp /tmp/agos-td-wrap.XXXXXX)
chmod 0666 "$td_out"
sudo -u nobody timeout 10 /run/wrappers/bin/tcpdump -n -p -i lo -c 1 -l udp port 19876 >"$td_out" 2>&1 &
td_pid=$!
for _ in $(seq 1 40); do
  if grep -q 'listening on lo' "$td_out" 2>/dev/null; then break; fi
  sleep 0.1
done
bash -c 'printf "agos-pkt-42" >/dev/udp/127.0.0.1/19876' 2>/dev/null || true
wait "$td_pid" || { cat "$td_out" >&2; rm -f "$td_out"; exit 1; }
grep -q '19876' "$td_out" || { cat "$td_out" >&2; rm -f "$td_out"; exit 1; }
rm -f "$td_out"

# 2. Capability wrapper keeps uid==euid==nobody, grants cap_net_raw (not cap_setpcap), and child inherits it.
child_out=$(sudo -u nobody /run/wrappers/bin/agos-rights-probe child)
grep -Fx "parent:uid=$uid euid=$uid" <<<"$child_out" || { echo "$child_out" >&2; exit 1; }
grep -Fx "parent:raw_socket=ok" <<<"$child_out" || { echo "$child_out" >&2; exit 1; }
grep -Fx "child:uid=$uid euid=$uid" <<<"$child_out" || { echo "$child_out" >&2; exit 1; }
grep -Fx "child:raw_socket=ok" <<<"$child_out" || { echo "$child_out" >&2; exit 1; }
parent_caps=$(grep '^parent:cap_inh=' <<<"$child_out")
cap_amb_hex=$(sed -nE 's/.*cap_amb=([0-9a-fA-F]+).*/\1/p' <<<"$parent_caps")
cap_eff_hex=$(sed -nE 's/.*cap_eff=([0-9a-fA-F]+).*/\1/p' <<<"$parent_caps")
if (( (16#$cap_amb_hex & (1 << 13)) == 0 )); then
  echo "expected cap_net_raw (bit 13) in parent CapAmb: $parent_caps" >&2
  exit 1
fi
if (( (16#$cap_amb_hex & (1 << 8)) != 0 || (16#$cap_eff_hex & (1 << 8)) != 0 )); then
  echo "cap_setpcap (bit 8) must not leak to wrapped program: $parent_caps" >&2
  exit 1
fi
child_caps=$(grep '^child:cap_inh=' <<<"$child_out")
c_amb_hex=$(sed -nE 's/.*cap_amb=([0-9a-fA-F]+).*/\1/p' <<<"$child_caps")
if (( (16#$c_amb_hex & (1 << 13)) == 0 )); then
  echo "expected cap_net_raw (bit 13) in child CapAmb: $child_caps" >&2
  exit 1
fi

# 3. Setuid wrapper (caps: []) runs with euid=0 and keeps real uid=nobody.
su_out=$(sudo -u nobody /run/wrappers/bin/agos-setuid-probe status)
grep -Fx "uid=$uid euid=0" <<<"$su_out" || { echo "$su_out" >&2; exit 1; }
grep -Fx "raw_socket=ok" <<<"$su_out" || { echo "$su_out" >&2; exit 1; }

# 4. Dangerous environment variables are stripped on BOTH cap and setuid wrappers, harmless vars pass.
for w in agos-rights-probe agos-setuid-probe; do
  mdir=$(mktemp -d /tmp/agos-evil-wrap.XXXXXX)
  chmod 0777 "$mdir"
  mark="$mdir/hit"
  errf="$mdir/err"
  env_out=$(sudo -u nobody env \
    LD_PRELOAD="$probe_pkg/lib/libagos-evil.so" \
    AGOS_EVIL_MARK="$mark" \
    LD_LIBRARY_PATH="/tmp/evil-lib" \
    LD_AUDIT="/tmp/evil.so" \
    LD_DEBUG="all" \
    LD_DEBUG_OUTPUT="/tmp/dbg" \
    LD_PROFILE="x" \
    LD_ORIGIN_PATH="/tmp" \
    GCONV_PATH="/tmp" \
    LOCPATH="/tmp" \
    HOSTALIASES="/tmp/ha" \
    NLSPATH="/tmp" \
    NIS_PATH="/tmp" \
    RESOLV_HOST_CONF="/tmp/rhc" \
    TMPDIR="/tmp/t" \
    TZDIR="/tmp/tz" \
    GLIBC_TUNABLES="glibc.malloc.check=1" \
    MALLOC_CHECK_="1" \
    MALLOC_TOP_PAD_="1" \
    MALLOC_PERTURB_="1" \
    MALLOC_MMAP_THRESHOLD_="1" \
    MALLOC_TRIM_THRESHOLD_="1" \
    MALLOC_MMAP_MAX_="1" \
    MALLOC_ARENA_MAX="1" \
    MALLOC_ARENA_TEST="1" \
    OUTPUT_CHARSET="UTF-8" \
    PYTHONPATH="/tmp/py" \
    BASH_ENV="/tmp/be" \
    PERL5LIB="/tmp/pl" \
    AGOS_SAFE_VAR="ok-42" \
    "/run/wrappers/bin/$w" status 2>"$errf")
  if test -s "$mark" || grep -q EVIL_PRELOAD_RAN "$errf"; then
    cat "$errf" >&2
    rm -rf "$mdir"
    echo "LD_PRELOAD executed through $w" >&2
    exit 1
  fi
  rm -rf "$mdir"
  grep -Fx "safe_var=ok-42" <<<"$env_out" || { echo "$w: $env_out" >&2; exit 1; }
  grep -Fx "leaked=" <<<"$env_out" || { echo "$w leaked env: $env_out" >&2; exit 1; }
done

# 5. Symlink next to a fake NAME.real still runs root's .real; hard link fails; argv0 is replaced.
udir=$(mktemp -d /tmp/agos-uattack.XXXXXX)
chmod 0755 "$udir"
ln -s /run/wrappers/bin/agos-rights-probe "$udir/agos-rights-probe"
printf '#!/bin/sh\necho FAKE_REAL_RAN\n' >"$udir/agos-rights-probe.real"
chmod 0755 "$udir/agos-rights-probe.real"
sym_out=$(sudo -u nobody "$udir/agos-rights-probe" status)
if grep -q FAKE_REAL_RAN <<<"$sym_out"; then
  echo "wrapper ran user's fake .real through symlink!" >&2
  exit 1
fi
grep -Fx "raw_socket=ok" <<<"$sym_out" || { echo "$sym_out" >&2; exit 1; }
if sudo -u nobody ln /run/wrappers/bin/agos-rights-probe "$udir/hardlink" 2>/dev/null; then
  echo "hard link to wrapper unexpectedly succeeded as nobody" >&2
  exit 1
fi
rm -rf "$udir"

spoof_out=$("$probe_pkg/bin/agos-rights-probe" spoof-argv /run/wrappers/bin/agos-rights-probe spoofed-name)
if grep -Fx "argv0=spoofed-name" <<<"$spoof_out"; then
  echo "wrapper kept spoofed argv[0]: $spoof_out" >&2
  exit 1
fi
grep -Eq '^argv0=/run/wrappers/wrappers\.[^/]+/agos-rights-probe\.real$' <<<"$spoof_out" || { echo "$spoof_out" >&2; exit 1; }

null_out=$("$probe_pkg/bin/agos-rights-probe" null-argv /run/wrappers/bin/agos-rights-probe)
grep -Eq '^argv0=/run/wrappers/wrappers\.[^/]+/agos-rights-probe\.real$' <<<"$null_out" || { echo "$null_out" >&2; exit 1; }

# 6. Permissions: /run/wrappers, active folder, wrappers and .real links are root-owned and not group/other writable.
active=$(readlink -f /run/wrappers/bin)
for p in /run/wrappers "$active" /run/wrappers/bin/tcpdump /run/wrappers/bin/agos-rights-probe /run/wrappers/bin/agos-setuid-probe; do
  owner=$(stat -c '%U' "$p")
  mode=$(stat -c '%a' "$p")
  [[ $owner == root ]] || { echo "$p owned by $owner, expected root" >&2; exit 1; }
  if (( (8#$mode & 0022) != 0 )); then
    echo "$p is group/other writable: mode=$mode" >&2
    exit 1
  fi
done
for name in tcpdump agos-rights-probe agos-setuid-probe; do
  real="/run/wrappers/bin/$name.real"
  [[ -L $real ]] || { echo "expected symlink $real" >&2; exit 1; }
  owner=$(stat -c '%U' "$real")
  [[ $owner == root ]] || { echo "$real owned by $owner, expected root" >&2; exit 1; }
  target=$(readlink -f "$real")
  [[ $target == /nix/store/* ]] || { echo "$real points outside /nix/store: $target" >&2; exit 1; }
done
echo agos-rights-verify-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-rights-verify-ok <<<"$out" || { echo "wrapper verify ended early" >&2; return 1; }
}

single_writer_and_swap_safety() {
  local out
  out=$(remote_bash <<'SH'
# Stale dangling /run/wrappers/bin-tmp and real folder must not break the swap.
sudo ln -sfn /nonexistent/agos-cut /run/wrappers/bin-tmp

# Hammer sudo continuously while restarting suid-sgid-wrappers.service 2 times (dangling bin-tmp, then stale dir).
# Keep total starts (including SIGKILL recovery below) under systemd's default StartLimitBurst=5/10s.
ok_count=0
fail_log=$(mktemp /tmp/agos-sudo-fail.XXXXXX)
count_file=$(mktemp /tmp/agos-sudo-cnt.XXXXXX)
stop_file=$(mktemp /tmp/agos-sudo-stop.XXXXXX)
chmod 0666 "$fail_log" "$count_file"
rm -f "$stop_file"

hammer=
cleanup_hammer() {
  touch "$stop_file"
  if [[ -n $hammer ]]; then wait "$hammer" 2>/dev/null || true; fi
  rm -f "$stop_file"
}
trap cleanup_hammer EXIT

(
  n=0
  start=$SECONDS
  while [[ ! -e $stop_file ]] && ((SECONDS - start < 25)); do
    if out=$(sudo -n id -u 2>&1) && [[ $out == "0" ]]; then
      n=$((n + 1))
    else
      echo "sudo failed at #$n: $out" >>"$fail_log"
    fi
  done
  echo "$n" >"$count_file"
) </dev/null >/dev/null 2>&1 &
hammer=$!

for i in 1 2; do
  if ! timeout 30 sudo systemctl restart suid-sgid-wrappers.service; then
    echo "suid-sgid-wrappers.service failed on restart $i" >&2
    exit 1
  fi
  if [[ -e /run/wrappers/bin-tmp || -L /run/wrappers/bin-tmp ]]; then
    echo "stale /run/wrappers/bin-tmp remained after restart $i" >&2
    exit 1
  fi
  if ((i == 1)); then
    sudo mkdir -p /run/wrappers/bin-tmp
    sudo touch /run/wrappers/bin-tmp/leftover
  fi
done

# Simulate a cut mid-run with SIGKILL; sudo must keep working and a restart recovers cleanly.
sudo systemctl start --no-block suid-sgid-wrappers.service || true
sudo systemctl kill -s KILL suid-sgid-wrappers.service 2>/dev/null || true
[[ $(sudo -n id -u) == "0" ]]
sudo systemctl reset-failed suid-sgid-wrappers.service 2>/dev/null || true
timeout 30 sudo systemctl restart suid-sgid-wrappers.service
sudo systemctl reset-failed suid-sgid-wrappers.service 2>/dev/null || true

touch "$stop_file"
wait "$hammer"
hammer=
ok_count=$(<"$count_file")
if [[ -s $fail_log ]]; then
  cat "$fail_log" >&2
  rm -f "$fail_log" "$count_file"
  exit 1
fi
rm -f "$fail_log" "$count_file"
trap - EXIT
echo "--    sudo calls during 2 wrapper swaps + SIGKILL recovery: $ok_count ok, 0 failed"
((ok_count > 0)) || { echo "sudo loop did not run" >&2; exit 1; }

# Restarting suid-sgid-wrappers.service must KEEP our wrappers (single writer).
if ! sudo -u nobody /run/wrappers/bin/agos-rights-probe raw >/dev/null; then
  echo "wrapper lost after restarting suid-sgid-wrappers.service" >&2
  exit 1
fi
test -e /run/wrappers/bin/tcpdump
test -L /run/wrappers/bin/tcpdump.real
echo agos-rights-swap-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-rights-swap-ok <<<"$out" || { echo "swap safety check ended early" >&2; return 1; }
}

unrelated_change_skips_restart() {
  local before after
  before=$(in_vm 'systemctl show -P ExecMainStartTimestampMonotonic suid-sgid-wrappers.service' </dev/null) || return
  [[ -n $before && $before != 0 ]] || { echo "unexpected ExecMainStartTimestampMonotonic: '$before'" >&2; return 1; }
  apply_rights '["hello", "git", "jq"]' "$(valid_rights)" || return
  after=$(in_vm 'systemctl show -P ExecMainStartTimestampMonotonic suid-sgid-wrappers.service' </dev/null) || return
  [[ $after == "$before" ]] || { echo "suid-sgid-wrappers.service restarted on unrelated change: $before -> $after" >&2; return 1; }
}

undo_removes_wrappers_and_keeps_sudo() {
  undo_within 1 || return
  undo_within 1 || return
  local out
  out=$(remote_bash "$probe_pkg" <<'SH'
probe_pkg=$1
if test -e /run/wrappers/bin/tcpdump || test -e /run/wrappers/bin/tcpdump.real; then
  echo "tcpdump wrapper still exists after undo" >&2
  exit 1
fi
if test -e /run/wrappers/bin/agos-rights-probe || test -e /run/wrappers/bin/agos-setuid-probe; then
  echo "probe wrappers still exist after undo" >&2
  exit 1
fi
[[ $(sudo -n id -u) == 0 ]]
if sudo -u nobody "$probe_pkg/bin/agos-rights-probe" raw >/dev/null 2>&1; then
  echo "probe unexpectedly retained raw socket rights after undo" >&2
  exit 1
fi
echo agos-rights-undo-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-rights-undo-ok <<<"$out" || { echo "undo check ended early" >&2; return 1; }
}

survives_base_update_and_reboot() {
  apply_rights '["hello", "git"]' "$(valid_rights)" || return
  apply_rights '["hello", "git"]' "$(valid_rights)" "$next_base" || return
  in_vm '[[ $(readlink /run/current-system/base) == "'"$next_base"'" ]] &&
    [[ $(sudo -n id -u) == 0 ]] &&
    sudo -u nobody /run/wrappers/bin/agos-rights-probe raw >/dev/null &&
    test -e /run/wrappers/bin/tcpdump &&
    test -L /run/wrappers/bin/tcpdump.real' </dev/null || return

  # One reboot covers both persistence and suid-sgid-wrappers reading agos/rights at boot.
  halt
  up "$(<"$state/vm")" || return
  local out
  out=$(remote_bash "$next_base" <<'SH'
next_base=$1
agos-check
[[ $(readlink /run/current-system/base) == "$next_base" ]]
[[ $(sudo -n id -u) == 0 ]]
sudo -u nobody /run/wrappers/bin/agos-rights-probe raw >/dev/null
test -e /run/wrappers/bin/tcpdump
test -L /run/wrappers/bin/tcpdump.real
echo agos-rights-reboot-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-rights-reboot-ok <<<"$out" || { echo "reboot check ended early" >&2; return 1; }
}

tests() {
  expect - "test fixtures (dev-next, tcpdump, probe, bad store paths) prepare offline" setup_fixtures
  expect - "baseline denies tcpdump, raw socket, setuid and lets LD_PRELOAD fire unwrapped" baseline_denied
  expect - "scripts, interpreters, base names, duplicates, +ep and escaping symlinks are refused pre-switch" refuses_unsafe_rights
  expect - "tcpdump, child caps, setuid, env clearing, symlink/hardlink/argv0 and permissions work" apply_and_verify_wrappers
  expect - "suid-sgid-wrappers keeps our wrappers, cleans stale bin-tmp, and sudo works through swaps" single_writer_and_swap_safety
  expect - "an unrelated package change does not restart suid-sgid-wrappers.service" unrelated_change_skips_restart
  expect - "undo removes the wrappers while sudo still works" undo_removes_wrappers_and_keeps_sudo
  expect - "wrappers survive a new base update and a reboot" survives_base_update_and_reboot
  expect U26 "one program gets extra rights (caps or setuid), refuses unsafe targets, survives update and undo" all_passed
}
