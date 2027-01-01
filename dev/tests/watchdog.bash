# shellcheck shell=bash disable=SC2034,SC2154
# A VM with the watchdog of most PCs. It counts to the end twice before it restarts the machine.
builds=()
extra_qemu="-machine q35 -global ICH9-LPC.noreboot=off"

# A change of the config, live.
watchdog() { # SECONDS
  local try=$state/try
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  sed -i "0,/watchdog_secs: .*/s//watchdog_secs: $1/" "$try/config/machines.blood"
  apply "$try" >/dev/null
}
# What systemd asks of the hardware, and whether that counts.
time_is() { # SECONDS, or "off"
  local wanted=active
  [[ $1 != off ]] || wanted=inactive
  in_vm 'cat /sys/class/watchdog/watchdog0/{identity,state,timeout}; busctl get-property org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager RuntimeWatchdogUSec' >"$state/watchdog" || return
  cat "$state/watchdog"
  grep -q iTCO "$state/watchdog" && grep -qx "$wanted" "$state/watchdog" || return
  if [[ $1 == off ]]; then grep -qx "t 0" "$state/watchdog"; else grep -qx "t $(($1 * 1000000))" "$state/watchdog"; fi
}
# systemd opens the device at most once in 5 s, and tries again later.
becomes() { # SECONDS, or "off"
  local end=$((SECONDS + 15))
  until time_is "$1" >/dev/null; do ((SECONDS < end)) || { time_is "$1"; return 1; }; sleep 0.5; done
}
boot_id() { in_vm cat /proc/sys/kernel/random/boot_id 2>/dev/null; }
# Waits for another start than this one.
another_start() { # BOOT_ID SECONDS
  local now end=$((SECONDS + $2))
  while ((SECONDS < end)); do
    now=$(ssh_wait=2 boot_id) && [[ $now != "$1" ]] && return
    sleep 0.5
  done
  echo "the machine did not start again in $2 s"
  return 1
}
# QEMU starts the system of the boot menu only after this, and the same one after each reset.
live_after_a_restart() {
  watchdog 25
  halt
  up "$(<"$state/vm")"
}
