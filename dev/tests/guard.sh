# shellcheck shell=bash disable=SC2034,SC2154
# Somebody can always log in: a change that locks everybody out goes back, also when it does so later, when
# apply was killed, and after a restart. This computer is the other one that logs in. dev/vm runs this.
builds=(dev-lockout)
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
# As root from the start, because sudo drops the setting.
applied() { # SECONDS TO WAIT
  tar -C "$try" -c workspace.blood config schema compose | in_vm 'rm -rf agos && mkdir agos && tar -C agos -xm && date >work'
  timeout 60 "$0" ssh "sudo AGOS_GUARD_WAIT=$1 agos-apply agos/config" >"$state/applied" 2>&1 || true
  cat "$state/applied"
}
# One login after the other. Sets "gone", the seconds from the last that worked to the next one.
comes_back() { # LIMIT
  local last=$EPOCHSECONDS end=$((EPOCHSECONDS + 100)) lost=''
  gone=0
  while ((EPOCHSECONDS < end)); do
    if timeout 4 "$0" ssh true 2>/dev/null; then
      if [[ -n $lost ]]; then
        gone=$((EPOCHSECONDS - last))
        echo "nobody could log in for $gone s, and $1 s are allowed"
        ((gone <= $1))
        return
      fi
      last=$EPOCHSECONDS
    else
      lost=1
    fi
    sleep 0.5
  done
  if [[ -n $lost ]]; then echo "nobody can log in"; else echo "it did not break at all"; fi
  return 1
}
as_before() { # SYSTEM
  in_vm 'for i in $(seq 50); do sudo flock /run/agos-activate.lock true; [[ $(readlink /run/current-system) == '"$1"' ]] && break; sleep 0.2; done
    sudo journalctl -q -b -o cat -t agos-guard | tail -n 20; test -s work && agos-check >/run/user/$UID/check || { cat /run/user/$UID/check; exit 1; }' || return
  echo "live $(system), default $(default), before $1"
  [[ $(system) == "$1" && $(default) == "$1" ]]
}
router() { in_vm ip -4 route show default | sed -n "1s/.* via \([^ ]*\) .*/\1/p"; }
stays() { # SYSTEM
  in_vm 'sudo agos-guard; sudo journalctl -q -b -o cat -t agos-guard | tail -n 20'
  echo "live $(system), and it was $1"
  [[ $(system) == "$1" && $(default) == "$1" ]]
}
# A machine that lost its network or its SSH server must not stop the tests after it.
start_again() {
  in_vm true 2>/dev/null && return
  halt
  up "$(<"$state/vm")"
}
# What a change does, and the whole way back.
goes_back() { # SECONDS TO WAIT, SERVICES
  local before status=0
  before=$(system)
  config "$2"
  applied "$1"
  comes_back 90 && as_before "$before" || status=1
  return "$status"
}

card_down() { goes_back 30 "$(root cut "ip link set eth0 down")"; }
# Its service also ignores that it must end, and something holds the lock of a switch for ever.
card_down_later() { goes_back "$short" "$(root later "trap : TERM; flock /run/agos-activate.lock sleep 1000 & sleep 12; ip link set eth0 down; while :; do sleep 1; done")"; }
port_closed() { goes_back "$short" "$(root wall "sleep 5; iptables -I INPUT -i eth0 -p tcp --dport 22 -j DROP")"; }
# Undo must not bring back what has locked us out.
undo_after_going_back() {
  local bad now
  bad=$(in_vm cut -d' ' -f1 /var/lib/agos/went-back)
  in_vm agos undo && now=$(system) && echo "undo after $bad went to $now" && [[ $now != "$bad" && $now == "$(default)" ]]
}
# agos-check sees this one, and the way back must start what was stopped.
ssh_stopped() {
  local before
  before=$(system)
  config "$(root stop "systemctl stop sshd")"
  applied "$short"
  comes_back 30 || [[ $gone == 0 ]] || return
  as_before "$before"
}
killed() {
  local before
  before=$(system)
  in_vm "date >work; sudo systemd-run --quiet --collect --setenv=AGOS_GUARD_WAIT=$short --unit=switch agos-activate ${built[0]}
    sudo systemd-run --quiet --collect bash -c 'while systemctl is-active --quiet sshd; do sleep 0.05; done; pkill -KILL -f [a]gos-activate'" || return
  comes_back 90 && as_before "$before"
}
# Without the guard, the new system would start again and again.
restart_in_the_trial() {
  local before
  before=$(system)
  config "$(root later "sleep 20; ip link set eth0 down")"
  applied "$short"
  [[ $(default) != "$before" ]] || { echo "the change is not the default"; return 1; }
  halt
  up "$(<"$state/vm")" || return
  [[ $(system) != "$before" ]] || { echo "the change is gone after a restart"; return 1; }
  comes_back 90 && as_before "$before"
}

tests() {
  # Blood compiles for the first time.
  apply . >/dev/null
  know "${built[@]}"
  expect S5.1 "the network card goes down: back in 90 s" card_down
  start_again
  expect S5.1 "the network card goes down later" card_down_later
  start_again
  expect S5.1 "the SSH server stops" ssh_stopped
  start_again
  expect S5.1 "a firewall rule closes SSH on the real card only" port_closed
  start_again
  expect S5.1 "the program that switched was killed" killed
  start_again
  expect S5.1 "a restart does not end the trial" restart_in_the_trial
  start_again
  expect - "undo after that does not go to what was taken back" undo_after_going_back
  timed "lock out and go back"
}
