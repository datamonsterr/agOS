# shellcheck shell=bash disable=SC2154
# Services, timers, files and ports of a config: they go live, a bad one goes back, and all of it is there
# after a power cut. dev/vm runs this.
try=$state/try
page() { echo "web_page(8081, \"$1\")"; }
steady='Service { name: "steady", run: "sleep infinity" }'
clock='Service { name: "clock", run: "date >>times", when: .At { calendar: "*:*:0/1" }, user: .Own }'
# It always runs when the config drops it. systemd calls a job that it stopped "failed".
long='Service { name: "long", run: "sleep 1000", when: .At { calendar: "*:*:0/1" } }'
file='File { path: "/etc/app/app.conf", text: "100% \"$HOME\"\n" }'

config() { # PORTS FILES SERVICES, as lists in Blood
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn ports() -> Vec<u64> { [$1] }
pub fn files() -> Vec<File> { [${2//\$/\$\$}] }
pub fn services() -> Vec<Service> { [$3] }
EOF
  sed -i '0,/open_ports: .*/s//open_ports: ports(), files: files(), services: services()/' "$try/config/machines.blood"
  apply "$try"
}
# Says nothing, unless it fails. Then also what the services that failed said, because nobody can ask them later.
quiet_config() {
  if config "$@" >"$state/applied"; then return; fi
  cat "$state/applied"
  in_vm 'systemctl list-units --failed --plain --no-legend | while read -r unit _; do sudo journalctl -b -u "$unit" -n 8 --no-pager </dev/null; done'
  return 1
}
# The time of "agos apply" on the machine.
config_in_2s() {
  quiet_config "$@" || return
  cat "$state/applied"
  (($(sed -nE 's/^--    agos apply: ([0-9]+) ms$/\1/p' "$state/applied") <= 20 * ${AGOS_TIME_PERCENT:-100}))
}
# From another network, because the firewall lets everything from the machine itself in.
make_outside() {
  in_vm 'sudo sh -c "ip netns add out && ip link add in0 type veth peer name out0 netns out &&
    ip addr add 192.0.2.1/24 dev in0 && ip link set in0 up &&
    ip -n out addr add 192.0.2.2/24 dev out0 && ip -n out link set out0 up"'
}
outside() { in_vm "sudo ip netns exec out curl -s --max-time 2 --retry 3 --retry-connrefused --retry-delay 1 http://192.0.2.1:$1"; }
# The firewall gives no answer at all, so one try is enough. "Refused" would mean that it is open.
closed() { in_vm "sudo ip netns exec out curl -s --max-time 1 http://192.0.2.1:$1; [[ \$? == 28 ]]"; }

port_opens() {
  in_vm 'for port in 8090 8091; do systemd-run --quiet --user python3 -m http.server $port --directory /etc/agos; done'
  closed 8090 && config_in_2s 8090 "" "" && outside 8090/version && closed 8091
}
file_is_there() { config_in_2s 8090 "$file" "" && in_vm cat /etc/app/app.conf | grep -Fx '100% "$HOME"'; }
service_runs() { config_in_2s 8090 "$file" "$(page one), $steady" && [[ $(outside 8081) == one ]] && in_vm 'systemctl show -P User steady; systemctl show -P ControlGroup steady' | tee -a /dev/stderr | paste -sd' ' | grep -x 'agent /agos.slice/steady.service'; }
pids() { in_vm systemctl show -P MainPID steady web-8081 | paste -sd' '; }
# The web server reads its file for each request, so only its number says that it started again.
only_the_changed_one_restarts() {
  local before now
  before=$(pids)
  config_in_2s 8090 "$file" "$(page two), $steady" && [[ $(outside 8081) == two ]] || return
  now=$(pids)
  echo "steady and web-8081 were $before and are $now"
  [[ ${now% *} == "${before% *}" && ${now#* } != "${before#* }" ]]
}
timer_runs() {
  config_in_2s 8090 "$file" "$(page two), $steady, $clock, $long" && sleep 3 && in_vm 'sudo cat /var/lib/clock/times' | tee -a /dev/stderr | wc -l | grep -vx '[01]'
}
undo_stops_it() {
  undo_within 1 && ! in_vm 'systemctl is-active clock.timer long.timer || systemctl is-failed long' && [[ $(outside 8081) == two ]] && undo_within 1 && [[ $(outside 8081) == one ]]
}
# The machine must be as before: the same system, and its services run.
goes_back() { # WHAT THE MESSAGE SAYS, CONFIG...
  local before says=$1
  shift
  before=$(system)
  ! config "$@" >"$state/refused" 2>&1 || return
  cat "$state/refused"
  grep -q "$says" "$state/refused" && grep -q "so this machine is back on $before" "$state/refused" && [[ $(system) == "$before" && $(outside 8081) == one ]] && in_vm systemctl is-active steady
}
system() { in_vm readlink /run/current-system; }
broken_service_goes_back() {
  goes_back "no such thing" 8090 "" "$(page broken), Service { name: \"broken\", run: \"echo no such thing; exit 3\" }" &&
    ! in_vm 'systemctl cat broken || systemctl is-active broken' && in_vm cat /etc/app/app.conf
}
silent_port_goes_back() { goes_back "nothing listens on port 8085" 8090 "" "Service { name: \"deaf\", run: \"sleep 100\", open_ports: [8085] }"; }
bad_time_goes_back() { goes_back "never" 8090 "" "Service { name: \"never\", run: \"true\", when: .At { calendar: \"99:99\" } }"; }

failed_job_is_repaired() {
  local job='Service { name: "repair", run: "exit 3", when: .At { calendar: "2099-01-01 00:00:00" } }'
  config "" "" "$job" || return
  in_vm '! sudo systemctl start repair.service && systemctl is-failed repair.service' || return
  config "" "" "${job/exit 3/touch done}" || return
  in_vm 'systemctl is-active repair.timer && [[ $(systemctl show -P ActiveState repair.service) == inactive ]] &&
    ! sudo test -e /var/lib/repair/done && sudo systemctl start repair.service && sudo test -e /var/lib/repair/done'
}

restarting_service_allows_change() {
  local loop='Service { name: "loop", run: "test ! -e /run/unavailable && exec sleep infinity" }'
  config "" "" "$loop" || return
  in_vm 'sudo touch /run/unavailable && sudo systemctl restart loop && timeout 10 bash -se' <<'SH' || return
until [[ $(systemctl show -P NRestarts loop) -ge 2 && $(systemctl show -P SubState loop) == auto-restart ]]; do sleep 0.1; done
SH
  config "" "$file" "$loop" && in_vm 'cat /etc/app/app.conf && sudo systemctl stop loop' || return
  # Even if we cannot bring it back, the next change must still work.
  config "" "" "$loop" && in_vm '[[ ! -e /etc/app/app.conf && $(systemctl show -P ActiveState loop) != inactive ]]'
}

stopped_service_starts_again() {
  local trap_exit='Service { name: "trap-exit", run: "trap \"exit 1\" TERM; while :; do sleep 0.1; done" }'
  local stop='sudo systemctl stop steady trap-exit && [[ $(systemctl show -P ActiveState steady) == inactive ]] && systemctl is-failed trap-exit'
  local running='systemctl is-active steady && systemctl is-active trap-exit'
  config "" "" "$steady, $trap_exit" && in_vm "$stop" || return
  config "" "$file" "$steady, $trap_exit" && in_vm "$running && $stop" &&
    undo_within 1 && in_vm "$running"
}

# Keep this session open while there is no SSH server for a new one.
ssh_switch_and_undo() {
  config "" "" "" || return
  in_vm 'bash -se' <<'SH'
cd agos/config
off() { [[ $(systemctl show -P LoadState sshd) == masked && $(systemctl show -P ActiveState sshd) == inactive ]]; }
pid=$(systemctl show -P MainPID sshd)
sed -i 's/Vec<u64> { \[\]/Vec<u64> { [8092]/' mine.blood
agos apply
[[ $pid != 0 && $(systemctl show -P MainPID sshd) == "$pid" ]]
if sudo grep -F sshd.service /run/agos-activate.log; then exit 1; fi
sed -i 's/ssh_keys:/ssh: false, ssh_keys:/' machines.blood
agos apply
off
sed -i 's/8092/8093/' mine.blood
agos apply
off
sudo iptables -C agos-ports -p tcp --dport 8093 -j ACCEPT
if sudo grep -F sshd.service /run/agos-activate.log; then exit 1; fi
sed -i 's/ssh: false/ssh: true/' machines.blood
agos apply
systemctl is-active sshd
agos undo
off
agos undo
off
sudo iptables -C agos-ports -p tcp --dport 8092 -j ACCEPT
if sudo grep -F sshd.service /run/agos-activate.log; then exit 1; fi
agos undo
systemctl is-active sshd
pid=$(systemctl show -P MainPID sshd)
agos undo
[[ $(systemctl show -P MainPID sshd) == "$pid" ]]
if sudo grep -F sshd.service /run/agos-activate.log; then exit 1; fi
SH
}

# Between download attempts nix/server.sh is active, but reports the last failure.
server_retry_allows_change() {
  local server='Service { name: "download", run: "sleep infinity" }'
  config "" "" "$server" || return
  in_vm 'echo "failed: download" >/var/lib/download/agos-state && systemctl is-active download && ! agos-check' |
    grep -F "download: failed: download" || return
  config "" "$file" "$server" && in_vm 'cat /etc/app/app.conf && systemctl is-active download' || return
  # A different command must pass its own check, even with the same state file.
  if config "" "$file" "${server/infinity/600}" >"$state/refused" 2>&1; then return 1; fi
  grep -F "download: failed: download" "$state/refused"
}

file_follows_switch() {
  config "" "$file" "" || return
  # An older base's switch left this link pointing at a single generation.
  in_vm 'sudo ln -sfnT "$(realpath /run/current-system)/etc" /etc/static' || return
  config "" "${file/100/200}" "" && in_vm 'cat /etc/app/app.conf' | grep -Fx '200% "$HOME"'
}

# Cut at the new link, or during the check after the services started.
cut_switch() {
  tar -C "$try" -c config | in_vm "tar -C agos -xm" || return
  in_vm "bash -s -- ${1:-link}" <<'SH'
before=$(readlink /run/current-system)
sudo timeout 20 bash -c '
  until [[ $(realpath /run/current-system) != "$1" ]]; do :; done
  if [[ $2 == check ]]; then
    new=$(realpath /run/current-system)
    until [[ $(</run/agos-live) == "$new" ]] && pgrep -f "$new/sw/bin/agos-check" >/dev/null; do sleep 0.02; done
  fi
  pkill -KILL -f "[a]gos-activate"
' bash "$before" "$1" &
killer=$! status=0
agos apply agos/config </dev/null || status=$?
wait "$killer" && ((status != 0)) || { echo "it was not cut off"; exit 1; }
cat /run/agos-live
if [[ $1 == check ]]; then
  [[ $(</run/agos-live) == "$(realpath /run/current-system)" && /nix/var/nix/profiles/system -ef $before ]]
else
  [[ $(wc -l </run/agos-live) == 2 ]]
fi
SH
}
cut_off_switch_is_finished() {
  local before
  quiet_config 8090 "$file" "$(page one), $steady" || return
  before=$(in_vm systemctl show -P MainPID web-8081)
  sed -i 's/"one"/"cut"/' "$try/config/mine.blood"
  cut_switch || return
  [[ $(in_vm systemctl show -P MainPID web-8081) == "$before" ]] || { echo "the service was started again before the cut"; return 1; }
  in_vm agos apply agos/config && [[ $(outside 8081) == cut && $(in_vm systemctl show -P MainPID web-8081) != "$before" ]]
}
cut_off_switch_checks_new_service() {
  local before
  config "" "" "" || return
  before=$(system)
  sed -i 's/Vec<Service> { \[\] }/Vec<Service> { [Service { name: "cut-job", run: "echo failed >agos-state; exit 3" }] }/' "$try/config/mine.blood"
  cut_switch "$@" || return
  if [[ ${1:-} != check ]]; then
    in_vm 'sudo systemctl daemon-reload && [[ $(systemctl show -P ActiveState cut-job) == inactive ]]' || return
  fi
  if in_vm agos apply agos/config >"$state/refused" 2>&1; then cat "$state/refused"; return 1; fi
  cat "$state/refused"
  grep -q 'cut-job.service does not run' "$state/refused" &&
    [[ $(in_vm realpath /nix/var/nix/profiles/system) == "$before" && $(system) == "$before" ]]
}
own_function_on_two_machines() {
  config "" "" "" >/dev/null
  cat >"$try/config/mine.blood" <<'EOF'
namespace fleet
/// A page that says the name of the machine.
pub fn hello(port: u64, name: str) -> Service { web_page(port, "I am $name") }
pub fn ports() -> Vec<u64> { [] }
pub fn files() -> Vec<File> { [] }
pub fn services() -> Vec<Service> { [hello(8081, "vm")] }
test "the page has the name" { assert hello(80, "x").files[0].text == "I am x" }
EOF
  # The same machine once more, with another name.
  sed -n '/^        Machine {/,/^        },/p' "$try/config/machines.blood" | sed 's/"vm"/"second"/; s/services()/[hello(80, "second")]/' >"$state/second"
  sed -i "/^        },/r $state/second" "$try/config/machines.blood"
  apply "$try" && [[ $(outside 8081) == "I am vm" ]] && in_vm 'cd agos/config && blood test . --engine vm' || return
  sed -i 's/hello(8081/hello(99999/' "$try/config/mine.blood"
  ! apply "$try" 2>"$state/err" && grep "port 99999" "$state/err" || return
  sed -i 's/hello(99999/hello("8081"/' "$try/config/mine.blood"
  ! apply "$try" 2>"$state/err" && grep type_mismatch "$state/err" && [[ $(outside 8081) == "I am vm" ]]
}
all_there_after_a_power_cut() {
  quiet_config 8090 "$file" "$(page last), $steady, $clock, $long" || return
  halt
  up "$(<"$state/vm")" && make_outside && [[ $(outside 8081) == last ]] && in_vm 'agos-check && cat /etc/app/app.conf && systemctl is-active clock.timer && systemctl is-active steady' &&
    in_vm 'systemd-run --quiet --user python3 -m http.server 8090 --directory /etc/agos' && outside 8090/version
}
nothing_is_left() {
  config "" "" "" && closed 8081 && closed 8090 && in_vm 'find /etc/app /etc/web-8081 ! -type d; systemctl list-units --plain --no-legend --all "web-*" steady "clock.*" "long.*"' | tee -a /dev/stderr | wc -c | grep -x 0
}

tests() {
  make_outside
  # Blood compiles for the first time.
  config "" "" "" >/dev/null
  expect - "an open port is live in 2 s, and only that one (S3.1)" port_opens
  expect - "a file in /etc is live in 2 s (S3.1)" file_is_there
  expect - "a service is live in 2 s (S3.1)" service_runs
  expect - "a change of its file starts only that service again (S3.1)" only_the_changed_one_restarts
  expect - "a timer is live in 2 s (S3.1)" timer_runs
  expect S3.3 "undo takes services back in 1 s or less" undo_stops_it
  timed "go live"
  expect - "a service that ends goes back, with its last lines" broken_service_goes_back
  expect - "a service that does not listen on its port goes back" silent_port_goes_back
  expect - "a time that systemd does not know goes back" bad_time_goes_back
  expect - "a switch that was cut off is finished by the next one (S3.5)" cut_off_switch_is_finished
  expect - "a new service that fails after a cut is still refused" cut_off_switch_checks_new_service
  expect - "a broken service is still refused after a cut during agos-check" cut_off_switch_checks_new_service check
  expect - "a change of text repairs an old link in /etc" file_follows_switch
  expect - "a failed timer job can be repaired without running it" failed_job_is_repaired
  expect - "a service that keeps restarting does not block a file change" restarting_service_allows_change
  expect - "apply and undo start a wanted service that somebody stopped" stopped_service_starts_again
  expect - "a download waiting for another try does not block a file change" server_retry_allows_change
  expect - "SSH can stop, stay off during a port change and start again, in both directions" ssh_switch_and_undo
  timed "go back"
  expect S3.9 "your own function, on two machines, and a wrong value changes nothing" own_function_on_two_machines
  expect - "all of it is there after a power cut" all_there_after_a_power_cut
  expect - "nothing is left when it is gone from the config" nothing_is_left
}
