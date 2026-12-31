# shellcheck shell=bash disable=SC2154
# Services with env, on_fail, more, OnConnect, OnChange, User.Named and base drop-ins.
# One restart covers the missed timer (U3) and once-at-boot oneshot (U2).
# Device (systemd tag), D-Bus, and sshd_config rollback wait for row 2 left (opened /etc folders
# and replacing base files), so U2 lines print "-" instead of "U2".
try=$state/try
steady='Service { name: "steady", run: "exec sleep infinity" }'

config_units() { # SERVICES (Blood list items)
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn my_services() -> Vec<Service> { [$1] }
EOF
  sed -i '0,/open_ports: .*/s//open_ports: [], services: my_services()/' "$try/config/machines.blood"
  apply "$try"
}

make_outside() {
  in_vm 'sudo sh -c "ip netns add out && ip link add in0 type veth peer name out0 netns out &&
    ip addr add 192.0.2.1/24 dev in0 && ip link set in0 up &&
    ip -n out addr add 192.0.2.2/24 dev out0 && ip -n out link set out0 up"'
}
outside() { in_vm "sudo ip netns exec out curl -s --max-time 3 --retry 3 --retry-connrefused --retry-delay 1 http://192.0.2.1:$1"; }
closed() { in_vm "sudo ip netns exec out curl -s --max-time 1 http://192.0.2.1:$1; [[ \$? == 28 ]]"; }
system() { in_vm readlink /run/current-system; }

env_byte_for_byte() {
  local svc pid
  svc='Service { name: "oddenv", run: "exec sleep infinity", env: [EnvVar { name: "ODD", value: "  '\''\"$$HOME $${X} $$$$ 100% %n \\n café 雪\nnext  " }, EnvVar { name: "EMPTY", value: "" }] }'
  config_units "$svc, $steady" || return
  pid=$(in_vm systemctl show -P MainPID oddenv) || return
  [[ $pid -gt 0 ]] || return
  in_vm "sudo python3 - '$pid'" <<'PY'
import sys
pairs = open(f"/proc/{sys.argv[1]}/environ", "rb").read().split(b"\0")
env = {}
for p in pairs:
    if b"=" in p:
        k, v = p.split(b"=", 1)
        env[k.decode()] = v.decode()
want = "  '\"$HOME ${X} $$ 100% %n \\n café 雪\nnext  "
assert env.get("ODD") == want, f"got {env.get('ODD')!r}, want {want!r}"
assert env.get("EMPTY") == "", f"got {env.get('EMPTY')!r}"
PY
}

