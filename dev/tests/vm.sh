# shellcheck shell=bash disable=SC2034,SC2154
# Virtual machines (U12): qemu-kvm, UEFI firmware with writable vars, user networking with
# 127.0.0.1-only forwarded ports, unrelated switch keeps PID, changed switch restarts,
# throwaway VM via systemd-run --user, persistent VM survives reboot while throwaway is gone,
# missing/shared disk and taken port refusals, SIGKILL recovery, /dev/kvm fallback, and deaf stop.
builds=(dev-vm-guest dev-qemu-kvm)

try=$state/try
work_dir=/home/agent/vm-test
server_port=18120
guest_port_a=18121
guest_port_b=18122
throwaway_port=18123
taken_port=18124
fallback_port=18125
deaf_port=18126
server_log=/var/tmp/agos-vm-server.log
server_unit=agos-vm-test-server
accel=unknown
saved_pid=
saved_boot=
saved_efivar=
saved_marker=
saved_mem_kb=
guest_dir=
qemu_dir=

all_passed() { ((failed == 0)); }

remote_bash() { # [ARGS...] ; script on stdin runs from a temp file so no command can eat it
  local qargs='' arg
  for arg in "$@"; do printf -v qargs '%s %q' "$qargs" "$arg"; done
  in_vm "f=\$(mktemp /tmp/agos-vm-test.XXXXXX); cat >\"\$f\"; r=0; bash -euo pipefail \"\$f\"$qargs </dev/null || r=\$?; rm -f \"\$f\"; exit \"\$r\""
}

write_vm_config() { # PARTS_BLOOD [PACKAGES_BLOOD]
  local parts=$1 pkgs=${2:-[]}
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  PARTS=$parts PKGS=$pkgs awk '
    !dp && /packages: / {
      if (ENVIRON["PKGS"] != "[]") { sub(/packages: .*/, "packages: " ENVIRON["PKGS"]) }
      print; dp=1; next
    }
    !do_ && /open_ports: / { print $0 ", parts: [" ENVIRON["PARTS"] "]"; do_=1; next }
    { print }
  ' "$try/config/machines.blood" >"$try/config/machines.blood.new"
  mv "$try/config/machines.blood.new" "$try/config/machines.blood"
}

apply_vm() { # PARTS_BLOOD [PACKAGES_BLOOD] [VM_TIMEOUT_SECS]
  local parts=$1 pkgs=${2:-[]} limit=${3:-}
  write_vm_config "$parts" "$pkgs" || return
  if [[ -z $limit ]]; then
    apply "$try" </dev/null
    return
  fi
  tar -C "$try" -c workspace.blood config schema compose |
    in_vm "rm -rf agos && mkdir agos && tar -C agos -xm && timeout $limit agos apply agos/config </dev/null"
}

kv() { # TEXT KEY
  awk -F= -v k="$2" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' <<<"$1"
}

wait_guest_info() { # PORT TIMEOUT_SECS
  local port=$1 timeout=$2
  local deadline=$((SECONDS + timeout)) body
  while ((SECONDS < deadline)); do
    if body=$(in_vm "curl -fsS --max-time 2 http://127.0.0.1:$port/cgi-bin/info" </dev/null 2>/dev/null) &&
      [[ $(kv "$body" guest) == "ok" ]]; then
      printf '%s\n' "$body"
      return 0
    fi
    sleep 0.5
  done
  echo "timed out waiting for guest on 127.0.0.1:$port after ${timeout}s" >&2
  return 1
}

wait_server_callback() { # MATCH TIMEOUT_SECS
  local match=$1 timeout=$2
  local deadline=$((SECONDS + timeout))
  while ((SECONDS < deadline)); do
    if in_vm "grep -Fq '$match' '$server_log' 2>/dev/null" </dev/null; then
      return 0
    fi
    sleep 0.5
  done
  echo "timed out waiting for test server callback matching '$match' after ${timeout}s" >&2
  in_vm "cat '$server_log' 2>/dev/null || true" </dev/null >&2 || true
  return 1
}

