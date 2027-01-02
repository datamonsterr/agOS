# shellcheck shell=bash disable=SC2034,SC2154
# Shared helpers for dev/tests/vm.sh, vm-changes.sh and vm-stop.sh (U12).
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

dump_vm_diag() { # [UNIT]
  local unit=${1:-vm-box.service}
  local sdir="/var/lib/${unit%.service}"
  in_vm "systemctl show -P MainPID -P ActiveState -P SubState '$unit' 2>/dev/null || true;
    sudo journalctl -b -u '$unit' -n 25 --no-pager 2>/dev/null || true;
    sudo ls -la '$sdir' 2>/dev/null || true;
    sudo tail -n 60 '$sdir'/*.log 2>/dev/null || true;
    ps -ef | grep '[q]emu' || true" </dev/null || true
}

wait_guest_info() { # PORT TIMEOUT_SECS [UNIT]
  local port=$1 timeout=$2 unit=${3:-vm-box.service}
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
  dump_vm_diag "$unit" >&2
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

setup_vm_fixtures() { # [WITH_NET]
  local with_net=${1:-0}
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
  out=$(remote_bash "$guest_dir" "$qemu_dir" "$work_dir" "$server_port" "$server_log" "$server_unit" "$with_net" <<'SH'
guest_dir=$1 qemu_dir=$2 work_dir=$3 server_port=$4 server_log=$5 server_unit=$6 with_net=$7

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

if [[ $with_net == 1 ]]; then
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
fi

echo agos-vm-setup-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-vm-setup-ok <<<"$out" || { echo "setup ended early" >&2; return 1; }
  accel=$(kv "$out" ACCEL)
  [[ $accel == kvm || $accel == tcg ]] || { echo "could not determine accel: '$accel'" >&2; return 1; }
  echo "--    VM accelerator for agent: $accel"
}

boot_box() { # PORT MEMORY_MB [UNIT]
  local port=$1 mem=$2 unit=${3:-vm-box.service}
  local boot_timeout=110
  [[ $accel == tcg ]] && boot_timeout=120
  local body
  body=$(wait_guest_info "$port" "$boot_timeout" "$unit") || return 1
  printf '%s\n' "$body"
}

cleanup_vm_fixtures() {
  in_vm "systemctl --user stop '$server_unit' throwaway-vm agos-vm-port-holder >/dev/null 2>&1 || true; sudo systemctl stop agos-vm-nokvm-test >/dev/null 2>&1 || true; sudo ip netns del out >/dev/null 2>&1 || true; sudo ip link del in0 >/dev/null 2>&1 || true" </dev/null || true
}
