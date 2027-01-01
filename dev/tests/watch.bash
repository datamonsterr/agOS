# shellcheck shell=bash
# Runs as root in the VM of a test, and asks the programs that every login needs. When one of them hangs, nobody can
# log in any more to see why. So what does not answer goes to the console, and dev/vm shows it after a failure.
# It starts nothing of systemd, and leaves no file.
{
  exec </dev/null >/dev/ttyS0 2>&1
  export PATH=/run/current-system/sw/bin
  ask() { timeout 3 busctl --timeout=2 call "$@" >/dev/null; }
  # What a process waits for, in the kernel.
  show() { # PID
    echo "  $1 $(tr '\0' ' ' <"/proc/$1/cmdline" | sed 's|/nix/store/[^/ ]*/||g' | cut -c1-80) state $(sed 's/.*) //' "/proc/$1/stat" | cut -c1), $(sed 's/+.*//' "/proc/$1/stack" | cut -d' ' -f2 | head -n 5 | paste -sd' ')"
  }
  last=-60
  while sleep 3; do
    silent=()
    ask org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus GetId || silent+=(dbus-broker)
    ask org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.DBus.Peer Ping || silent+=(systemd)
    ask org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.DBus.Peer Ping || silent+=(systemd-logind)
    ((${#silent[@]})) || continue
    read -r up _ </proc/uptime
    {
      echo "no answer from ${silent[*]}, $up s after the start"
      if ((${up%.*} - last >= 20)); then
        last=${up%.*}
        for pid in 1 $(pgrep 'dbus-broker|systemd-logind|systemctl|agos-activate|sshd-session'); do show "$pid"; done
        grep -E 'MemAvailable' /proc/meminfo
        grep some /proc/pressure/io
        ps -eo pid,stat,args | awk '$2 ~ /^D/ { print "  waits for the disk:", $0 }' | cut -c1-120
      fi
    } 2>/dev/null | sed 's/^/WATCH /'
  done
}
