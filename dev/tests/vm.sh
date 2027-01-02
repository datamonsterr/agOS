# shellcheck shell=bash disable=SC2034,SC2154
# Virtual machines (U12): refusals, UEFI guest with base kernel, user networking on 127.0.0.1 only,
# unrelated switch keeping PID, throwaway VM via systemd-run --user, and host reboot persistence.
# shellcheck source=dev/tests/vm.bash
. dev/tests/vm.bash

refuse_pre_switch() { # LABEL PARTS_BLOOD PATTERN
  local label=$1 parts=$2 pattern=$3 before after rc=0
  before=$(in_vm 'readlink /run/current-system && cat /run/agos-live' </dev/null) || return
  apply_vm "$parts" "[]" 30 >"$state/vm-refused" 2>&1 || rc=$?
  if ((rc == 0)); then
    cat "$state/vm-refused" >&2
    echo "$label unexpectedly succeeded" >&2
    return 1
  fi
  if grep -q 'so this machine is back on' "$state/vm-refused"; then
    cat "$state/vm-refused" >&2
    echo "$label switched and rolled back instead of refusing before the switch" >&2
    return 1
  fi
  if ! grep -Eqi "$pattern" "$state/vm-refused"; then
    cat "$state/vm-refused" >&2
    echo "$label output did not match /$pattern/" >&2
    return 1
  fi
  after=$(in_vm 'readlink /run/current-system && cat /run/agos-live' </dev/null) || return
  if [[ $before != "$after" ]]; then
    echo "$label changed current-system or /run/agos-live" >&2
    return 1
  fi
  echo "--    refused $label"
}

refuses_bad_vm_names_and_inputs() {
  refuse_pre_switch "shell semicolon in name" "vm(\"a;id\", \"$work_dir/box.qcow2\", 256, [])" "a;id|name" || return
  refuse_pre_switch "command substitution in name" "vm(\"a\$\$(id)\", \"$work_dir/box.qcow2\", 256, [])" 'a\$\(id\)' || return
  refuse_pre_switch "systemd specifier in name" "vm(\"a%i\", \"$work_dir/box.qcow2\", 256, [])" "a%i|name" || return
  refuse_pre_switch "space in name" "vm(\"a b\", \"$work_dir/box.qcow2\", 256, [])" "a b|name" || return
  refuse_pre_switch "relative disk path" "vm(\"box\", \"relative.qcow2\", 256, [])" "relative\\.qcow2|disk" || return
  refuse_pre_switch "zero memory" "vm(\"box\", \"$work_dir/box.qcow2\", 0, [])" "memory|0" || return
}

