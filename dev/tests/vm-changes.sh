# shellcheck shell=bash disable=SC2034,SC2154
# Virtual machines (U12): missing/shared disk and taken port, changed memory/port switch,
# and SIGKILL recovery with intact disk and UEFI variables.
# shellcheck source=dev/tests/vm.bash
. dev/tests/vm.bash

guest_boots_for_changes() {
  apply_vm "vm(\"box\", \"$work_dir/box.qcow2\", 256, [$guest_port_a])" || return
  local body
  body=$(boot_box "$guest_port_a" 256 vm-box.service) || return
  saved_pid=$(in_vm 'systemctl show -P MainPID vm-box.service' </dev/null) || return
  saved_boot=$(kv "$body" boot_id)
  saved_efivar=$(kv "$body" efivar)
  saved_marker=$(kv "$body" disk_marker)
  saved_mem_kb=$(kv "$body" mem_kb)
  [[ $saved_pid =~ ^[1-9][0-9]*$ && -n $saved_boot && $saved_efivar == "efi-persisted-$saved_boot" ]] || {
    echo "unexpected initial guest state: pid=$saved_pid boot=$saved_boot efivar=$saved_efivar" >&2
    return 1
  }
}

missing_disk_dup_disk_and_taken_port() {
  local missing_disk="$work_dir/no-such-disk.qcow2" before after rc=0
  before=$(in_vm 'readlink /run/current-system' </dev/null) || return

  # Missing disk file must fail and roll back without creating the missing file.
  apply_vm "vm(\"box\", \"$work_dir/box.qcow2\", 256, [$guest_port_a]), vm(\"missing\", \"$missing_disk\", 256, [])" "[]" 30 >"$state/vm-missing" 2>&1 || rc=$?
  if ((rc == 0)); then
    cat "$state/vm-missing" >&2
    echo "missing disk unexpectedly succeeded" >&2
    return 1
  fi
  in_vm "if test -e '$missing_disk'; then echo 'missing disk was created'; exit 1; fi" </dev/null || return
  after=$(in_vm 'readlink /run/current-system' </dev/null) || return
  [[ $after == "$before" ]] || { echo "missing disk did not roll back" >&2; return 1; }
  echo "--    missing disk failed and rolled back"

  # Disk already in use by vm-box must fail to start a second guest.
  rc=0
  apply_vm "vm(\"box\", \"$work_dir/box.qcow2\", 256, [$guest_port_a]), vm(\"dup\", \"$work_dir/box.qcow2\", 256, [])" "[]" 30 >"$state/vm-dup" 2>&1 || rc=$?
  if ((rc == 0)); then
    cat "$state/vm-dup" >&2
    echo "second guest on same disk unexpectedly succeeded" >&2
    return 1
  fi
  after=$(in_vm 'readlink /run/current-system' </dev/null) || return
  [[ $after == "$before" ]] || { echo "duplicate disk did not roll back" >&2; return 1; }
  local body_check
  body_check=$(wait_guest_info "$guest_port_a" 10 vm-box.service) || return
  [[ $(kv "$body_check" boot_id) == "$saved_boot" ]] || { echo "duplicate disk disturbed running vm-box" >&2; return 1; }
  echo "--    duplicate disk refused and vm-box stayed up"

  # Port already taken on 127.0.0.1 must fail to start the guest.
  in_vm "systemd-run --quiet --user --unit=agos-vm-port-holder python3 -c \"import socket,time; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(('127.0.0.1',$taken_port)); s.listen(1); time.sleep(60)\"" </dev/null || return
  sleep 0.3
  rc=0
  apply_vm "vm(\"box\", \"$work_dir/box.qcow2\", 256, [$guest_port_a]), vm(\"taken\", \"$work_dir/taken.qcow2\", 256, [$taken_port])" "[]" 30 >"$state/vm-taken" 2>&1 || rc=$?
  in_vm 'systemctl --user stop agos-vm-port-holder >/dev/null 2>&1 || true' </dev/null || true
  if ((rc == 0)); then
    cat "$state/vm-taken" >&2
    echo "taken port unexpectedly succeeded" >&2
    return 1
  fi
  after=$(in_vm 'readlink /run/current-system' </dev/null) || return
  [[ $after == "$before" ]] || { echo "taken port did not roll back" >&2; return 1; }
  echo "--    taken port failed and rolled back"
}

