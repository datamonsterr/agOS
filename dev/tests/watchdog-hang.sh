# shellcheck shell=bash disable=SC2034,SC2154
# After a hang, the machine restarts in 60 s or less. dev/vm runs this.
# shellcheck source=dev/tests/watchdog.bash
. dev/tests/watchdog.bash

# No program gets a turn any more, also not systemd. The kernel keeps 5% of each processor for normal programs (the
# "fair server"), and with these the machine is slow, but it does not hang. All loops are there before the first one takes
# its processor: started one by one from a shell, only the first one ran, and systemd went on with the watchdog.
hang='import os, time
count, begin = os.cpu_count(), time.monotonic() + 1
open("/proc/sys/kernel/sched_rt_runtime_us", "w").write("-1")
for n in range(count):
    open(f"/sys/kernel/debug/sched/fair_server/cpu{n}/runtime", "w").write("0")
for n in range(count):
    if os.fork() == 0:
        os.setsid()
        for stream in (0, 1, 2): os.dup2(os.open("/dev/null", os.O_RDWR), stream)
        os.sched_setaffinity(0, {n})
        time.sleep(begin - time.monotonic())
        os.sched_setscheduler(0, os.SCHED_FIFO, os.sched_param(98))
        while True: pass'
hang_ends() {
  local boot began started
  becomes 25 || return
  boot=$(boot_id)
  began=$(in_vm date +%s) || return
  timeout 5 "$0" ssh "sudo python3 -c $(printf %q "$hang")" || true
  sleep 3
  ! ssh_wait=2 in_vm true 2>/dev/null || { echo "it does not hang"; return 1; }
  another_start "$boot" 130 || return
  # When its kernel started, and when SSH answers.
  started=$(in_vm 'echo $(($(date +%s) - $(cut -d. -f1 /proc/uptime)))')
  echo "--    the watchdog restarted it after $((started - began)) s, and somebody could log in after $(($(in_vm date +%s) - began)) s"
  ((started - began <= 60)) && in_vm 'sudo journalctl -q -b -o cat -u agos-watchdog | tee /dev/stderr | grep "^This machine started again"' && becomes 25
}

tests() {
  live_after_a_restart
  expect S5.5 "after a hang, it restarts in 60 s or less" hang_ends
  timed "a hang"
}
