#!/usr/bin/env bash
# A broken watchdog turns itself off, and a good one stays on. Without a VM: each start of the machine is a new folder
# for /run and one call, and systemctl only counts. dev/check runs this.
set -euo pipefail
cd "$(dirname "$0")/.."
all=$(mktemp -d)
trap 'rm -rf "$all"' EXIT
mkdir "$all/bin"
cat >"$all/bin/systemctl" <<'STUB'
#!/bin/sh
case $1 in
  show) cat "$AGOS_ROOT/run/finished" 2>/dev/null || echo 0 ;;
  *) echo "$*" >>"$AGOS_ROOT/systemctl" ;;
esac
STUB
# Who waits for the end of the start runs later here, see boot.
printf '#!/bin/sh\n: >"$AGOS_ROOT/run/later"\n' >"$all/bin/systemd-run"
chmod +x "$all/bin/"*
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
early() { rm -rf "$AGOS_ROOT/run"; mkdir "$AGOS_ROOT/run"; : >"$AGOS_ROOT/systemctl"; tool start; }
finish() { echo 9123456 >"$AGOS_ROOT/run/finished"; [[ ! -e $AGOS_ROOT/run/later ]] || bash -euo pipefail nix/agos/watchdog.sh settle >>"$AGOS_ROOT/said" 2>&1; }
boot() { early; finish; }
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

# systemd 262 ends with an assertion when it gets 0 before it has found a watchdog, and before its start is finished.
# Then nobody can log in.
quiet() { on && ! reloaded; }
held() { grep -qx "RuntimeWatchdogSec=$1s" "$AGOS_ROOT/run/systemd/system.conf.d/95-agos-watchdog-hold.conf" 2>/dev/null; }
machine crash 25
resets 3; early; ok "nothing turns it off before the start is finished" quiet
finish; ok "and then it is off" eval 'off && reloaded'
early; ok "the same in the next start" quiet
card=$AGOS_ROOT/sys/class/watchdog/watchdog0
echo active >"$card/state"; early; ok "with the watchdog open, nobody has to wait" eval 'off && reloaded'
echo inactive >"$card/state"
machine change 25
early; tool hold; ok "a change to 0 during the start keeps the old time" eval 'held 25 && [[ -e $AGOS_ROOT/run/later ]]'
config 0; finish; ok "until the start is finished" eval '! held 25 && reloaded && on'
config 25; tool hold; ok "after the start, nothing is held" eval '! held 25'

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
