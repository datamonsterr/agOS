# shellcheck shell=bash disable=SC2034,SC2154
# A broken watchdog turns itself off, and the time changes without a restart. dev/vm runs this.
# shellcheck source=dev/tests/watchdog.bash
. dev/tests/watchdog.bash

changes_live() {
  local boot
  boot=$(boot_id)
  becomes off && watchdog 30 && becomes 30 && watchdog 0 && becomes off && in_vm agos undo && becomes 30 || return
  [[ $(boot_id) == "$boot" ]]
}
reset() {
  python3 - "$state/qmp" <<'PYTHON'
import json, socket, sys
with socket.socket(socket.AF_UNIX) as line:
    line.settimeout(10)
    line.connect(sys.argv[1])
    answers = line.makefile()
    answers.readline()
    for command in ("qmp_capabilities", "system_reset"):
        line.sendall(json.dumps({"execute": command}).encode())
        while "return" not in json.loads(answers.readline()):
            pass
PYTHON
}
# One that restarts a machine which is fine, for as long as it is on. Without it, each start is complete: when it goes off
# too early in a start, systemd stands still, and nobody can log in.
broken_turns_itself_off() {
  local boot n system
  system=$(in_vm readlink /run/current-system)
  for n in 1 2 3 4; do
    if ((n < 4)); then becomes 25 || return; fi
    boot=$(boot_id)
    reset && another_start "$boot" 60 || return
    echo "after reset $n: $(in_vm cat /proc/uptime)"
    ((n < 3)) && continue
    becomes off && in_vm 'timeout 30 systemctl is-system-running --wait' || return
    in_vm 'sudo journalctl -q -b -o cat _PID=1 | grep -i "assertion\|freezing"' && return 1
    [[ $(in_vm readlink /run/current-system) == "$system" ]] || { echo "another system runs"; return 1; }
    ((n == 4)) || in_vm 'sudo journalctl -q -b -o cat -u agos-watchdog | tee /dev/stderr | grep "is turned off now" && agos-check | tee /dev/stderr | grep "^Warning: The watchdog is off"' || return
  done
}
# Restarts that somebody wants do not count.
on_again() { in_vm 'agos watchdog on && cat /var/lib/agos/watchdog/running && [[ ! -e /var/lib/agos/watchdog/count ]]' && becomes 25; }
clean_stops_do_not_count() {
  local boot
  boot=$(boot_id)
  in_vm sudo systemctl reboot || true
  another_start "$boot" 120 && becomes 25 && in_vm '[[ $(cat /var/lib/agos/watchdog/count) == 0 ]]'
}

tests() {
  apply . >/dev/null
  expect - "the time of the watchdog changes without a restart, and undo brings it back" changes_live
  live_after_a_restart
  expect S5.5 "a watchdog that restarts a good machine turns itself off after 3 times" broken_turns_itself_off
  expect - "somebody can turn it on again" on_again
  expect - "a restart that somebody wants does not count" clean_stops_do_not_count
  timed "a broken watchdog"
}
