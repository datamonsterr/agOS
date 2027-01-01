# shellcheck shell=bash disable=SC2034,SC2154
# Phone testing (ADB / usbmuxd / udev), device groups, ARM64 binfmt, and opt-in box devices.
builds=()
# shellcheck source=dev/tests/trace.bash
. dev/tests/trace.bash

agent_groups() {
  local groups
  groups=$(in_vm 'id -nG agent')
  echo "agent groups: $groups"
  for g in wheel kvm video render plugdev adbusers dialout; do
    grep -qw "$g" <<<"$groups" || { echo "missing group: $g"; return 1; }
  done
}

android_udev_rules() {
  in_vm 'set -e
    grep -q "GROUP=\"adbusers\"" /etc/udev/rules.d/99-local.rules
    grep -q "idVendor.*18d1" /etc/udev/rules.d/99-local.rules
    grep -q "ff4201" /etc/udev/rules.d/99-local.rules
    grep -q "ID_DEBUG_APPLIANCE" /etc/udev/rules.d/70-uaccess.rules
    udevadm verify --resolve-names=late --no-style /etc/udev/rules.d'
}

usbmuxd_on_demand() {
  in_vm 'set -e
    systemctl cat usbmuxd.service | grep -q "usbmuxd --user usbmux --systemd"
    state=$(systemctl is-active usbmuxd.service || true)
    echo "usbmuxd.service state at boot: $state"
    [[ $state == inactive ]]
    ! systemctl is-enabled usbmuxd.service >/dev/null 2>&1
    grep -q "ENV{SYSTEMD_WANTS}=\"usbmuxd.service\"" /etc/udev/rules.d/99-local.rules
    grep -q "5ac/12\[9a\]" /etc/udev/rules.d/99-local.rules
    grep -q "ACTION==\"remove\".*usbmuxd -x" /etc/udev/rules.d/99-local.rules
    test_out=$(udevadm test-builtin path_id /devices 2>&1 || true)
    true'
}

binfmt_runs_arm64() {
  in_vm 'set -e
    cat /proc/sys/fs/binfmt_misc/aarch64-linux
    grep -qx enabled /proc/sys/fs/binfmt_misc/aarch64-linux
    grep -q "^flags: .*P" /proc/sys/fs/binfmt_misc/aarch64-linux
    grep -q "^flags: .*F" /proc/sys/fs/binfmt_misc/aarch64-linux
    out=$(python3 - <<'\''PY'\''
import os, stat, struct, subprocess, tempfile
vaddr = 0x400000
ehdr = struct.pack("<16sHHIQQQIHHHHHH",
    b"\x7fELF\x02\x01\x01" + b"\x00"*9, 2, 183, 1, vaddr + 120, 64, 0, 0, 64, 56, 1, 0, 0, 0)
code = struct.pack("<8I",
    0xD2800020, # mov x0, #1
    0x100000E1, # adr x1, msg (+28)
    0xD2800102, # mov x2, #8
    0xD2800808, # mov x8, #64 (write)
    0xD4000001, # svc #0
    0xD2800000, # mov x0, #0
    0xD2800BA8, # mov x8, #93 (exit)
    0xD4000001, # svc #0
) + b"arm64ok\n"
phdr = struct.pack("<IIQQQQQQ", 1, 5, 0, vaddr, vaddr, 120 + len(code), 120 + len(code), 0x1000)
with tempfile.NamedTemporaryFile(delete=False) as f:
    f.write(ehdr + phdr + code)
    path = f.name
os.chmod(path, os.stat(path).st_mode | stat.S_IEXEC)
try:
    print(subprocess.check_output([path], text=True).strip())
finally:
    os.unlink(path)
PY
)
    echo "arm64 output: $out"
    [[ $out == arm64ok ]]'
}

base_closure_under_limit() {
  in_vm 'set -e
    base=$(readlink /run/current-system/base)
    bytes=$(nix path-info -S "$base" | awk "{ print \$2 }")
    mb=$((bytes / 1000000))
    echo "$bytes bytes ($mb MB, limit 1800 MB)"
    ((mb > 500 && mb <= 1800))'
}

