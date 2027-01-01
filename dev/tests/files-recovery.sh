# shellcheck shell=bash disable=SC2154
# A cut in the final check, and a rollback that has work after an error.
# shellcheck source=dev/tests/files.bash
. dev/tests/files.bash

empty_and_selected_values() {
  local choice value
  in_vm 'echo | sudo tee /proc/sys/net/ipv4/ip_local_reserved_ports' || return
  choice=$(in_vm 'grep -oE "\[[a-z]+\]" /sys/kernel/mm/transparent_hugepage/enabled') || return
  value=never
  [[ $choice != '[never]' ]] || value=madvise
  config_files "sysctl(\"net.ipv4.ip_local_reserved_ports\", \"8080\"), sys_value(\"/sys/kernel/mm/transparent_hugepage/enabled\", \"$value\")" || return
  in_vm "grep -x 8080 /proc/sys/net/ipv4/ip_local_reserved_ports &&
    grep -F '[$value]' /sys/kernel/mm/transparent_hugepage/enabled &&
    echo 8081 | sudo tee /proc/sys/net/ipv4/ip_local_reserved_ports" || return
  config_files "" || return
  in_vm "grep -x '' /proc/sys/net/ipv4/ip_local_reserved_ports &&
    grep -F '$choice' /sys/kernel/mm/transparent_hugepage/enabled &&
    ! sudo grep -E 'reserved_ports|hugepage/enabled' /var/lib/agos/before"
}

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

ssh_start_limit() {
  local limit config first second next
  config=$(in_vm cat /etc/ssh/sshd_config) || return
  limit='Service { name: "sshd", run: "", more: "[Unit]\nStartLimitIntervalSec=60s\nStartLimitBurst=1\n" }'
  first=$(blood_str "$config"$'\nPort 2226\n') || return
  second=$(blood_str "$config"$'\nPort 2227\n') || return
  echo "--    clearing the SSH limit and adding port 2226"
  in_vm 'sudo systemctl reset-failed sshd' || return
  config_files "Part { services: [$limit], files: [File { path: \"/etc/ssh/sshd_config\", text: $first }] }" || return
  echo "--    staging port 2227"
  next=$(stage_config "Part { services: [$limit], files: [File { path: \"/etc/ssh/sshd_config\", text: $second }] }" "") || return
  in_vm "sudo bash -se -- $next" <<'SH' | grep -Fx switched || return
show_ssh() {
  echo "--    $1"
  systemctl show -p ActiveState,Result,StartLimitBurst sshd | sed 's/^/--    /'
  ss -Hlnt 'sport = :2226 or sport = :2227' | sed 's/^/--    /'
}
trap 'show_ssh "SSH test failed at $BASH_COMMAND" >&2; systemctl reset-failed sshd && systemctl start sshd' ERR
show_ssh "first switch, expecting port 2226 and a start limit of one" >&2
ss -Hlt 'sport = :2226' | grep -q .
[[ $(systemctl show -P StartLimitBurst sshd) == 1 ]]
agos-activate "$1" </dev/null >&2
show_ssh "second switch, expecting only port 2227 of the two" >&2
ss -Hlt 'sport = :2227' | grep -q .
if ss -Hlt 'sport = :2226' | grep -q .; then exit 1; fi
agos undo </dev/null >&2
show_ssh "undo, expecting only port 2226 of the two" >&2
ss -Hlt 'sport = :2226' | grep -q .
if ss -Hlt 'sport = :2227' | grep -q .; then exit 1; fi
echo switched
SH
  echo "--    restoring the base SSH config"
  config_files ""
}

cut_before_reload() {
  local original value
  config_files "" || return
  original=$(in_vm cat /proc/sys/vm/swappiness) || return
  value=17
  [[ $original != "$value" ]] || value=18
  config_files "sysctl(\"vm.swappiness\", \"$value\"), Part { services: [Service { name: \"needs-reload\", run: \"true\", when: .OnDemand }] }" || return
  in_vm "sudo bash -se -- $value $original" <<'SH' | grep -Fx restored
gate=$(mktemp -d)
trap 'rm -rf "$gate"' EXIT
cat >"$gate/watch" <<'BASH'
[[ $0 == */agos-activate ]] || return 0
python3() {
  [[ ${3:-} != *back ]] || touch "$gate/preparing"
  command python3 "$@"
}
systemctl() {
  [[ $1 == daemon-reload ]] || { command systemctl "$@"; return; }
  for _ in {1..100}; do [[ ! -e $gate/preparing ]] || break; sleep 0.02; done
  # The helper has time to load but must not touch the kernel.
  sleep 0.3
  touch "$gate/cut"
  kill -KILL "$$"
}
BASH
if gate=$gate BASH_ENV=$gate/watch agos-activate --undo </dev/null >&2; then exit 1; fi
flock -w 5 /run/agos-activate.lock true
[[ -e $gate/cut && $(</proc/sys/vm/swappiness) == "$1" ]]
[[ -e $gate/preparing ]] || { echo "the file helper did not load during the reload" >&2; exit 1; }
default=$(realpath /nix/var/nix/profiles/system)
agos-activate "$default" </dev/null >&2
[[ $(</proc/sys/vm/swappiness) == "$2" && $(</run/agos-live) == "$default" ]]
echo restored
SH
}

tests() {
  expect U7 "removing a setting restores an empty value and the selected word in a list, even after a manual edit" empty_and_selected_values
  expect - "a cut in the check and a failed retry return SSH and sysctl to the default system" cut_during_check
  expect - "a blocked folder on rollback leaves a repair pending and still puts SSH back" keep_going_on_the_way_back
  expect U2 "a start limit on SSH does not lock out a second change or its undo" ssh_start_limit
  expect - "the file helper loads during a reload but a cut cancels it before any kernel write" cut_before_reload
}
