# shellcheck shell=bash disable=SC2034,SC2154
# Virtual machines (U12): /dev/kvm hidden TCG fallback, normal quick ACPI poweroff,
# and deaf guest waiting ~60 s before forced stop.
# shellcheck source=dev/tests/vm.bash
. dev/tests/vm.bash

no_kvm_fallback_check() {
  apply_vm "vm(\"box\", \"$work_dir/box.qcow2\", 256, [$guest_port_a])" || return
  local out
  out=$(remote_bash "$work_dir" "$fallback_port" "$guest_port_a" <<'SH'
work_dir=$1 fallback_port=$2 old_port=$3
raw_exec=$(systemctl cat vm-box.service | sed -n 's/^ExecStart=//p' | head -n 1)
[[ -n $raw_exec ]] || { echo "could not read ExecStart of vm-box.service" >&2; exit 1; }
path_env=$(systemctl show -P Environment vm-box.service | tr ' ' '\n' | sed -n 's/^PATH=//p' | head -n 1)
unit=agos-vm-nokvm-test
sudo systemctl stop "$unit" >/dev/null 2>&1 || true
sudo systemctl reset-failed "$unit" >/dev/null 2>&1 || true
state_dir=$(mktemp -d /var/tmp/agos-vm-nokvm.XXXXXX)

# Rewrite only the disk path, host-side forwarded port, and systemd %S/STATE_DIRECTORY.
cmd=${raw_exec//"$work_dir/box.qcow2"/"$work_dir/fallback.qcow2"}
cmd=${cmd//127.0.0.1:$old_port-:/127.0.0.1:$fallback_port-:}
cmd=${cmd//"%S/vm-box"/"$state_dir"}
cmd=${cmd//'${STATE_DIRECTORY}'/"$state_dir"}
cmd=${cmd//'$STATE_DIRECTORY'/"$state_dir"}
if [[ $cmd == /bin/sh\ -c\ \"*\" ]]; then
  inner=${cmd#/bin/sh -c \"}
  inner=${inner%\"}
  inner=${inner//\\\"/\"}
  inner=${inner//\\\\/\\}
  inner=${inner//\\n/$'\n'}
  inner=${inner//\$\$/\$}
  cmd=$inner
fi

{
  printf 'if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then echo KVM_STILL_VISIBLE >&2; exit 1; fi\n'
  printf '%s\n' "$cmd"
} >"$state_dir/run.sh"
chmod 755 "$state_dir/run.sh"

sudo systemd-run --quiet --unit="$unit" \
  -p User=agent \
  -p InaccessiblePaths=/dev/kvm \
  -p WorkingDirectory="$state_dir" \
  -p Environment="PATH=$path_env" \
  -p Environment="STATE_DIRECTORY=$state_dir" \
  /bin/sh "$state_dir/run.sh"

ok=0
for _ in $(seq 1 150); do
  if curl -fsS --max-time 1 "http://127.0.0.1:$fallback_port/cgi-bin/info" 2>/dev/null | grep -Fxq guest=ok; then
    ok=1
    break
  fi
  if [[ $(systemctl show -P ActiveState "$unit" 2>/dev/null || echo failed) != active ]]; then
    break
  fi
  sleep 0.5
done
main_pid=$(systemctl show -P MainPID "$unit" 2>/dev/null || echo 0)
if [[ $main_pid =~ ^[1-9][0-9]*$ ]]; then
  qcmd=$(tr '\0' ' ' <"/proc/$main_pid/cmdline" 2>/dev/null || true)
  echo "nokvm_cmdline=$qcmd"
  if grep -qE '(-enable-kvm|accel=kvm|-accel kvm)' <<<"$qcmd"; then
    sudo systemctl stop "$unit" >/dev/null 2>&1 || true
    rm -rf "$state_dir"
    echo "expected TCG fallback when /dev/kvm is inaccessible, got KVM flag: $qcmd" >&2
    exit 1
  fi
fi
# Stop early once TCG cmdline is verified or guest responded.
if [[ $ok != 1 ]]; then
  sudo journalctl -b -u "$unit" -n 20 --no-pager >&2 || true
  tail -n 40 "$state_dir"/*.log 2>/dev/null >&2 || true
  sudo systemctl stop "$unit" >/dev/null 2>&1 || true
  rm -rf "$state_dir"
  echo "vm-box start command did not boot under TCG with /dev/kvm inaccessible" >&2
  exit 1
fi
sudo systemctl stop "$unit" >/dev/null 2>&1 || true
rm -rf "$state_dir"
echo agos-vm-nokvm-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-vm-nokvm-ok <<<"$out" || { echo "nokvm check ended early" >&2; return 1; }
}

stop_normal_and_deaf_guest() {
  local start_s elapsed deaf_body
  # Replace vm-box with vm-deaf: vm-box listens to ACPI power button so it must stop quickly (< 35 s).
  boot_box "$guest_port_a" 256 vm-box.service >/dev/null || return
  start_s=$SECONDS
  apply_vm "vm(\"deaf\", \"$work_dir/deaf.qcow2\", 256, [$deaf_port])" || return
  elapsed=$((SECONDS - start_s))
  echo "--    normal guest stop + deaf guest apply took ${elapsed}s"
  if ((elapsed > 35)); then
    echo "normal guest did not stop quickly on ACPI power button (${elapsed}s)" >&2
    return 1
  fi

  deaf_body=$(boot_box "$deaf_port" 256 vm-deaf.service) || return
  [[ $(kv "$deaf_body" ignore_power) == "1" ]] || { echo "deaf guest is not ignoring power button" >&2; return 1; }

  # Remove vm-deaf: must wait ~60 s for ACPI power button, then force-stop without hanging or failing.
  start_s=$SECONDS
  apply_vm "" "[]" 90 || {
    echo "removing deaf guest failed (check activate.sh timeout 60 vs TimeoutStopSec=60)" >&2
    return 1
  }
  elapsed=$((SECONDS - start_s))
  echo "--    deaf guest stop took ${elapsed}s"
  if ((elapsed < 50)); then
    echo "deaf guest stopped in ${elapsed}s instead of waiting ~60 s for ACPI poweroff" >&2
    return 1
  fi
  if ((elapsed > 80)); then
    echo "deaf guest stop took too long: ${elapsed}s" >&2
    return 1
  fi
  if in_vm "pgrep -f 'qemu.*deaf\.qcow2'" </dev/null >/dev/null 2>&1; then
    echo "deaf guest qemu process is still running after removal" >&2
    return 1
  fi
  if in_vm "curl -fsS --max-time 1 http://127.0.0.1:$deaf_port/cgi-bin/info" </dev/null >/dev/null 2>&1; then
    echo "deaf guest port $deaf_port still answers after removal" >&2
    return 1
  fi
}

tests() {
  expect - "tiny UEFI guest fixtures prepare offline" setup_vm_fixtures 0
  expect - "with /dev/kvm hidden from agent, QEMU falls back to TCG and boots" no_kvm_fallback_check
  expect - "normal guest stops quickly on power button and deaf guest stops after waiting ~60 s" stop_normal_and_deaf_guest
  cleanup_vm_fixtures
}
