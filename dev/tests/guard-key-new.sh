# shellcheck shell=bash disable=SC2034,SC2154
# A change replaces the only SSH key, and stays when somebody logs in with the new one. dev/vm runs this.
# shellcheck source=dev/tests/guard.sh
. dev/tests/guard.sh
builds=(dev-new-key dev-other-key)

new_key() {
  trusted
  in_vm "sudo AGOS_GUARD_WAIT=$short agos-activate ${built[0]}" || return
  ! in_vm true || { echo "the old key still opens it"; return 1; }
  install -m 600 "${built[1]}" "$state/key"
  in_vm true || return
  sleep $((short + 5))
  stays "${built[0]}" && in_vm "sudo journalctl -q -b -o cat -t agos-guard" | grep -F "somebody logged in to this system with $(ssh-keygen -lf "${built[1]}" | cut -d' ' -f2)"
}

tests() {
  like_a_machine
  know "${built[0]}"
  expect S5.1 "a new key stays when somebody logs in with it" whole new_key
  timed "replace the key"
}
