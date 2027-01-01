# shellcheck shell=bash disable=SC2034,SC2154
# The router is away: for a short time a change stays, and after that the old system is live in 90 s. All with the real
# times. dev/vm runs this.
# shellcheck source=dev/tests/guard.sh
. dev/tests/guard.sh
builds=()

# A command that hides the router, and writes down how long the system stays that runs now.
away() { # SECONDS
  echo "sudo systemd-run --quiet --collect sh -c 'sleep 1; ip neigh replace $(router) lladdr 02:00:00:00:00:99 nud permanent dev eth0
    now=\$(readlink /run/current-system); i=0
    while [ \$i -lt $1 ]; do sleep 1; i=\$((i + 1)); [ \$(readlink /run/current-system) = \$now ] || { echo \$i >/run/changed-after; now=; break; }; done
    [ \$i -ge $1 ] || sleep \$(($1 - i)); ip neigh del $(router) dev eth0'"
}
# The router has another address for 40 s, so nothing gets in or out.
router_starts_again() {
  local now
  config "$(root other "true")"
  tar -C "$try" -c workspace.blood config schema compose | in_vm 'rm -rf agos && mkdir agos && tar -C agos -xm && agos apply agos/config' || return
  now=$(system)
  in_vm "$(away 40)"
  sleep 3
  ! timeout 4 "$0" ssh true || { echo "the router was not away"; return 1; }
  comes_back 60 && ((gone >= 30)) && stays "$now"
}

router_stays_away() {
  local before
  before=$(default)
  config "$(root another "true")"
  tar -C "$try" -c workspace.blood config schema compose | in_vm 'rm -rf agos && mkdir agos && tar -C agos -xm && date >work && agos apply agos/config' || return
  [[ $(system) != "$before" ]] && in_vm "$(away 95)" || return
  sleep 90
  for _ in {1..20}; do in_vm true 2>/dev/null && break; sleep 1; done
  echo "the old system was live after $(in_vm cat /run/changed-after) s"
  (($(in_vm cat /run/changed-after) <= 90)) && as_before "$before" && in_vm 'uptime -s; [[ $(cut -d. -f1 /proc/uptime) -gt 95 ]]'
}

tests() {
  apply . >/dev/null
  expect S5.1 "a change stays when the router is away for 40 s" router_starts_again
  in_vm agos undo >/dev/null
  expect S5.1 "the router stays away: the old system is live in 90 s, without a restart" router_stays_away
  timed "router away"
}
