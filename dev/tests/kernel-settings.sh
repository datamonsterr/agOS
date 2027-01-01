# shellcheck shell=bash disable=SC2154
# Kernel settings, modules and switch checks. U8 still needs CI-built modules and firmware.
# shellcheck source=dev/tests/files.bash
. dev/tests/files.bash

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

cut_sysctl() {
  local next
  next=$(stage_config "$1" "") || return
  in_vm "sudo bash -se -- $next" <<'SH' | grep -Fx cut
default=$(realpath /nix/var/nix/profiles/system)
gate=$(mktemp -d)
trap 'rm -rf "$gate"' EXIT
cat >"$gate/cut" <<'BASH'
#!/bin/sh
"$real" "$@" || exit 1
# Between the kernel write and putting back the saved value of the removed key.
touch "$gate/hit"
kill -KILL "$switch"
exit 1
BASH
chmod +x "$gate/cut"
cat >"$gate/watch" <<'BASH'
python3() {
  if [[ ${3:-} == apply ]]; then
    export real=$SYSTEMD_SYSCTL switch=$$ SYSTEMD_SYSCTL=$gate/cut
  fi
  command python3 "$@"
}
BASH
if gate=$gate BASH_ENV=$gate/watch agos-activate "$1" </dev/null; then exit 1; fi
flock -w 5 /run/agos-activate.lock true
[[ -e $gate/hit && /run/current-system -ef $1 && /nix/var/nix/profiles/system -ef $default ]]
[[ $(wc -l </run/agos-live) == 2 ]]
grep -q 'kernel/panic' /var/lib/agos/before
echo cut
SH
}

u7_sysctl_before_cut_and_refusals() {
  local orig target orig_panic panic_target before start ms bad
  orig=$(in_vm cat /proc/sys/vm/swappiness) || return
  orig_panic=$(in_vm cat /proc/sys/kernel/panic) || return
  target=13
  [[ $orig != "$target" ]] || target=14
  panic_target=25
  [[ $orig_panic != "$panic_target" ]] || panic_target=26
  start=${EPOCHREALTIME/./}
  config_files "sysctl(\"vm.swappiness\", \"$target\")" || return
  ms=$(((${EPOCHREALTIME/./} - start) / 1000))
  echo "--    sysctl apply: $ms ms"
  [[ $(in_vm cat /proc/sys/vm/swappiness) == "$target" ]] || return
  in_vm "sudo grep -q 'vm/swappiness\\|vm\\.swappiness' /var/lib/agos/before" || return
  ((ms <= 20 * ${AGOS_TIME_PERCENT:-100})) || return
  undo_within 1 || return
  [[ $(in_vm cat /proc/sys/vm/swappiness) == "$orig" ]] || return
  in_vm "! sudo grep -q 'vm/swappiness\\|vm\\.swappiness' /var/lib/agos/before 2>/dev/null" || return
  # A real cut must leave enough on disk to restore even a value set by hand.
  in_vm 'echo 19 | sudo tee /proc/sys/kernel/panic' || return
  config_files "sysctl(\"vm.swappiness\", \"$target\"), sysctl(\"kernel.panic\", \"$panic_target\")" || return
  [[ $(in_vm cat /proc/sys/kernel/panic) == "$panic_target" ]] || return
  cut_sysctl "sysctl(\"vm.swappiness\", \"$target\")" || return
  config_files "sysctl(\"vm.swappiness\", \"$target\")" || return
  [[ $(in_vm cat /proc/sys/kernel/panic) == 19 && $(in_vm cat /proc/sys/vm/swappiness) == "$target" ]] || return
  in_vm "echo $orig_panic | sudo tee /proc/sys/kernel/panic" || return
  in_vm "! sudo grep -q 'kernel/panic\\|kernel\\.panic' /var/lib/agos/before 2>/dev/null" || return
  config_files "" || return
  before=$(system) || return
  for bad in agos.no.such.key net.ipv4.route.flush vm.drop_caches kernel.modules_disabled 'net.ipv4.conf.*.forwarding'; do
    ! config_files "sysctl(\"$bad\", \"1\")" >"$state/refused" 2>&1 || return
    [[ $(system) == "$before" && $(in_vm cat /proc/sys/vm/swappiness) == "$orig" ]] || return
  done
}

