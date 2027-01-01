# shellcheck shell=bash disable=SC2034,SC2154
# A broken watchdog turns itself off, and the time changes without a restart. dev/vm runs this.
# shellcheck source=dev/tests/watchdog.bash
. dev/tests/watchdog.bash

changes_live() {
  local boot
  boot=$(boot_id)
  time_is off && watchdog 30 && time_is 30 && watchdog 0 && time_is off && in_vm agos undo && time_is 30 || return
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
# One that restarts a machine which is fine, for as long as it is on.
broken_turns_itself_off() {
  local boot resets=0
  while time_is 25; do
    ((resets < 5)) || { echo "it is still on after $resets resets"; return 1; }
    boot=$(boot_id)
    reset && resets=$((resets + 1)) && another_start "$boot" 90 || return
  done
  echo "off after $resets resets"
  time_is off && ((resets == 3)) && in_vm 'sudo journalctl -q -b -o cat -u agos-watchdog | tee /dev/stderr | grep "is turned off now" && agos-check | tee /dev/stderr | grep "^Warning: The watchdog is off"'
}
# Restarts that somebody wants do not count.
on_again() { in_vm 'agos watchdog on && cat /var/lib/agos/watchdog/running && [[ ! -e /var/lib/agos/watchdog/count ]]' && time_is 25; }
clean_stops_do_not_count() {
  local boot
  boot=$(boot_id)
  in_vm sudo systemctl reboot || true
  another_start "$boot" 120 && time_is 25 && in_vm '[[ $(cat /var/lib/agos/watchdog/count) == 0 ]]'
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