setup_vm_fixtures() {
  # Register host-built guest image and qemu_kvm in the VM store DB so apply works offline.
  know "${built[@]}" || return
  guest_dir=${built[0]}
  qemu_dir=${built[1]}
  [[ -s $guest_dir/guest.qcow2 && -s $guest_dir/guest-deaf.qcow2 ]] || {
    echo "missing built guest images in $guest_dir" >&2
    return 1
  }
  [[ -x $qemu_dir/bin/qemu-img ]] || {
    echo "missing qemu-img in $qemu_dir" >&2
    return 1
  }

  local out
  out=$(remote_bash "$guest_dir" "$qemu_dir" "$work_dir" "$server_port" "$server_log" "$server_unit" <<'SH'
guest_dir=$1 qemu_dir=$2 work_dir=$3 server_port=$4 server_log=$5 server_unit=$6

# Determine KVM vs TCG as agent (the user that runs vm() services).
if [[ -r /dev/kvm && -w /dev/kvm ]]; then
  echo "ACCEL=kvm"
else
  echo "ACCEL=tcg"
  if [[ -e /dev/kvm ]]; then
    echo "note: /dev/kvm exists but is not readable/writable by agent ($(id))" >&2
  fi
fi

# Verify qemu_kvm is not already installed on the bare base machine.
if command -v qemu-system-x86_64 >/dev/null 2>&1 || command -v qemu-kvm >/dev/null 2>&1; then
  echo "expected no qemu on base machine before config" >&2
  exit 1
fi

rm -rf "$work_dir"
mkdir -p "$work_dir"
for name in box deaf throwaway taken fallback; do
  base="$guest_dir/guest.qcow2"
  [[ $name == deaf ]] && base="$guest_dir/guest-deaf.qcow2"
  "$qemu_dir/bin/qemu-img" create -q -f qcow2 -F qcow2 -b "$base" "$work_dir/$name.qcow2"
done

# Start the local test HTTP server on 127.0.0.1:server_port (QEMU user net maps its host gateway to it).
rm -f "$server_log"
: >"$server_log"
systemctl --user stop "$server_unit" >/dev/null 2>&1 || true
systemctl --user reset-failed "$server_unit" >/dev/null 2>&1 || true
systemd-run --quiet --user --unit="$server_unit" python3 -c "
import http.server, sys
log_path = sys.argv[1]
port = int(sys.argv[2])
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(log_path, 'a') as f:
            f.write(self.path + '\n')
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b'server-ok-42\n')
    def log_message(self, *args):
        pass
http.server.ThreadingHTTPServer(('127.0.0.1', port), H).serve_forever()
" "$server_log" "$server_port"

for _ in $(seq 1 30); do
  if curl -fsS --max-time 1 "http://127.0.0.1:$server_port/probe" 2>/dev/null | grep -Fxq server-ok-42; then
    break
  fi
  sleep 0.1
done
curl -fsS --max-time 1 "http://127.0.0.1:$server_port/probe" | grep -Fxq server-ok-42

# Create an outside network namespace to prove 127.0.0.1 VM ports are not exposed externally.
sudo ip netns del out >/dev/null 2>&1 || true
sudo ip link del in0 >/dev/null 2>&1 || true
sudo sh -c 'ip netns add out && ip link add in0 type veth peer name out0 netns out &&
  ip addr add 192.0.2.1/24 dev in0 && ip link set in0 up &&
  ip -n out addr add 192.0.2.2/24 dev out0 && ip -n out link set out0 up'

echo agos-vm-setup-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-vm-setup-ok <<<"$out" || { echo "setup ended early" >&2; return 1; }
  accel=$(kv "$out" ACCEL)
  [[ $accel == kvm || $accel == tcg ]] || { echo "could not determine accel: '$accel'" >&2; return 1; }
  echo "--    VM accelerator for agent: $accel"
}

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

  local body boot_timeout=90 base_kernel out
  [[ $accel == tcg ]] && boot_timeout=120
  body=$(wait_guest_info "$guest_port_a" "$boot_timeout") || {
    in_vm 'sudo journalctl -b -u vm-box.service -n 30 --no-pager </dev/null; sudo tail -n 60 /var/lib/vm-box/*.log 2>/dev/null </dev/null || true' || true
    return 1
  }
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

# Inspect qemu process command line for accelerator and absence of libvirt/tpm.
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

