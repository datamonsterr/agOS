# shellcheck shell=bash disable=SC2034,SC2154
# The programs of the new system are broken, or the network goes down later with other programs in the way. dev/vm runs this.
# shellcheck source=dev/tests/guard.sh
. dev/tests/guard.sh
builds=()

tests() {
  like_a_machine
  expect S5.1 "the programs of the new system are broken" whole new_tools_are_broken
  start_again
  expect S5.1 "the network card goes down later, and two programs are in the way" whole card_down_later
  timed "lock out and go back"
}
