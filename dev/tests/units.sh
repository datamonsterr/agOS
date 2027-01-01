# shellcheck shell=bash disable=SC2154
# Service overrides, failure hooks and base drop-ins.
# Device (systemd tag), D-Bus, and sshd_config rollback wait for row 2 left (opened /etc folders
# and replacing base files), so U2 lines print "-" instead of "U2".
# shellcheck source=dev/tests/switch.bash
. dev/tests/switch.bash
steady='Service { name: "steady", run: "exec sleep infinity" }'
slow_hook='Service { name: "slowhook", run: "exit 8", when: .OnDemand, more: "[Service]\nType=oneshot\n", on_fail: "cd /var/lib/slowhook; trap '\''date +%s > ended; exit 0'\'' TERM; date +%s > began; sleep 90; touch wrong" }'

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
  in_vm 'sudo systemctl stop nix-daemon && systemctl is-active nix-daemon.socket' || return
  base_max=$(in_vm systemctl show -P MemoryMax nix-daemon) || return
  [[ -n $base_max && $base_max != 536870912 ]] || { echo "unexpected base nix-daemon MemoryMax=$base_max"; return 1; }
  dropin='Service { name: "nix-daemon", run: "", more: "[Service]\nMemoryMax=536870912\n" }'
  config_units "$steady, $dropin" || return
  in_vm 'test -f /run/current-system/units/nix-daemon.service.d/zz-agos.conf &&
    [[ $(systemctl show -P ActiveState nix-daemon) == inactive ]]' || { echo "missing drop-in or started an idle daemon"; return 1; }
  now_max=$(in_vm systemctl show -P MemoryMax nix-daemon) || return
  [[ $now_max == 536870912 ]] || { echo "nix-daemon MemoryMax=$now_max (want 536870912)"; return 1; }
  config_units "$steady" || return
  now_max=$(in_vm systemctl show -P MemoryMax nix-daemon) || return
  [[ $now_max == "$base_max" ]] || { echo "nix-daemon MemoryMax=$now_max (want restored $base_max)"; return 1; }
  in_vm '[[ $(systemctl show -P ActiveState nix-daemon) == inactive ]]'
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

daemon_ready() {
  in_vm 'sudo systemctl reset-failed nix-daemon.service nix-daemon.socket &&
    sudo systemctl start nix-daemon.socket && sudo systemctl start nix-daemon.service'
}

daemon_at_limit() {
  in_vm 'for i in {1..60}; do
      if [[ $(systemctl show -P Result nix-daemon.socket) == service-start-limit-hit ]] &&
        [[ $(systemctl show -P Result nix-daemon.service) == start-limit-hit ]]; then exit 0; fi
      sleep 0.05
    done
    systemctl show -p ActiveState -p Result nix-daemon.service nix-daemon.socket
    exit 1'
}

daemon_restored() {
  in_vm 'test ! -e /run/current-system/units/nix-daemon.service.d/zz-agos.conf &&
    [[ /nix/var/nix/profiles/system -ef /run/current-system ]] &&
    systemctl is-active nix-daemon.service && systemctl is-active nix-daemon.socket'
}

unrelated_base_failure() {
  daemon_ready || return
  in_vm 'sudo systemctl kill -s KILL nix-daemon.service || exit 1
    for i in {1..30}; do systemctl is-failed --quiet nix-daemon.service && exit 0; sleep 0.05; done
    exit 1' || return
  config_units "$steady" hello && in_vm systemctl is-failed nix-daemon.service && daemon_ready
}

reject_change() { # SERVICES
  local before
  before=$(system) || return
  if config_units "$1, Service { name: \"refused\", run: \"exit 42\" }" >"$state/refused" 2>&1; then
    echo "accepted a broken service"
    return 1
  fi
  cat "$state/refused"
  grep -Fq "refused.service does not run" "$state/refused" &&
    grep -Fq "so this machine is back on $before" "$state/refused" &&
    [[ $(system) == "$before" && $(in_vm cat /run/agos-live) == "$before" ]]
}

boot_menu_rollback() {
  local older default
  config_units "$steady" || return
  older=$(system) || return
  config_units "$steady, Service { name: \"nix-daemon\", run: \"\", more: \"[Service]\\nMemoryMax=512M\\n\" }" || return
  default=$(system) || return
  [[ $older != "$default" ]] || return 1
  halt
  up "$(<"$state/vm")" "" "$older" || return
  in_vm "[[ /run/booted-system -ef $older && /run/current-system -ef $older && /nix/var/nix/profiles/system -ef $default ]]" &&
    reject_change "$steady" &&
    in_vm "[[ /nix/var/nix/profiles/system -ef $default ]] && systemctl is-active steady"
}