u7_module_with_its_sysctl_and_sys_value() {
  local orig target rule
  in_vm '! test -d /sys/module/br_netfilter' || return
  config_files 'module("br_netfilter"), sysctl("net.bridge.bridge-nf-call-iptables", "0")' || return
  in_vm 'test -d /sys/module/br_netfilter && [[ $(cat /proc/sys/net/bridge/bridge-nf-call-iptables) == 0 ]]' || return
  config_files "" || return
  orig=$(in_vm cat /sys/block/vda/queue/read_ahead_kb) || return
  target=256
  [[ $orig != "$target" ]] || target=512
  in_vm 'sudo ip link del agostest0 2>/dev/null || true; sudo ip link del agosother0 2>/dev/null || true' || return
  rule='ACTION=="add", SUBSYSTEM=="net", KERNEL=="agostest0", ATTR{tx_queue_len}="1234"'
  config_files "sys_value(\"/sys/block/vda/queue/read_ahead_kb\", \"$target\"), Part { files: [File { path: \"/etc/udev/rules.d/99-agos-sys.rules\", text: $(blood_str "$rule"$'\n') }] }" || return
  [[ $(in_vm cat /sys/block/vda/queue/read_ahead_kb) == "$target" ]] || return
  in_vm 'sudo ip link add agostest0 type dummy && sudo ip link add agosother0 type dummy && sudo udevadm settle --timeout=5 &&
    [[ $(cat /sys/class/net/agostest0/tx_queue_len) == 1234 ]] &&
    other=$(cat /sys/class/net/agosother0/tx_queue_len) && [[ -n $other && $other != 1234 ]]' || return
  in_vm 'sudo ip link del agostest0; sudo ip link del agosother0; sudo modprobe -r dummy 2>/dev/null || true' || return
  config_files "" || return
  [[ $(in_vm cat /sys/block/vda/queue/read_ahead_kb) == "$orig" ]]
}

u8_module_option_block_and_preloaded() {
  local before out
  in_vm '! test -d /sys/module/dummy && sudo modprobe dummy numdummies=0 && sudo modprobe -r dummy' || return
  config_files 'module("dummy", "numdummies=2")' || return
  in_vm 'test -d /sys/module/dummy && ip link show dummy0 >/dev/null && ip link show dummy1 >/dev/null' || return
  # Changing options while loaded does not fail and says "after a restart".
  out=$(config_files 'module("dummy", "numdummies=3")' 2>&1) || return
  grep -q 'after a restart' <<<"$out" && in_vm 'test -d /sys/module/dummy' || return
  config_files "" || return
  in_vm '! test -d /sys/module/dummy' || return
  # A module loaded before us stays loaded after undo.
  in_vm 'sudo modprobe dummy numdummies=1' || return
  config_files 'module("dummy")' || return
  config_files "" || return
  in_vm 'test -d /sys/module/dummy && sudo modprobe -r dummy' || return
  config_files 'no_module("dummy")' || return
  in_vm '! sudo modprobe dummy 2>/dev/null && ! test -d /sys/module/dummy' || return
  before=$(system) || return
  ! config_files 'module("agos_no_such_module_xyz")' >/dev/null 2>&1 || return
  ! config_files 'no_module("agos_no_such_module_xyz")' >/dev/null 2>&1 || return
  [[ $(system) == "$before" ]]
}

silent_warnings_are_refused() {
  local before
  before=$(system) || return
  [[ -n $before ]] || return
  # sysctl write-only, tmpfiles missing /sys and duplicate, udev bad MODE and missing RUN, no_module wrong name.
  ! config_files 'sysctl("vm.drop_caches", "3")' >/dev/null 2>&1 || return
  ! config_files 'sys_value("/sys/agos-missing/file", "1")' >/dev/null 2>&1 || return
  ! config_files 'Part { files: [File { path: "/etc/tmpfiles.d/90-dup.conf", text: "d /srv/dup 0755 agent - -\nd /srv/dup 0755 agent - -\n" }] }' >/dev/null 2>&1 || return
  ! config_files 'Part { files: [File { path: "/etc/udev/rules.d/90-badmode.rules", text: "SUBSYSTEM==\"net\", MODE=\"rw\"\n" }] }' >/dev/null 2>&1 || return
  ! config_files 'Part { files: [File { path: "/etc/udev/rules.d/90-missing-run.rules", text: "SUBSYSTEM==\"net\", RUN+=\"/nonexistent/agos-prog\"\n" }] }' >/dev/null 2>&1 || return
  ! config_files 'no_module("agos_no_such_module_xyz")' >/dev/null 2>&1 || return
  [[ $(system) == "$before" ]]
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

tests() {
  expect U7 "sysctl goes live in 2 s, undo restores from disk, cut recovery cleans before, bad keys are refused" u7_sysctl_before_cut_and_refusals
  expect U7 "a module with its own sysctl works in one change, and /sys works now and via udev later" u7_module_with_its_sysctl_and_sys_value
  expect - "a module loads with options, says after a restart while loaded, keeps preloaded ones, and blocks modprobe (U8)" u8_module_option_block_and_preloaded
  expect - "check warnings that exit 0 are still refused for each live folder" silent_warnings_are_refused
  expect - "agos apply --base forwards --base to the target base program" base_flag_forwards_to_new_program
  expect - "a tools-only change starts no process of any live step" tools_only_starts_no_step
}
