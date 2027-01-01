# shellcheck shell=bash disable=SC2034,SC2154
# It goes back without the program that switched, and after a restart. dev/vm runs this.
# shellcheck source=dev/tests/guard.sh
. dev/tests/guard.sh
builds=(dev-lockout)

tests() {
  apply . >/dev/null
  know "${built[@]}"
  expect S5.1 "the program that switched was killed" killed
  start_again
  expect S5.1 "the network card goes down later, and two programs are in the way" card_down_later
  start_again
  expect S5.1 "a restart does not end the trial" restart_in_the_trial
  start_again
  expect S5.1 "an undo that was killed is finished" undo_killed
  timed "lock out and go back"
}
