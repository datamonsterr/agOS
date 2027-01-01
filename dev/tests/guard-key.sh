# shellcheck shell=bash disable=SC2034,SC2154
# A change replaces the only SSH key. It stays when somebody logs in with the new one. dev/vm runs this.
# shellcheck source=dev/tests/guard.sh
. dev/tests/guard.sh
builds=(dev-new-key dev-other-key dev-both-keys)

# Two changes: the new key comes, somebody logs in with the old one, and then the old one goes. That login says nothing
# about the new key. With the real times, from the start of the second change. Who tried the old key all the time can use it as soon as it works again: sshd blocks an address
# after some logins that failed.
wrong_key() {
  local before after start
  trusted
  before=$(system)
  in_vm "sudo agos-activate ${built[2]}" && in_vm true || return
  start=$EPOCHSECONDS
  in_vm "sudo agos-activate ${built[0]}" 2>&1 | tee -a /dev/stderr | grep "none was used here in 7 days: .* within 45 seconds after this change" || return
  ! in_vm true || { echo "the old key still opens it"; return 1; }
  comes_back 90 || return
  echo "--    the old key works $((EPOCHSECONDS - start)) s after the start of the change"
  sshd_starts || return
  after=$(in_vm 'echo $(($(date +%s) - $(sudo journalctl -q -b -o short-unix -t agos-guard | grep "agos-activate: back on" | tail -n 1 | cut -d. -f1)))')
  echo "--    the first login came $after s after the way back"
  # Else this says nothing about the new start of sshd.
  in_vm 'sudo journalctl -q -b -o short-monotonic -u sshd | grep -i "penalty:" | tail -n 5 | grep .' || { echo "sshd never refused who tried the old key"; return 1; }
  ((after <= 5)) && as_before "$before" && went_back | tee -a /dev/stderr | grep "^${built[2]} ${built[0]} went back to $before: no SSH key that is known to work"
}
new_key() {
  trusted
  in_vm "sudo AGOS_GUARD_WAIT=$short agos-activate ${built[0]}" || return
  ! in_vm true || { echo "the old key still opens it"; return 1; }
  install -m 600 "${built[1]}" "$state/key"
  in_vm true || return
  sleep $((short * 2 + 5))
  stays "${built[0]}" && in_vm "sudo journalctl -q -b -o cat -t agos-guard" | grep -F "somebody logged in to this system with $(ssh-keygen -lf "${built[1]}" | cut -d' ' -f2)"
}

tests() {
  like_a_machine
  know "${built[0]}" "${built[2]}"
  expect S5.1 "the only SSH key left is one that nobody has: back in 90 s" whole wrong_key
  expect S5.1 "a new key stays when somebody logs in with it" whole new_key
  timed "replace the key"
}
