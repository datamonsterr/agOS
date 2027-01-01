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
    grep -q "DEVTYPE.*usb_device.*18d1" /etc/udev/rules.d/99-local.rules
    grep -q "ff4201" /etc/udev/rules.d/99-local.rules
    grep -q "ID_DEBUG_APPLIANCE" /etc/udev/rules.d/70-uaccess.rules
    udevadm verify --resolve-names=late --no-style /etc/udev/rules.d'
}

usbmuxd_on_demand() {
  in_vm 'set -e
    trap '\''sudo systemctl stop usbmuxd.service >/dev/null 2>&1 || true'\'' EXIT
    exec_line=$(systemctl show -p ExecStart --value usbmuxd.service)
    echo "usbmuxd ExecStart: $exec_line"
    grep -q "usbmuxd --user usbmux --systemd" <<<"$exec_line"
    bin=$(sed -n "s/.*path=\([^ ;]*\).*/\1/p" <<<"$exec_line")
    [[ -x $bin ]] || { echo "missing usbmuxd binary: $bin"; exit 1; }
    "$bin" --version
    state=$(systemctl is-active usbmuxd.service || true)
    echo "usbmuxd.service state at boot: $state"
    [[ $state == inactive ]]
    enabled=$(systemctl is-enabled usbmuxd.service 2>/dev/null || true)
    echo "usbmuxd.service enabled state: $enabled"
    if [[ $enabled == enabled* ]]; then
      echo "usbmuxd.service must not be enabled at boot"
      exit 1
    fi
    grep -q "ENV{SYSTEMD_WANTS}=\"usbmuxd.service\"" /etc/udev/rules.d/99-local.rules
    grep -q "5ac/12\[9a\]" /etc/udev/rules.d/99-local.rules
    grep -q "ACTION==\"remove\".*usbmuxd -x" /etc/udev/rules.d/99-local.rules
    # Verify our stripped usbmuxd binary actually starts, listens on /run/usbmuxd, and stops cleanly.
    sudo systemctl start usbmuxd.service
    for i in $(seq 50); do
      [[ -S /run/usbmuxd ]] && break
      sleep 0.05
    done
    test -S /run/usbmuxd
    [[ $(systemctl is-active usbmuxd.service) == active ]]
    sudo systemctl stop usbmuxd.service
    [[ $(systemctl is-active usbmuxd.service || true) == inactive ]]'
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
    echo "$bytes bytes (limit 1800000000 bytes)"
    ((bytes > 500000000 && bytes <= 1800000000))'
}

box_device_adb() {
  as_agent 'set -e
    python3 - <<'\''PY'\'' >/tmp/fake-adb.log 2>&1 &
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.settimeout(15)
s.bind(("127.0.0.1", 5037))
s.listen(8)
open("/tmp/fake-adb.ready", "w").close()
try:
    while True:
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
    trap '\''kill "$adb_pid" 2>/dev/null || true; wait "$adb_pid" 2>/dev/null || true; rm -f /tmp/fake-adb.ready /tmp/fake-adb.log /tmp/dev-err; agos box rm >/dev/null 2>&1 || true'\'' EXIT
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
    echo "adb reply: $reply"
    [[ $reply == OKAY00040029 ]]
    # Changing ADB_SERVER_SOCKET while box is running must fail clearly instead of hitting the old server.
    if ADB_SERVER_SOCKET=tcp:127.0.0.1:5038 agos box run --device adb -- true 2>/tmp/dev-err; then
      echo "expected error when changing ADB_SERVER_SOCKET on a running box"
      exit 1
    fi
    cat /tmp/dev-err
    grep -q "different target" /tmp/dev-err
    rm -f /tmp/dev-err
    agos box rm
    if systemctl --user list-units --plain --no-legend "agos-adb-*.service" | grep -q .; then
      echo "adb bridge unit still active after agos box rm"
      exit 1
    fi'
}