# A fault outside the agOS config survives every restart, even after rollback.
failed_before_dropin() ( # add | undo | remove | reject
  local before rule=/run/systemd/system/nix-daemon.service.d/00-test-failure.conf
  local dropin='Service { name: "nix-daemon", run: "", env: [EnvVar { name: "HARMLESS", value: "yes" }] }'
  local file=/run/current-system/units/nix-daemon.service.d/zz-agos.conf
  daemon_ready && config_units "$steady" || return
  before=$(system) || return
  if [[ $1 == undo || $1 == remove ]]; then config_units "$steady, $dropin" || return; fi
  in_vm "sudo mkdir -p '${rule%/*}' && test ! -e '$rule' && sudo tee '$rule' >/dev/null" <<'UNIT' || return
[Unit]
StartLimitIntervalSec=0
[Service]
Restart=no
ExecStartPre=/bin/sh -c 'exit 76'
UNIT
  trap 'in_vm "sudo rm $rule && sudo systemctl daemon-reload" && daemon_ready' EXIT
  in_vm 'sudo systemctl daemon-reload && ! sudo systemctl restart nix-daemon && systemctl is-failed nix-daemon' || return
  case $1 in
    add) config_units "$steady, $dropin" && in_vm test -f "$file" ;;
    undo) in_vm agos undo && [[ $(system) == "$before" ]] && in_vm test ! -e "$file" ;;
    remove) config_units "$steady" && in_vm test ! -e "$file" ;;
    reject)
      reject_change "$steady, $dropin" && in_vm test ! -e "$file" &&
        config_units "$steady" hello && in_vm hello && in_vm agos undo && [[ $(system) == "$before" ]]
      ;;
  esac || return
  in_vm 'systemctl is-failed nix-daemon && [[ /nix/var/nix/profiles/system -ef /run/current-system ]]'
)

# Let only the first run fail or wait. A second run would finish successfully
# and be inactive, so checking a job like a daemon would refuse the switch.
base_job_untouched() ( # failed | activating
  local name=systemd-tmpfiles-clean mark=/run/agos-job-runs first='exit 23'
  local rule=/run/systemd/system/$name.service.d/00-test-job.conf
  [[ $1 == failed ]] || first='exec /run/current-system/sw/bin/sleep infinity'
  in_vm "sudo mkdir -p '${rule%/*}' && test ! -e '$rule' && sudo tee '$rule' >/dev/null" <<UNIT || return
[Service]
ExecStart=
ExecStart=/bin/sh -c 'if test -e $mark; then echo again >>$mark; exit 0; fi; echo first >$mark; $first'
UNIT
  trap 'in_vm "sudo systemctl stop $name; sudo systemctl reset-failed $name; sudo rm -f $mark $rule; sudo systemctl daemon-reload"' EXIT
  in_vm "sudo systemctl daemon-reload && [[ \$(systemctl show -P Type $name) == oneshot ]] &&
    sudo systemctl start --no-block $name || exit 1
    for i in {1..50}; do
      if [[ -s $mark && \$(systemctl show -P ActiveState $name) == $1 ]]; then exit 0; fi
      sleep 0.05
    done
    systemctl status $name
    exit 1" || return
  if config_units "$steady, Service { name: \"$name\", run: \"\", env: [EnvVar { name: \"TEST_JOB\", value: \"yes\" }] }" &&
    in_vm "test -f /run/current-system/units/$name.service.d/zz-agos.conf && [[ \$(systemctl show -P ActiveState $name) == $1 ]]" &&
    undo_within 1 &&
    in_vm "[[ \$(systemctl show -P ActiveState $name) == $1 && \$(sudo cat $mark) == first ]]"; then
    return 0
  fi
  in_vm "systemctl show -p ActiveState -p Result $name; sudo cat $mark"
  return 1
)

retained_job_after_cut() (
  local name=systemd-tmpfiles-resetup
  in_vm "sudo systemctl start $name && [[ \$(systemctl show -P SubState $name) == exited ]]" || return
  write_units "$steady, Service { name: \"$name\", run: \"\", more: \"[Service]\\nExecStartPre=/bin/sh -c 'test ! -e /run/deny-job'\\n\" }" || return
  cut_switch check || return
  trap 'in_vm "sudo rm -f /run/deny-job; sudo systemctl reset-failed $name"' EXIT
  in_vm "sudo touch /run/deny-job && ! sudo systemctl restart $name && systemctl is-failed $name" &&
    in_vm agos undo && in_vm "systemctl is-active $name && test ! -e /run/current-system/units/$name.service.d/zz-agos.conf"
)

