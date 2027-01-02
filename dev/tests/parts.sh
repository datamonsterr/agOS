# shellcheck shell=bash disable=SC2154
# Parts of a machine: a part goes live and away, undo brings it back, duplicate ports are refused,
# only port changes run the ports step, idle timer jobs stay idle, and unchanged services keep their PID.
try=$state/try
steady='Service { name: "steady", run: "sleep infinity" }'
part_file='File { path: "/etc/part-test/note.conf", text: "from-part\n" }'
idle_job() { echo "Service { name: \"idle-job\", run: \"echo $1 >>runs\", when: .At { calendar: \"2099-01-01 00:00:00\" } }"; }
page() { echo "web_page(8082, \"$1\")"; }

write_config() { # PARTS [PACKAGES]
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn my_parts() -> Vec<Part> { [$1] }
EOF
  sed -i '0,/open_ports: .*/s//&, parts: my_parts()/' "$try/config/machines.blood"
  if [[ -n ${2:-} ]]; then
    sed -i "0,/packages: .*/s//packages: $2/" "$try/config/machines.blood"
  fi
}

config_parts() { write_config "$@" && apply "$try"; }

stage_config() { # PARTS PACKAGES
  write_config "$@" || return
  tar -C "$try" -c workspace.blood config schema compose |
    in_vm 'set -euo pipefail
      rm -rf agos && mkdir agos && tar -C agos -xm
      fleet=$(agos-evaluate --with-source agos/config)
      now=$(realpath /run/current-system)
      from=$(readlink "$now/base" || echo "$now")
      work=$(mktemp -d)
      trap '\''rm -rf "$work"'\'' EXIT
      "$from/agos/compose" "$from" "$(</proc/sys/kernel/hostname)" <<<"$fleet" |
        xargs --no-run-if-empty sudo nix-store --add-root "$work/root" --realise >/dev/null
      new=$("$from/agos/compose" "$from" "$(</proc/sys/kernel/hostname)" "$work/system" <<<"$fleet")
      sudo nix-store --option fsync-store-paths true --import <"$work/system" >/dev/null
      echo "$new"'
}

# Counts execve calls between updating /run/current-system and invoking agos-check.
count_switch_execs() { # PARTS
  local new
  new=$(stage_config "$1" '["strace", "hello", "jq"]') || return
  in_vm "sudo bash -c 'set -euo pipefail
    log=/run/parts-exec.log
    rm -f \"\$log\"
    trap \"rm -f \$log\" EXIT
    strace -f -s 4096 -e trace=execve -o \"\$log\" agos-activate \"$new\" >/dev/null
    awk '\''
      /execve\\(/ && /\"\\/run\\/current-system\\.new\"/ && /\"\\/run\\/current-system\"/ { mv = 1; next }
      mv && /execve\\(/ && /agos-check/ { check = 1; exit }
      mv && /execve\\(/ { count++; if (/agos-load-ports|ip6?tables-restore/) ports++ }
      END { if (!mv || !check) exit 2; print count + 0, ports + 0 }
    '\'' \"\$log\"'"
}

make_outside() {
  in_vm 'sudo sh -c "ip netns add out && ip link add in0 type veth peer name out0 netns out &&
    ip addr add 192.0.2.1/24 dev in0 && ip link set in0 up &&
    ip -n out addr add 192.0.2.2/24 dev out0 && ip -n out link set out0 up"'
}
outside() { in_vm "sudo ip netns exec out curl -s --max-time 2 --retry 3 --retry-connrefused --retry-delay 1 http://192.0.2.1:$1"; }
closed() { in_vm "sudo ip netns exec out curl -s --max-time 1 http://192.0.2.1:$1; [[ \$? == 28 ]]"; }
system() { in_vm readlink /run/current-system; }

# Hold each step until all three arrive. Fail the reload only after systemd can start the service.
parallel_switch_steps() {
  local new probe='Service { name: "probe", run: "touch started; exec sleep infinity" }'
  new=$(stage_config "Part { services: [$probe], files: [$part_file], open_ports: [8092] }" "") || return
  in_vm "sudo bash -se -- $new" <<'SH'
before=$(realpath /run/current-system)
gate=$(mktemp -d)
trap 'rm -rf "$gate"' EXIT
cat >"$gate/wait" <<'BASH'
meet() {
  [[ /run/current-system -ef $target ]] || return 0
  touch "$gate/$1"
  local end=$((SECONDS + 5))
  until [[ -e $gate/files && -e $gate/units && -e $gate/ports ]]; do
    ((SECONDS < end)) || { echo "$1 ran alone"; touch "$gate/timeout"; return 1; }
    sleep 0.02
  done
}
case $0 in
  */agos/setup-etc) meet files || exit 1 ;;
  */agos-load-ports) meet ports || exit 1 ;;
  */agos-activate)
    systemctl() {
      command systemctl "$@" || return
      if [[ $1 == daemon-reload && /run/current-system -ef $target ]]; then
        meet units || return 1
        echo "refusing the new units"
        return 1
      fi
    } ;;
esac
BASH
if BASH_ENV="$gate/wait" gate=$gate target=$1 agos-activate "$1" </dev/null >"$gate/log" 2>&1; then exit 1; fi
cat "$gate/log"
grep -Fx "refusing the new units" "$gate/log"
[[ ! -e $gate/timeout && /run/current-system -ef $before && ! -e /etc/part-test/note.conf && ! -e /var/lib/probe/started ]]
agos-activate "$1" </dev/null
[[ -e /var/lib/probe/started ]]
agos undo </dev/null
SH
}