box_adb_unit_no_collision() {
  as_agent 'set -e
    python3 - <<'\''PY'\'' >/tmp/fake-adb-col.log 2>&1 &
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.settimeout(15)
s.bind(("127.0.0.1", 5037))
s.listen(8)
open("/tmp/fake-adb-col.ready", "w").close()
try:
    while True:
        conn, _ = s.accept()
        conn.settimeout(15)
        data = conn.recv(64)
        conn.sendall(b"OKAY00040029" if data == b"000chost:version" else b"FAIL0003bad")
        conn.close()
finally:
    s.close()
PY
    adb_pid=$!
    trap '\''kill "$adb_pid" 2>/dev/null || true; wait "$adb_pid" 2>/dev/null || true; rm -f /tmp/fake-adb-col.ready /tmp/fake-adb-col.log; agos box --name foo rm >/dev/null 2>&1 || true; agos box --name foo-adb rm >/dev/null 2>&1 || true'\'' EXIT
    for i in $(seq 50); do [[ -e /tmp/fake-adb-col.ready ]] && break; sleep 0.05; done
    [[ -e /tmp/fake-adb-col.ready ]] || { echo "fake adb listener did not start"; cat /tmp/fake-adb-col.log; exit 1; }
    rm -f /tmp/fake-adb-col.ready
    check_adb() {
      local reply
      reply=$(agos box --name foo run --device adb -- python3 -c "
import os, socket
with socket.socket(socket.AF_UNIX) as c:
    c.settimeout(10)
    c.connect(os.environ[\"ADB_SERVER_SOCKET\"].split(\":\", 1)[1])
    c.sendall(b\"000chost:version\")
    print(c.recv(64).decode())
")
      [[ $reply == OKAY00040029 ]]
    }
    # Order 1: foo-adb first, then foo --device adb; removing foo must leave foo-adb intact.
    agos box --name foo-adb run -- touch /tmp/marker-foo-adb
    check_adb
    agos box --name foo rm
    agos box --name foo-adb run -- test -e /tmp/marker-foo-adb
    agos box --name foo-adb rm
    # Order 2: foo --device adb first, then foo-adb; removing foo-adb must leave foo bridge intact.
    check_adb
    agos box --name foo-adb run -- touch /tmp/marker-foo-adb
    agos box --name foo-adb rm
    check_adb
    agos box --name foo rm'
}

box_device_running_rejects_new_device() {
  as_agent 'set -e
    trap '\''rm -f /tmp/dev-err; agos box rm >/dev/null 2>&1 || true'\'' EXIT
    agos box run -- true
    if agos box run --device adb -- true 2>/tmp/dev-err; then
      echo "expected error adding --device adb to running box"
      exit 1
    fi
    cat /tmp/dev-err
    grep -q "already running without --device adb" /tmp/dev-err'
}

box_device_usbmux() {
  start_fake_usbmux() {
    local prefix=$1
    in_vm "sudo rm -f /run/usbmuxd /tmp/fake-usbmux.ready /tmp/fake-usbmux.log /tmp/fake-usbmux.pid"
    in_vm "sudo python3 - <<'PY' >/tmp/fake-usbmux.log 2>&1 &
import os, socket
path = '/run/usbmuxd'
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(15)
s.bind(path)
os.chmod(path, 0o666)
s.listen(8)
open('/tmp/fake-usbmux.ready', 'w').close()
try:
    while True:
        conn, _ = s.accept()
        conn.settimeout(15)
        data = conn.recv(64)
        conn.sendall(b'${prefix}:' + data)
        conn.close()
finally:
    s.close()
PY
      echo \$! | sudo tee /tmp/fake-usbmux.pid >/dev/null
      for i in \$(seq 50); do [[ -e /tmp/fake-usbmux.ready ]] && break; sleep 0.05; done
      [[ -e /tmp/fake-usbmux.ready ]] || { echo 'fake usbmux listener did not start'; cat /tmp/fake-usbmux.log; exit 1; }
      sudo rm -f /tmp/fake-usbmux.ready"
  }
  stop_fake_usbmux() {
    in_vm 'if [[ -s /tmp/fake-usbmux.pid ]]; then sudo kill "$(cat /tmp/fake-usbmux.pid)" 2>/dev/null || true; fi
      sudo rm -f /run/usbmuxd /tmp/fake-usbmux.ready /tmp/fake-usbmux.log /tmp/fake-usbmux.pid'
  }
  query_usbmux() {
    local expected=$1
    as_agent "set -e
      reply=\$(agos box run --device usbmux -- python3 -c \"
import socket
out = []
for p in ('/run/usbmuxd', '/var/run/usbmuxd'):
    with socket.socket(socket.AF_UNIX) as c:
        c.settimeout(10)
        c.connect(p)
        c.sendall(b'ping')
        out.append(c.recv(64).decode())
print(','.join(out))
\")
      echo 'usbmux reply:' \"\$reply\"
      [[ \$reply == ${expected} ]]"
  }
  local rc=0
  start_fake_usbmux v1 && query_usbmux "v1:ping,v1:ping" || rc=1
  if ((rc == 0)); then
    # Replace /run/usbmuxd with a new socket inode while the box keeps running.
    stop_fake_usbmux
    start_fake_usbmux v2 && query_usbmux "v2:ping,v2:ping" || rc=1
  fi
  as_agent 'agos box rm >/dev/null 2>&1 || true'
  stop_fake_usbmux
  return "$rc"
}

box_device_kvm_and_gpu() {
  as_agent 'set -e
    locks="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/agos-box"
    for dev in kvm gpu; do
      host_path=/dev/kvm
      [[ $dev == gpu ]] && host_path=/dev/dri
      if [[ -e $host_path ]]; then
        echo "$dev present on host -> checking real usability in box"
        if [[ $dev == kvm ]]; then
          agos box --name "dev-$dev" run --device "$dev" -- python3 -c "
import fcntl, os
fd = os.open(\"/dev/kvm\", os.O_RDWR)
try:
    ver = fcntl.ioctl(fd, 0xAE00)  # KVM_GET_API_VERSION
    assert ver == 12, ver
finally:
    os.close(fd)
"
        else
          agos box --name "dev-$dev" run --device "$dev" -- python3 -c "
import glob, os
nodes = sorted(glob.glob(\"/dev/dri/renderD*\") + glob.glob(\"/dev/dri/card*\"))
assert nodes, \"no /dev/dri renderD* or card* nodes\"
opened = False
for node in nodes:
    try:
        fd = os.open(node, os.O_RDWR)
        os.close(fd)
        opened = True
        break
    except PermissionError:
        continue
assert opened, f\"could not open any DRI node: {nodes}\"
"
        fi
        agos box --name "dev-$dev" rm
      else
        echo "$dev absent on host -> checking actionable error and no leaked lock"
        for attempt in 1 2; do
          if agos box --name "dev-$dev" run --device "$dev" -- true 2>/tmp/dev-err; then
            echo "expected error for missing $host_path"
            agos box --name "dev-$dev" rm
            exit 1
          fi
          cat /tmp/dev-err
          grep -q "$host_path" /tmp/dev-err
          rm -f /tmp/dev-err
          if compgen -G "$locks/*dev-${dev}.lock" >/dev/null; then
            echo "lock file leaked after failed --device $dev (attempt $attempt)"
            ls -la "$locks"
            exit 1
          fi
        done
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
    if systemctl --user list-units --plain --no-legend "agos-adb-*.service" "agos-usbmux-*.service" | grep -q .; then
      echo "unexpected bridge units running for default box"
      exit 1
    fi
    ((ms <= 2000 && mb > 0 && mb <= 80))'
}

tests() {
  make_project
  expect - "agent belongs to device groups" agent_groups
  expect - "Android udev rules exist and pass udevadm verify" android_udev_rules
  expect - "usbmuxd runs cleanly, stays inactive at boot, and is udev-activated" usbmuxd_on_demand
  expect - "static ARM64 binfmt executes aarch64 binaries" binfmt_runs_arm64
  expect - "base closure stays within 1800000000 bytes" base_closure_under_limit
  timed "base checks"
  # Warm up the shared Podman storage, skeleton and user session helpers before snapshotting.
  expect - "default box has no extra overhead or bridge units" box_default_fast_and_small
  trace "$state/before"
  expect - "box --device adb bridges 127.0.0.1:5037, detects target change, and cleans up" box_device_adb
  expect - "adb bridge unit never collides with a box named <name>-adb" box_adb_unit_no_collision
  expect - "box rejects adding --device to a running box" box_device_running_rejects_new_device
  expect - "box --device usbmux reconnects after /run/usbmuxd inode replacement" box_device_usbmux
  expect - "box --device kvm/gpu checks usability or errors cleanly without lock leak" box_device_kvm_and_gpu
  expect - "nothing is left behind after device boxes" nothing_left
  timed "box device checks"
}
