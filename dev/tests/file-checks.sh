# shellcheck shell=bash disable=SC2154
# File checker diagnostics, base handover and the cost of an unrelated change.
# shellcheck source=dev/tests/files.bash
. dev/tests/files.bash

refuse_file() { # EXPECTED DIAGNOSTIC, PART
  if config_files "$2" >"$state/refused" 2>&1; then echo "accepted $2"; return 1; fi
  if ! grep -Fqi "$1" "$state/refused" || grep -q 'so this machine is back on' "$state/refused"; then
    cat "$state/refused"
    return 1
  fi
}

silent_warnings_are_refused() {
  local before
  before=$(system) || return
  [[ -n $before ]] || return
  # sysctl write-only, tmpfiles missing /sys and duplicate, udev bad MODE and missing RUN, no_module wrong name.
  refuse_file 'vm.drop_caches' 'sysctl("vm.drop_caches", "3")' || return
  refuse_file '/sys/agos-missing/file' 'sys_value("/sys/agos-missing/file", "1")' || return
  refuse_file 'duplicate' 'Part { files: [File { path: "/etc/tmpfiles.d/90-dup.conf", text: "d /srv/dup 0755 agent - -\nd /srv/dup 0755 agent - -\n" }] }' || return
  refuse_file 'duplicate' 'Part { files: [File { path: "/etc/tmpfiles.d/90-dup.conf", text: "d /srv/dup 0755 agent - -\nd /srv/dup 0700 root - -\n" }] }' || return
  refuse_file 'mode' 'Part { files: [File { path: "/etc/udev/rules.d/90-badmode.rules", text: "SUBSYSTEM==\"net\", MODE=\"rw\"\n" }] }' || return
  refuse_file '95-agos-bad.rules' 'Part { files: [File { path: "/etc/udev/rules.d/95-agos-bad.rules", text: "AGOS_UNKNOWN==\"value\"\n" }] }' || return
  refuse_file '/nonexistent/agos-prog' 'Part { files: [File { path: "/etc/udev/rules.d/90-missing-run.rules", text: "SUBSYSTEM==\"net\", RUN+=\"/nonexistent/agos-prog\"\n" }] }' || return
  refuse_file 'agos_no_such_module_xyz' 'no_module("agos_no_such_module_xyz")' || return
  refuse_file 'unknown option' 'module("dummy", "none_of_these=1")' || return
  refuse_file 'blocked' 'module("dummy"), no_module("dummy")' || return
  in_vm 'grep -x nvme /run/current-system/agos/initrd-modules' || return
  refuse_file 'initrd' 'no_module("nvme")' || return
  refuse_file 'initrd' 'module("nvme", "io_timeout=40")' || return
  [[ $(system) == "$before" ]]
}

base_folders_are_reserved() {
  local before
  before=$(system) || return
  refuse_file '/srv is made by the base' 'folder("/srv", "root")' || return
  refuse_file '/var/cache is made by the base' 'folder("/var/cache", "root", "0755", "10d")' || return
  refuse_file '/root/.ssh is made by the base' 'folder("/root/.ssh", "root", "0700")' || return
  refuse_file 'd /tmp 1777 root root' 'folder("/tmp", "agent", "0755", "1d")' || return
  refuse_file '/etc/ssh' 'folder("/etc/ssh", "agent", "0775")' || return
  [[ $(system) == "$before" ]] && in_vm '[[ $(stat -c "%U %G %a" /tmp) == "root root 1777" ]]'
}

base_flag_forwards_to_new_program() {
  config_files "" || return
  write_config 'sysctl("vm.swappiness", "17")' || return
  tar -C "$try" -c workspace.blood config schema compose | in_vm 'rm -rf agos && mkdir agos && tar -C agos -xm' || return
  # Two distinct programs. The target must run before even evaluating the new config.
  in_vm 'bash -se' <<'SH' | grep -Fx forwarded
base=$(readlink /run/current-system/base)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$base/sw/bin/agos-apply" "$work/agos-apply"
cat >"$work/watch" <<'BASH'
if [[ $0 == "$base/sw/bin/agos-apply" && $1 == --base && $2 == "$base" ]]; then
  touch "$work/forwarded"
elif [[ $0 == */agos-evaluate && ! -e $work/forwarded ]]; then
  exit 1
fi
BASH
BASH_ENV=$work/watch work=$work base=$base "$work/agos-apply" --base "$base" agos/config
[[ -e $work/forwarded && $(</proc/sys/vm/swappiness) == 17 ]]
echo forwarded
SH
}

tools_only_starts_no_step() {
  local base_part sys_part tools_new live_new tools_count live_count
  base_part='sysctl("vm.swappiness", "13"), folder("/srv/agos-dir-test", "agent", "0750", "2s")'
  sys_part='sysctl("vm.swappiness", "14"), folder("/srv/agos-dir-test", "agent", "0750", "2s")'
  config_files "$base_part" '["strace", "hello"]' >/dev/null || return
  tools_new=$(stage_config "$base_part" '["strace", "hello", "jq"]') || return
  tools_count=$(count_switch_execs "$tools_new") || return
  live_new=$(stage_config "$sys_part" '["strace", "hello", "jq"]') || return
  live_count=$(count_switch_execs "$live_new") || return
  echo "--    switch execve count: tools-only=$tools_count sysctl-change=$live_count"
  ((live_count > 0 && tools_count == 0))
}