# Both run at once, so systemd can read its units between any two steps of setup-etc. This stops setup-etc at the first
# step after which the units are gone, and lets systemd read them there.
units_stay_while_files_change() {
  local new probe='Service { name: "probe", run: "touch started; exec sleep infinity" }'
  new=$(stage_config "Part { services: [$probe], files: [$part_file], open_ports: [8092] }" "") || return
  in_vm "sudo bash -se -- $new" <<'SH'
gate=$(mktemp -d)
trap 'rm -rf "$gate"' EXIT
cat >"$gate/Hold.pm" <<'PERL'
package Hold;
sub mark { open my $file, ">", "$ENV{gate}/$_[0]" }
BEGIN {
    *CORE::GLOBAL::unlink = sub {
        my $count = CORE::unlink(@_ ? @_ : $_);
        mark("used");
        unless (-e "/etc/systemd/system" or -e "$ENV{gate}/gone") {
            mark("gone");
            for (1 .. 500) { last if -e "$ENV{gate}/reloaded"; select undef, undef, undef, 0.01 }
        }
        return $count;
    };
}
1;
PERL
cat >"$gate/hold" <<'BASH'
if [[ $0 == */agos/setup-etc && /run/current-system -ef $target ]]; then
  export PERL5OPT="-I$gate -MHold"
  trap 'touch "$gate/done"' EXIT
fi
systemctl() {
  [[ $1 == daemon-reload && /run/current-system -ef $target ]] || { command systemctl "$@"; return; }
  local i status=0
  for ((i = 0; i < 500; i++)); do [[ ! -e $gate/gone && ! -e $gate/done ]] || break; sleep 0.01; done
  command systemctl "$@" || status=$?
  touch "$gate/reloaded"
  return "$status"
}
BASH
# An undo leaves the files of a service, so the one of the test before is still there.
rm -f /var/lib/probe/started
status=0
BASH_ENV="$gate/hold" gate=$gate target=$1 agos-activate "$1" </dev/null || status=$?
[[ ! -e $gate/gone ]] || echo "setup-etc took /etc/systemd/system away while systemd could read it"
[[ $status == 0 && -e $gate/used && -e $gate/done && -e $gate/reloaded && ! -e $gate/gone && -e /var/lib/probe/started ]] || status=1
[[ ! /run/current-system -ef $1 ]] || agos undo </dev/null
exit "$status"
SH
}

