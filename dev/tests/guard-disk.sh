# shellcheck shell=bash disable=SC2034,SC2154
# The guard keeps what it needs where nobody else comes, and goes back also when the disk is full. Then two
# short cases, so that the jobs of CI take the same time. dev/vm runs this.
# shellcheck source=dev/tests/guard.sh
. dev/tests/guard.sh
builds=()

only_root() {
  in_vm 'sudo stat -c "%a %U %n" /nix/var/agos-guard /run/agos-guard/locks /run/agos-activate.lock
    [[ $(sudo stat -c "%a %U" /nix/var/agos-guard /run/agos-guard/locks /run/agos-activate.lock | xargs) == "700 root 700 root 600 root" ]]'
}
no_space_no_change() {
  local before
  trusted
  before=$(system)
  config "$(root small "true")"
  in_vm 'sudo mount -t tmpfs -o size=1m,mode=700 none /nix/var/agos-guard'
  applied "$short"
  in_vm 'sudo umount /nix/var/agos-guard'
  grep "nobody would look after this change" "$state/applied" && grep "nothing has changed" "$state/applied" && [[ $(system) == "$before" && $(default) == "$before" ]]
}
disk_is_full() {
  in_vm 'cat >fill' <<'SH'
sleep 5
fallocate -l $(($(stat -f -c "%f * %S" .) - 100000000)) most
cat /dev/zero >rest
ip link set eth0 down
SH
  goes_back "$short" "$(root fill "sh /home/agent/fill")"
  local r=$?
  in_vm 'sudo rm -f /var/lib/fill/most; sudo ls -l /var/lib/fill; sudo test -s /var/lib/fill/rest && sudo rm /var/lib/fill/rest' && return "$r"
}
# This computer is in the same network as the VM, and sees nothing of it. Each login from here would give the change more
# time, so it does not ask.
no_way_out() {
  local before
  trusted
  before=$(system)
  config "$(root route "sleep 5; ip route del default")"
  applied "$short"
  [[ $(system) != "$before" ]] || return
  sleep $((short + 20))
  as_before "$before" && in_vm 'for i in $(seq 20); do ip -4 route show default | grep . && exit; sleep 0.5; done; exit 1' &&
    went_back | tee -a /dev/stderr | grep "there is no default route for IPv4"
}

tests() {
  apply . >/dev/null
  expect - "without space for the way back, nothing changes" whole no_space_no_change
  expect - "only root can hold the locks or change what the guard knows" whole only_root
  expect S5.1 "the disk is full: back in 90 s" whole disk_is_full
  start_again
  expect S5.1 "only the command of a service changes, and the network is gone" whole only_a_command
  start_again
  expect S5.1 "an undo that was killed is finished" whole undo_killed
  start_again
  expect S5.1 "the default route is gone: back in 90 s" whole no_way_out
  timed "full disk"
}