count_switch_execs() { # SYSTEM
  in_vm "sudo bash -c 'set -euo pipefail
    log=/run/files-exec.log
    rm -f \"\$log\"
    trap \"rm -f \$log\" EXIT
    strace -f -s 256 -e trace=execve -o \"\$log\" agos-activate \"$1\" >/dev/null
    awk '\''
      /execve\\(/ && /\"\\/run\\/current-system\\.new\"/ && /\"\\/run\\/current-system\"/ { mv = 1; next }
      mv && /execve\\(/ && /agos-check/ { check = 1; exit }
      mv && /execve\\(/ { count++ }
      END { if (!mv || !check) exit 2; print count + 0 }
    '\'' \"\$log\"'"
}

stage_with_base() { # [EXTRA_TMPFILES_RULE]
  in_vm "sudo bash -se -- $(jq -Rn --arg r "${1:-}" '$r')" <<'SH'
set -euo pipefail
extra=$1
now=$(realpath /run/current-system)
real_base=$(readlink "$now/base")
real_etc=$(readlink -f "$real_base/etc")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/etc" "$work/etc/tmpfiles.d"
for entry in "$real_etc"/* "$real_etc"/.*; do
  name=${entry##*/}
  [[ $name == . || $name == .. || $name == tmpfiles.d ]] && continue
  ln -s "$entry" "$work/etc/$name"
done
for entry in "$real_etc/tmpfiles.d"/*; do
  [[ -e $entry || -L $entry ]] || continue
  ln -s "$entry" "$work/etc/tmpfiles.d/${entry##*/}"
done
[[ -z $extra ]] || printf '%s\n' "$extra" >"$work/etc/tmpfiles.d/99-agos-reserved.conf"
fake_etc=$(nix store add "$work/etc")
mkdir "$work/base"
for entry in "$real_base"/*; do
  name=${entry##*/}
  [[ $name == etc ]] && continue
  ln -s "$entry" "$work/base/$name"
done
ln -s "$fake_etc" "$work/base/etc"
fake_base=$(nix store add "$work/base")
mkdir "$work/sys"
tar -C "$now" -c . | tar -C "$work/sys" -x
ln -sfn "$fake_base" "$work/sys/base"
# The copied activate script would point /run/current-system back at the original.
sed -i 's|^systemConfig=.*|systemConfig=${0%/*}|' "$work/sys/activate"
if [[ -f $work/sys/bin/switch-to-configuration && ! -L $work/sys/bin/switch-to-configuration ]]; then
  sed -i -E 's/^(export )?(OUT|TOPLEVEL)=.*/\1\2=$(dirname "$(dirname "$(realpath "$0")")")/' "$work/sys/bin/switch-to-configuration"
fi
nix store add "$work/sys"
SH
}

base_update_with_gone_device() {
  local next
  in_vm 'sudo ip link del agosmtu0 2>/dev/null || true; sudo ip link add agosmtu0 type dummy' || return
  config_files 'sys_value("/sys/class/net/agosmtu0/mtu", "1400"), folder("/srv/agos-base-keep", "agent", "0755")' || return
  in_vm '[[ $(</sys/class/net/agosmtu0/mtu) == 1400 && -d /srv/agos-base-keep ]]' || return
  in_vm 'sudo ip link del agosmtu0 && { sudo modprobe -r dummy 2>/dev/null || true; } && ! test -e /sys/class/net/agosmtu0/mtu' || return
  next=$(stage_with_base "") || return
  in_vm "sudo agos-activate '$next'" && [[ $(system) == "$next" ]]
}

base_update_reserving_folder_is_refused() {
  local before next
  config_files 'folder("/srv/agos-base-keep", "agent", "0755")' || return
  before=$(system) || return
  next=$(stage_with_base 'd /srv/agos-base-keep 0755 root root -') || return
  if in_vm "sudo agos-activate '$next'" >"$state/refused" 2>&1; then
    echo "accepted base reserving /srv/agos-base-keep"
    return 1
  fi
  if ! grep -Fqi '/srv/agos-base-keep is made by the base' "$state/refused" || grep -q 'so this machine is back on' "$state/refused"; then
    cat "$state/refused"
    return 1
  fi
  [[ $(system) == "$before" ]]
}

missing_sys_value_is_refused() {
  local before
  in_vm 'sudo ip link del agosmtu0 2>/dev/null || true; ! test -e /sys/class/net/agosmtu0/mtu' || return
  before=$(system) || return
  refuse_file '/sys/class/net/agosmtu0/mtu' 'sys_value("/sys/class/net/agosmtu0/mtu", "1300")' &&
    [[ $(system) == "$before" ]]
}

tests() {
  expect - "check warnings that exit 0 are still refused for each live folder" silent_warnings_are_refused
  expect U10 "folder leaves the base system's folders and their permissions alone" base_folders_are_reserved
  expect - "agos apply --base forwards --base to the target base program" base_flag_forwards_to_new_program
  expect - "a tools-only change starts no process of any live step" tools_only_starts_no_step
  expect - "a base-only update passes when a sys_value device is gone" base_update_with_gone_device
  expect - "a new base that reserves an existing folder is still refused" base_update_reserving_folder_is_refused
  expect - "a config change with a missing /sys path is still refused" missing_sys_value_is_refused
}