box_device_adb() {
  as_agent 'set -e
    python3 - <<'\''PY'\'' >/tmp/fake-adb.log 2>&1 &
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.settimeout(15)
s.bind(("127.0.0.1", 5037))
s.listen(4)
open("/tmp/fake-adb.ready", "w").close()
try:
    conn, _ = s.accept()
    conn.settimeout(15)
    data = conn.recv(64)
    if data == b"000chost:version":
        conn.sendall(b"OKAY00040029")
    else:
        conn.sendall(b"FAIL0003bad")
    conn.close()
finally:
    s.close()
PY
    adb_pid=$!
    trap '\''kill "$adb_pid" 2>/dev/null || true; wait "$adb_pid" 2>/dev/null || true; rm -f /tmp/fake-adb.ready /tmp/fake-adb.log'\'' EXIT
    for i in $(seq 50); do [[ -e /tmp/fake-adb.ready ]] && break; sleep 0.05; done
    [[ -e /tmp/fake-adb.ready ]] || { echo "fake adb listener did not start"; cat /tmp/fake-adb.log; exit 1; }
    rm -f /tmp/fake-adb.ready
    reply=$(agos box run --device adb -- python3 -c "
import os, socket
sock = os.environ[\"ADB_SERVER_SOCKET\"]
assert sock == \"localfilesystem:/run/box/adb.sock\", sock
with socket.socket(socket.AF_UNIX) as c:
    c.settimeout(10)
    c.connect(sock.split(\":\", 1)[1])
    c.sendall(b\"000chost:version\")
    print(c.recv(64).decode())
")
    wait "$adb_pid"
    trap - EXIT
    cat /tmp/fake-adb.log
    rm -f /tmp/fake-adb.log
    echo "adb reply: $reply"
    [[ $reply == OKAY00040029 ]]
    agos box rm'
}

box_device_running_rejects_new_device() {
  as_agent 'set -e
    agos box run -- true
    if agos box run --device adb -- true 2>/tmp/dev-err; then
      echo "expected error adding --device adb to running box"
      agos box rm
      exit 1
    fi
    cat /tmp/dev-err
    grep -q "already running without --device adb" /tmp/dev-err
    rm -f /tmp/dev-err
    agos box rm'
}

box_device_usbmux() {
  in_vm 'sudo rm -f /run/usbmuxd /tmp/fake-usbmux.ready /tmp/fake-usbmux.log /tmp/fake-usbmux.pid'
  in_vm 'sudo python3 - <<'\''PY'\'' >/tmp/fake-usbmux.log 2>&1 &
import os, socket
path = "/run/usbmuxd"
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(15)
s.bind(path)
os.chmod(path, 0o666)
s.listen(4)
open("/tmp/fake-usbmux.ready", "w").close()
try:
    for _ in range(2):
        conn, _ = s.accept()
        conn.settimeout(15)
        data = conn.recv(64)
        conn.sendall(b"echo:" + data)
        conn.close()
finally:
    s.close()
    if os.path.exists(path):
        os.unlink(path)
PY
    echo $! | sudo tee /tmp/fake-usbmux.pid >/dev/null
    for i in $(seq 50); do [[ -e /tmp/fake-usbmux.ready ]] && break; sleep 0.05; done
    [[ -e /tmp/fake-usbmux.ready ]] || { echo "fake usbmux listener did not start"; cat /tmp/fake-usbmux.log; exit 1; }
    sudo rm -f /tmp/fake-usbmux.ready'
  local rc=0
  as_agent 'set -e
    reply=$(agos box run --device usbmux -- python3 -c "
import socket
out = []
for p in (\"/run/usbmuxd\", \"/var/run/usbmuxd\"):
    with socket.socket(socket.AF_UNIX) as c:
        c.settimeout(10)
        c.connect(p)
        c.sendall(b\"ping\")
        out.append(c.recv(64).decode())
print(\",\".join(out))
")
    echo "usbmux reply: $reply"
    [[ $reply == echo:ping,echo:ping ]]
    agos box rm' || rc=1
  in_vm 'if [[ -s /tmp/fake-usbmux.pid ]]; then sudo kill "$(cat /tmp/fake-usbmux.pid)" 2>/dev/null || true; fi
    sudo rm -f /run/usbmuxd /tmp/fake-usbmux.ready /tmp/fake-usbmux.log /tmp/fake-usbmux.pid'
  return "$rc"
}

box_device_kvm_and_gpu() {
  as_agent 'set -e
    for dev in kvm gpu; do
      host_path=/dev/kvm
      [[ $dev == gpu ]] && host_path=/dev/dri
      if [[ -e $host_path ]]; then
        echo "$dev present on host -> checking box access"
        agos box --name "dev-$dev" run --device "$dev" -- test -e "$host_path"
        agos box --name "dev-$dev" rm
      else
        echo "$dev absent on host -> checking actionable error"
        if agos box --name "dev-$dev" run --device "$dev" -- true 2>/tmp/dev-err; then
          echo "expected error for missing $host_path"
          agos box --name "dev-$dev" rm
          exit 1
        fi
        cat /tmp/dev-err
        grep -q "$host_path" /tmp/dev-err
        rm -f /tmp/dev-err
      fi
    done'
}

box_default_fast_and_small() {
  as_agent 'set -e
    trap '\''agos box rm >/dev/null 2>&1 || true'\'' EXIT
    # Warm up Podman storage and skeleton copy once before measuring, as dev/tests/boxes.sh does.
    agos box rm >/dev/null 2>&1 || true
    agos box run -- true
    agos box rm
    start=${EPOCHREALTIME/./}
    agos box run -- true
    ms=$(((${EPOCHREALTIME/./} - start) / 1000))
    mb=$(agos box list | cut -f2 | cut -d" " -f1)
    echo "default box: ${ms} ms, ${mb} MB"
    test ! -e ~/.local/share/agos-box/live/*/devices
    ! systemctl --user list-units --plain --no-legend "agos-box-*-adb.service" | grep -q .
    ((ms <= 2000 && mb > 0 && mb <= 80))'
}

tests() {
  make_project
  expect - "agent belongs to device groups" agent_groups
  expect - "Android udev rules exist and pass udevadm verify" android_udev_rules
  expect - "usbmuxd is inactive at boot and udev-activated" usbmuxd_on_demand
  expect - "static ARM64 binfmt executes aarch64 binaries" binfmt_runs_arm64
  expect - "base closure stays within 1800 MB" base_closure_under_limit
  timed "base checks"
  # Warm up the shared Podman storage, skeleton and user session helpers before snapshotting.
  expect - "default box has no extra overhead or adb unit" box_default_fast_and_small
  trace "$state/before"
  expect - "box --device adb bridges host 127.0.0.1:5037 and cleans up" box_device_adb
  expect - "box rejects adding --device to a running box" box_device_running_rejects_new_device
  expect - "box --device usbmux mounts /run/usbmuxd and /var/run/usbmuxd" box_device_usbmux
  expect - "box --device kvm/gpu passes when present or errors clearly" box_device_kvm_and_gpu
  expect - "nothing is left behind after device boxes" nothing_left
  timed "box device checks"
}
