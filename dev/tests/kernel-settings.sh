# shellcheck shell=bash disable=SC2154
# Kernel settings and modules. U8 still needs CI-built modules and firmware.
# shellcheck source=dev/tests/files.bash
. dev/tests/files.bash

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
  # Compile the test's new my_parts function before timing a setting edit, as in services.sh.
  config_files "" || return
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
  ((ms <= 20 * ${AGOS_TIME_PERCENT:-100}))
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
  local before out devices message='dummy stays loaded until a restart'
  in_vm '! test -d /sys/module/dummy && sudo modprobe dummy numdummies=0 && sudo modprobe -r dummy' || return
  config_files 'module("dummy", "numdummies=2")' || return
  in_vm 'test -d /sys/module/dummy && ip link show dummy0 >/dev/null && ip link show dummy1 >/dev/null' || return
  devices=$(in_vm 'cat /sys/class/net/dummy{0,1}/ifindex') || return
  out=$(in_vm 'agos undo' 2>&1) || return
  [[ $(in_vm 'cat /sys/class/net/dummy{0,1}/ifindex') == "$devices" ]] && grep -F "$message" <<<"$out" || return
  in_vm 'sudo modprobe -r dummy' || return
  config_files 'module("dummy", "numdummies=2")' || return
  devices=$(in_vm 'cat /sys/class/net/dummy{0,1}/ifindex') || return
  in_vm 'sudo test -f /var/lib/agos/before && ! sudo grep -F "module:" /var/lib/agos/before' || return
  out=$(config_files 'module("dummy", "numdummies=3")' 2>&1) || return
  grep -F "$message" <<<"$out" && in_vm 'ip link show dummy1 && ! ip link show dummy2' || return
  out=$(config_files 'no_module("dummy")' 2>&1) || return
  grep -F "$message" <<<"$out" && in_vm 'test -d /sys/module/dummy' || return
  config_files "" || return
  [[ $(in_vm 'cat /sys/class/net/dummy{0,1}/ifindex') == "$devices" ]] || return
  in_vm 'sudo modprobe -r dummy && sudo modprobe dummy numdummies=1' || return
  config_files 'module("dummy")' || return
  out=$(config_files "" 2>&1) || return
  grep -F "$message" <<<"$out" || return
  in_vm 'test -d /sys/module/dummy && sudo modprobe -r dummy' || return
  config_files 'no_module("dummy")' || return
  in_vm '! sudo modprobe dummy 2>/dev/null && ! test -d /sys/module/dummy' || return
  before=$(system) || return
  ! config_files 'module("agos_no_such_module_xyz")' >/dev/null 2>&1 || return
  ! config_files 'no_module("agos_no_such_module_xyz")' >/dev/null 2>&1 || return
  [[ $(system) == "$before" ]]
}

tests() {
  expect U7 "sysctl goes live in 2 s, undo restores from disk, cut recovery cleans before, bad keys are refused" u7_sysctl_before_cut_and_refusals
  expect U7 "a module with its own sysctl works in one change, and /sys works now and via udev later" u7_module_with_its_sysctl_and_sys_value
  expect - "module options and blocks work, and both undo and removal keep existing interfaces and preloaded modules (U8)" u8_module_option_block_and_preloaded
}
