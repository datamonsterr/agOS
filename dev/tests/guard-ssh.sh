# shellcheck shell=bash disable=SC2034,SC2154
# The SSH server stops, or the firewall closes its port. dev/vm runs this.
# shellcheck source=dev/tests/guard.sh
. dev/tests/guard.sh
builds=()

tests() {
  apply . >/dev/null
  expect S5.1 "the SSH server stops" ssh_stopped
  start_again
  expect S5.1 "a firewall rule closes SSH on the real card only" port_closed
  start_again
  expect S5.1 "the programs of the new system are broken" new_tools_are_broken
  timed "lock out and go back"
}