guest_boots_uefi_and_networks() {
  apply_vm "vm(\"box\", \"$work_dir/box.qcow2\", 256, [$guest_port_a])" || return

  local body base_kernel out
  body=$(boot_box "$guest_port_a" 256 vm-box.service) || return
  echo "$body"

  base_kernel=$(in_vm 'uname -r' </dev/null) || return
  saved_boot=$(kv "$body" boot_id)
  saved_efivar=$(kv "$body" efivar)
  saved_marker=$(kv "$body" disk_marker)
  saved_mem_kb=$(kv "$body" mem_kb)
  [[ $(kv "$body" uefi) == "yes" ]] || { echo "guest did not boot over UEFI" >&2; return 1; }
  [[ $(kv "$body" kernel) == "$base_kernel" ]] || { echo "guest kernel $(kv "$body" kernel) != base $base_kernel" >&2; return 1; }
  [[ -n $saved_boot && $saved_efivar == "efi-persisted-$saved_boot" ]] || {
    echo "unexpected efivar '$saved_efivar' for boot '$saved_boot'" >&2
    return 1
  }
  [[ $saved_marker == "disk-marker-$saved_boot" ]] || {
    echo "unexpected disk_marker '$saved_marker' for boot '$saved_boot'" >&2
    return 1
  }

  # Guest must have called our test server over QEMU user-mode networking.
  wait_server_callback "boot_id=$saved_boot" 15 || return

  out=$(remote_bash "$guest_port_a" "$accel" <<'SH'
port=$1 accel=$2
user=$(systemctl show -P User vm-box.service)
cg=$(systemctl show -P ControlGroup vm-box.service)
pid=$(systemctl show -P MainPID vm-box.service)
[[ $user == "agent" ]] || { echo "expected User=agent, got $user" >&2; exit 1; }
[[ $cg == "/agos.slice/vm-box.service" ]] || { echo "unexpected ControlGroup=$cg" >&2; exit 1; }
[[ $pid =~ ^[1-9][0-9]*$ ]] || { echo "invalid MainPID=$pid" >&2; exit 1; }

qemu_cmd=$(tr '\0' ' ' <"/proc/$pid/cmdline")
echo "qemu_cmd=$qemu_cmd"
if grep -qE 'libvirt|swtpm' <<<"$qemu_cmd"; then
  echo "unexpected libvirt or swtpm in qemu cmdline" >&2
  exit 1
fi
if [[ $accel == kvm ]]; then
  if ! grep -qE '(-enable-kvm|accel=kvm|-accel kvm)' <<<"$qemu_cmd"; then
    echo "expected KVM acceleration when /dev/kvm is accessible to agent" >&2
    exit 1
  fi
fi

vars_file=$(find /var/lib/vm-box -maxdepth 2 -type f \( -name '*vars*' -o -name '*.fd' \) | head -n 1 || true)
[[ -n $vars_file ]] || { echo "no UEFI vars file found under /var/lib/vm-box" >&2; ls -la /var/lib/vm-box >&2; exit 1; }
[[ -w $vars_file ]] || { echo "UEFI vars file $vars_file is not writable by agent" >&2; exit 1; }
echo "VARS_FILE=$vars_file"

listeners=$(ss -Hltn "sport = :$port")
echo "listeners=$listeners"
if ! grep -qE "127\.0\.0\.1:$port\b" <<<"$listeners"; then
  echo "port $port is not listening on 127.0.0.1" >&2
  exit 1
fi
if grep -qE "(0\.0\.0\.0|\*|\[::\]):$port\b" <<<"$listeners"; then
  echo "port $port is exposed beyond 127.0.0.1: $listeners" >&2
  exit 1
fi
if sudo iptables -S agos-ports | grep -qE -- "--dport $port\b"; then
  echo "port $port should not be opened in agos-ports" >&2
  exit 1
fi
if sudo ip netns exec out curl -fsS --max-time 2 "http://192.0.2.1:$port/cgi-bin/info" >/dev/null 2>&1; then
  echo "port $port was reachable from out netns although only 127.0.0.1 was asked" >&2
  exit 1
fi

echo "MAIN_PID=$pid"
echo agos-vm-boot-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-vm-boot-ok <<<"$out" || { echo "boot check ended early" >&2; return 1; }
  saved_pid=$(kv "$out" MAIN_PID)
  [[ $saved_pid =~ ^[1-9][0-9]*$ ]] || { echo "missing MAIN_PID" >&2; return 1; }
}

unrelated_switch_keeps_pid() {
  # Switch changing only an unrelated file and adding qemu_kvm to packages for throwaway-vm.
  apply_vm "vm(\"box\", \"$work_dir/box.qcow2\", 256, [$guest_port_a]), Part { packages: [\"qemu_kvm\"], files: [File { path: \"/etc/agos-vm-note/note.txt\", text: \"unchanged-vm\\n\" }] }" || return
  local pid_after body_after
  pid_after=$(in_vm 'systemctl show -P MainPID vm-box.service' </dev/null) || return
  body_after=$(wait_guest_info "$guest_port_a" 15 vm-box.service) || return
  if [[ $pid_after != "$saved_pid" ]]; then
    echo "unrelated switch changed vm-box PID from $saved_pid to $pid_after" >&2
    return 1
  fi
  if [[ $(kv "$body_after" boot_id) != "$saved_boot" ]]; then
    echo "unrelated switch rebooted guest from $saved_boot to $(kv "$body_after" boot_id)" >&2
    return 1
  fi
  in_vm 'grep -Fxq unchanged-vm /etc/agos-vm-note/note.txt' </dev/null || return
}

throwaway_vm_and_host_restart() {
  # Start a throwaway guest using the two documented steps: qemu_kvm in packages, and systemd-run --user.
  local out
  out=$(remote_bash "$work_dir" "$throwaway_port" "$accel" <<'SH'
work_dir=$1 throwaway_port=$2 accel=$3
qemu_bin=$(command -v qemu-system-x86_64)
qemu_prefix=$(dirname "$(dirname "$qemu_bin")")
code=$(find "$qemu_prefix/share/qemu" -name 'edk2-x86_64-code.fd' | head -n 1)
vars_src=$(find "$qemu_prefix/share/qemu" -name 'edk2-i386-vars.fd' | head -n 1)
vars_copy="$work_dir/throwaway-vars.fd"
cp "$vars_src" "$vars_copy"
chmod 644 "$vars_copy"
accel_flag=(-accel tcg)
[[ $accel == kvm ]] && accel_flag=(-accel kvm)
systemctl --user stop throwaway-vm >/dev/null 2>&1 || true
systemctl --user reset-failed throwaway-vm >/dev/null 2>&1 || true
systemd-run --quiet --user --unit=throwaway-vm \
  "$qemu_bin" "${accel_flag[@]}" -m 256 -nographic \
  -drive if=pflash,format=raw,readonly=on,file="$code" \
  -drive if=pflash,format=raw,file="$vars_copy" \
  -drive file="$work_dir/throwaway.qcow2",format=qcow2,if=virtio \
  -nic user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:"$throwaway_port"-:18121
echo agos-vm-throwaway-started
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-vm-throwaway-started <<<"$out" || return 1

  local tb boot_timeout=60
  [[ $accel == tcg ]] && boot_timeout=120
  tb=$(wait_guest_info "$throwaway_port" "$boot_timeout" throwaway-vm.service) || {
    in_vm 'journalctl --user -u throwaway-vm -n 20 --no-pager </dev/null' || true
    return 1
  }
  echo "$tb"
  [[ $(kv "$tb" uefi) == "yes" ]] || { echo "throwaway guest did not boot over UEFI" >&2; return 1; }
  [[ $(kv "$tb" boot_id) != "$saved_boot" ]] || { echo "throwaway guest matched vm-box boot_id" >&2; return 1; }

  # Reboot the host VM: vm-box must come back with its UEFI var and disk marker; throwaway-vm must be gone.
  local boot_before=$saved_boot
  halt
  up "$(<"$state/vm")" || return

  local body_after
  body_after=$(boot_box "$guest_port_a" 256 vm-box.service) || return
  echo "$body_after"
  [[ $(kv "$body_after" boot_id) != "$boot_before" ]] || { echo "vm-box boot_id did not change across host reboot" >&2; return 1; }
  [[ $(kv "$body_after" uefi) == "yes" ]] || { echo "vm-box did not boot over UEFI after host reboot" >&2; return 1; }
  [[ $(kv "$body_after" efivar) == "$saved_efivar" ]] || {
    echo "UEFI var did not survive host reboot: expected '$saved_efivar', got '$(kv "$body_after" efivar)'" >&2
    return 1
  }
  [[ $(kv "$body_after" disk_marker) == "$saved_marker" ]] || {
    echo "disk marker did not survive host reboot: expected '$saved_marker', got '$(kv "$body_after" disk_marker)'" >&2
    return 1
  }

  if in_vm 'systemctl --user is-active throwaway-vm' </dev/null >/dev/null 2>&1; then
    echo "throwaway-vm is still active after host reboot" >&2
    return 1
  fi
  if in_vm "curl -fsS --max-time 1 http://127.0.0.1:$throwaway_port/cgi-bin/info" </dev/null >/dev/null 2>&1; then
    echo "throwaway-vm port $throwaway_port still answers after host reboot" >&2
    return 1
  fi
}

tests() {
  expect - "tiny UEFI guest fixtures and local test server prepare offline" setup_vm_fixtures 1
  expect - "bad vm names, relative disk and zero memory are refused before switching" refuses_bad_vm_names_and_inputs
  expect - "guest boots base kernel over UEFI, calls test server and answers on 127.0.0.1 only" guest_boots_uefi_and_networks
  expect - "unrelated switch keeps guest PID and boot_id" unrelated_switch_keeps_pid
  expect - "throwaway VM runs via systemd-run --user and is gone while vm-box returns after host reboot" throwaway_vm_and_host_restart
  expect U12 "start a virtual machine with $accel, UEFI and a network, and throw it away or have it back after a restart" all_passed
  cleanup_vm_fixtures
}