only_ports_run_firewall() {
  local part='Part { open_ports: [8092] }' tools files services ports
  config_parts "$part" '["strace", "hello"]' >/dev/null || return
  tools=$(count_switch_execs "$part") || return
  part+=", Part { files: [$part_file] }"
  files=$(count_switch_execs "$part") || return
  part+=", Part { services: [$steady] }"
  services=$(count_switch_execs "$part") || return
  ports=$(count_switch_execs "${part/8092/8092, 8094}") || return
  echo "--    execve counts (all, firewall): tools=$tools file=$files service=$services port=$ports"
  [[ $tools == "0 0" && $files == *" 0" && $services == *" 0" && ${ports##* } -eq 3 ]]
}

part_goes_live_and_away_and_undo() {
  local part
  part="Part { services: [$(page one), $steady], files: [$part_file], open_ports: [8092] }"
  # The process count left port 8092 open and took python3 out of the tools.
  apply . >/dev/null || return
  in_vm 'systemd-run --quiet --user python3 -m http.server 8092 --directory /etc/agos' || return
  closed 8092 && closed 8093 || return
  config_parts "$part" || return
  [[ $(outside 8082) == one ]] && outside 8092/version >/dev/null && closed 8093 || return
  in_vm 'cat /etc/part-test/note.conf' | grep -Fx 'from-part' && in_vm systemctl is-active steady || return
  config_parts "" || return
  closed 8082 && closed 8092 || return
  ! in_vm 'test -e /etc/part-test/note.conf' || return
  in_vm 'systemctl list-units --plain --no-legend --all "web-8082*" steady' | wc -c | grep -x 0 || return
  undo_within 1 || return
  [[ $(outside 8082) == one ]] && outside 8092/version >/dev/null || return
  in_vm 'cat /etc/part-test/note.conf' | grep -Fx 'from-part' && in_vm systemctl is-active steady
}

duplicate_port_is_refused() {
  local before
  before=$(system)
  ! config_parts 'Part { open_ports: [8092] }, Part { open_ports: [8092] }' >"$state/refused" 2>&1 || return
  cat "$state/refused"
  grep -q '8092' "$state/refused" && grep -qF 'parts[0]' "$state/refused" && grep -qF 'parts[1]' "$state/refused" || return
  [[ $(system) == "$before" && $(outside 8082) == one ]] && in_vm systemctl is-active steady
}

unchanged_service_keeps_pid() {
  local before now part
  before=$(in_vm systemctl show -P MainPID steady)
  part="Part { services: [$(page two), $steady, $(idle_job one)], files: [$part_file], open_ports: [8092] }"
  config_parts "$part" || return
  now=$(in_vm systemctl show -P MainPID steady)
  echo "steady PID was $before and is $now"
  [[ -n $before && $before != 0 && $now == "$before" && $(outside 8082) == two ]] || return
  in_vm 'systemctl is-active idle-job.timer && [[ $(systemctl show -P ExecMainStartTimestampMonotonic idle-job.service) == 0 ]]'
}

idle_timer_service_not_started() {
  local before_steady before_timer part
  before_steady=$(in_vm systemctl show -P MainPID steady)
  before_timer=$(in_vm systemctl show -P ActiveEnterTimestampMonotonic idle-job.timer)
  part="Part { services: [$(page two), $steady, $(idle_job two)], files: [$part_file], open_ports: [8092] }"
  config_parts "$part" || return
  [[ $(in_vm systemctl show -P MainPID steady) == "$before_steady" ]] || return
  [[ $(in_vm systemctl show -P ActiveEnterTimestampMonotonic idle-job.timer) == "$before_timer" ]] || return
  in_vm 'systemctl is-active idle-job.timer && [[ $(systemctl show -P ActiveState idle-job.service) == inactive ]] &&
    [[ $(systemctl show -P ExecMainStartTimestampMonotonic idle-job.service) == 0 ]] && ! sudo test -e /var/lib/idle-job/runs'
}

# A timer job is "activating" for as long as its command runs.
running_timer_service_restarts() {
  local job='Service { name: "long-job", run: "exec sleep 600", when: .At { calendar: "2099-01-01 00:00:00" } }'
  local part before now timer
  part="Part { services: [$(page two), $steady, $(idle_job two), $job], files: [$part_file], open_ports: [8092] }"
  config_parts "$part" || return
  timer=$(in_vm systemctl show -P ActiveEnterTimestampMonotonic long-job.timer) || return
  in_vm 'sudo systemctl start --no-block long-job.service' || return
  before=$(in_vm systemctl show -P MainPID long-job.service) || return
  [[ $before -gt 0 ]] || return
  config_parts "${part/sleep 600/sleep 601}" || return
  now=$(in_vm systemctl show -P MainPID long-job.service) || return
  [[ $now -gt 0 && $now != "$before" && $(in_vm systemctl show -P ActiveEnterTimestampMonotonic long-job.timer) == "$timer" ]]
}

survives_restart() {
  halt
  up "$(<"$state/vm")" && make_outside || return
  [[ $(outside 8082) == two ]] || return
  in_vm 'agos-check && cat /etc/part-test/note.conf | grep -Fx from-part &&
    systemctl is-active steady idle-job.timer &&
    [[ $(systemctl show -P ExecMainStartTimestampMonotonic idle-job.service) == 0 ]] && ! sudo test -e /var/lib/idle-job/runs &&
    systemd-run --quiet --user python3 -m http.server 8092 --directory /etc/agos' || return
  outside 8092/version >/dev/null && closed 8093
}

# Before agos/live, only the port rules themselves told us what was open.
legacy_ports() {
  in_vm 'set -euo pipefail
    old=$(mktemp -d)
    tar -C /run/current-system --exclude=./agos/live --exclude=./agos/ports4 --exclude=./agos/ports6 -c . | tar -C "$old" -x
    chmod u+w "$old/agos"
    sed "/agos-forward/d" /run/current-system/agos/ports4 >"$old/agos/ports"
    [[ ! -e $old/agos/live && -f $old/agos/ports ]]
    legacy=$(sudo nix store add "$old")
    sudo agos-activate "$legacy"' || return
  outside 8092/version && config_parts "" && closed 8092 && in_vm agos undo && outside 8092/version
}

base_key_follows_base_settings() {
  local key field edit changed
  key=$(base_key <generated/fleet.json) || return
  # Check each setting both on the machine and inside one part.
  for field in 'packages=["hello"]' 'services=[{name:"app",run:"true"}]' 'files=[{path:"/etc/app.conf",text:"hi"}]' 'open_ports=[8090]'; do
    for edit in ".[0].$field" ".[0].parts=[{}] | .[0].parts[0].$field"; do
      echo "$edit"
      changed=$(jq "$edit" generated/fleet.json | base_key) || return
      [[ $changed == "$key" ]] || return 1
    done
  done
  for edit in '.[0].home.git.name="Agent"' '.[0].ssh=false' '.[0].timezone="Europe/Paris"'; do
    changed=$(jq "$edit" generated/fleet.json | base_key) || return
    [[ $changed == "$key" ]] || return 1
  done
  for field in name role boot state_version ssh_keys watchdog_secs auto_update agent_memory_percent; do
    echo "$field"
    changed=$(jq --arg field "$field" 'del(.[0][$field])' generated/fleet.json | base_key) || return
    [[ $changed != "$key" ]] || return 1
  done
}

tests() {
  expect - "only settings of the base change the VM base key" base_key_follows_base_settings
  make_outside
  expect - "files, units and ports run at once and a failed step prevents a service start" parallel_switch_steps
  expect - "systemd finds its units at every step of setup-etc" units_stay_while_files_change
  expect - "only a port change runs the firewall, and a tools change runs no step" only_ports_run_firewall
  expect - "a part with a service, a file and a port goes live, away, and undo brings it back" part_goes_live_and_away_and_undo
  expect - "a second part with the same port is refused before anything changes" duplicate_port_is_refused
  expect - "the process ID of a service that did not change stays" unchanged_service_keeps_pid
  expect - "a service whose timer did not change is not started while it is idle" idle_timer_service_not_started
  expect - "a changed job starts again while it runs and its timer stays" running_timer_service_restarts
  expect - "the part is still there after a restart" survives_restart
  expect - "ports from before agos/live close and open again on the way back" legacy_ports
}
