#!/usr/bin/env bash
# A broken watchdog turns itself off, and a good one stays on. Without a VM: each start of the machine is a new folder
# for /run and one call, and systemctl only counts. dev/check runs this.
set -euo pipefail
cd "$(dirname "$0")/.."
all=$(mktemp -d)
trap 'rm -rf "$all"' EXIT
mkdir "$all/bin"
printf '#!/bin/sh\necho "$*" >>"$AGOS_ROOT/systemctl"\n' >"$all/bin/systemctl"
chmod +x "$all/bin/systemctl"
export PATH="$all/bin:$PATH" AGOS_ROOT
failed=0

machine() { # NAME SECONDS: a new one, with this value in its config
  AGOS_ROOT=$all/$1
  mkdir -p "$AGOS_ROOT"/{etc/systemd/system.conf.d,var/lib,run} "$AGOS_ROOT/sys/class/watchdog/watchdog0"
  echo 0 >"$AGOS_ROOT/sys/class/watchdog/watchdog0/nowayout"
  echo 0 >"$AGOS_ROOT/sys/class/watchdog/watchdog0/bootstatus"
  config "$2"
}
config() {
  rm -f "$AGOS_ROOT/etc/systemd/system.conf.d/60-agos-watchdog.conf"
  (($1 == 0)) || printf '[Manager]\nRuntimeWatchdogSec=%ss\n' "$1" >"$AGOS_ROOT/etc/systemd/system.conf.d/60-agos-watchdog.conf"
}
tool() { bash -euo pipefail nix/agos/watchdog.sh "$@" >"$AGOS_ROOT/said" 2>&1; }
boot() { rm -rf "$AGOS_ROOT/run"; mkdir "$AGOS_ROOT/run"; : >"$AGOS_ROOT/systemctl"; tool start; }
# It ends with nobody to say so, as when the watchdog fires.
resets() { local i; for ((i = 0; i < $1; i++)); do boot; done; }
off() { grep -qx 'RuntimeWatchdogSec=0' "$AGOS_ROOT/run/systemd/system.conf.d/90-agos-watchdog.conf" 2>/dev/null; }
on() { ! off; }
says() { grep -q "$1" "$AGOS_ROOT/said"; }
reloaded() { grep -qx daemon-reload "$AGOS_ROOT/systemctl"; }
ok() { # NAME COMMAND...
  local name=$1
  shift
  if "$@"; then echo "ok   $name"; else echo "FAIL $name"; sed 's/^/      /' "$AGOS_ROOT/said"; failed=1; fi
}

machine broken 25
boot; ok "the first start has it" on
boot; ok "the second too" on
boot; ok "and the third" on
boot; ok "the fourth start is without" off
ok "systemd hears of it" reloaded
ok "and the journal" says "turned off"
boot; ok "it stays off" off
tool steady; boot; ok "also after a good start" off
tool stop; boot; ok "and after a clean stop" off
config 20; boot; ok "another value in the config turns it on" on
resets 2; ok "and it has three new tries" on
boot; ok "and no more" off

machine clean 25
for _ in {1..5}; do boot; tool stop; done
boot; ok "clean restarts do not count" on
resets 2; tool stop; resets 3; ok "a clean stop begins again" on

machine late 25
for _ in {1..5}; do boot; tool steady; done
boot; ok "a hang after 5 minutes does not count" on
resets 1; tool steady; resets 3; ok "5 minutes begin again" on

machine none 0
resets 5; config 25; boot; ok "power cuts without a watchdog do not count" on

machine fixed 25
echo 1 >"$AGOS_ROOT/sys/class/watchdog/watchdog0/nowayout"
resets 5; ok "one that cannot be turned off stays on" on
ok "and the journal says what to do" says "systemd.watchdog_sec=0"

machine person 25
boot; tool off; ok "somebody turns it off" off
ok "at once" reloaded
tool stop; boot; ok "for the next starts too" off
tool on; ok "and on again" on
boot; ok "it stays on" on
config 0; ok "without one in the config, there is nothing to turn on" eval "! tool on && says watchdog_secs"

machine why 25
boot; ok "the first start names no reason" eval '! says "clean stop"'
tool stop; boot; ok "nor does one after a clean stop" eval '! says "clean stop"'
boot; ok "one without a clean stop does" says "without a clean stop"
echo 32 >"$AGOS_ROOT/sys/class/watchdog/watchdog0/bootstatus"
boot; ok "the watchdog knows that it was it" says "the watchdog restarted"

machine owner 0
ok "without one in the config, it says so, and that is fine" eval 'tool && says "watchdog_secs is 0"'
config 25; echo inactive >"$AGOS_ROOT/sys/class/watchdog/watchdog0/state"
ok "one that does not run is an error" eval '! tool && says "does not run"'
echo active >"$AGOS_ROOT/sys/class/watchdog/watchdog0/state"; echo iTCO_wdt >"$AGOS_ROOT/sys/class/watchdog/watchdog0/identity"
ok "one that runs is fine, and has a name" eval 'tool && says "^On: .*iTCO_wdt"'
boot; tool off; ok "one that is off is an error" eval '! tool && says "agos watchdog on"'
tool on; rm -r "$AGOS_ROOT/sys/class/watchdog/watchdog0"
ok "a machine without one says so" eval '! tool && says "has no watchdog"'

machine torn 25
resets 2
echo "no number" >"$AGOS_ROOT/var/lib/agos/watchdog/count"
boot; ok "a file that a power cut has broken" on
resets 3; ok "and it still counts" off
exit "$failed"