on_connect_direct_and_proxy() {
  local direct backend proxied
  direct='Service { name: "sock-direct", run: "exec python3 -c '\''import socket; s=socket.socket(fileno=3)\nwhile True:\n c,_=s.accept(); c.sendall(b\"HTTP/1.0 200 OK\\r\\nContent-Length: 6\\r\\n\\r\\ndirect\"); c.close()'\''", packages: ["python3"], when: .OnConnect {}, open_ports: [8095] }'
  backend='Service { name: "sock-back", run: "exec python3 -c '\''import socket; s=socket.socket(); s.setsockopt(1,2,1); s.bind((\"127.0.0.1\",18096)); s.listen(8)\nwhile True:\n c,_=s.accept(); c.sendall(b\"HTTP/1.0 200 OK\\r\\nContent-Length: 7\\r\\n\\r\\nproxied\"); c.close()'\''", packages: ["python3"] }'
  proxied='Service { name: "sock-proxy", run: "true", when: .OnConnect { to: "127.0.0.1:18096" }, open_ports: [8096] }'
  config_units "$direct, $backend, $proxied, $steady" || return
  in_vm 'systemctl is-active sock-direct.socket sock-proxy.socket &&
    ! systemctl is-active sock-direct.service && ! systemctl is-active sock-proxy.service' || return
  [[ $(outside 8095) == direct ]] || return
  [[ $(outside 8096) == proxied ]] || return
  closed 18096 && closed 8097
}

on_change_and_coalesce() {
  local watcher count
  in_vm 'sudo rm -rf /run/agos-watch && sudo install -d -m 1777 /run/agos-watch' || return
  watcher='Service { name: "watcher", run: "date +%s%N >> runs", when: .OnChange { path: "/run/agos-watch/flag" } }'
  config_units "$watcher, $steady" || return
  in_vm 'echo unrelated >/run/agos-watch/other && sleep 1 && ! sudo test -e /var/lib/watcher/runs' || return
  in_vm 'echo first >/run/agos-watch/flag && sleep 1 && sudo test -s /var/lib/watcher/runs' || return
  in_vm 'sudo rm -f /var/lib/watcher/runs; for i in $(seq 1 20); do echo "$i" >/run/agos-watch/flag; done; sleep 2' || return
  count=$(in_vm 'sudo wc -l < /var/lib/watcher/runs') || return
  echo "--    OnChange 20 writes triggered $count runs"
  ((count >= 1 && count <= 2))
}

memory_limit_kills_only_one() {
  local base_steady oom_bad oom_ok after_steady
  base_steady=$(in_vm systemctl show -P MainPID steady) || return
  # Stay alive past agos-check (0.5 s) before allocating past MemoryMax.
  oom_bad='Service { name: "oom-bad", run: "sleep 1; exec tail /dev/zero", more: "[Service]\nMemoryMax=16M\nRestart=no\n" }'
  oom_ok='Service { name: "oom-ok", run: "exec sleep infinity", more: "[Service]\nMemoryMax=256M\n" }'
  config_units "$steady, $oom_ok, $oom_bad" || return
  in_vm 'for i in $(seq 1 40); do [[ $(systemctl show -P Result oom-bad) == oom-kill ]] && break; sleep 0.25; done
    [[ $(systemctl show -P Result oom-bad) == oom-kill ]] || exit 1
    sudo systemctl reset-failed oom-bad 2>/dev/null || true' || return
  after_steady=$(in_vm systemctl show -P MainPID steady) || return
  [[ $after_steady == "$base_steady" ]] && in_vm systemctl is-active oom-ok
}

protect_system_strict_and_port_80() {
  local strict loose cap_yes cap_no
  strict='Service { name: "prot-strict", run: "echo ok >/var/lib/prot-strict/ok; ! touch /var/tmp/prot-strict-nope 2>/dev/null && echo blocked >blocked; exec sleep infinity", more: "[Service]\nProtectSystem=strict\nReadWritePaths=/var/lib/prot-strict\n" }'
  loose='Service { name: "prot-loose", run: "touch /var/tmp/prot-loose-ok && echo free >free; exec sleep infinity" }'
  cap_yes='Service { name: "cap-yes", run: "python3 -c '\''import socket; socket.socket().bind((\"127.0.0.1\", 80)); print(\"bound\")'\'' >status && exec sleep infinity", packages: ["python3"], user: .Agent, more: "[Service]\nAmbientCapabilities=CAP_NET_BIND_SERVICE\n" }'
  cap_no='Service { name: "cap-no", run: "python3 -c '\''import socket; s=socket.socket()\ntry:\n s.bind((\"127.0.0.1\", 81)); print(\"bound\")\nexcept PermissionError:\n print(\"denied\")'\'' >status && exec sleep infinity", packages: ["python3"], user: .Agent }'
  in_vm 'sudo rm -f /var/tmp/prot-strict-nope /var/tmp/prot-loose-ok' || return
  config_units "$steady, $strict, $loose, $cap_yes, $cap_no" || return
  in_vm 'sudo cat /var/lib/prot-strict/ok | grep -Fx ok &&
    sudo cat /var/lib/prot-strict/blocked | grep -Fx blocked &&
    ! test -e /var/tmp/prot-strict-nope &&
    sudo cat /var/lib/prot-loose/free | grep -Fx free &&
    test -e /var/tmp/prot-loose-ok &&
    sudo cat /var/lib/cap-yes/status | grep -Fx bound &&
    sudo cat /var/lib/cap-no/status | grep -Fx denied'
}

nix_daemon_dropin() {
  local base_max dropin
  base_max=$(in_vm systemctl show -P MemoryMax nix-daemon) || return
  dropin='Service { name: "nix-daemon", run: "", more: "[Service]\nMemoryMax=536870912\n" }'
  config_units "$steady, $dropin" || return
  [[ $(in_vm systemctl show -P MemoryMax nix-daemon) == 536870912 && $base_max != 536870912 ]] || return
  config_units "$steady" || return
  [[ $(in_vm systemctl show -P MemoryMax nix-daemon) == "$base_max" ]]
}

wrong_directive_in_more_is_refused() {
  local before before_pid
  before=$(system) || return
  before_pid=$(in_vm systemctl show -P MainPID steady) || return
  ! config_units "$steady, Service { name: \"badmore\", run: \"true\", more: \"[Service]\\nMemoryMux=2G\\n\" }" >"$state/refused" 2>&1 || return
  cat "$state/refused"
  grep -q 'badmore' "$state/refused" && grep -q 'MemoryMux' "$state/refused" &&
    ! grep -q 'so this machine is back on' "$state/refused" &&
    [[ $(system) == "$before" && $(in_vm systemctl show -P MainPID steady) == "$before_pid" ]] || return
  config_units "$steady, Service { name: \"goodmore\", run: \"exec sleep infinity\", more: \"[Service]\\nMemoryMax=2G\\n\" }"
}

on_fail_crash_and_job_once_an_hour() {
  local boom badjob calls lines job_calls
  # Stay alive past agos-check (0.5 s) so apply commits before the crash loop begins.
  boom='Service { name: "boom", run: "sleep 0.7; for i in $$(seq 1 55); do echo \"BOOM $$INVOCATION_ID $$i\"; done; exit 7", user: .Own, on_fail: "data=$$(cat); n=$$(printf '\''%s\\n'\'' \"$$data\" | wc -l); f=$$(printf '\''%s\\n'\'' \"$$data\" | head -n1); l=$$(printf '\''%s\\n'\'' \"$$data\" | tail -n1); echo \"AGOS_HOOK_BOOM id=$$MONITOR_INVOCATION_ID n=$$n f=[$$f] l=[$$l]\"; exit 9", more: "[Service]\nRestart=always\nRestartSec=0.3\n" }'
  badjob='Service { name: "badjob", run: "for i in $$(seq 1 5); do echo \"JOB $$INVOCATION_ID $$i\"; done; exit 5", when: .At { calendar: "*:*:0/1" }, user: .Own, on_fail: "data=$$(cat); n=$$(printf '\''%s\\n'\'' \"$$data\" | wc -l); echo \"AGOS_HOOK_JOB id=$$MONITOR_INVOCATION_ID n=$$n\"" }'
  config_units "$steady, $boom, $badjob" || return
  in_vm 'sleep 4 && sudo systemctl stop badjob.timer boom 2>/dev/null || true' || return
  calls=$(in_vm 'sudo journalctl -b -o cat --no-pager | grep -c "^AGOS_HOOK_BOOM " || true') || return
  job_calls=$(in_vm 'sudo journalctl -b -o cat --no-pager | grep -c "^AGOS_HOOK_JOB " || true') || return
  echo "--    on_fail calls: boom=$calls badjob=$job_calls"
  [[ $calls == 1 && $job_calls == 1 ]] || return
  lines=$(in_vm 'sudo journalctl -b -o cat --no-pager | grep "^AGOS_HOOK_BOOM "') || return
  echo "--    $lines"
  [[ $lines == *"n=50 "* && $lines == *"f=[BOOM "*" 6]"* && $lines == *"l=[BOOM "*" 55]"* ]] || return
  in_vm 'sudo journalctl -b -o cat --no-pager | grep "^AGOS_HOOK_JOB " | grep -q "n=5"' || return
  # A failing hook (exit 9) must not leave a failed helper unit behind.
  in_vm 'sudo systemctl reset-failed boom badjob 2>/dev/null || true; ! systemctl list-units --failed --plain --no-legend | grep -q "."'
}

on_fail_not_called_on_stop_switch_undo() {
  local quiet quiet_v2 quietjob hits
  quiet='Service { name: "quiet", run: "exec sleep infinity", on_fail: "echo AGOS_HOOK_QUIET stop-or-switch" }'
  quiet_v2='Service { name: "quiet", run: "exec sleep 999", on_fail: "echo AGOS_HOOK_QUIET stop-or-switch" }'
  quietjob='Service { name: "quietjob", run: "exec sleep 999", when: .At { calendar: "2099-01-01 00:00:00" }, on_fail: "echo AGOS_HOOK_QUIET undo-job" }'
  config_units "$steady, $quiet, $quietjob" || return
  in_vm 'sudo systemctl stop quiet && sudo systemctl start --no-block quietjob' || return
  config_units "$steady, $quiet_v2, $quietjob" || return
  in_vm 'sudo systemctl start --no-block quietjob' || return
  undo_within 1 || return
  hits=$(in_vm 'sudo journalctl -b -o cat --no-pager | grep -c "^AGOS_HOOK_QUIET " || true') || return
  [[ $hits == 0 ]]
}

undo_within_s3_3() {
  local base_max
  base_max=$(in_vm systemctl show -P MemoryMax nix-daemon) || return
  config_units "$steady, Service { name: \"nix-daemon\", run: \"\", more: \"[Service]\\nMemoryMax=536870912\\n\" }" || return
  [[ $(in_vm systemctl show -P MemoryMax nix-daemon) == 536870912 ]] || return
  undo_within 1 || return
  [[ $(in_vm systemctl show -P MemoryMax nix-daemon) == "$base_max" ]]
}

once_and_missed_timer_across_restart() {
  local now target target_cal once missed nomiss
  once='Service { name: "once", run: "echo once >> times", more: "[Service]\nType=oneshot\nRemainAfterExit=yes\nRestart=no\n" }'
  config_units "$steady, $once" || return
  in_vm '[[ $(sudo wc -l < /var/lib/once/times) == 1 ]] &&
    [[ $(systemctl show -P ActiveState once) == active ]] &&
    [[ $(systemctl show -P SubState once) == exited ]] &&
    [[ $(systemctl show -P Restart once) == no ]]' || return
  # An unchanged apply must not re-run the oneshot.
  config_units "$steady, $once" || return
  in_vm '[[ $(sudo wc -l < /var/lib/once/times) == 1 ]]' || return

  # Schedule both timers slightly ahead of VM UTC clock, halt before they fire, boot after they pass.
  now=$(in_vm date -u +%s) || return
  target=$((now + 6))
  target_cal=$(date -u -d "@$target" '+%Y-%m-%d %H:%M:%S')
  missed="Service { name: \"missed\", run: \"echo ran >> ran\", when: .At { calendar: \"$target_cal\" } }"
  nomiss="Service { name: \"nomiss\", run: \"echo ran >> ran\", when: .At { calendar: \"$target_cal\" }, more: \"[Timer]\\nPersistent=false\\n\" }"
  config_units "$steady, $once, $missed, $nomiss" || return
  in_vm '! sudo test -e /var/lib/missed/ran && ! sudo test -e /var/lib/nomiss/ran' || return

  halt
  while (($(date -u +%s) < target + 2)); do sleep 0.5; done
  up "$(<"$state/vm")" && make_outside || return

  in_vm 'agos-check &&
    [[ $(sudo wc -l < /var/lib/once/times) == 2 ]] &&
    [[ $(sudo wc -l < /var/lib/missed/ran) == 1 ]] &&
    ! sudo test -e /var/lib/nomiss/ran' || return
  # Opposite: RemainAfterExit=no fails agos-check.
  ! config_units "$steady, Service { name: \"once\", run: \"echo once >> times\", more: \"[Service]\\nType=oneshot\\nRemainAfterExit=no\\nRestart=no\\n\" }" >/dev/null 2>&1
}

tests() {
  make_outside
  config_units "" >/dev/null
  # U2 stays "-" until row 2 left adds device tags (udev), D-Bus policy/activation, and sshd_config replacement.
  expect - "env variables reach the process byte for byte (U2, partial)" env_byte_for_byte
  expect - "OnConnect starts on connect and systemd-socket-proxyd forwards (U2, partial)" on_connect_direct_and_proxy
  expect - "OnChange runs on change and coalesces bursts (U2, partial)" on_change_and_coalesce
  expect - "a memory limit kills only that service (U2, partial)" memory_limit_kills_only_one
  expect - "ProtectSystem=strict limits writes and AmbientCapabilities binds port 80 (U2, partial)" protect_system_strict_and_port_80
  expect - "a drop-in changes MemoryMax of nix-daemon and removing it restores it (U2, partial)" nix_daemon_dropin
  expect U32 "a wrong directive name in more is refused before anything changes" wrong_directive_in_more_is_refused
  expect U32 "a crash and a failed job call on_fail with that run's lines once an hour" on_fail_crash_and_job_once_an_hour
  expect U32 "a stop, a switch and an undo do not call on_fail" on_fail_not_called_on_stop_switch_undo
  expect U32 "undo takes changes back within the time of S3.3" undo_within_s3_3
  expect U3 "a timer missed while the VM was off runs once, and Persistent=false does not" once_and_missed_timer_across_restart
}
