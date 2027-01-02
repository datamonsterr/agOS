# shellcheck shell=bash disable=SC2034,SC2154
# It goes back without the program that switched, and after a restart. dev/vm runs this.
# shellcheck source=dev/tests/guard.sh
. dev/tests/guard.sh
builds=(dev-lockout dev-next)

# As a power cut between the two: the menu starts the new system already, and the profile is still the old one.
menu_is_ahead() {
  local before
  trusted
  before=$(system)
  later "until grep -m 1 init= /boot/grub/grub.cfg | grep -q init=${built[1]}/init; do :; done; pkill -KILL -f [a]gos-activate && touch /run/killed-menu" || return
  in_vm "sudo AGOS_GUARD_WAIT=$short agos-activate ${built[1]}" && { echo "it was not cut off"; return 1; }
  in_vm 'test -e /run/killed-menu; sudo grep -m 1 -o "init=[^ ]*" /boot/grub/grub.cfg; readlink /run/current-system'
  [[ $(default) == "$before" && $(system) != "$before" ]] || { echo "it was cut off at another place"; return 1; }
  for _ in {1..40}; do [[ $(system) != "$before" ]] || break; sleep 1; done
  as_before "$before" && in_vm 'sudo grep -m 1 -o "init=[^ ]*" /boot/grub/grub.cfg' | tee -a /dev/stderr | grep -x "init=/nix/var/nix/profiles/system/init"
}

tests() {
  like_a_machine
  know "${built[@]}"
  expect S5.1 "the program that switched was killed" whole killed
  start_again
  expect S5.1 "a restart does not end the trial" whole restart_in_the_trial
  start_again
  expect S5.1 "the power goes while the boot menu gets the new system" whole menu_is_ahead
  timed "lock out and go back"
}