# The hash order of these particular names happens to put the socket first even
# in a single invocation. Check the two actual calls, independently of that order.
socket_before_daemon() {
  in_vm sudo bash -se <<'TRACE'
log=$(mktemp)
trap 'rm -f "$log"' EXIT
strace -f -s 512 -e trace=execve -o "$log" agos undo
awk '
  /execve\(.*\["systemctl", "(start|restart)"/ && / = 0$/ {
    print
    if (/"nix-daemon\.socket"/) socket = NR
    if (/"nix-daemon\.service"/) service = NR
  }
  END { exit !(socket && socket < service) }
' "$log"
TRACE
}

# Let the drop-in pass its check, then fail each new start until the socket fails too.
repair_after_limit() { # undo | order | apply, [TOOL]
  local dropin='Service { name: "nix-daemon", run: "", more: "[Unit]\nStartLimitIntervalSec=60s\nStartLimitBurst=3\n[Service]\nRestart=always\nRestartSec=50ms\nExecStartPre=/bin/sh -c '\''test ! -e /run/deny-daemon'\''\n" }'
  daemon_ready && config_units "$steady, $dropin" "${2:-}" || return
  in_vm 'sudo touch /run/deny-daemon && ! sudo systemctl restart nix-daemon' || return
  daemon_at_limit || return
  if [[ $1 == undo ]]; then
    undo_within 1 || return
  elif [[ $1 == order ]]; then
    socket_before_daemon || return
  else
    # An existing failure must not veto an unrelated change of tools.
    config_units "$steady, $dropin" hello && daemon_at_limit || return
    config_units "$steady" || return
  fi
  in_vm sudo rm /run/deny-daemon && daemon_restored
}

retry_cut_dropin() { # With a start limit, or between automatic restarts.
  local before limit='StartLimitIntervalSec=60s\nStartLimitBurst=2' delay=50ms
  if [[ ${1:-} == loop ]]; then limit=StartLimitIntervalSec=0; delay=1s; fi
  before=$(system) || return
  daemon_ready || return
  write_units "$steady, Service { name: \"nix-daemon\", run: \"\", more: \"[Unit]\\n$limit\\n[Service]\\nRestart=always\\nRestartSec=$delay\\nRuntimeMaxSec=150ms\\n\" }" || return
  cut_switch check || return
  if [[ ${1:-} == loop ]]; then
    in_vm 'for i in {1..50}; do [[ $(systemctl show -P SubState nix-daemon) == auto-restart ]] && exit 0; sleep 0.05; done; exit 1' || return
  else daemon_at_limit || return; fi
  if [[ ${1:-} == other ]]; then
    write_units "$steady, Service { name: \"after-cut\", run: \"exit 42\" }" || return
    tar -C "$try" -c config | in_vm "tar -C agos -xm" || return
  fi
  if in_vm agos apply agos/config >"$state/retry" 2>&1; then
    cat "$state/retry"
    echo "retry kept a broken drop-in"
    return 1
  fi
  cat "$state/retry"
  [[ ${1:-} != other ]] || grep -q "after-cut.service does not run" "$state/retry" || return 1
  grep -F "so this machine is back on $before" "$state/retry" &&
    [[ $(system) == "$before" ]] && daemon_restored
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

hook_runtime_directory() {
  local services=$steady name user
  for name in agent own root named; do
    case $name in
      agent) user=.Agent ;;
      own) user=.Own ;;
      root) user=.Root ;;
      named) user='.Named { name: "agent" }' ;;
    esac
    services+=", Service { name: \"rtd-$name\", user: $user, more: \"[Service]\\nRuntimeDirectory=rtd-$name\\n\",
      run: \"echo \$\$RUNTIME_DIRECTORY > path; exec sleep infinity\", on_fail: \"echo CRASH-$name\" }"
  done
  config_units "$services" || return
  # Leave a stop mark from the switch. The next real crash must still call the hook.
  config_units "${services//path; exec sleep infinity/path; exec sleep 999}" || return
  in_vm 'set -e
    for name in agent own root named; do
      dir=$(sudo cat /var/lib/rtd-$name/path)
      echo "$name RUNTIME_DIRECTORY=$dir"
      [[ $dir == /run/rtd-$name && -d $dir && ! -e /run/agos-hour-rtd-$name ]]
      sudo test -d /var/lib/rtd-$name/.agos-stopped
    done
    sudo systemctl kill -s KILL rtd-{agent,own,root,named}.service
    for name in agent own root named; do
      for i in {1..30}; do
        if sudo journalctl -b -q -o cat --no-pager -u agos-failed@rtd-$name.service | grep -Fx "CRASH-$name"; then continue 2; fi
        sleep 0.1
      done
      echo "missing hook after $name crashed"
      exit 1
    done'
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

