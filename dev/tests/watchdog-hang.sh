# shellcheck shell=bash disable=SC2034,SC2154
# After a hang, the machine restarts in 60 s or less. dev/vm runs this.
# shellcheck source=dev/tests/watchdog.bash
. dev/tests/watchdog.bash

# No program gets a turn any more, also not systemd. The kernel keeps 5% of each processor for normal programs (the
# "fair server"), and with these the machine is slow, but it does not hang.
hang='echo -1 >/proc/sys/kernel/sched_rt_runtime_us
for f in /sys/kernel/debug/sched/fair_server/cpu*/runtime; do echo 0 >$f; done
exec chrt -f 99 sh -c "for c in \$(seq 0 \$((\$(nproc) - 1))); do taskset -c \$c chrt -f 98 sh -c \"while :; do :; done\" </dev/null >/dev/null 2>&1 & done"'
hang_ends() {
  local boot began started
  time_is 25 || return
  boot=$(boot_id)
  began=$(in_vm date +%s) || return
  timeout 5 "$0" ssh "sudo bash -c $(printf %q "$hang")" || true
  sleep 3
  ! ssh_wait=2 in_vm true 2>/dev/null || { echo "it does not hang"; return 1; }
  another_start "$boot" 130 || return
  # When its kernel started, and not when SSH answers.
  started=$(in_vm 'echo $(($(date +%s) - $(cut -d. -f1 /proc/uptime)))')
  echo "--    it started again $((started - began)) s after the hang"
  ((started - began <= 60)) && in_vm 'sudo journalctl -q -b -o cat -u agos-watchdog | tee /dev/stderr | grep "^This machine started again"' && time_is 25
}

tests() {
  live_after_a_restart
  expect S5.5 "after a hang, it restarts in 60 s or less" hang_ends
  timed "a hang"
}
