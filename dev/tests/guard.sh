# shellcheck shell=bash disable=SC2034,SC2154
# Somebody can always log in: a change that locks everybody out goes back, also when it does so later, when
# apply was killed, and after a restart. This computer is the other one that logs in. dev/vm runs this.
builds=()
try=$state/try
# The guard waits for 30 s. Only the first case does that here, or CI would take too long. AGOS_WAIT=30: all of them.
short=${AGOS_WAIT:-15}

config() { # SERVICES, as a list in Blood
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<BLOOD
namespace fleet
pub fn services() -> Vec<Service> { [$1] }
BLOOD
  sed -i '0,/open_ports: .*/s//&, services: services()/' "$try/config/machines.blood"
}
root() { echo "Service { name: \"$1\", run: \"${2//\"/\\\"}; sleep infinity\", user: .Root }"; }
system() { in_vm readlink /run/current-system; }
default() { in_vm realpath /nix/var/nix/profiles/system; }
# Goes on without us, as root.
later() { in_vm "sudo systemd-run --quiet --collect --setenv=PATH=\"\$PATH\" bash -c '$1'"; }
# As root from the start, because sudo drops the setting.
applied() { # SECONDS TO WAIT
  tar -C "$try" -c workspace.blood config schema compose | in_vm 'rm -rf agos && mkdir agos && tar -C agos -xm && date >work'
  timeout 60 "$0" ssh "sudo AGOS_GUARD_WAIT=$1 ${tools:+$tools/}agos-apply agos/config" >"$state/applied" 2>&1 || true
  cat "$state/applied"
}
# One login after the other, also while apply works. Sets "gone", the seconds from the last that worked to the next one.
comes_back() { # LIMIT [MAYBE]: with MAYBE, it can be too short to see
  local last=$EPOCHSECONDS end=$((EPOCHSECONDS + 130)) lost=''
  gone=0
  while ((EPOCHSECONDS < end)); do
    if timeout 4 "$0" ssh true 2>/dev/null; then
      if [[ -n $lost ]]; then
        gone=$((EPOCHSECONDS - last))
        echo "--    nobody could log in for $gone s"
        ((gone <= $1))
        return
      fi
      last=$EPOCHSECONDS
      [[ -z ${2:-} || -d /proc/$job ]] || return 0
    else
      lost=1
    fi
    sleep 0.5
  done
  if [[ -n $lost ]]; then echo "nobody can log in"; else echo "it did not break at all"; fi
  return 1
}
# The first step of each file. sshd refuses who fails too often for a while, as on a real machine, and nix/dev-vm.nix turns
# that off. Without it, no test sees whether the guard starts sshd again after a lockout.
like_a_machine() {
  apply . >/dev/null
  expect - "sshd refuses who fails too often" penalties
}
penalties() {
  in_vm 'sudo mkdir -p /var/lib/agos-test && echo "OPTIONS=-o PerSourcePenalties=yes" | sudo tee /var/lib/agos-test/sshd && sudo systemctl restart sshd &&
    ps -o args= -p "$(systemctl show -P MainPID sshd)" | tee /dev/stderr | grep -q "PerSourcePenalties=yes"'
}
# What was on trial before is good. Else the way back is older than the system before this change.
trusted() { in_vm 'agos guard accept; sudo rm -f /nix/var/agos-guard/went-back; date >work'; }
went_back() { in_vm sudo cat /nix/var/agos-guard/went-back; }
# Only after a real lockout: the guard starts sshd again, so that it forgets the logins that failed. Until it listens, it
# refuses everybody. That may take 2 s, and another reason is a failure. Also "Connection closed": sshd was there.
sshd_starts() {
  local from=${EPOCHREALTIME/./} now='' said
  until said=$(in_vm 'sudo flock /run/agos-activate.lock true
    for i in $(seq 50); do [[ -n $(systemctl list-jobs --no-legend sshd.service) ]] || exit 0; sleep 0.1; done; echo "sshd does not start"; exit 1' 2>&1); do
    now=${EPOCHREALTIME/./}
    if [[ $said != *"Connection reset by"* && $said != *"Connection refused"* ]] || ((now - from > 2000000)); then
      echo "$said"
      return 1
    fi
  done
  [[ -z $now ]] || echo "--    sshd refused logins for $(((now - from) / 1000)) ms, because it started again"
}
as_before() { # SYSTEM
  in_vm 'for i in $(seq 50); do sudo flock /run/agos-activate.lock true; [[ $(readlink /run/current-system) == '"$1"' ]] && break; sleep 0.2; done
    sudo journalctl -q -o short-monotonic -t agos-guard | tail -n 25; test -s work && agos-check >/run/user/$UID/check || { cat /run/user/$UID/check; exit 1; }' || return
  echo "live $(system), default $(default), before $1"
  [[ $(system) == "$1" && $(default) == "$1" ]]
}
router() { in_vm ip -4 route show default | sed -n "1s/.* via \([^ ]*\) .*/\1/p"; }
stays() { # SYSTEM
  in_vm 'sudo agos-guard; sudo journalctl -q -b -o cat -t agos-guard | tail -n 20'
  echo "live $(system), and it was $1"
  [[ $(system) == "$1" && $(default) == "$1" ]]
}
# Why it refused a login, right after that. With too many logins that are not done, it closes new ones by chance.
sshd_says() {
  local i
  for i in {1..10}; do
    in_vm 'echo "sshd, $(cut -d" " -f1 /proc/uptime) s after the start of the machine: $(ss -Htn state established "sport = :22" | wc -l) connections are open, with this one."
      echo "It started at $(($(systemctl show --property=ActiveEnterTimestampMonotonic --value sshd) / 1000000)) s. Why it refused somebody in the last minute, and then its last lines:"
      said=$(sudo journalctl -q -b -o short-monotonic --since=-60s -t sshd -t sshd-session | grep -vE "Accepted|pam_unix|Received disconnect|Disconnected from")
      why="MaxStartups|penalt|drop connection"
      if grep -qiE "$why" <<<"$said"; then grep -iE "$why" <<<"$said" | tail -n 6; else echo "no reason"; fi
      grep -ivE "$why" <<<"$said" | tail -n 6
      echo "The network, the guard, and how busy the machine is: $(cut -d" " -f1-3 /proc/loadavg), of 100 ticks $(awk "/^cpu /{s=0; for(i=2;i<=9;i++)s+=\$i; printf \"%.1f were taken by the host\", 100*\$9/s}" /proc/stat)"
      sudo journalctl -q -b -o short-monotonic --since=-60s | grep -E " (dhcpcd|agos-guard|kernel)\[?|sshd.service" | cut -c1-180 | tail -n 40' 2>/dev/null && return
    sleep 1
  done
  echo "sshd lets nobody in to say why"
}
# systemd starts a guard again that has ended, so the machine comes back also then, and only this sees it. No case ends
# it on purpose.
whole() { # CASE...
  # Else ssh says nothing when sshd closes a connection at once.
  local ssh_says=INFO
  "$@" || {
    ! grep -qE "Connection (closed|reset) by|Connection refused|timed out" "$state/out" || sshd_says
    return 1
  }
  in_vm 'sudo journalctl -q -o short-monotonic _PID=1 | grep -E "agos-guard[^ ]*\.service: (Main process exited|Failed with|Scheduled restart)" || exit 0
    echo "the guard ended by itself:"; sudo journalctl -q -o short-monotonic -t agos-guard | grep -A 20 Traceback | tail -n 25; exit 1'
}
# A machine that lost its network or its SSH server must not stop the tests after it.
start_again() {
  in_vm true 2>/dev/null && return
  halt
  up "$(<"$state/vm")"
}
# What a change does, and the whole way back.
goes_back() { # SECONDS TO WAIT, SERVICES
  local before
  trusted
  before=$(system)
  config "$2"
  applied "$1" &
  job=$!
  comes_back 90 || { wait "$job"; return 1; }
  wait "$job"
  sshd_starts && as_before "$before" && went_back | tee -a /dev/stderr | grep -q " went back to $before: "
}

card_down() { goes_back 30 "$(root cut "ip link set eth0 down")"; }
# Undo must not bring back what has locked us out.
undo_after_going_back() {
  local bad now
  bad=$(went_back)
  in_vm agos undo && now=$(system) && echo "$bad; undo went to $now" && [[ $now != "${bad%% *}" && $now == "$(default)" ]]
}
# Its service also ignores that it must end, and something holds the lock of a switch for ever.
# Who only waits for the lock is another apply, and must survive.
card_down_later() {
  goes_back "$short" "$(root later "trap : TERM; rm -f /run/held; flock /run/agos-activate.lock sh -c ': >/run/held; exec sleep 1000' & until [ -e /run/held ]; do sleep 0.1; done; systemd-run --quiet --collect --unit=waiter flock /run/agos-activate.lock -c ': >/run/waited'; until systemctl is-active --quiet waiter; do sleep 0.1; done; sleep 1; ip link set eth0 down; while :; do sleep 1; done")" &&
    in_vm 'for i in $(seq 20); do [[ -e /run/waited ]] && exit; sleep 0.5; done; echo "who waited for the lock was ended"; exit 1'
}
# Only for the address that others use. Meanwhile a program like Tailscale adds a chain of its own, which must stay.
# A second card without a cable answers itself, and says nothing about the real one.
# dhcpcd leaves cards with this name alone. Any other one it switches on, and with both ends on there is a cable.
port_closed() {
  in_vm 'sudo sh -c "ip link add vnet0 type veth peer name vnet1 && ip addr add 203.0.113.2/24 dev vnet0 && ip link set vnet0 up &&
    ip route add default via 203.0.113.1 dev vnet0 metric 5000"; ip addr show vnet0; ip addr show vnet0 | grep -q NO-CARRIER' || return
  in_vm 'cat >wall' <<'SH'
sleep 5
iptables -N from-others
iptables -I INPUT -j from-others
for address in $(ip -4 -o addr show eth0 | sed 's/.* inet \([0-9.]*\).*/\1/'); do iptables -I INPUT -d $address -p tcp --dport 22 -j DROP; done
SH
  goes_back "$short" "$(root wall "sh /home/agent/wall")" &&
    in_vm 'sudo iptables -S INPUT; sudo iptables -S INPUT | grep -q -- "-j from-others" && ! sudo iptables -S INPUT | grep -q -- "--dport 22 -j DROP"'
}
# agos-check sees this one, so it is no test of the guard. And the way back must start what was stopped.
ssh_stopped() {
  local before
  trusted
  before=$(system)
  config "$(root stop "systemctl stop sshd")"
  applied "$short" &
  job=$!
  comes_back 90 maybe || { wait "$job"; return 1; }
  wait "$job"
  as_before "$before" && grep "so this machine is back on $before" "$state/applied"
}
killed() {
  local before
  trusted
  before=$(system)
  later "while systemctl is-active --quiet sshd; do sleep 0.05; done; pkill -KILL -f [a]gos-activate && touch /run/killed" &&
    in_vm "sudo systemd-run --quiet --collect --setenv=AGOS_GUARD_WAIT=$short --unit=switch agos-activate ${built[0]}" || return
  comes_back 90 && sshd_starts && as_before "$before" && in_vm test -e /run/killed && went_back | tee -a /dev/stderr | grep "^${built[0]} went back to $before: "
}
# The default is the old system already, and the one that runs is not.
undo_killed() {
  local before new
  trusted
  before=$(system)
  config "$(root fine "true")"
  applied "$short"
  new=$(system)
  [[ $new != "$before" ]] || return
  later "until [[ \$(realpath /nix/var/nix/profiles/system) == $before ]]; do :; done; pkill -KILL -f [a]gos-activate && touch /run/killed-undo" || return
  in_vm "sudo AGOS_GUARD_WAIT=$short agos-activate --undo" && { echo "the undo was not cut off"; return 1; }
  [[ $(system) == "$new" ]] || { echo "the undo came too far"; return 1; }
  for _ in {1..60}; do [[ $(system) != "$before" ]] || break; sleep 1; done
  in_vm test -e /run/killed-undo && as_before "$before"
}
# The smallest change: the base stays, no unit is new, and only the command of a service is another one.
only_a_command() {
  config "$(root same "true")"
  applied "$short"
  goes_back "$short" "$(root same "sleep 5; ip link set eth0 down")" || return
  in_vm 'bad=$(sudo cut -d" " -f1 /nix/var/agos-guard/went-back); realpath "$bad/base" /run/current-system/base
    [[ $bad/base -ef /run/current-system/base ]] && ! cmp "$bad/units/same.service" /run/current-system/units/same.service &&
      systemctl is-active same && ! systemctl show --property=ExecStart same | grep eth0'
}
# As in an update to a release whose programs do not start.
new_tools_are_broken() {
  in_vm 'mkdir new && cd new && printf "#!/bin/sh\nexit 1\n" >agos-guard &&
    for name in agos-activate agos-apply; do sed "s|^export PATH=\"|&$PWD:|" "$(readlink -f "$(command -v $name)")" >$name; grep -q "PATH=\"$PWD:" $name || exit; done; chmod +x *' || return
  local tools=/home/agent/new
  goes_back "$short" "$(root broken "sleep 5; ip link set eth0 down")"
}
# Without the guard, the new system would start again and again.
restart_in_the_trial() {
  local before
  trusted
  before=$(system)
  config "$(root later "sleep 10; ip link set eth0 down")"
  applied "$short"
  [[ $(default) != "$before" ]] || { echo "the change is not the default"; return 1; }
  halt
  up "$(<"$state/vm")" || return
  [[ $(system) != "$before" ]] || { echo "the change is gone after a restart"; return 1; }
  comes_back 90 && sshd_starts && as_before "$before" && went_back | tee -a /dev/stderr | grep " went back to $before: "
}

# A command that lets nothing out, as if the router was away, and writes down how long the system stays that runs now.
away() { # SECONDS [AFTER]
  later "sleep 1; rm -f /run/changed-after; now=\$(readlink /run/current-system); tc qdisc add dev eth0 clsact; tc filter add dev eth0 egress matchall action drop
    after=0
    for ((i = 1; i <= $1; i++)); do
      sleep 1
      if ((! after)) && [[ \$(readlink /run/current-system) != \$now ]]; then after=\$i; echo \$i >/run/changed-after; fi
      ((! after || ! ${2:-0} || i < after + ${2:-0})) || break
    done
    tc qdisc del dev eth0 clsact"
}
# As when the router at the other end of it has no power: no connection, and soon no address and no route.
cable() { # true or false
  python3 - "$state/qmp" "$1" <<'PYTHON'
import json, socket, sys
with socket.socket(socket.AF_UNIX) as line:
    line.settimeout(10)
    line.connect(sys.argv[1])
    answers = line.makefile()
    answers.readline()
    for command in ({"execute": "qmp_capabilities"}, {"execute": "set_link", "arguments": {"name": "user.0", "up": sys.argv[2] == "true"}}):
        line.sendall(json.dumps(command).encode())
        while "event" in (answer := json.loads(answers.readline())):
            pass
        if "error" in answer:
            sys.exit(str(answer))
PYTHON
}
router_starts_again() {
  local now
  trusted
  config "$(root other "true")"
  tar -C "$try" -c workspace.blood config schema compose | in_vm 'rm -rf agos && mkdir agos && tar -C agos -xm && agos apply agos/config' || return
  now=$(system)
  cable false || return
  (sleep 40; cable true) &
  sleep 3
  ! timeout 4 "$0" ssh true || { echo "the router was not away"; return 1; }
  comes_back 60 && ((gone >= 30)) && stays "$now" && saw_it
}
# It was the guard that decided, and it did not only sleep.
saw_it() {
  in_vm 'for i in $(seq 20); do sudo journalctl -q -b -o cat -t agos-guard | tail -n 30 | grep -x "somebody can log in again" && break; sleep 0.5; done; sudo journalctl -q -b -o cat -t agos-guard | tail -n 30 | grep "^nobody can log in since .*: .*the network card has no connection"'
}


tests() {
  # Blood compiles for the first time.
  like_a_machine
  expect S5.1 "a change stays when the router is away for 40 s" whole router_starts_again
  start_again
  expect S5.1 "the network card goes down: back in 90 s" whole card_down
  start_again
  expect - "undo after that does not go to what was taken back" whole undo_after_going_back
  timed "lock out and go back"
}
