# shellcheck shell=bash disable=SC2034,SC2154
# Other processors (U13): emulate(["aarch64-linux"]) with binfmt_misc flags F and C,
# containers of root and agent, boxes, Nix extra-platforms builder, setuid under C,
# foreign registration safety, native execution, SIGKILL/restart, undo while running,
# reboot persistence, and AppImage without FUSE.
builds=(dev-qemu-aarch64 dev-emulate-bins)
# shellcheck source=dev/tests/trace.bash
. dev/tests/trace.bash

try=$state/try

remote_bash() { # [ARGS...] ; script on stdin runs from a temp file so no command can eat it
  local qargs='' arg
  for arg in "$@"; do printf -v qargs '%s %q' "$qargs" "$arg"; done
  in_vm "f=\$(mktemp /tmp/agos-emulate-test.XXXXXX); cat >\"\$f\"; r=0; bash -euo pipefail \"\$f\"$qargs </dev/null || r=\$?; rm -f \"\$f\"; exit \"\$r\""
}

switch_state() {
  in_vm 'readlink /run/current-system && cat /run/agos-live &&
    realpath /nix/var/nix/profiles/system' </dev/null
}

write_emulate_config() { # PARTS_BLOOD [EXTRA_PKGS_BLOOD]
  local parts=$1 extra=${2:-}
  local pkgs='"hello", "git"'
  [[ -z $extra ]] || pkgs="$pkgs, $extra"
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  PKGS=$pkgs PARTS=$parts awk '
    !dp && /packages: / { sub(/packages: .*/, "packages: ["); print $0 ENVIRON["PKGS"] "]"; dp=1; next }
    !do_ && /open_ports: / {
      if (ENVIRON["PARTS"] != "") print $0 ", parts: [" ENVIRON["PARTS"] "]";
      else print $0;
      do_=1; next
    }
    { print }
  ' "$try/config/machines.blood" >"$try/config/machines.blood.new"
  mv "$try/config/machines.blood.new" "$try/config/machines.blood"
}

apply_emulate() { # PARTS_BLOOD [EXTRA_PKGS_BLOOD]
  write_emulate_config "$1" "${2:-}" && apply "$try"
}

refuse_emulate() { # LABEL PARTS_BLOOD PATTERN
  local label=$1 parts=$2 pattern=$3
  local before after rc=0
  before=$(switch_state) || return
  write_emulate_config "$parts" || return
  tar -C "$try" -c workspace.blood config schema compose |
    in_vm 'rm -rf agos && mkdir agos && tar -C agos -xm && timeout 30 agos apply agos/config </dev/null' >"$state/emulate-refused" 2>&1 || rc=$?
  if ((rc == 0)); then
    echo "$label was accepted instead of refused" >&2
    cat "$state/emulate-refused" >&2
    return 1
  fi
  if grep -q 'so this machine is back on' "$state/emulate-refused"; then
    cat "$state/emulate-refused" >&2
    echo "$label switched and rolled back instead of refusing before the switch" >&2
    return 1
  fi
  if ! grep -Eqi "$pattern" "$state/emulate-refused"; then
    cat "$state/emulate-refused" >&2
    echo "$label did not match expected pattern: $pattern" >&2
    return 1
  fi
  after=$(switch_state) || return
  if [[ $after != "$before" ]]; then
    echo "$label changed the current system, live system or profile" >&2
    diff -u <(echo "$before") <(echo "$after") >&2
    return 1
  fi
  echo "--    refused $label"
}

emulate_unit() {
  in_vm 'systemctl list-units --all --plain --no-legend "emulate*.service" | awk "{print \$1}" | head -n 1' </dev/null
}

