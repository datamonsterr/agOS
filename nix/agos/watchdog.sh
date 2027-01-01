# A watchdog that restarts a machine which is fine must turn itself off. Needs root.
#   start    early in each start of the machine: counts, and turns it off after three that ended too soon
#   steady   5 minutes later: this start was good
#   stop     at a clean stop
#   on, off  for a person: "agos watchdog on"
#   hold     for agos-activate, before a config without a watchdog comes: keeps the time of now until 0 is safe
#   settle   waits for that, and then does what the config and the file "off" say
#   nothing  says whether a hang ends by itself. Fails when the config wants that, and it does not
# The time comes from the config, in $conf. Off is a file in /run that wins over it, so nothing is left without us.
root=${AGOS_ROOT:-}
[[ -n $root || -z ${1:-} || $EUID == 0 ]] || exec sudo -n "$0" "$@"
home=$root/var/lib/agos/watchdog
conf=$root/etc/systemd/system.conf.d/60-agos-watchdog.conf
off=$root/run/systemd/system.conf.d/90-agos-watchdog.conf
hold=$root/run/systemd/system.conf.d/95-agos-watchdog-hold.conf
card=$root/sys/class/watchdog/watchdog0
tries=3

text() { [[ ! -r $1 ]] || head -n 1 "$1"; }
number() { local n; n=$(text "$1"); [[ $n =~ ^[0-9]{1,6}$ ]] || n=0; echo $((10#$n)); }
# On the disk at once: what comes next can be a power cut.
keep() { # NAME TEXT
  echo "$2" >"$home/$1.new"
  sync "$home/$1.new"
  mv "$home/$1.new" "$home/$1"
  sync "$home"
}
forget() { (cd "$home" && rm -f "$@"); sync "$home"; }
wanted() { [[ ! -r $conf ]] || sed -n 's/^RuntimeWatchdogSec=\([0-9]*\)s*$/\1/p' "$conf" | tail -n 1; }
# systemd 262 looks for the watchdog once more when the start is finished. When it has found none until then, because
# there is none or its driver comes late, and the time is 0 by now, an assertion fails (watchdog_open). Then PID 1 stands
# still, and nobody can log in. So 0 comes only after the start, or when systemd has the watchdog open.
zero_is_safe() { [[ $(text "$card/state") == active || $(systemctl show -P FinishTimestampMonotonic || true) =~ ^[1-9] ]]; }
# As a service of its own: the start is not finished while one of its services waits.
later() { systemd-run --quiet --collect --no-block --service-type=exec --unit=agos-watchdog-settle "$0" settle || systemctl is-active --quiet agos-watchdog-settle; }
turn_off() {
  zero_is_safe || { later; return; }
  mkdir -p "${off%/*}"
  printf '[Manager]\nRuntimeWatchdogSec=0\n' >"$off"
  systemctl daemon-reload
}

secs=$(wanted)
secs=${secs:-0}
if [[ -z ${1:-} ]]; then
  if ((secs == 0)); then
    echo "The config has no watchdog: watchdog_secs is 0. A hang of this machine does not end by itself."
  elif [[ -e $home/off ]]; then
    echo "The watchdog is off, because the last starts of this machine ended too soon, or somebody turned it off. A hang does not end by itself. Turn it on with: agos watchdog on"
    exit 1
  elif [[ ! -e $card ]]; then
    echo "This machine has no watchdog that the kernel knows, so a hang does not end by itself. Look for one in the BIOS."
    exit 1
  elif [[ $(text "$card/state") != active ]]; then
    echo "The watchdog of this machine does not run, so a hang does not end by itself. See: journalctl -b _PID=1 | grep -i watchdog"
    exit 1
  else
    echo "On: after a hang of $secs s, or twice that, $(text "$card/identity") restarts this machine."
  fi
  exit
fi
mkdir -p "$home"
case ${1:-} in
  start)
    before=$(text "$home/running")
    if [[ -n $before ]]; then
      if (($(number "$card/bootstatus") & 32)); then
        echo "This machine started again because the watchdog restarted it."
      else
        echo "This machine started again without a clean stop: a hang, a power cut or a reset."
      fi
    fi
    # Somebody has changed the config since.
    [[ ! -e $home/off || $(text "$home/off") == "$secs" ]] || forget off count
    count=$(number "$home/count")
    # "early": it was on, and the start did not last 5 minutes.
    [[ $before != early ]] || count=$((count + 1))
    keep count "$count"
    if ((secs > 0 && count >= tries)) && [[ ! -e $home/off ]]; then
      if [[ $(text "$card/nowayout") == 1 ]]; then
        echo "The last $count starts ended too soon, and this watchdog cannot be turned off. If it is broken, turn it off in the BIOS, or start with the kernel argument systemd.watchdog_sec=0."
      else
        keep off "$secs"
        echo "The last $count starts ended too soon, so the watchdog is turned off now. A hang does not end by itself. Turn it on with: agos watchdog on"
      fi
    fi
    now=early
    if ((secs == 0)) || [[ -e $home/off ]]; then now=without; fi
    keep running "$now"
    if ((secs > 0)) && [[ $now == without ]]; then turn_off; fi
    ;;
  steady)
    keep count 0
    keep running steady
    ;;
  stop) forget running count ;;
  hold)
    if ((secs == 0)) || [[ -e $off ]] || zero_is_safe; then exit; fi
    mkdir -p "${hold%/*}"
    printf '[Manager]\nRuntimeWatchdogSec=%ss\n' "$secs" >"$hold"
    later || echo "agos-watchdog: the watchdog stays on until the next start"
    ;;
  settle)
    until zero_is_safe; do sleep 0.2; done
    rm -f "$hold"
    if [[ -e $home/off ]]; then turn_off; else systemctl daemon-reload; fi
    ;;
  off)
    ((secs > 0)) || { echo "The config has no watchdog: watchdog_secs is 0."; exit; }
    keep off "$secs"
    keep running without
    turn_off
    ;;
  on)
    ((secs > 0)) || { echo "The config has no watchdog. Set watchdog_secs there, and run agos apply." >&2; exit 1; }
    forget off count
    keep running early
    rm -f "$off"
    systemctl daemon-reload
    ;;
  *) echo "Use: agos watchdog, agos watchdog on, or agos watchdog off" >&2; exit 1 ;;
esac
