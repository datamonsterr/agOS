# A watchdog that restarts a machine which is fine must turn itself off. Needs root.
#   start    early in each start of the machine: counts, and turns it off after three that ended too soon
#   steady   5 minutes later: this start was good
#   stop     at a clean stop
#   on, off  for a person: "agos watchdog on"
# The time comes from the config, in $conf. Off is a file in /run that wins over it, so nothing is left without us.
root=${AGOS_ROOT:-}
[[ -n $root || $EUID == 0 ]] || exec sudo -n "$0" "$@"
home=$root/var/lib/agos/watchdog
conf=$root/etc/systemd/system.conf.d/60-agos-watchdog.conf
off=$root/run/systemd/system.conf.d/90-agos-watchdog.conf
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
turn_off() {
  mkdir -p "${off%/*}"
  printf '[Manager]\nRuntimeWatchdogSec=0\n' >"$off"
  systemctl daemon-reload
}

mkdir -p "$home"
secs=$(wanted)
secs=${secs:-0}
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
  *) echo "Use: agos watchdog on, or agos watchdog off" >&2; exit 1 ;;
esac
