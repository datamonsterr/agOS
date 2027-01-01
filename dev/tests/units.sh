# shellcheck shell=bash disable=SC2154
# Services with env, on_fail, more, OnConnect, OnChange, OnDemand, User.Named and base drop-ins.
# One restart covers the missed timer (U3) and once-at-boot oneshot (U2).
# Device (systemd tag), D-Bus, and sshd_config rollback wait for row 2 left (opened /etc folders
# and replacing base files), so U2 lines print "-" instead of "U2".
try=$state/try
steady='Service { name: "steady", run: "exec sleep infinity" }'
slow_hook='Service { name: "slowhook", run: "exit 8", when: .OnDemand, more: "[Service]\nType=oneshot\n", on_fail: "cd /var/lib/slowhook; trap '\''date +%s > ended; exit 0'\'' TERM; date +%s > began; sleep 90; touch wrong" }'

config_units() { # SERVICES (Blood list items) [TOOL]
  local add=
  [[ -z ${2:-} ]] || add=", parts: [Part { packages: [\"$2\"] }]"
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn my_services() -> Vec<Service> { [$1] }
EOF
  sed -i "0,/open_ports: .*/s//open_ports: [], services: my_services()$add/" "$try/config/machines.blood"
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

start_slow_hook() {
  config_units "$steady" || return
  in_vm '! sudo systemctl start slowhook && sudo systemctl reset-failed slowhook &&
    for i in {1..30}; do test ! -s /var/lib/slowhook/began || exit 0; sleep 0.1; done; exit 1'
}

slow_hook_times_out() {
  in_vm 'cd /var/lib/slowhook && test -s began && test -s ended && ! test -e wrong &&
    [[ $(systemctl show -P ActiveState agos-failed@slowhook.service) == inactive ]] &&
    seconds=$(($(<ended) - $(<began))) && echo "--    on_fail stopped after $seconds s" &&
    (( seconds >= 29 && seconds <= 32 ))'
}

env_byte_for_byte() {
  local svc pid
  svc='Service { name: "oddenv", run: "exec sleep infinity", env: [EnvVar { name: "ODD", value: "  '\''\"$$HOME $${X} $$$$ 100% %n \\n café 雪\nnext  " }, EnvVar { name: "TRAIL", value: "ends\\" }, EnvVar { name: "EMPTY", value: "" }] }'
  config_units "$svc, $steady" || return
  pid=$(in_vm systemctl show -P MainPID oddenv) || return
  [[ -n $pid && $pid -gt 0 ]] || { echo "oddenv MainPID=$pid"; return 1; }
  in_vm "sudo python3 - '$pid'" <<'PY' | grep -Fx env-ok
import sys
pairs = open(f"/proc/{sys.argv[1]}/environ", "rb").read().split(b"\0")
env = {}
for p in pairs:
    if b"=" in p:
        k, v = p.split(b"=", 1)
        env[k.decode()] = v.decode()
want = "  '\"$HOME ${X} $$ 100% %n \\n café 雪\nnext  "
assert env.get("ODD") == want, f"got {env.get('ODD')!r}, want {want!r}"
assert env.get("TRAIL") == "ends\\", f"got {env.get('TRAIL')!r}"
assert env.get("EMPTY") == "", f"got {env.get('EMPTY')!r}"
print("env-ok")
PY
}

