# shellcheck shell=bash disable=SC2034,SC2154
# The SSH server stops, or the firewall closes its port. dev/vm runs this.
# shellcheck source=dev/tests/guard.sh
. dev/tests/guard.sh
builds=()

# Nobody can log in then, and that is what the config asks for. We stay in with one connection, which sshd does not end.
ssh_is_off_on_purpose() {
  trusted
  config ""
  sed -i '0,/ssh_keys:/s//ssh: false, ssh_keys:/' "$try/config/machines.blood"
  tar -C "$try" -c workspace.blood config schema compose | in_vm 'rm -rf agos && mkdir agos && tar -C agos -xm' || return
  in_vm "bash -s -- $short" <<'SH'
before=$(readlink /run/current-system) failed=0
said=$(sudo AGOS_GUARD_WAIT="$1" agos-apply agos/config 2>&1 </dev/null) || failed=1
echo "$said"
grep -q "turns SSH off" <<<"$said" || failed=1
now=$(readlink /run/current-system)
sleep $(($1 + 12))
echo "sshd: $(systemctl is-active sshd). live $(readlink /run/current-system), it was $now, and before $before"
[[ $now != "$before" && $(readlink /run/current-system) == "$now" && $(systemctl is-active sshd) == inactive ]] || failed=1
agos undo </dev/null
[[ $(readlink /run/current-system) == "$before" ]] && systemctl is-active sshd || failed=1
sudo journalctl -q -b -o short-monotonic -t agos-guard | tail -n 12
exit "$failed"
SH
}

tests() {
  like_a_machine
  expect - "the SSH server stops" whole ssh_stopped
  start_again
  expect S5.1 "a firewall rule closes SSH on the real card only" whole port_closed
  start_again
  expect - "a change that turns SSH off stays" whole ssh_is_off_on_purpose
  timed "lock out and go back"
}
