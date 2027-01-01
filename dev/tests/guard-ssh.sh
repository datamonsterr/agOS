# shellcheck shell=bash disable=SC2034,SC2154
# The SSH server stops, or the firewall closes its port. Then other ways to lose the network. dev/vm runs this.
# shellcheck source=dev/tests/guard.sh
. dev/tests/guard.sh
builds=()

tests() {
  apply . >/dev/null
  expect - "the SSH server stops" whole ssh_stopped
  start_again
  expect S5.1 "a firewall rule closes SSH on the real card only" whole port_closed
  start_again
  expect S5.1 "the programs of the new system are broken" whole new_tools_are_broken
  start_again
  expect S5.1 "the network card goes down later, and two programs are in the way" whole card_down_later
  timed "lock out and go back"
}
