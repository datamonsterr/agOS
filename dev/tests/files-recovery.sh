# shellcheck shell=bash disable=SC2154
# A cut in the final check, and a rollback that has work after an error.
# shellcheck source=dev/tests/files.bash
. dev/tests/files.bash

cut_during_check() {
  local config next
  config_files 'sysctl("vm.swappiness", "11")' || return
  config=$(in_vm cat /etc/ssh/sshd_config) || return
  next=$(stage_config "sysctl(\"vm.swappiness\", \"12\"), Part { files: [File { path: \"/etc/ssh/sshd_config\", text: $(blood_str "$config"$'\nPort 2224\n') }] }" "") || return
  # Keep this very SSH session open through the restart, the cut and the repair.
  in_vm "sudo bash -se -- $next" <<'SH' | grep -Fx restored
default=$(realpath /nix/var/nix/profiles/system)
gate=$(mktemp -d)
trap 'rm -rf "$gate"' EXIT
cat >"$gate/watch" <<'BASH'
timeout() {
  if [[ ${2:-} == */sw/bin/agos-check ]]; then
    if [[ ! -e $gate/cut ]]; then touch "$gate/cut"; kill -KILL "$$"; fi
    if [[ $(</proc/sys/vm/swappiness) == 12 ]]; then touch "$gate/reapplied"; fi
    return 1
  fi
  command timeout "$@"
}
BASH
if gate=$gate BASH_ENV=$gate/watch agos-activate "$1" </dev/null; then exit 1; fi
[[ -e $gate/cut && $(</run/agos-live) == "$1" && /nix/var/nix/profiles/system -ef $default ]]
ss -Hlt 'sport = :2224' | grep -q .
echo 13 >/proc/sys/vm/swappiness
# Retrying the same candidate must compare it with the default too.
if gate=$gate BASH_ENV=$gate/watch agos-activate "$1" </dev/null; then exit 1; fi
[[ -e $gate/reapplied && $(</run/agos-live) == "$default" && /run/current-system -ef $default ]]
[[ /nix/var/nix/profiles/system -ef $default && $(</proc/sys/vm/swappiness) == 11 ]]
if ss -Hlt 'sport = :2224' | grep -q .; then exit 1; fi
echo restored
SH
}

keep_going_on_the_way_back() {
  local before old bad config
  config=$(in_vm cat /etc/ssh/sshd_config) || return
  old='folder("/srv/must-be-a-directory"), sysctl("vm.swappiness", "14")'
  config_files "$old" || return
  before=$(system) || return
  # The old directory cannot be restored, but steps after tmpfiles still have to run.
  in_vm 'sudo rmdir /srv/must-be-a-directory && echo mine | sudo tee /srv/must-be-a-directory' || return
  bad="sysctl(\"vm.swappiness\", \"15\"), Part { files: [File { path: \"/etc/ssh/sshd_config\", text: $(blood_str "$config"$'\nPort 2225\n') }], services: [Service { name: \"refuse\", run: \"exit 1\" }] }"
  ! config_files "$bad" >"$state/refused" 2>&1 || return
  grep -q 'rollback was incomplete' "$state/refused" &&
    grep -q 'expected a directory' "$state/refused" && [[ $(system) == "$before" ]] || { cat "$state/refused"; return 1; }
  in_vm 'test "$(cat /proc/sys/vm/swappiness)" = 14 && grep -x mine /srv/must-be-a-directory &&
    ! ss -Hlt "sport = :2225" | grep -q . && sudo rm /srv/must-be-a-directory' || return
  config_files "$old" || return
  in_vm 'test -d /srv/must-be-a-directory && [[ $(</run/agos-live) == "$(realpath /nix/var/nix/profiles/system)" ]]'
}

tests() {
  expect - "a cut in the check and a failed retry return SSH and sysctl to the default system" cut_during_check
  expect - "a blocked folder on rollback leaves a repair pending and still puts SSH back" keep_going_on_the_way_back
}