build_arm64_drv() { # BUILDER ARG EXPECT_OUT
  local out
  out=$(remote_bash "$1" "$2" "$3" <<'SH'
builder=$1 arg=$2 expect=$3
err=$(mktemp)
trap 'rm -f "$err"' EXIT
if ! out=$(nix-build --no-out-link --option substitute false -E "derivation {
  name = \"agos-arm64-drv-$arg\";
  system = \"aarch64-linux\";
  builder = builtins.storePath \"$builder\";
  args = [ \"$arg\" ];
}" 2>"$err"); then
  cat "$err" >&2
  exit 1
fi
got=$(<"$out")
if [[ $got != "$expect" ]]; then
  echo "expected $expect, got $got" >&2
  exit 1
fi
nix-store --check-validity "$out"
echo "$got"
echo agos-emulate-drv-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-emulate-drv-ok <<<"$out" || { echo "arm64 derivation check ended early" >&2; return 1; }
}

before_emulate() {
  local bins=${built[1]} out
  out=$(remote_bash "$bins" <<'SH'
bins=$1
if [[ -e /proc/sys/fs/binfmt_misc/aarch64-linux ]]; then
  echo "aarch64-linux is already registered in /proc/sys/fs/binfmt_misc before emulate():" >&2
  cat /proc/sys/fs/binfmt_misc/aarch64-linux >&2
  exit 1
fi
if "$bins/bin/arm64-id" >/dev/null 2>&1; then
  echo "arm64-id ran outside before emulate()" >&2
  exit 1
fi
if nix config show extra-platforms | grep -qw aarch64-linux; then
  echo "nix extra-platforms already contains aarch64-linux before emulate()" >&2
  exit 1
fi
err=$(mktemp)
if nix-build --no-out-link --option substitute false -E "derivation {
  name = \"agos-arm64-before\";
  system = \"aarch64-linux\";
  builder = builtins.storePath \"$bins/bin/arm64-builder\";
  args = [ \"before\" ];
}" >/dev/null 2>"$err"; then
  rm -f "$err"
  echo "aarch64-linux derivation built before emulate()" >&2
  exit 1
fi
if ! grep -Eq "Required system: 'aarch64-linux'|a 'aarch64-linux' with features" "$err"; then
  echo "unexpected nix-build error before emulate():" >&2
  cat "$err" >&2
  rm -f "$err"
  exit 1
fi
rm -f "$err"

rootfs_root=$(mktemp -d /var/tmp/agos-emu-r0.XXXXXX)
rootfs_agent=$(mktemp -d /tmp/agos-emu-a0.XXXXXX)
trap 'sudo rm -rf "$rootfs_root"; rm -rf "$rootfs_agent"; agos box rm </dev/null >/dev/null 2>&1 || true' EXIT
mkdir -p "$rootfs_root"/{dev,proc,sys,tmp} "$rootfs_agent"/{dev,proc,sys,tmp}
cp "$bins/bin/arm64-id" "$rootfs_root/arm64-id"
cp "$bins/bin/arm64-id" "$rootfs_agent/arm64-id"
chmod 0755 "$rootfs_root/arm64-id" "$rootfs_agent/arm64-id"

if sudo podman run --rm --network=none --rootfs "$rootfs_root" /arm64-id </dev/null >/dev/null 2>&1; then
  echo "arm64-id ran in root container before emulate()" >&2
  exit 1
fi
if podman run --rm --network=none --rootfs "$rootfs_agent" /arm64-id </dev/null >/dev/null 2>&1; then
  echo "arm64-id ran in agent container before emulate()" >&2
  exit 1
fi
cd ~/dev/app
if agos box run -- "$bins/bin/arm64-id" </dev/null >/dev/null 2>&1; then
  echo "arm64-id ran in box before emulate()" >&2
  exit 1
fi
echo agos-emulate-before-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-emulate-before-ok <<<"$out" || { echo "before_emulate ended early" >&2; return 1; }
}

refusals_before_switch() {
  refuse_emulate "empty list" 'emulate([])' 'at least one' || return
  refuse_emulate "host x86_64-linux" 'emulate(["x86_64-linux"])' 'x86_64-linux' || return
  refuse_emulate "unknown system" 'emulate(["bogus-linux"])' 'bogus-linux' || return
  refuse_emulate "duplicate system" 'emulate(["aarch64-linux", "aarch64-linux"])' 'twice' || return
  refuse_emulate "trailing backslash" 'emulate(["aarch64-linux\\"])' 'control|backslash|invalid|unknown' || return
  refuse_emulate "mixed valid and host" 'emulate(["aarch64-linux", "x86_64-linux"])' 'x86_64-linux'
}

foreign_binfmt_protected() {
  local out rc=0
  out=$(remote_bash <<'SH'
if ! mountpoint -q /proc/sys/fs/binfmt_misc; then
  sudo mount -t binfmt_misc binfmt_misc /proc/sys/fs/binfmt_misc
fi
if [[ -e /proc/sys/fs/binfmt_misc/aarch64-linux ]]; then
  echo -1 | sudo tee /proc/sys/fs/binfmt_misc/aarch64-linux >/dev/null
fi
line=':aarch64-linux:M::\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\xb7\x00:\xff\xff\xff\xff\xff\xff\xff\x00\xff\xff\xff\xff\xff\xff\x00\xff\xfe\xff\xff\xff:/run/current-system/sw/bin/true:F'
printf '%s\n' "$line" | sudo tee /proc/sys/fs/binfmt_misc/register >/dev/null
grep -Fx 'interpreter /run/current-system/sw/bin/true' /proc/sys/fs/binfmt_misc/aarch64-linux
echo agos-emulate-foreign-ready
SH
) || { echo "$out"; return 1; }
  grep -qx agos-emulate-foreign-ready <<<"$out" || { echo "foreign setup ended early" >&2; return 1; }

  # Switching to emulate(["aarch64-linux"]) must NOT succeed by clobbering the foreign line.
  write_emulate_config 'emulate(["aarch64-linux"])' || { in_vm 'echo -1 | sudo tee /proc/sys/fs/binfmt_misc/aarch64-linux >/dev/null 2>&1 || true' </dev/null; return 1; }
  tar -C "$try" -c workspace.blood config schema compose |
    in_vm 'rm -rf agos && mkdir agos && tar -C agos -xm && timeout 45 agos apply agos/config </dev/null' >"$state/emulate-foreign" 2>&1 || rc=$?

  # Always remove our synthetic foreign entry afterwards so the next test starts clean.
  out=$(remote_bash <<'SH'
status=0
if [[ ! -e /proc/sys/fs/binfmt_misc/aarch64-linux ]]; then
  echo "foreign aarch64-linux registration was deleted" >&2
  status=1
elif ! grep -Fx 'interpreter /run/current-system/sw/bin/true' /proc/sys/fs/binfmt_misc/aarch64-linux; then
  echo "foreign aarch64-linux registration was overwritten:" >&2
  cat /proc/sys/fs/binfmt_misc/aarch64-linux >&2
  status=1
else
  echo -1 | sudo tee /proc/sys/fs/binfmt_misc/aarch64-linux >/dev/null
fi
exit "$status"
SH
) || { cat "$state/emulate-foreign"; echo "$out"; return 1; }
  if ((rc == 0)); then
    echo "expected emulate apply to refuse while a foreign aarch64-linux line is registered" >&2
    cat "$state/emulate-foreign" >&2
    return 1
  fi
  echo "--    foreign line stayed intact and emulate refused (exit $rc)"
}

emulate_runs_arm64_everywhere() {
  local bins=${built[1]} out
  apply_emulate 'emulate(["aarch64-linux"])' '"strace"' || return

  out=$(remote_bash "$bins" <<'SH'
bins=$1
if [[ ! -e /proc/sys/fs/binfmt_misc/aarch64-linux ]]; then
  echo "missing /proc/sys/fs/binfmt_misc/aarch64-linux after emulate()" >&2
  exit 1
fi
cat /proc/sys/fs/binfmt_misc/aarch64-linux
grep -Fx enabled /proc/sys/fs/binfmt_misc/aarch64-linux
flags=$(sed -n 's/^flags: //p' /proc/sys/fs/binfmt_misc/aarch64-linux)
if [[ $flags != *F* || $flags != *C* ]]; then
  echo "expected flags F and C in binfmt_misc, got: $flags" >&2
  exit 1
fi
if [[ -e /proc/sys/fs/binfmt_misc/x86_64-linux ]]; then
  echo "x86_64-linux must not be registered in binfmt_misc" >&2
  exit 1
fi

# Verify no new live-files row was added (only nix, never emulate or binfmt).
if [[ -e /run/current-system/agos/live ]]; then
  cat /run/current-system/agos/live
  if grep -E '^(emulate|binfmt) ' /run/current-system/agos/live; then
    echo "unexpected emulate/binfmt row in agos/live" >&2
    exit 1
  fi
  grep -q '^nix ' /run/current-system/agos/live
fi

unit=$(systemctl list-units --all --plain --no-legend "emulate*.service" | awk '{print $1}' | head -n 1)
if [[ -z $unit ]]; then
  echo "missing emulate*.service unit" >&2
  exit 1
fi
[[ $(systemctl is-active "$unit") == active ]]
[[ $(systemctl show -P Type "$unit") == oneshot ]]
[[ $(systemctl show -P RemainAfterExit "$unit") == yes ]]
user=$(systemctl show -P User "$unit")
if [[ -n $user && $user != root ]]; then
  echo "expected emulate service to run as root, got User=$user" >&2
  exit 1
fi

# Outside: agent and root.
got_agent=$("$bins/bin/arm64-id")
echo "outside agent: $got_agent"
[[ $got_agent == "arm64-uid=1000 euid=1000 gid=100 egid=100 token=42" ]]
got_root=$(sudo "$bins/bin/arm64-id")
echo "outside root: $got_root"
[[ $got_root == "arm64-uid=0 euid=0 gid=0 egid=0 token=42" ]]

# Minimal rootfs with NO /nix/store and NO emulator binary: directly proves flag F.
rootfs_root=$(mktemp -d /var/tmp/agos-emu-r.XXXXXX)
rootfs_agent=$(mktemp -d /tmp/agos-emu-a.XXXXXX)
trap 'sudo rm -rf "$rootfs_root"; rm -rf "$rootfs_agent"; agos box rm </dev/null >/dev/null 2>&1 || true' EXIT
mkdir -p "$rootfs_root"/{dev,proc,sys,tmp} "$rootfs_agent"/{dev,proc,sys,tmp}
cp "$bins/bin/arm64-id" "$rootfs_root/arm64-id"
cp "$bins/bin/arm64-id" "$rootfs_agent/arm64-id"
chmod 0755 "$rootfs_root/arm64-id" "$rootfs_agent/arm64-id"
test ! -e "$rootfs_root/nix"
test ! -e "$rootfs_agent/nix"

got_croot=$(sudo podman run --rm --network=none --rootfs "$rootfs_root" /arm64-id </dev/null)
echo "root container: $got_croot"
[[ $got_croot == "arm64-uid=0 euid=0 gid=0 egid=0 token=42" ]]

got_cagent=$(podman run --rm --network=none --rootfs "$rootfs_agent" /arm64-id </dev/null)
echo "agent container: $got_cagent"
[[ $got_cagent == "arm64-uid=0 euid=0 gid=0 egid=0 token=42" ]]

cd ~/dev/app
got_box=$(agos box run -- "$bins/bin/arm64-id" </dev/null)
echo "box: $got_box"
[[ $got_box == "arm64-uid=1000 euid=1000 gid=100 egid=100 token=42" ]]

# Native x86_64 binaries must never go through qemu-aarch64.
trace=$(strace -f -s 4096 -e trace=execve /run/current-system/sw/bin/true 2>&1)
if grep -q qemu <<<"$trace"; then
  echo "native x86_64 binary went through qemu:" >&2
  echo "$trace" >&2
  exit 1
fi
echo agos-emulate-everywhere-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-emulate-everywhere-ok <<<"$out" || { echo "emulate_runs_arm64_everywhere ended early" >&2; return 1; }
}

emulate_builds_arm64_derivation() {
  local bins=${built[1]}
  in_vm 'nix config show extra-platforms | grep -qw aarch64-linux' </dev/null || { echo "extra-platforms missing aarch64-linux"; return 1; }
  build_arm64_drv "$bins/bin/arm64-builder" 42 "built-by-arm64-42"
}

setuid_under_flag_c() {
  local bins=${built[1]} out
  out=$(remote_bash "$bins" <<'SH'
bins=$1
opts=$(findmnt -no OPTIONS -T /var/tmp)
if [[ ,$opts, == *,nosuid,* ]]; then
  echo "/var/tmp is mounted nosuid ($opts); cannot test setuid" >&2
  exit 1
fi
dir=/var/tmp/agos-emulate-suid
sudo rm -rf "$dir"
sudo mkdir -m 0755 "$dir"
trap 'sudo rm -rf "$dir"' EXIT
secret="$dir/secret"
printf 'suid-secret-%s\n' "$((6 * 7))" | sudo tee "$secret" >/dev/null
sudo chown root:root "$secret"
sudo chmod 0600 "$secret"

sudo cp "$bins/bin/arm64-id" "$dir/arm64-suid"
sudo cp "$bins/bin/arm64-id" "$dir/arm64-plain"
sudo chown root:root "$dir/arm64-suid" "$dir/arm64-plain"
sudo chmod 04755 "$dir/arm64-suid"
sudo chmod 0755 "$dir/arm64-plain"

# With flag C, a setuid-root arm64 binary invoked by agent (uid 1000) runs with euid=0.
got_suid=$("$dir/arm64-suid" "$secret")
echo "setuid arm64: $got_suid"
grep -Fx 'arm64-uid=1000 euid=0 gid=100 egid=100 token=42' <<<"$got_suid"
grep -Fx 'file=suid-secret-42' <<<"$got_suid"

# Opposite: the same binary without setuid runs with euid=1000 and cannot read the root file.
rc=0
got_plain=$("$dir/arm64-plain" "$secret") || rc=$?
echo "plain arm64 (rc=$rc): $got_plain"
if ((rc == 0)); then
  echo "expected plain arm64 binary to fail reading root-only secret" >&2
  exit 1
fi
grep -Fx 'arm64-uid=1000 euid=1000 gid=100 egid=100 token=42' <<<"$got_plain"
grep -Fx 'file=ERR' <<<"$got_plain"
echo agos-emulate-setuid-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-emulate-setuid-ok <<<"$out" || { echo "setuid_under_flag_c ended early" >&2; return 1; }
}

sigkill_and_restart() {
  local bins=${built[1]} unit out
  unit=$(emulate_unit) || return
  [[ -n $unit ]] || { echo "missing emulate unit" >&2; return 1; }
  out=$(remote_bash "$bins" "$unit" <<'SH'
bins=$1 unit=$2
# Save the exact registration written by the emulate service.
interp=$(sed -n 's/^interpreter //p' /proc/sys/fs/binfmt_misc/aarch64-linux)
if [[ -z $interp ]]; then
  echo "missing interpreter in /proc/sys/fs/binfmt_misc/aarch64-linux" >&2
  exit 1
fi

# Restarting while active must leave the registration enabled with F and C.
sudo systemctl restart "$unit"
[[ $(systemctl is-active "$unit") == active ]]
grep -Fx enabled /proc/sys/fs/binfmt_misc/aarch64-linux
flags=$(sed -n 's/^flags: //p' /proc/sys/fs/binfmt_misc/aarch64-linux)
[[ $flags == *F* && $flags == *C* ]]

# Stop cleanly removes the line.
sudo systemctl stop "$unit"
if [[ -e /proc/sys/fs/binfmt_misc/aarch64-linux ]]; then
  echo "aarch64-linux remained in binfmt_misc after stopping $unit" >&2
  exit 1
fi

# Simulate SIGKILL during ExecStart/ExecStop leaving our own line registered while unit is inactive.
line=":aarch64-linux:M::\\x7fELF\\x02\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x02\\x00\\xb7\\x00:\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\x00\\xff\\xff\\xff\\xff\\xff\\xff\\x00\\xff\\xfe\\xff\\xff\\xff:$interp:FC"
printf '%s\n' "$line" | sudo tee /proc/sys/fs/binfmt_misc/register >/dev/null
sudo systemctl start "$unit"
[[ $(systemctl is-active "$unit") == active ]]
grep -Fx enabled /proc/sys/fs/binfmt_misc/aarch64-linux
flags=$(sed -n 's/^flags: //p' /proc/sys/fs/binfmt_misc/aarch64-linux)
[[ $flags == *F* && $flags == *C* ]]
got=$("$bins/bin/arm64-id")
[[ $got == "arm64-uid=1000 euid=1000 gid=100 egid=100 token=42" ]]
echo agos-emulate-restart-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-emulate-restart-ok <<<"$out" || { echo "sigkill_and_restart ended early" >&2; return 1; }
}

unrelated_switch_keeps_service() {
  local unit before after
  unit=$(emulate_unit) || return
  [[ -n $unit ]] || { echo "missing emulate unit" >&2; return 1; }
  before=$(in_vm "systemctl show -P ExecMainStartTimestampMonotonic '$unit'" </dev/null) || return
  [[ -n $before && $before != 0 ]] || { echo "unexpected ExecMainStartTimestampMonotonic before: '$before'" >&2; return 1; }
  apply_emulate 'emulate(["aarch64-linux"])' '"strace", "jq"' || return
  after=$(in_vm "systemctl show -P ExecMainStartTimestampMonotonic '$unit'" </dev/null) || return
  [[ $after == "$before" ]] || { echo "unrelated switch restarted $unit ($before -> $after)" >&2; return 1; }
  echo "--    $unit kept start timestamp $before"
}

survives_reboot() {
  local bins=${built[1]} out
  halt
  up "$(<"$state/vm")" || return
  out=$(remote_bash "$bins" <<'SH'
bins=$1
unit=$(systemctl list-units --all --plain --no-legend "emulate*.service" | awk '{print $1}' | head -n 1)
if [[ -z $unit ]]; then
  echo "missing emulate unit after reboot" >&2
  exit 1
fi
for _ in $(seq 50); do
  [[ $(systemctl is-active "$unit") == active ]] && break
  sleep 0.1
done
[[ $(systemctl is-active "$unit") == active ]]
grep -Fx enabled /proc/sys/fs/binfmt_misc/aarch64-linux
flags=$(sed -n 's/^flags: //p' /proc/sys/fs/binfmt_misc/aarch64-linux)
[[ $flags == *F* && $flags == *C* ]]
got=$("$bins/bin/arm64-id")
[[ $got == "arm64-uid=1000 euid=1000 gid=100 egid=100 token=42" ]]
nix config show extra-platforms | grep -qw aarch64-linux
echo agos-emulate-reboot-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-emulate-reboot-ok <<<"$out" || { echo "survives_reboot ended early" >&2; return 1; }
}

undo_while_running_and_after() {
  local bins=${built[1]} out
  # Start an arm64 process that waits 4 s before writing finished-42, then undo while it runs.
  out=$(remote_bash "$bins" <<'SH'
bins=$1
work=$(mktemp -d /tmp/agos-emu-undo.XXXXXX)
"$bins/bin/arm64-sleep" "$work/started" "$work/finished" </dev/null >"$work/out" 2>"$work/err" &
pid=$!
echo "$pid $work" > /tmp/agos-emu-undo.state
for _ in $(seq 50); do
  [[ -s $work/started ]] && break
  sleep 0.05
done
if [[ ! -s $work/started ]]; then
  echo "arm64-sleep did not create $work/started:" >&2
  cat "$work/err" >&2 || true
  exit 1
fi
grep -Fx started-42 "$work/started"
echo agos-emulate-sleeping
SH
) || { echo "$out"; return 1; }
  grep -qx agos-emulate-sleeping <<<"$out" || { echo "arm64-sleep did not start" >&2; return 1; }

  # Undo must finish within the switch budget even while the arm64 process is still running.
  undo_within 15 || return

  # Roll back past the unrelated jq switch if needed so emulate is actually gone.
  if in_vm 'systemctl list-units --all --plain --no-legend "emulate*.service" | grep -q .' </dev/null; then
    undo_within 15 || return
  fi

  out=$(remote_bash "$bins" <<'SH'
bins=$1
read -r pid work < /tmp/agos-emu-undo.state
rm -f /tmp/agos-emu-undo.state
rootfs_root='' rootfs_agent=''
trap 'sudo rm -rf "$rootfs_root" "$work"; rm -rf "$rootfs_agent"; agos box rm </dev/null >/dev/null 2>&1 || true' EXIT

if [[ -e /proc/sys/fs/binfmt_misc/aarch64-linux ]]; then
  echo "aarch64-linux remained in binfmt_misc after undo" >&2
  exit 1
fi
if "$bins/bin/arm64-id" >/dev/null 2>&1; then
  echo "arm64-id still ran outside after undo" >&2
  exit 1
fi
if nix config show extra-platforms | grep -qw aarch64-linux; then
  echo "extra-platforms still contains aarch64-linux after undo" >&2
  exit 1
fi
err=$(mktemp)
if nix-build --no-out-link --option substitute false -E "derivation {
  name = \"agos-arm64-after-undo\";
  system = \"aarch64-linux\";
  builder = builtins.storePath \"$bins/bin/arm64-builder\";
  args = [ \"48\" ];
}" >/dev/null 2>"$err"; then
  rm -f "$err"
  echo "aarch64-linux derivation still built after undo" >&2
  exit 1
fi
if ! grep -Eq "Required system: 'aarch64-linux'|a 'aarch64-linux' with features" "$err"; then
  echo "unexpected nix-build error after undo:" >&2
  cat "$err" >&2
  rm -f "$err"
  exit 1
fi
rm -f "$err"

rootfs_root=$(mktemp -d /var/tmp/agos-emu-ru.XXXXXX)
rootfs_agent=$(mktemp -d /tmp/agos-emu-au.XXXXXX)
mkdir -p "$rootfs_root"/{dev,proc,sys,tmp} "$rootfs_agent"/{dev,proc,sys,tmp}
cp "$bins/bin/arm64-id" "$rootfs_root/arm64-id"
cp "$bins/bin/arm64-id" "$rootfs_agent/arm64-id"
chmod 0755 "$rootfs_root/arm64-id" "$rootfs_agent/arm64-id"
if sudo podman run --rm --network=none --rootfs "$rootfs_root" /arm64-id </dev/null >/dev/null 2>&1; then
  echo "arm64-id still ran in root container after undo" >&2
  exit 1
fi
if podman run --rm --network=none --rootfs "$rootfs_agent" /arm64-id </dev/null >/dev/null 2>&1; then
  echo "arm64-id still ran in agent container after undo" >&2
  exit 1
fi
cd ~/dev/app
if agos box run -- "$bins/bin/arm64-id" </dev/null >/dev/null 2>&1; then
  echo "arm64-id still ran in box after undo" >&2
  exit 1
fi

# The already-running arm64 process must finish cleanly after the undo.
for _ in $(seq 150); do
  kill -0 "$pid" 2>/dev/null || break
  sleep 0.1
done
if kill -0 "$pid" 2>/dev/null; then
  echo "arm64-sleep pid $pid did not finish after undo" >&2
  exit 1
fi
grep -Fx finished-42 "$work/finished"
echo agos-emulate-undo-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-emulate-undo-ok <<<"$out" || { echo "undo_while_running_and_after ended early" >&2; return 1; }
}

appimage_runs_on_machine() {
  local bins=${built[1]} out
  out=$(remote_bash "$bins" <<'SH'
bins=$1
if [[ ${APPIMAGE_EXTRACT_AND_RUN:-} != 1 ]]; then
  echo "expected APPIMAGE_EXTRACT_AND_RUN=1 in session, got '${APPIMAGE_EXTRACT_AND_RUN:-}'" >&2
  exit 1
fi
if [[ -d /proc/sys/fs/binfmt_misc ]]; then
  for f in /proc/sys/fs/binfmt_misc/*; do
    [[ $f == */register || $f == */status ]] && continue
    if grep -qi appimage "$f" 2>/dev/null; then
      echo "unexpected appimage entry in binfmt_misc: $f" >&2
      exit 1
    fi
  done
fi
got=$("$bins/bin/tiny.AppImage")
echo "appimage output: $got"
[[ $got == appimage-42 ]]

# Opposite: without APPIMAGE_EXTRACT_AND_RUN, the AppImage fails expecting FUSE.
err=$(mktemp)
trap 'rm -f "$err"' EXIT
if env -u APPIMAGE_EXTRACT_AND_RUN "$bins/bin/tiny.AppImage" >/dev/null 2>"$err"; then
  echo "expected tiny.AppImage to fail without APPIMAGE_EXTRACT_AND_RUN" >&2
  exit 1
fi
grep -qi 'FUSE\|APPIMAGE_EXTRACT_AND_RUN' "$err"
echo agos-emulate-appimage-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-emulate-appimage-ok <<<"$out" || { echo "appimage_runs_on_machine ended early" >&2; return 1; }
}

tests() {
  make_project || return
  know "${built[1]}" || return
  expect - "before emulate: arm64, containers, box and nix build fail" before_emulate
  expect - "emulate refuses empty, host, unknown, duplicate and bad systems" refusals_before_switch
  expect - "foreign binfmt_misc line with same name is protected" foreign_binfmt_protected
  expect U13 "emulate runs static arm64 outside, in root/agent containers and in a box" emulate_runs_arm64_everywhere
  expect U13 "emulate builds an aarch64-linux derivation with arm64 builder" emulate_builds_arm64_derivation
  expect - "setuid arm64 binary under flag C runs as owner" setuid_under_flag_c
  expect - "binfmt_misc line survives restart, stop and start" sigkill_and_restart
  expect - "unrelated switch keeps emulate service untouched" unrelated_switch_keeps_service
  expect - "emulate survives reboot" survives_reboot
  expect U13 "undo while arm64 runs finishes cleanly and removes emulation" undo_while_running_and_after
  expect U13 "tiny AppImage runs on the machine with no binfmt" appimage_runs_on_machine
}