on_connect_changed_and_removed() {
  local direct direct_v2 backend proxied
  direct='Service { name: "sock-direct", run: "exec python3 -c '\''import socket; s=socket.socket(fileno=3)\nwhile True:\n c,_=s.accept(); c.sendall(b\"HTTP/1.0 200 OK\\r\\nContent-Length: 6\\r\\n\\r\\ndirect\"); c.close()'\''", packages: ["python3"], when: .OnConnect {}, open_ports: [8095] }'
  direct_v2='Service { name: "sock-direct", run: "exec python3 -c '\''import socket; s=socket.socket(fileno=3)\nwhile True:\n c,_=s.accept(); c.sendall(b\"HTTP/1.0 200 OK\\r\\nContent-Length: 6\\r\\n\\r\\ndirect\"); c.close()'\''", packages: ["python3"], when: .OnConnect {}, open_ports: [8097] }'
  backend='Service { name: "sock-back", run: "exec python3 -c '\''import socket; s=socket.socket(); s.setsockopt(1,2,1); s.bind((\"127.0.0.1\",18096)); s.listen(8)\nwhile True:\n c,_=s.accept(); c.sendall(b\"HTTP/1.0 200 OK\\r\\nContent-Length: 7\\r\\n\\r\\nproxied\"); c.close()'\''", packages: ["python3"] }'
  # Empty run is allowed when OnConnect.to is set.
  proxied='Service { name: "sock-proxy", run: "", when: .OnConnect { to: "127.0.0.1:18096" }, open_ports: [8096] }'
  config_units "$direct, $backend, $proxied, $steady" || return
  in_vm 'systemctl is-active sock-direct.socket sock-proxy.socket &&
    ! systemctl is-active sock-direct.service && ! systemctl is-active sock-proxy.service' || { echo "sockets not active or services started before connect"; return 1; }
  [[ $(outside 8095) == direct ]] || { echo "direct socket did not answer on 8095"; return 1; }
  [[ $(outside 8096) == proxied ]] || { echo "proxied socket did not answer on 8096"; return 1; }
  { closed 18096 && closed 8097; } || { echo "internal or unused port is open"; return 1; }
  # Change the socket while sock-direct.service is running (systemctl restart x.socket alone fails).
  in_vm systemctl is-active sock-direct.service || { echo "sock-direct.service not running before socket change"; return 1; }
  config_units "$direct_v2, $backend, $proxied, $steady" || return
  closed 8095 || { echo "old socket port 8095 is still open"; return 1; }
  [[ $(outside 8097) == direct ]] || { echo "changed socket did not answer on 8097"; return 1; }
  # Remove the sockets and verify nothing is left behind.
  config_units "$steady" || return
  { closed 8096 && closed 8097; } || { echo "removed socket port still open"; return 1; }
  in_vm 'left=$(systemctl list-units --plain --no-legend --all "sock-*")
    [[ -z $left ]] || { echo "leftover socket units: $left"; exit 1; }'
}

proxy_waits_for_backend() {
  local svc
  svc='Service { name: "slowserver", run: "sleep 0.5; exec python3 -m http.server 18098 --bind 127.0.0.1 --directory /etc/agos", packages: ["python3"], when: .OnConnect { to: "127.0.0.1:18098" }, more: "[Socket]\nListenStream=/run/agos-front.sock\n" }'
  config_units "$steady, $svc" || return
  in_vm 'test -S /run/agos-front.sock && ! systemctl is-active slowserver &&
    curl -fsS --max-time 5 --unix-socket /run/agos-front.sock http://localhost/version | cmp - /etc/agos/version'
}

socket_file_removed() {
  in_vm test -S /run/agos-front.sock || return
  config_units "$steady" || return
  in_vm 'test ! -e /run/agos-front.sock && ! systemctl is-active slowserver'
}

on_change_coalesce_and_remove() {
  local watcher count
  in_vm 'sudo rm -rf /run/agos-watch && sudo install -d -m 1777 /run/agos-watch' || return
  watcher='Service { name: "watcher", run: "date +%s%N >> runs", when: .OnChange { path: "/run/agos-watch/flag" } }'
  config_units "$watcher, $steady" || return
  in_vm 'echo unrelated >/run/agos-watch/other && sleep 1 && ! sudo test -e /var/lib/watcher/runs' || { echo "watcher ran for an unrelated file"; return 1; }
  in_vm 'echo first >/run/agos-watch/flag && sleep 1 && sudo test -s /var/lib/watcher/runs' || { echo "watcher did not run when flag changed"; return 1; }
  in_vm 'sudo rm -f /var/lib/watcher/runs; for i in $(seq 1 20); do echo "$i" >/run/agos-watch/flag; done; sleep 2' || return
  count=$(in_vm 'sudo wc -l < /var/lib/watcher/runs') || return
  echo "--    OnChange 20 writes triggered $count runs"
  { [[ -n $count ]] && ((count >= 1 && count <= 2)); } || { echo "expected 1 or 2 runs, got $count"; return 1; }
  # Move the watch. A write to the old file must no longer trigger it.
  config_units "${watcher/\/flag/\/other}, $steady" || return
  in_vm 'sudo rm -f /var/lib/watcher/runs && echo old >/run/agos-watch/flag && sleep 1 &&
    ! sudo test -e /var/lib/watcher/runs && echo new >/run/agos-watch/other && sleep 1 &&
    sudo test -s /var/lib/watcher/runs' || { echo "change of watched path did not take effect"; return 1; }
  # Remove the path unit and verify nothing is left behind.
  config_units "$steady" || return
  in_vm 'left=$(systemctl list-units --plain --no-legend --all "watcher.*")
    [[ -z $left ]] || { echo "leftover path units: $left"; exit 1; }'
}

# Exercise the switch directly until the config has mounts.
mount_changes_and_goes_away() {
  in_vm sudo bash -se <<'MOUNT' | grep -Fx mount-check-complete
set -euo pipefail
original=$(readlink /run/current-system)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
tar -C "$original" -c . | tar -C "$work" -x
unit=run-agostest.mount
mkdir -p "$work/units/multi-user.target.wants"
ln -s "../$unit" "$work/units/multi-user.target.wants/$unit"
for size in 2 4; do
  printf '[Mount]\nWhat=tmpfs\nWhere=/run/agostest\nType=tmpfs\nOptions=size=%sM\n' "$size" >"$work/units/$unit"
  agos-activate "$(nix store add "$work")"
  [[ $(findmnt -bno SIZE -M /run/agostest) == "$((size * 1024 * 1024))" ]]
done
agos-activate "$original"
if mountpoint -q /run/agostest; then exit 1; fi
echo mount-check-complete
MOUNT
}

ondemand_does_not_start_until_asked() {
  local svc
  svc='Service { name: "ondemand", run: "echo asked >> ran", when: .OnDemand, more: "[Service]\nType=oneshot\n" }'
  config_units "$steady, $svc" || return
  in_vm 'systemctl cat ondemand.service >/dev/null &&
    ! systemctl is-active ondemand.service &&
    ! sudo test -e /var/lib/ondemand/ran &&
    ! grep -q "ondemand" /run/current-system/agos/services' || { echo "ondemand ran or was listed in agos/services before being asked"; return 1; }
  in_vm 'sudo systemctl start ondemand.service && [[ $(sudo wc -l < /var/lib/ondemand/ran) == 1 ]]' || { echo "ondemand did not run when started"; return 1; }
}

memory_limit_kills_only_one() {
  local base_steady oom_bad oom_ok bad_max ok_max after_steady start
  base_steady=$(in_vm systemctl show -P MainPID steady) || return
  [[ -n $base_steady && $base_steady != 0 ]] || { echo "steady MainPID=$base_steady"; return 1; }
  start=$(in_vm date +%s) || return
  # Stay alive past agos-check (0.5 s) before allocating past MemoryMax.
  oom_bad='Service { name: "oom-bad", run: "sleep 1; exec tail /dev/zero", more: "[Service]\nMemoryMax=16M\nRestart=no\n" }'
  oom_ok='Service { name: "oom-ok", run: "exec sleep infinity", more: "[Service]\nMemoryMax=256M\n" }'
  config_units "$steady, $oom_ok, $oom_bad" || return
  bad_max=$(in_vm systemctl show -P MemoryMax oom-bad) || return
  ok_max=$(in_vm systemctl show -P MemoryMax oom-ok) || return
  [[ $bad_max == 16777216 && $ok_max == 268435456 ]] || { echo "MemoryMax oom-bad=$bad_max (want 16777216) oom-ok=$ok_max (want 268435456)"; return 1; }
  in_vm "for i in \$(seq 1 40); do [[ \$(systemctl show -P Result oom-bad) == oom-kill ]] && break; sleep 0.25; done
    res=\$(systemctl show -P Result oom-bad)
    [[ \$res == oom-kill ]] || { echo \"oom-bad Result=\$res (want oom-kill)\"; exit 1; }
    sudo journalctl --quiet --dmesg --since '@$start' --grep 'oom_memcg=/agos.slice/oom-bad.service' | tail -n 1 | grep -q . || { echo 'oom kill was not from oom-bad.service cgroup'; exit 1; }
    sudo systemctl reset-failed oom-bad 2>/dev/null || true" || return
  after_steady=$(in_vm systemctl show -P MainPID steady) || return
  [[ $after_steady == "$base_steady" ]] || { echo "steady PID changed: $base_steady -> $after_steady"; return 1; }
  in_vm systemctl is-active oom-ok || { echo "oom-ok is not active"; return 1; }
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
  local base_max now_max dropin
  base_max=$(in_vm systemctl show -P MemoryMax nix-daemon) || return
  [[ -n $base_max && $base_max != 536870912 ]] || { echo "unexpected base nix-daemon MemoryMax=$base_max"; return 1; }
  dropin='Service { name: "nix-daemon", run: "", more: "[Service]\nMemoryMax=536870912\n" }'
  config_units "$steady, $dropin" || return
  in_vm test -f /run/current-system/units/nix-daemon.service.d/zz-agos.conf || { echo "missing zz-agos.conf drop-in"; return 1; }
  now_max=$(in_vm systemctl show -P MemoryMax nix-daemon) || return
  [[ $now_max == 536870912 ]] || { echo "nix-daemon MemoryMax=$now_max (want 536870912)"; return 1; }
  config_units "$steady" || return
  now_max=$(in_vm systemctl show -P MemoryMax nix-daemon) || return
  [[ $now_max == "$base_max" ]] || { echo "nix-daemon MemoryMax=$now_max (want restored $base_max)"; return 1; }
}

broken_dropin_goes_back() { # SERVICE SETTINGS
  local before status=0
  before=$(system) || return
  in_vm 'sudo systemctl start nix-daemon && systemctl is-active nix-daemon && systemctl is-active nix-daemon.socket' || return
  config_units "$steady, Service { name: \"nix-daemon\", run: \"\", more: \"[Service]\\nRestart=always\\nRestartSec=1\\n$1\\n\" }" >"$state/dropin" 2>&1 || status=$?
  cat "$state/dropin"
  if ((status == 0)); then
    echo "kept a broken nix-daemon drop-in"
    in_vm "sudo agos-activate '$before' && sudo systemctl restart nix-daemon"
    return 1
  fi
  grep -F "so this machine is back on $before" "$state/dropin" &&
    [[ $(system) == "$before" ]] && in_vm 'systemctl is-active nix-daemon && systemctl is-active nix-daemon.socket &&
      ! test -e /run/current-system/units/nix-daemon.service.d/zz-agos.conf'
}

program_in_same_change() {
  local svc typo before
  svc='Service { name: "newtool", run: "exec sleep infinity", more: "[Service]\nExecStartPre=/run/current-system/tools/bin/hello --version\n" }'
  typo='Service { name: "typo", run: "true", more: "[Service]\nMemoryMux=2G\n" }'
  before=$(system) || return
  in_vm 'test ! -e /run/current-system/tools/bin/hello' || return
  if config_units "$steady, $svc" >"$state/tool" 2>&1; then echo "accepted missing hello"; return 1; fi
  grep -q hello "$state/tool" && ! grep -q 'back on' "$state/tool" || return 1
  if config_units "$steady, $svc, $typo" hello >"$state/tool" 2>&1; then echo "ignored the typo"; return 1; fi
  grep -q MemoryMux "$state/tool" && ! grep -q 'back on' "$state/tool" && [[ $(system) == "$before" ]] || return 1
  config_units "$steady, $svc" hello || return
  in_vm 'systemctl is-active newtool && test -x /run/current-system/tools/bin/hello' || return
  # The inverse must also be checked against the candidate, while hello is still live.
  before=$(system) || return
  if config_units "$steady, ${svc/newtool/removedtool}" >"$state/tool" 2>&1; then echo "accepted removed hello"; return 1; fi
  grep -q hello "$state/tool" && ! grep -q 'back on' "$state/tool" && [[ $(system) == "$before" ]]
}

wrong_directive_in_more_is_refused() {
  local before before_pid
  before=$(system) || return
  before_pid=$(in_vm systemctl show -P MainPID steady) || return
  [[ -n $before && -n $before_pid && $before_pid != 0 ]] || { echo "bad baseline: system=$before pid=$before_pid"; return 1; }
  ! config_units "$steady, Service { name: \"badmore\", run: \"true\", more: \"[Service]\\nMemoryMux=2G\\n\" }" >"$state/refused" 2>&1 || { echo "badmore was accepted"; return 1; }
  cat "$state/refused"
  { grep -q 'badmore' "$state/refused" && grep -q 'MemoryMux' "$state/refused" &&
    ! grep -q 'so this machine is back on' "$state/refused" &&
    [[ $(system) == "$before" && $(in_vm systemctl show -P MainPID steady) == "$before_pid" ]]; } || { echo "wrong refusal or machine changed"; return 1; }
  config_units "$steady, Service { name: \"goodmore\", run: \"exec sleep infinity\", more: \"[Service]\\nMemoryMax=2G\\n\" }"
}

hook_env_stays_with_user() {
  local svc
  svc=$(cat <<'BLOOD'
Service {
    name: "hookvars", run: "exit 21", user: .Named { name: "agent" }, when: .OnDemand
    env: [EnvVar { name: "HOOK_DATA", value: "  \"$$HOME %n\nend\\" }]
    more: "[Service]\nType=oneshot\n"
    on_fail: "printf '%s' \"$$HOOK_DATA\" > /var/lib/hookvars/data"
}
BLOOD
)
  config_units "$steady, $svc" || return
  in_vm sudo bash -se <<'PROBE' | grep -Fx hook-env-ok
set -euo pipefail
dir=/run/systemd/system/agos-failed@hookvars.service.d
mkdir "$dir"
trap 'rm -f "$dir/probe.conf"; rmdir "$dir"; systemctl daemon-reload' EXIT
cat >"$dir/probe.conf" <<'UNIT'
[Service]
ExecStartPre=+/bin/sh -c 'echo "$$(id -u):$${HOOK_DATA+set}" >/run/agos-hook-vars'
UNIT
systemctl daemon-reload
if systemctl start hookvars; then exit 1; fi
systemctl reset-failed hookvars
for i in {1..30}; do [[ ! -s /var/lib/hookvars/data ]] || break; sleep 0.1; done
printf '  "$HOME %%n\nend\\' | cmp - /var/lib/hookvars/data
[[ $(stat -c %U /var/lib/hookvars/data) == agent ]]
[[ $(</run/agos-hook-vars) == 0: ]] || { echo "a privileged command saw the service environment" >&2; exit 1; }
echo hook-env-ok
PROBE
}

on_fail_crash_and_job_once_an_hour() {
  local boom badjob calls lines job_calls invocation
  # Stay alive past agos-check (0.5 s) so apply commits before the crash loop begins.
  boom='Service { name: "boom", run: "sleep 0.7; for i in $$(seq 1 55); do echo \"BOOM $$INVOCATION_ID $$i\"; done; exit 7", user: .Own, on_fail: "data=$$(cat); n=$$(printf '\''%s\\n'\'' \"$$data\" | wc -l); f=$$(printf '\''%s\\n'\'' \"$$data\" | head -n1); l=$$(printf '\''%s\\n'\'' \"$$data\" | tail -n1); echo \"AGOS_HOOK_BOOM id=$$MONITOR_INVOCATION_ID n=$$n f=[$$f] l=[$$l]\"; exit 9", more: "[Service]\nRestart=always\nRestartSec=0.3\n" }'
  badjob='Service { name: "badjob", run: "for i in $$(seq 1 5); do echo \"JOB $$INVOCATION_ID $$i\"; done; exit 5", when: .At { calendar: "*:*:0/1" }, user: .Own, on_fail: "data=$$(cat); n=$$(printf '\''%s\\n'\'' \"$$data\" | wc -l); echo \"AGOS_HOOK_JOB id=$$MONITOR_INVOCATION_ID n=$$n\"" }'
  config_units "$steady, $boom, $badjob" || return
  in_vm 'sleep 4 && sudo systemctl stop badjob.timer boom 2>/dev/null || true' || return
  calls=$(in_vm 'sudo journalctl -b -o cat --no-pager | grep -c "^AGOS_HOOK_BOOM " || true') || return
  job_calls=$(in_vm 'sudo journalctl -b -o cat --no-pager | grep -c "^AGOS_HOOK_JOB " || true') || return
  echo "--    on_fail calls: boom=$calls badjob=$job_calls"
  [[ $calls == 1 && $job_calls == 1 ]] || { echo "expected boom=1 badjob=1, got boom=$calls badjob=$job_calls"; return 1; }
  lines=$(in_vm 'sudo journalctl -b -o cat --no-pager | grep "^AGOS_HOOK_BOOM "') || return
  echo "--    $lines"
  [[ $lines == *"id="* && $lines != *"id= "* && $lines == *"n=50 "* && $lines == *"f=[BOOM "*" 6]"* && $lines == *"l=[BOOM "*" 55]"* ]] || { echo "unexpected boom hook output: $lines"; return 1; }
  invocation=${lines#*id=}
  invocation=${invocation%% *}
  [[ $lines == *"f=[BOOM $invocation 6] l=[BOOM $invocation 55]" ]] || { echo "lines came from another run"; return 1; }
  in_vm 'sudo journalctl -b -o cat --no-pager | grep "^AGOS_HOOK_JOB " | grep -q "n=5"' || { echo "unexpected badjob hook output"; return 1; }
  # A failing hook (exit 9) must not leave a failed helper unit behind.
  in_vm 'sudo systemctl reset-failed boom badjob 2>/dev/null || true; ! systemctl list-units --failed --plain --no-legend | grep -q "."' || { echo "failed helper unit left behind"; return 1; }
}

job_started() {
  in_vm "for i in {1..40}; do
    if [[ -f /var/lib/quietjob/starts && \$(wc -l </var/lib/quietjob/starts) == $1 ]]; then exit 0; fi
    sleep 0.1
  done; echo 'expected $1 starts'; exit 1"
}

on_fail_not_called_on_stop_switch_undo() {
  local quiet quiet_v2 quietjob quietjob_v2 hits hook
  quiet='Service { name: "quiet", run: "exec sleep infinity", on_fail: "echo AGOS_HOOK_QUIET id=$$MONITOR_INVOCATION_ID" }'
  quiet_v2='Service { name: "quiet", run: "exec sleep 999", on_fail: "echo AGOS_HOOK_QUIET id=$$MONITOR_INVOCATION_ID" }'
  # The second job fails after undo has released its lock. Both commands really start.
  quietjob='Service { name: "quietjob", run: "trap '\''exit 11'\'' TERM; echo $$INVOCATION_ID >> starts; sleep 999", when: .At { calendar: "2099-01-01 00:00:00" }, on_fail: "echo AGOS_HOOK_QUIET undo-job id=$$MONITOR_INVOCATION_ID" }'
  quietjob_v2=${quietjob/exit 11/sleep 0.8; exit 12}
  config_units "$steady, $quiet, $quietjob" || return
  hook=$(in_vm systemctl show -P OnFailure quiet) || return
  [[ -n $hook ]] || { echo "quiet.service has no OnFailure unit"; return 1; }
  in_vm 'sudo systemctl stop quiet && sudo systemctl start --no-block quietjob' || return
  job_started 1 || return
  config_units "$steady, $quiet_v2, $quietjob_v2" || return
  in_vm 'sudo systemctl start --no-block quietjob' || return
  job_started 2 || return
  undo_within 1 || return
  job_started 3 || return
  in_vm sleep 0.5 || return
  hits=$(in_vm 'sudo journalctl -b -o cat --no-pager | grep -c "^AGOS_HOOK_QUIET " || true') || return
  [[ $hits == 0 ]] || {
    echo "on_fail ran during stop/switch/undo: hits=$hits"
    in_vm 'sudo journalctl -b -o cat --no-pager --grep "^AGOS_HOOK_QUIET "'
    return 1
  }
  # Prove this same service does call on_fail when it crashes outside the activation lock.
  in_vm 'sudo systemctl kill -s KILL quiet
    for i in $(seq 1 20); do
      c=$(sudo journalctl -b -o cat --no-pager | grep -c "^AGOS_HOOK_QUIET " || true)
      [[ $c == 1 ]] && exit 0
      sleep 0.25
    done
    echo "on_fail did not fire when quiet crashed (hits=$c)"; exit 1' || return
  # A later manual stop that exits with an error must still call the hook for this very job.
  in_vm 'id=$(tail -n1 /var/lib/quietjob/starts)
    sudo systemctl stop quietjob
    for i in {1..30}; do
      if sudo journalctl -b -q -o cat --no-pager -u agos-failed@quietjob.service | grep -Fx "AGOS_HOOK_QUIET undo-job id=$id"; then
        sudo systemctl reset-failed quietjob
        exit
      fi
      sleep 0.1
    done
    echo "manual stop of quietjob missing its hook for $id"; exit 1'
}

user_slice_limit() {
  local limit before svc
  limit='cat /sys/fs/cgroup/user.slice/user-1000.slice/memory.max'
  before=$(in_vm "$limit") || return
  [[ -n $before && $before != 4294967296 ]] || return 1
  svc='Service { name: "user-1000.slice", run: "", more: "[Slice]\nMemoryMax=4G\n" }'
  config_units "$steady, $svc" || return
  [[ $(in_vm "$limit") == 4294967296 ]] || { echo "missing limit on user-1000.slice"; return 1; }
  config_units "$steady" && [[ $(in_vm "$limit") == "$before" ]]
}

undo_within_s3_3() {
  local base_max now_max before pid added
  config_units "$steady" || return
  before=$(system) || return
  pid=$(in_vm systemctl show -P MainPID steady) || return
  base_max=$(in_vm systemctl show -P MemoryMax nix-daemon) || return
  [[ -n $base_max && $base_max != 536870912 ]] || { echo "unexpected base nix-daemon MemoryMax=$base_max"; return 1; }
  added='Service { name: "nix-daemon", run: "", more: "[Service]\nMemoryMax=536870912\n" },
    Service { name: "undowatch", run: "true", when: .OnChange { path: "/run/undo.flag" } },
    Service { name: "undosock", run: "true", when: .OnConnect {}, more: "[Socket]\nListenStream=/run/undo.sock\n" },
    Service { name: "undojob", run: "true", when: .At { calendar: "2099-01-01 00:00:00" } },
    Service { name: "undoapp", run: "echo $$WORD > word; exec sleep infinity", on_fail: "echo failed", env: [EnvVar { name: "WORD", value: "here" }], files: [File { path: "/etc/undoapp/note", text: "yes" }] }'
  config_units "$steady, $added" || return
  now_max=$(in_vm systemctl show -P MemoryMax nix-daemon) || return
  [[ $now_max == 536870912 ]] || { echo "nix-daemon MemoryMax=$now_max (want 536870912)"; return 1; }
  in_vm 'for unit in undoapp.service undowatch.path undosock.socket undojob.timer; do systemctl is-active "$unit" || exit 1; done
    test -S /run/undo.sock && grep -Fx here /var/lib/undoapp/word && grep -Fx yes /etc/undoapp/note &&
    systemctl cat agos-failed@undoapp.service >/dev/null' || return
  undo_within 1 || return
  now_max=$(in_vm systemctl show -P MemoryMax nix-daemon) || return
  [[ $now_max == "$base_max" ]] || { echo "nix-daemon MemoryMax=$now_max after undo (want $base_max)"; return 1; }
  [[ $(system) == "$before" && $(in_vm systemctl show -P MainPID steady) == "$pid" ]] &&
    in_vm 'test ! -e /run/undo.sock && test ! -e /etc/undoapp/note &&
      [[ -z $(systemctl list-units --all --plain --no-legend "undo*" "agos-failed@undo*") ]] &&
      ! systemctl cat agos-failed@undoapp.service >/dev/null 2>&1'
}

keep_base_processes() {
  local first bus login
  bus='Service { name: "dbus", run: "", env: [EnvVar { name: "AGOS_DEFERRED", value: "yes" }] }'
  login=${bus/dbus/systemd-logind}
  first=$(in_vm 'systemctl show -P MainPID dbus systemd-logind') || return
  [[ $(grep -cE '^[1-9][0-9]*$' <<<"$first") == 2 ]] || { echo "missing base PID: $first"; return 1; }
  config_units "$steady, $bus, $login" >"$state/deferred" 2>&1 || { cat "$state/deferred"; return 1; }
  cat "$state/deferred"
  [[ $(in_vm 'systemctl show -P MainPID dbus systemd-logind') == "$first" ]] || { echo "a protected service restarted"; return 1; }
  grep -q 'dbus.service.*restart' "$state/deferred" && grep -q 'systemd-logind.service.*restart' "$state/deferred" &&
    in_vm 'for name in dbus systemd-logind; do test -f /run/current-system/units/$name.service.d/zz-agos.conf || exit 1; done'
}

once_and_missed_timer_across_restart() {
  local now target target_cal once missed nomiss
  once='Service { name: "once", run: "echo once >> times", more: "[Service]\nType=oneshot\nRemainAfterExit=yes\nRestart=no\n" }'
  config_units "$steady, $once" || return
  in_vm '[[ $(sudo wc -l < /var/lib/once/times) == 1 ]] &&
    [[ $(systemctl show -P ActiveState once) == active ]] &&
    [[ $(systemctl show -P SubState once) == exited ]] &&
    [[ $(systemctl show -P Restart once) == no ]]' || { echo "once did not run cleanly once"; return 1; }
  # An unchanged apply must not re-run the oneshot.
  config_units "$steady, $once" || return
  in_vm '[[ $(sudo wc -l < /var/lib/once/times) == 1 ]]' || { echo "unchanged apply re-ran once"; return 1; }

  # Schedule both timers slightly ahead of VM UTC clock, halt before they fire, boot after they pass.
  now=$(in_vm date -u +%s) || return
  target=$((now + 6))
  target_cal=$(date -u -d "@$target" '+%Y-%m-%d %H:%M:%S')
  missed="Service { name: \"missed\", run: \"echo ran >> ran\", when: .At { calendar: \"$target_cal\" } }"
  nomiss="Service { name: \"nomiss\", run: \"echo ran >> ran\", when: .At { calendar: \"$target_cal\" }, more: \"[Timer]\\nPersistent=false\\n\" }"
  config_units "$steady, $once, $missed, $nomiss" || return
  in_vm '! sudo test -e /var/lib/missed/ran && ! sudo test -e /var/lib/nomiss/ran' || { echo "timer ran before halt"; return 1; }

  # halt cuts the power. Keep the first boot's evidence and the timer stamp on disk.
  in_vm '[[ $(sudo wc -l < /var/lib/once/times) == 1 ]] && sudo sync -f /var/lib/once/times' || return
  halt
  while (($(date -u +%s) < target + 2)); do sleep 0.5; done
  up "$(<"$state/vm")" && make_outside || return

  in_vm 'agos-check &&
    [[ $(sudo wc -l < /var/lib/once/times) == 2 ]] &&
    [[ $(sudo wc -l < /var/lib/missed/ran) == 1 ]] &&
    ! sudo test -e /var/lib/nomiss/ran' || { echo "unexpected state after restart"; return 1; }
  # Opposite: RemainAfterExit=no fails agos-check.
  ! config_units "$steady, Service { name: \"once\", run: \"echo once >> times\", more: \"[Service]\\nType=oneshot\\nRemainAfterExit=no\\nRestart=no\\n\" }" >/dev/null 2>&1 || { echo "RemainAfterExit=no was accepted"; return 1; }
}

tests() {
  make_outside
  config_units "" >/dev/null
  # Let the timeout run while the next tests change unrelated services.
  steady="$steady, $slow_hook"
  expect - "a failed job starts its hanging hook" start_slow_hook
  # U2 stays "-" until row 2 left adds device tags (udev), D-Bus policy/activation, and sshd_config replacement.
  expect - "env variables reach the process byte for byte (U2, partial)" env_byte_for_byte
  expect - "OnConnect starts, changes while running, proxies, and goes away (U2, partial)" on_connect_changed_and_removed
  expect - "a proxy waits for its backend on the first connection" proxy_waits_for_backend
  expect - "removing the socket removes its file too" socket_file_removed
  expect - "OnChange runs on change, coalesces bursts, and goes away (U2, partial)" on_change_coalesce_and_remove
  expect - "a changed mount gets its new size and a removed one is unmounted" mount_changes_and_goes_away
  expect - "OnDemand does not start until asked for (U2, partial)" ondemand_does_not_start_until_asked
  expect - "a memory limit kills only that service (U2, partial)" memory_limit_kills_only_one
  expect - "a hanging hook ends at 30 seconds and leaves no failed helper" slow_hook_times_out
  steady=${steady%", $slow_hook"}
  expect - "ProtectSystem=strict limits writes and AmbientCapabilities binds port 80 (U2, partial)" protect_system_strict_and_port_80
  expect - "a drop-in changes MemoryMax of nix-daemon and removing it restores it (U2, partial)" nix_daemon_dropin
  expect - "a base service that cannot start with its drop-in comes back" broken_dropin_goes_back "ExecStartPre=/bin/sh -c 'exit 42'"
  expect - "a base service that loops after startup also comes back" broken_dropin_goes_back "RuntimeMaxSec=150ms"
  expect - "hitting a service start limit also restores its socket" broken_dropin_goes_back "RuntimeMaxSec=150ms\\n[Unit]\\nStartLimitIntervalSec=30s\\nStartLimitBurst=2"
  expect U32 "a wrong directive name in more is refused before anything changes" wrong_directive_in_more_is_refused
  expect - "more sees a tool installed or removed by the same change" program_in_same_change
  expect - "only the unprivileged hook receives the service variables" hook_env_stays_with_user
  expect U32 "a crash and a failed job call on_fail with that run's lines once an hour" on_fail_crash_and_job_once_an_hour
  expect U32 "a stop, a switch and an undo do not call on_fail" on_fail_not_called_on_stop_switch_undo
  expect - "a user-UID.slice drop-in changes the live limit and removal restores it" user_slice_limit
  expect U32 "undo takes changes back within the time of S3.3" undo_within_s3_3
  expect U3 "a timer missed while the VM was off runs once, and Persistent=false does not" once_and_missed_timer_across_restart
  expect - "drop-ins for dbus and logind wait for a restart and say so" keep_base_processes
}
