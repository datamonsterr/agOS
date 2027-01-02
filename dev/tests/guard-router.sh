# shellcheck shell=bash disable=SC2034,SC2154
# The router stays away: the old system is live in 90 s, and no agent loses its work. With the real times. dev/vm runs this.
# shellcheck source=dev/tests/guard.sh
. dev/tests/guard.sh
builds=()
router_stays_away() {
  local before boot
  trusted
  before=$(system)
  boot=$(in_vm cat /proc/sys/kernel/random/boot_id)
  config "$(root another "true")"
  tar -C "$try" -c workspace.blood config schema compose | in_vm 'rm -rf agos && mkdir agos && tar -C agos -xm && date >work && agos apply agos/config' || return
  [[ $(system) != "$before" ]] && away 95 20 || return
  sleep 65
  for _ in {1..40}; do timeout 3 "$0" ssh true 2>/dev/null && break; sleep 1; done
  echo "--    the old system was live after $(in_vm cat /run/changed-after) s"
  (($(in_vm cat /run/changed-after) <= 90)) && as_before "$before" && in_vm "uptime -s; [[ \$(cat /proc/sys/kernel/random/boot_id) == $boot ]]"
}
tests() {
  like_a_machine
  expect S5.1 "the router stays away: the old system is live in 90 s, without a restart" whole router_stays_away
  timed "router away"
}