refuse_manual_stop() {
  local before
  before=$(in_vm 'systemctl is-active --quiet systemd-tmpfiles-setup &&
    [[ $(systemctl show -P RefuseManualStop systemd-tmpfiles-setup) == yes ]] &&
    systemctl show -P InvocationID systemd-tmpfiles-setup') || return
  [[ -n $before ]] || return 1
  config_units "$steady, Service { name: \"systemd-tmpfiles-setup\", run: \"\", env: [EnvVar { name: \"AGOS_DEFERRED\", value: \"yes\" }] }" >"$state/protected" 2>&1 ||
    { cat "$state/protected"; return 1; }
  cat "$state/protected"
  grep -q 'systemd-tmpfiles-setup.service.*restart' "$state/protected" &&
    in_vm test -f /run/current-system/units/systemd-tmpfiles-setup.service.d/zz-agos.conf &&
    [[ $(in_vm systemctl show -P InvocationID systemd-tmpfiles-setup) == "$before" ]]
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

tests() {
  config_units "" >/dev/null
  # Let the timeout run while the next tests change unrelated services.
  steady="$steady, $slow_hook"
  expect - "a failed job starts its hanging hook" start_slow_hook
  # U2 stays "-" until row 2 left adds device tags (udev), D-Bus policy/activation, and sshd_config replacement.
  expect - "env variables reach the process byte for byte (U2, partial)" env_byte_for_byte
  expect - "a changed mount gets its new size and a removed one is unmounted" mount_changes_and_goes_away
  expect - "a memory limit kills only that service (U2, partial)" memory_limit_kills_only_one
  expect - "ProtectSystem=strict limits writes and AmbientCapabilities binds port 80 (U2, partial)" protect_system_strict_and_port_80
  expect - "a drop-in changes MemoryMax of nix-daemon and removing it restores it (U2, partial)" nix_daemon_dropin
  expect - "a base service that cannot start with its drop-in comes back" broken_dropin_goes_back "ExecStartPre=/bin/sh -c 'exit 42'"
  expect - "a base service that loops after startup also comes back" broken_dropin_goes_back "RuntimeMaxSec=150ms"
  expect - "hitting a service start limit also restores its socket" broken_dropin_goes_back "RuntimeMaxSec=150ms\\n[Unit]\\nStartLimitIntervalSec=30s\\nStartLimitBurst=2"
  expect - "an unrelated base failure does not block a change of tools" unrelated_base_failure
  expect - "a drop-in leaves a failed base job for its next run" base_job_untouched failed
  expect - "a drop-in leaves a running base job alone" base_job_untouched activating
  expect - "undo after a cut restores a failed base oneshot with RemainAfterExit" retained_job_after_cut
  expect - "a lasting base failure allows a new drop-in" failed_before_dropin add
  expect - "a lasting base failure allows undo of a drop-in" failed_before_dropin undo
  expect - "a lasting base failure allows removing a drop-in" failed_before_dropin remove
  expect - "a lasting base failure allows rollback of a rejected drop-in and the next change" failed_before_dropin reject
  expect - "undo repairs a daemon and its socket after a late start limit" repair_after_limit undo
  expect - "undo starts the socket in its own call before the daemon" repair_after_limit order strace
  expect - "removing a drop-in repairs a daemon and its socket after a late start limit" repair_after_limit apply
  expect - "retry after a cut in agos-check rejects the broken drop-in and restores the daemon and socket" retry_cut_dropin
  expect - "retry after a cut also rejects a drop-in between automatic restarts" retry_cut_dropin loop
  expect - "a different bad config after a cut returns to the last default" retry_cut_dropin other
  expect - "a hanging hook ends at 30 seconds and leaves no failed helper" slow_hook_times_out
  steady=${steady%", $slow_hook"}
  expect U32 "a wrong directive name in more is refused before anything changes" wrong_directive_in_more_is_refused
  expect - "more sees a tool installed or removed by the same change" program_in_same_change
  expect - "only the unprivileged hook receives the service variables" hook_env_stays_with_user
  expect - "on_fail preserves RuntimeDirectory and sees the next crash for all four users" hook_runtime_directory
  expect U32 "a crash and a failed job call on_fail with that run's lines once an hour" on_fail_crash_and_job_once_an_hour
  expect U32 "a stop, a switch and an undo do not call on_fail" on_fail_not_called_on_stop_switch_undo
  expect - "a user-UID.slice drop-in changes the live limit and removal restores it" user_slice_limit
  expect U32 "undo takes changes back within the time of S3.3" undo_within_s3_3
  expect - "drop-ins for dbus and logind wait for a restart and say so" keep_base_processes
  expect - "a drop-in with RefuseManualStop waits for a restart and is named" refuse_manual_stop
  expect - "a refused change returns to the system chosen in the boot menu" boot_menu_rollback
}