changed_switch_restarts_with_new_memory_and_port() {
  apply_vm "vm(\"box\", \"$work_dir/box.qcow2\", 384, [$guest_port_b])" || return
  local pid_new body_new mem_new
  pid_new=$(in_vm 'systemctl show -P MainPID vm-box.service' </dev/null) || return
  if [[ $pid_new == "$saved_pid" ]]; then
    echo "changed switch kept vm-box PID $saved_pid instead of restarting" >&2
    return 1
  fi
  body_new=$(boot_box "$guest_port_b" 384 vm-box.service) || return
  echo "$body_new"
  if in_vm "curl -fsS --max-time 1 http://127.0.0.1:$guest_port_a/cgi-bin/info" </dev/null >/dev/null 2>&1; then
    echo "old forwarded port $guest_port_a still answers after switch to $guest_port_b" >&2
    return 1
  fi
  mem_new=$(kv "$body_new" mem_kb)
  if ((mem_new <= saved_mem_kb + 20000)); then
    echo "expected guest memory to rise after 256->384 MB switch: $saved_mem_kb -> $mem_new KB" >&2
    return 1
  fi
  if [[ $(kv "$body_new" efivar) != "$saved_efivar" ]]; then
    echo "UEFI variable did not persist across VM restart: expected '$saved_efivar', got '$(kv "$body_new" efivar)'" >&2
    return 1
  fi
  if [[ $(kv "$body_new" disk_marker) != "$saved_marker" ]]; then
    echo "disk marker did not persist across VM restart: expected '$saved_marker', got '$(kv "$body_new" disk_marker)'" >&2
    return 1
  fi
  saved_pid=$pid_new
  saved_boot=$(kv "$body_new" boot_id)
  saved_mem_kb=$mem_new
}

sigkill_qemu_recovers_and_keeps_disk() {
  local pid_before pid_after body
  pid_before=$(in_vm 'systemctl show -P MainPID vm-box.service' </dev/null) || return
  [[ $pid_before =~ ^[1-9][0-9]*$ ]] || { echo "bad pid before SIGKILL: $pid_before" >&2; return 1; }

  in_vm "qp=\$(pgrep -f 'qemu.*box\.qcow2' | head -n 1 || echo '$pid_before'); sudo kill -KILL \"\$qp\"" </dev/null || return

  local deadline=$((SECONDS + 30))
  while ((SECONDS < deadline)); do
    pid_after=$(in_vm 'systemctl show -P MainPID vm-box.service' </dev/null 2>/dev/null || echo 0)
    if [[ $pid_after =~ ^[1-9][0-9]*$ && $pid_after != "$pid_before" ]]; then
      break
    fi
    sleep 0.5
  done
  [[ $pid_after =~ ^[1-9][0-9]*$ && $pid_after != "$pid_before" ]] || {
    echo "vm-box did not restart after SIGKILL (was $pid_before, now $pid_after)" >&2
    return 1
  }
  body=$(boot_box "$guest_port_b" 384 vm-box.service) || return
  [[ $(kv "$body" disk_marker) == "$saved_marker" ]] || {
    echo "disk marker lost after SIGKILL: expected '$saved_marker', got '$(kv "$body" disk_marker)'" >&2
    return 1
  }
  [[ $(kv "$body" efivar) == "$saved_efivar" ]] || {
    echo "UEFI var lost after SIGKILL: expected '$saved_efivar', got '$(kv "$body" efivar)'" >&2
    return 1
  }
  in_vm "$qemu_dir/bin/qemu-img check -U '$work_dir/box.qcow2'" </dev/null || return
}

tests() {
  expect - "tiny UEFI guest fixtures prepare offline" setup_vm_fixtures 0
  expect - "guest boots over UEFI for change and recovery checks" guest_boots_for_changes
  expect - "missing disk, duplicate disk and taken port fail cleanly and keep vm-box up" missing_disk_dup_disk_and_taken_port
  expect - "changed switch restarts vm-box with new memory, port and persisted UEFI var" changed_switch_restarts_with_new_memory_and_port
  expect - "SIGKILL of qemu restarts vm-box and leaves the disk intact" sigkill_qemu_recovers_and_keeps_disk
  cleanup_vm_fixtures
}
