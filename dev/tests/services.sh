# shellcheck shell=bash disable=SC2154
# Live service changes, refusals and undo.
# shellcheck source=dev/tests/services.bash
. dev/tests/services.bash

# The time of "agos apply" on the machine.
config_in_2s() {
  quiet_config "$@" || return
  cat "$state/applied"
  (($(sed -nE 's/^--    agos apply: ([0-9]+) ms$/\1/p' "$state/applied") <= 20 * ${AGOS_TIME_PERCENT:-100}))
}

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
broken_service_goes_back() {
  goes_back "no such thing" 8090 "" "$(page broken), Service { name: \"broken\", run: \"echo no such thing; exit 3\" }" &&
    ! in_vm 'systemctl cat broken || systemctl is-active broken' && in_vm cat /etc/app/app.conf
}
silent_port_goes_back() { goes_back "nothing listens on port 8085" 8090 "" "Service { name: \"deaf\", run: \"sleep 100\", open_ports: [8085] }"; }
bad_time_is_refused() {
  local before
  before=$(system)
  ! config 8090 "" "Service { name: \"never\", run: \"true\", when: .At { calendar: \"99:99\" } }" >"$state/refused" 2>&1 || return
  cat "$state/refused"
  grep -q "never" "$state/refused" && ! grep -q "so this machine is back on" "$state/refused" &&
    [[ $(system) == "$before" && $(outside 8081) == one ]] && in_vm systemctl is-active steady
}

failed_job_is_repaired() {
  local job='Service { name: "repair", run: "exit 3", when: .At { calendar: "2099-01-01 00:00:00" } }'
  config "" "" "$job" || return
  in_vm '! sudo systemctl start repair.service && systemctl is-failed repair.service' || return
  config "" "" "${job/exit 3/touch done}" || return
  in_vm 'systemctl is-active repair.timer && [[ $(systemctl show -P ActiveState repair.service) == inactive ]] &&
    ! sudo test -e /var/lib/repair/done && sudo systemctl start repair.service && sudo test -e /var/lib/repair/done'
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
# Off, and with a setting for it at the same time: nobody starts it for that.
sed -i 's/Vec<Service> { \[\]/Vec<Service> { [Service { name: "sshd", run: "", env: [EnvVar { name: "A", value: "1" }] }]/' mine.blood
sed -i 's/ssh: true/ssh: false/' machines.blood
agos apply
off
agos undo
systemctl is-active sshd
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
  expect - "a time that systemd does not know is refused before the switch" bad_time_is_refused
  expect - "a failed timer job can be repaired without running it" failed_job_is_repaired
  expect - "apply and undo start a wanted service that somebody stopped" stopped_service_starts_again
  expect - "a download waiting for another try does not block a file change" server_retry_allows_change
  expect - "SSH can stop, stay off during a port change and start again, in both directions" ssh_switch_and_undo
  timed "go back"
  expect S3.9 "your own function, on two machines, and a wrong value changes nothing" own_function_on_two_machines
}