# Verify a writable UEFI variables file exists inside the service StateDirectory.
vars_file=$(find /var/lib/vm-box -maxdepth 2 -type f \( -name '*vars*' -o -name '*.fd' \) | head -n 1 || true)
[[ -n $vars_file ]] || { echo "no UEFI vars file found under /var/lib/vm-box" >&2; ls -la /var/lib/vm-box >&2; exit 1; }
[[ -w $vars_file ]] || { echo "UEFI vars file $vars_file is not writable by agent" >&2; exit 1; }
echo "VARS_FILE=$vars_file"

# Port must bind only 127.0.0.1, have no firewall rule, and be unreachable from out netns.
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

unrelated_switch_keeps_pid_and_changed_switch_restarts() {
  # Switch changing only an unrelated file: VM must keep its exact PID and guest boot_id.
  apply_vm "vm(\"box\", \"$work_dir/box.qcow2\", 256, [$guest_port_a]), Part { files: [File { path: \"/etc/agos-vm-note/note.txt\", text: \"unchanged-vm\\n\" }] }" || return
  local pid_after body_after
  pid_after=$(in_vm 'systemctl show -P MainPID vm-box.service' </dev/null) || return
  body_after=$(wait_guest_info "$guest_port_a" 10) || return
  if [[ $pid_after != "$saved_pid" ]]; then
    echo "unrelated switch changed vm-box PID from $saved_pid to $pid_after" >&2
    return 1
  fi
  if [[ $(kv "$body_after" boot_id) != "$saved_boot" ]]; then
    echo "unrelated switch rebooted guest from $saved_boot to $(kv "$body_after" boot_id)" >&2
    return 1
  fi
  in_vm 'grep -Fxq unchanged-vm /etc/agos-vm-note/note.txt' </dev/null || return

  # Switch changing memory and port: VM must restart with new PID, more RAM, new port, and persisted efivar.
  apply_vm "vm(\"box\", \"$work_dir/box.qcow2\", 384, [$guest_port_b]), Part { files: [File { path: \"/etc/agos-vm-note/note.txt\", text: \"unchanged-vm\\n\" }] }" || return
  local pid_new body_new mem_new boot_timeout=90
  [[ $accel == tcg ]] && boot_timeout=120
  pid_new=$(in_vm 'systemctl show -P MainPID vm-box.service' </dev/null) || return
  if [[ $pid_new == "$saved_pid" ]]; then
    echo "changed switch kept vm-box PID $saved_pid instead of restarting" >&2
    return 1
  fi
  body_new=$(wait_guest_info "$guest_port_b" "$boot_timeout") || {
    in_vm 'sudo journalctl -b -u vm-box.service -n 30 --no-pager </dev/null; sudo tail -n 60 /var/lib/vm-box/*.log 2>/dev/null </dev/null || true' || true
    return 1
  }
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

missing_disk_dup_disk_and_taken_port() {
  local missing_disk="$work_dir/no-such-disk.qcow2" before after rc=0
  before=$(in_vm 'readlink /run/current-system' </dev/null) || return

  # Missing disk file must fail and roll back without creating the missing file.
  apply_vm "vm(\"box\", \"$work_dir/box.qcow2\", 384, [$guest_port_b]), vm(\"missing\", \"$missing_disk\", 256, [])" "[]" 45 >"$state/vm-missing" 2>&1 || rc=$?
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
  apply_vm "vm(\"box\", \"$work_dir/box.qcow2\", 384, [$guest_port_b]), vm(\"dup\", \"$work_dir/box.qcow2\", 256, [])" "[]" 45 >"$state/vm-dup" 2>&1 || rc=$?
  if ((rc == 0)); then
    cat "$state/vm-dup" >&2
    echo "second guest on same disk unexpectedly succeeded" >&2
    return 1
  fi
  after=$(in_vm 'readlink /run/current-system' </dev/null) || return
  [[ $after == "$before" ]] || { echo "duplicate disk did not roll back" >&2; return 1; }
  # vm-box must still be healthy with the same boot_id.
  local body_check
  body_check=$(wait_guest_info "$guest_port_b" 5) || return
  [[ $(kv "$body_check" boot_id) == "$saved_boot" ]] || { echo "duplicate disk disturbed running vm-box" >&2; return 1; }
  echo "--    duplicate disk refused and vm-box stayed up"

  # Port already taken on 127.0.0.1 must fail to start the guest.
  in_vm "systemd-run --quiet --user --unit=agos-vm-port-holder python3 -c \"import socket,time; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(('127.0.0.1',$taken_port)); s.listen(1); time.sleep(120)\"" </dev/null || return
  sleep 0.3
  rc=0
  apply_vm "vm(\"box\", \"$work_dir/box.qcow2\", 384, [$guest_port_b]), vm(\"taken\", \"$work_dir/taken.qcow2\", 256, [$taken_port])" "[]" 45 >"$state/vm-taken" 2>&1 || rc=$?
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

no_kvm_fallback_check() {
  # Verify running vm-box's actual start command with /dev/kvm hidden falls back to TCG cleanly.
  local out
  out=$(remote_bash "$work_dir" "$fallback_port" "$guest_port_b" <<'SH'
work_dir=$1 fallback_port=$2 old_port=$3
raw_exec=$(systemctl cat vm-box.service | sed -n 's/^ExecStart=//p' | head -n 1)
[[ -n $raw_exec ]] || { echo "could not read ExecStart of vm-box.service" >&2; exit 1; }
path_env=$(systemctl show -P Environment vm-box.service | tr ' ' '\n' | sed -n 's/^PATH=//p' | head -n 1)
unit=agos-vm-nokvm-test
sudo systemctl stop "$unit" >/dev/null 2>&1 || true
sudo systemctl reset-failed "$unit" >/dev/null 2>&1 || true
state_dir=$(mktemp -d /var/tmp/agos-vm-nokvm.XXXXXX)

# Rewrite only the disk path, host-side forwarded port, and systemd %S/STATE_DIRECTORY to isolated scratch paths.
cmd=${raw_exec//"$work_dir/box.qcow2"/"$work_dir/fallback.qcow2"}
cmd=${cmd//127.0.0.1:$old_port-:/127.0.0.1:$fallback_port-:}
cmd=${cmd//127.0.0.1:$((old_port - 1))-:/127.0.0.1:$fallback_port-:}
cmd=${cmd//"%S/vm-box"/"$state_dir"}
cmd=${cmd//'${STATE_DIRECTORY}'/"$state_dir"}
cmd=${cmd//'$STATE_DIRECTORY'/"$state_dir"}
# Unescape systemd ExecStart quoting for /bin/sh -c "..."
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
for _ in $(seq 1 60); do
  if curl -fsS --max-time 2 "http://127.0.0.1:$fallback_port/cgi-bin/info" 2>/dev/null | grep -Fxq guest=ok; then
    ok=1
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
sudo systemctl stop "$unit" >/dev/null 2>&1 || true
rm -rf "$state_dir"
if [[ $ok != 1 ]]; then
  sudo journalctl -b -u "$unit" -n 20 --no-pager >&2 || true
  tail -n 40 "$state_dir"/*.log 2>/dev/null >&2 || true
  echo "vm-box start command did not boot under TCG with /dev/kvm inaccessible" >&2
  exit 1
fi
echo agos-vm-nokvm-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-vm-nokvm-ok <<<"$out" || { echo "nokvm check ended early" >&2; return 1; }
}

sigkill_qemu_recovers_and_keeps_disk() {
  local pid_before pid_after body boot_timeout=90
  [[ $accel == tcg ]] && boot_timeout=120
  pid_before=$(in_vm 'systemctl show -P MainPID vm-box.service' </dev/null) || return
  [[ $pid_before =~ ^[1-9][0-9]*$ ]] || { echo "bad pid before SIGKILL: $pid_before" >&2; return 1; }

  # Kill the QEMU process directly (not just a wrapper shell).
  in_vm "qp=\$(pgrep -f 'qemu.*box\.qcow2' | head -n 1 || echo '$pid_before'); sudo kill -KILL \"\$qp\"" </dev/null || return

  # systemd must restart vm-box with a new PID and intact disk data.
  local deadline=$((SECONDS + boot_timeout))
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
  body=$(wait_guest_info "$guest_port_b" "$boot_timeout") || return
  [[ $(kv "$body" disk_marker) == "$saved_marker" ]] || {
    echo "disk marker lost after SIGKILL: expected '$saved_marker', got '$(kv "$body" disk_marker)'" >&2
    return 1
  }
  [[ $(kv "$body" efivar) == "$saved_efivar" ]] || {
    echo "UEFI var lost after SIGKILL: expected '$saved_efivar', got '$(kv "$body" efivar)'" >&2
    return 1
  }
  in_vm "$qemu_dir/bin/qemu-img check -U '$work_dir/box.qcow2'" </dev/null || return
  saved_pid=$pid_after
  saved_boot=$(kv "$body" boot_id)
}

throwaway_vm_and_host_restart() {
  # Start a throwaway guest using the two documented steps: qemu_kvm in packages, and systemd-run --user.
  apply_vm "vm(\"box\", \"$work_dir/box.qcow2\", 384, [$guest_port_b]), Part { packages: [\"qemu_kvm\"], files: [File { path: \"/etc/agos-vm-note/note.txt\", text: \"unchanged-vm\\n\" }] }" || return
  local out boot_timeout=90
  [[ $accel == tcg ]] && boot_timeout=120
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

  local tb
  tb=$(wait_guest_info "$throwaway_port" "$boot_timeout") || {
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
  body_after=$(wait_guest_info "$guest_port_b" "$boot_timeout") || {
    in_vm 'sudo journalctl -b -u vm-box.service -n 30 --no-pager </dev/null' || true
    return 1
  }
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

  # Throwaway VM must be gone after the host restart.
  if in_vm 'systemctl --user is-active throwaway-vm' </dev/null >/dev/null 2>&1; then
    echo "throwaway-vm is still active after host reboot" >&2
    return 1
  fi
  if in_vm "curl -fsS --max-time 1 http://127.0.0.1:$throwaway_port/cgi-bin/info" </dev/null >/dev/null 2>&1; then
    echo "throwaway-vm port $throwaway_port still answers after host reboot" >&2
    return 1
  fi
}

stop_normal_and_deaf_guest() {
  local boot_timeout=90 start_s elapsed
  [[ $accel == tcg ]] && boot_timeout=120

  # Replace vm-box with vm-deaf: vm-box listens to ACPI power button so it must stop quickly (< 45 s).
  start_s=$SECONDS
  apply_vm "vm(\"deaf\", \"$work_dir/deaf.qcow2\", 256, [$deaf_port])" || return
  elapsed=$((SECONDS - start_s))
  echo "--    normal guest stop + deaf guest apply took ${elapsed}s"
  if ((elapsed > 45)); then
    echo "normal guest did not stop quickly on ACPI power button (${elapsed}s)" >&2
    return 1
  fi

  local deaf_body
  deaf_body=$(wait_guest_info "$deaf_port" "$boot_timeout") || return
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

cleanup_vm_fixtures() {
  in_vm "systemctl --user stop '$server_unit' throwaway-vm agos-vm-port-holder >/dev/null 2>&1 || true; sudo systemctl stop agos-vm-nokvm-test >/dev/null 2>&1 || true; sudo ip netns del out >/dev/null 2>&1 || true; sudo ip link del in0 >/dev/null 2>&1 || true" </dev/null || true
}

tests() {
  expect - "tiny UEFI guest fixtures and local test server prepare offline" setup_vm_fixtures
  expect - "bad vm names, relative disk and zero memory are refused before switching" refuses_bad_vm_names_and_inputs
  expect - "guest boots base kernel over UEFI, calls test server and answers on 127.0.0.1 only" guest_boots_uefi_and_networks
  expect - "unrelated switch keeps guest PID and changed switch restarts with new memory and port" unrelated_switch_keeps_pid_and_changed_switch_restarts
  expect - "missing disk, duplicate disk and taken port fail cleanly and keep vm-box up" missing_disk_dup_disk_and_taken_port
  expect - "with /dev/kvm hidden from agent, QEMU falls back to TCG and boots" no_kvm_fallback_check
  expect - "SIGKILL of qemu restarts vm-box and leaves the disk intact" sigkill_qemu_recovers_and_keeps_disk
  expect - "throwaway VM runs via systemd-run --user and is gone while vm-box returns after host reboot" throwaway_vm_and_host_restart
  expect - "normal guest stops quickly on power button and deaf guest stops after waiting ~60 s" stop_normal_and_deaf_guest
  expect U12 "start a virtual machine with $accel, UEFI and a network, and throw it away or have it back after a restart" all_passed
  cleanup_vm_fixtures
}
