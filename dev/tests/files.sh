# shellcheck shell=bash disable=SC2154
# Files in /etc with owner and mode, kernel settings, modules, folders, udev rules, D-Bus and sshd.
# U8 stays "-" because CI-built modules and firmware are not in this slice.
# The three missing parts of U2 (device, D-Bus, sshd_config) stay "-" here because units.sh holds
# the other parts of U2; combine both before reporting U2.
try=$state/try

write_config() { # PARTS [PACKAGES]
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn my_parts() -> Vec<Part> { [$1] }
EOF
  sed -i '0,/open_ports: .*/s//&, parts: my_parts()/' "$try/config/machines.blood"
  if [[ -n ${2:-} ]]; then
    sed -i "0,/packages: .*/s//packages: $2/" "$try/config/machines.blood"
  fi
}

config_files() { write_config "$@" && apply "$try"; }

stage_config() { # PARTS PACKAGES
  write_config "$@" || return
  tar -C "$try" -c workspace.blood config schema compose |
    in_vm 'set -euo pipefail
      rm -rf agos && mkdir agos && tar -C agos -xm
      fleet=$(agos-evaluate --with-source agos/config)
      now=$(realpath /run/current-system)
      from=$(readlink "$now/base" || echo "$now")
      work=$(mktemp -d)
      trap '\''rm -rf "$work"'\'' EXIT
      "$from/agos/compose" "$from" "$(</proc/sys/kernel/hostname)" <<<"$fleet" |
        xargs --no-run-if-empty sudo nix-store --add-root "$work/root" --realise >/dev/null
      new=$("$from/agos/compose" "$from" "$(</proc/sys/kernel/hostname)" "$work/system" <<<"$fleet")
      sudo nix-store --option fsync-store-paths true --import <"$work/system" >/dev/null
      echo "$new"'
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

system() { in_vm readlink /run/current-system; }

blood_str() { # VALUE -> escaped Blood string literal
  jq -Rn --arg s "$1" '$s'
}

u4_mode_owner_text_and_defaults() {
  local part_600 part_640 part_two before
  part_600='Part { files: [File { path: "/etc/agos-file-test/secret.conf", text: "top\n", mode: "0600", owner: "agent", group: "users" }, File { path: "/etc/agos-file-test/plain.conf", text: "open\n" }, File { path: "/etc/agos-file-test/owned.conf", text: "own\n", owner: "agent" }] }'
  part_640='Part { files: [File { path: "/etc/agos-file-test/secret.conf", text: "top\n", mode: "0640", owner: "agent", group: "users" }, File { path: "/etc/agos-file-test/plain.conf", text: "open\n" }, File { path: "/etc/agos-file-test/owned.conf", text: "own\n", owner: "agent" }] }'
  part_two='Part { files: [File { path: "/etc/agos-file-test/secret.conf", text: "two\n", mode: "0640", owner: "agent", group: "users" }, File { path: "/etc/agos-file-test/plain.conf", text: "open\n" }, File { path: "/etc/agos-file-test/owned.conf", text: "own\n", owner: "agent" }] }'
  config_files "$part_600" || return
  in_vm '[[ $(stat -c "%U %G %a" /etc/agos-file-test/secret.conf) == "agent users 600" ]] &&
    [[ ! -L /etc/agos-file-test/secret.conf ]] &&
    [[ $(cat /etc/agos-file-test/secret.conf) == "top" ]] &&
    [[ $(stat -c "%U %G %a" /etc/agos-file-test/owned.conf) == "agent root 644" ]] &&
    [[ -L /etc/agos-file-test/plain.conf ]] &&
    [[ $(readlink /etc/agos-file-test/plain.conf) == /etc/static/* ]]' || return
  # Only the mode changes.
  config_files "$part_640" || return
  in_vm '[[ $(stat -c "%U %G %a" /etc/agos-file-test/secret.conf) == "agent users 640" ]]' || return
  # Only the text of a copied file changes.
  config_files "$part_two" || return
  in_vm '[[ $(cat /etc/agos-file-test/secret.conf) == "two" ]]' || return
  undo_within 1 || return
  in_vm '[[ $(cat /etc/agos-file-test/secret.conf) == "top" && $(stat -c "%a" /etc/agos-file-test/secret.conf) == "640" ]]' || return
  # Unknown owner or group and sidecar suffixes are refused before anything changes.
  before=$(system) || return
  [[ -n $before ]] || return
  ! config_files 'Part { files: [File { path: "/etc/agos-file-test/bad.conf", text: "x", mode: "0600", owner: "no_such_user" }] }' >/dev/null 2>&1 || return
  ! config_files 'Part { files: [File { path: "/etc/agos-file-test/bad.conf", text: "x", mode: "0600", group: "no_such_group" }] }' >/dev/null 2>&1 || return
  ! config_files 'Part { files: [File { path: "/etc/agos-file-test/bad.conf.mode", text: "0600" }] }' >/dev/null 2>&1 || return
  [[ $(system) == "$before" ]] || return
  config_files "" || return
  in_vm '! test -e /etc/agos-file-test/secret.conf && ! test -e /etc/agos-file-test/plain.conf'
}

u4_replace_sshd_and_logrotate() {
  local base_sshd good_sshd allow_sshd noport_sshd before
  base_sshd=$(in_vm cat /etc/ssh/sshd_config) || return
  good_sshd=$(blood_str "${base_sshd}"$'\nPort 2222\n') || return
  allow_sshd=$(blood_str "${base_sshd}"$'\nAllowUsers root\n') || return
  noport_sshd=$(blood_str "$(sed '/^Port /d' <<<"$base_sshd")"$'\nPort 2222\n') || return
  in_vm '! ss -Hlt "sport = :2222" | grep -q .' || return
  config_files "Part { files: [File { path: \"/etc/ssh/sshd_config\", text: $good_sshd }] }" || return
  in_vm 'ss -Hlt "sport = :2222" | grep -q .' || return
  before=$(system) || return
  [[ -n $before ]] || return
  # Lock-outs are refused before the switch, not rolled back after it.
  ! config_files "Part { files: [File { path: \"/etc/ssh/sshd_config\", text: $allow_sshd }] }" >"$state/refused" 2>&1 || return
  ! grep -q 'so this machine is back on' "$state/refused" && [[ $(system) == "$before" ]] || return
  ! config_files "Part { files: [File { path: \"/etc/ssh/sshd_config\", text: $noport_sshd }] }" >"$state/refused" 2>&1 || return
  ! grep -q 'so this machine is back on' "$state/refused" && [[ $(system) == "$before" ]] || return
  # Replacing a base copy (logrotate.conf) without a mode makes it a symlink so text changes go live.
  config_files 'Part { files: [File { path: "/etc/logrotate.conf", text: "ours-1\n" }] }' || return
  in_vm '[[ -L /etc/logrotate.conf && $(cat /etc/logrotate.conf) == "ours-1" ]]' || return
  config_files 'Part { files: [File { path: "/etc/logrotate.conf", text: "ours-2\n" }] }' || return
  in_vm '[[ $(cat /etc/logrotate.conf) == "ours-2" ]]' || return
  config_files "" || return
  in_vm '! ss -Hlt "sport = :2222" | grep -q .'
}

u4_udev_hand_rule_and_refusals() {
  local base_count before marker
  base_count=$(in_vm 'ls -1 /etc/udev/rules.d | wc -l') || return
  in_vm 'printf "# hand\n" | sudo tee /etc/udev/rules.d/80-agos-hand.rules >/dev/null' || return
  config_files 'Part { files: [File { path: "/etc/udev/rules.d/90-agos-mode.rules", text: "# ours\n", mode: "0644" }] }' || return
  in_vm 'test -e /etc/udev/rules.d/90-agos-mode.rules && test -e /etc/udev/rules.d/80-agos-hand.rules' || return
  undo_within 1 || return
  in_vm "test -e /etc/udev/rules.d/80-agos-hand.rules &&
    ! test -e /etc/udev/rules.d/90-agos-mode.rules &&
    test -e /etc/udev/rules.d/00-path.rules &&
    test -e /etc/udev/rules.d/73-seat-late.rules &&
    [[ \$(ls -1 /etc/udev/rules.d | grep -vx '80-agos-hand.rules' | wc -l) == $base_count ]]" || return
  in_vm 'sudo rm -f /etc/udev/rules.d/80-agos-hand.rules' || return
  before=$(system) || return
  for path in /etc/sudoers.d/99-agos /etc/pam.d/agos /etc/systemd/system/agos.service /etc/systemd/user/agos.service /etc/ssh/authorized_keys.d/agent /etc/agos/x /etc/udev/hwdb.d/99-agos.hwdb /etc/fonts/conf.d/99-agos.conf; do
    ! config_files "Part { files: [File { path: \"$path\", text: \"x\\n\" }] }" >/dev/null 2>&1 || return
  done
  marker="PRIVATE ""KEY-----"
  ! config_files "Part { files: [File { path: \"/etc/agos-file-test/key\", text: \"${marker}\n\", mode: \"0600\" }] }" >"$state/refused" 2>&1 || return
  ! grep -qF "$marker" "$state/refused" && [[ $(system) == "$before" ]] || return
  config_files 'Part { files: [File { path: "/etc/systemd/network/90-agos-note.conf", text: "# ok\n" }] }'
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
  # Simulate a cut between two lines of /var/lib/agos/before: next apply restores the leftover line and deletes it.
  config_files "sysctl(\"vm.swappiness\", \"$target\"), sysctl(\"kernel.panic\", \"$panic_target\")" || return
  [[ $(in_vm cat /proc/sys/kernel/panic) == "$panic_target" ]] || return
  config_files "sysctl(\"vm.swappiness\", \"$target\")" || return
  [[ $(in_vm cat /proc/sys/kernel/panic) == "$orig_panic" && $(in_vm cat /proc/sys/vm/swappiness) == "$target" ]] || return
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

u10_folder_age_and_undo() {
  local before
  in_vm 'sudo rm -rf /srv/agos-dir-test /srv/agos-dir-keep && ! test -e /srv/agos-dir-test' || return
  config_files 'folder("/srv/agos-dir-test", "agent", "0750", "2s"), folder("/srv/agos-dir-keep", "agent", "0750")' || return
  in_vm '[[ $(stat -c "%U %a" /srv/agos-dir-test) == "agent 750" ]] &&
    [[ $(stat -c "%U %a" /srv/agos-dir-keep) == "agent 750" ]] &&
    touch /srv/agos-dir-test/old /srv/agos-dir-keep/old &&
    sleep 3 &&
    touch /srv/agos-dir-test/new' || return
  # A switch only creates; it must not delete old files.
  config_files 'folder("/srv/agos-dir-test", "agent", "0750", "2s"), folder("/srv/agos-dir-keep", "agent", "0750"), Part { files: [File { path: "/etc/agos-file-test/tick", text: "1\n" }] }' || return
  in_vm 'test -e /srv/agos-dir-test/old &&
    sudo systemctl start systemd-tmpfiles-clean.service &&
    ! test -e /srv/agos-dir-test/old &&
    test -e /srv/agos-dir-test/new &&
    test -e /srv/agos-dir-keep/old' || return
  before=$(system) || return
  ! config_files 'folder("/srv/agos-dir-bad", "agent", "0750", "0")' >/dev/null 2>&1 || return
  ! config_files 'folder("/srv/agos-dir-bad", "agent", "0750", "10")' >/dev/null 2>&1 || return
  ! config_files 'folder("/home/agent", "agent", "0700", "1d")' >/dev/null 2>&1 || return
  ! config_files 'folder("/var/lib", "root", "0755", "1d")' >/dev/null 2>&1 || return
  [[ $(system) == "$before" ]] || return
  undo_within 1 || return
  in_vm 'test -d /srv/agos-dir-test && test -e /srv/agos-dir-test/new'
}

u18_uaccess_and_on_demand_wants() {
  local rule wants svc
  in_vm 'test -e /dev/loop0 && test -e /dev/loop1 && ! test -r /dev/loop0 && ! test -r /dev/loop1' || return
  rule='ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="loop0", TAG+="uaccess"'
  wants='ACTION=="add", SUBSYSTEM=="net", KERNEL=="agosdev0", TAG+="systemd", ENV{SYSTEMD_WANTS}+="dev-seen.service"'
  svc='Service { name: "dev-seen", run: "echo seen >> seen", when: .OnDemand }'
  in_vm 'sudo ip link del agosdev0 2>/dev/null || true' || return
  config_files "Part { services: [$svc], files: [File { path: \"/etc/udev/rules.d/99-agos-loop.rules\", text: $(blood_str "$rule"$'\n') }, File { path: \"/etc/udev/rules.d/99-agos-wants.rules\", text: $(blood_str "$wants"$'\n') }] }" || return
  in_vm 'grep -qF "TAG==\"uaccess\", GROUP=\"users\"" /etc/udev/rules.d/* &&
    test -r /dev/loop0 &&
    ! test -r /dev/loop1 &&
    [[ $(systemctl show -P ActiveState dev-seen.service) == inactive ]] &&
    [[ $(systemctl show -P ExecMainStartTimestampMonotonic dev-seen.service) == 0 ]] &&
    sudo ip link add agosdev0 type dummy &&
    for _ in $(seq 1 50); do [[ $(systemctl show -P ExecMainStartTimestampMonotonic dev-seen.service) -gt 0 ]] && break; sleep 0.1; done &&
    [[ $(systemctl show -P ExecMainStartTimestampMonotonic dev-seen.service) -gt 0 ]] &&
    sudo test -s /var/lib/dev-seen/seen' || return
  in_vm 'sudo ip link del agosdev0; sudo modprobe -r dummy 2>/dev/null || true' || return
  undo_within 1 || return
  in_vm '! test -r /dev/loop0'
}

u2_device_part() {
  local wants svc
  wants='ACTION=="add", SUBSYSTEM=="net", KERNEL=="agosu2", TAG+="systemd", ENV{SYSTEMD_WANTS}+="u2-dev.service"'
  svc='Service { name: "u2-dev", run: "echo triggered >> hit", when: .OnDemand }'
  in_vm 'sudo ip link del agosu2 2>/dev/null || true' || return
  config_files "Part { services: [$svc], files: [File { path: \"/etc/udev/rules.d/99-agos-u2.rules\", text: $(blood_str "$wants"$'\n') }] }" || return
  in_vm '[[ $(systemctl show -P ActiveState u2-dev.service) == inactive && $(systemctl show -P ExecMainStartTimestampMonotonic u2-dev.service) == 0 ]] &&
    sudo ip link add agosu2 type dummy &&
    for _ in $(seq 1 50); do [[ $(systemctl show -P ExecMainStartTimestampMonotonic u2-dev.service) -gt 0 ]] && break; sleep 0.1; done &&
    [[ $(systemctl show -P ExecMainStartTimestampMonotonic u2-dev.service) -gt 0 ]] &&
    sudo test -s /var/lib/u2-dev/hit' || return
  in_vm 'sudo ip link del agosu2; sudo modprobe -r dummy 2>/dev/null || true'
}

u2_dbus_broken_xml_goes_back() {
  local good bad before
  good='<busconfig><policy context="default"><allow send_destination="org.agos.Test"/></policy></busconfig>'
  bad='<busconfig><policy context="default"><unclosed></busconfig>'
  config_files "Part { files: [File { path: \"/etc/dbus-1/system.d/org.agos.Test.conf\", text: $(blood_str "$good"$'\n') }] }" || return
  before=$(system) || return
  [[ -n $before ]] || return
  ! config_files "Part { files: [File { path: \"/etc/dbus-1/system.d/org.agos.Test.conf\", text: $(blood_str "$bad"$'\n') }] }" >"$state/refused" 2>&1 || return
  [[ $(system) == "$before" ]] && in_vm 'grep -qF "org.agos.Test" /etc/dbus-1/system.d/org.agos.Test.conf && ! grep -qF "unclosed" /etc/dbus-1/system.d/org.agos.Test.conf' || return
  config_files "" || return
  in_vm '! test -e /etc/dbus-1/system.d/org.agos.Test.conf'
}

u2_sshd_part() {
  local base_sshd good_sshd allow_sshd before
  base_sshd=$(in_vm cat /etc/ssh/sshd_config) || return
  good_sshd=$(blood_str "${base_sshd}"$'\nPort 2223\n') || return
  allow_sshd=$(blood_str "${base_sshd}"$'\nAllowUsers no_such_user\n') || return
  config_files "Part { files: [File { path: \"/etc/ssh/sshd_config\", text: $good_sshd }] }" || return
  in_vm 'ss -Hlt "sport = :2223" | grep -q .' || return
  before=$(system) || return
  [[ -n $before ]] || return
  ! config_files "Part { files: [File { path: \"/etc/ssh/sshd_config\", text: $allow_sshd }] }" >"$state/refused" 2>&1 || return
  [[ $(system) == "$before" ]] && in_vm 'ss -Hlt "sport = :2223" | grep -q .'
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

hanging_rule_does_not_hold_lock() {
  local rule start elapsed
  rule='ACTION=="add|change", SUBSYSTEM=="net", KERNEL=="agoshang0", IMPORT{program}="/bin/sh -c '\''sleep 30'\''"'
  in_vm 'sudo ip link del agoshang0 2>/dev/null || true; sudo modprobe -r dummy 2>/dev/null || true' || return
  in_vm 'sudo ip link add agoshang0 type dummy' || return
  start=$SECONDS
  config_files "Part { files: [File { path: \"/etc/udev/rules.d/99-agos-hang.rules\", text: $(blood_str "$rule"$'\n') }] }" >"$state/hang.out" 2>&1 || true
  elapsed=$((SECONDS - start))
  in_vm 'sudo ip link del agoshang0 2>/dev/null || true; sudo modprobe -r dummy 2>/dev/null || true' || return
  ((elapsed >= 8 && elapsed < 25)) && in_vm 'sudo flock -n /run/agos-activate.lock true'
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

survives_restart() {
  local base_sshd good_sshd rule sys_rule wants svc all orig_swap target_swap
  config_files "" || return
  orig_swap=$(in_vm cat /proc/sys/vm/swappiness) || return
  target_swap=13
  [[ $orig_swap != "$target_swap" ]] || target_swap=14
  base_sshd=$(in_vm cat /etc/ssh/sshd_config) || return
  good_sshd=$(blood_str "${base_sshd}"$'\nPort 2222\n') || return
  rule='ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="loop0", TAG+="uaccess"'
  sys_rule='ACTION=="add", SUBSYSTEM=="net", KERNEL=="agostest0", ATTR{tx_queue_len}="1234"'
  wants='ACTION=="add", SUBSYSTEM=="net", KERNEL=="agosdev0", TAG+="systemd", ENV{SYSTEMD_WANTS}+="dev-seen.service"'
  svc='Service { name: "dev-seen", run: "echo seen >> seen", when: .OnDemand }'
  all="sysctl(\"vm.swappiness\", \"$target_swap\"), sys_value(\"/sys/block/vda/queue/read_ahead_kb\", \"256\"), module(\"dummy\", \"numdummies=2\"), module(\"br_netfilter\"), sysctl(\"net.bridge.bridge-nf-call-iptables\", \"0\"), folder(\"/srv/agos-dir-test\", \"agent\", \"0750\", \"2s\"), Part { services: [$svc], files: [File { path: \"/etc/agos-file-test/secret.conf\", text: \"top\n\", mode: \"0600\", owner: \"agent\", group: \"users\" }, File { path: \"/etc/ssh/sshd_config\", text: $good_sshd }, File { path: \"/etc/udev/rules.d/99-agos-loop.rules\", text: $(blood_str "$rule"$'\n') }, File { path: \"/etc/udev/rules.d/99-agos-sys.rules\", text: $(blood_str "$sys_rule"$'\n') }, File { path: \"/etc/udev/rules.d/99-agos-wants.rules\", text: $(blood_str "$wants"$'\n') }] }"
  config_files "$all" || return
  halt
  up "$(<"$state/vm")" || return
  in_vm "agos-check &&
    [[ \$(stat -c '%U %G %a' /etc/agos-file-test/secret.conf) == 'agent users 600' ]] &&
    ss -Hlt 'sport = :2222' | grep -q . &&
    test -e /etc/udev/rules.d/00-path.rules &&
    [[ \$(cat /proc/sys/vm/swappiness) == $target_swap ]] &&
    sudo grep -q 'vm/swappiness\\|vm\\.swappiness' /var/lib/agos/before &&
    [[ \$(cat /sys/block/vda/queue/read_ahead_kb) == 256 ]] &&
    test -d /sys/module/dummy && ip link show dummy0 >/dev/null && ip link show dummy1 >/dev/null &&
    test -d /sys/module/br_netfilter && [[ \$(cat /proc/sys/net/bridge/bridge-nf-call-iptables) == 0 ]] &&
    [[ \$(stat -c '%U %a' /srv/agos-dir-test) == 'agent 750' ]] &&
    test -r /dev/loop0 && ! test -r /dev/loop1 &&
    [[ \$(systemctl show -P ActiveState dev-seen.service) == inactive ]] &&
    sudo ip link add agostest0 type dummy &&
    sudo ip link add agosdev0 type dummy &&
    sudo udevadm settle --timeout=5 &&
    [[ \$(cat /sys/class/net/agostest0/tx_queue_len) == 1234 ]] &&
    for _ in \$(seq 1 50); do [[ \$(systemctl show -P ExecMainStartTimestampMonotonic dev-seen.service) -gt 0 ]] && break; sleep 0.1; done &&
    [[ \$(systemctl show -P ExecMainStartTimestampMonotonic dev-seen.service) -gt 0 ]]" || return
  # Undo after restart restores the saved sysctl value and clears its line from disk.
  undo_within 1 || return
  [[ $(in_vm cat /proc/sys/vm/swappiness) == "$orig_swap" ]] &&
    in_vm "! sudo grep -q 'vm/swappiness\\|vm\\.swappiness' /var/lib/agos/before 2>/dev/null"
}

tests() {
  expect U4 "a file of the agent has mode, owner, group, text updates, 0644 default and refusals" u4_mode_owner_text_and_defaults
  expect U4 "replacing sshd_config adds a port, lock-outs are refused pre-switch, and logrotate becomes a link" u4_replace_sshd_and_logrotate
  expect U4 "a rule with a mode and one by hand keep all base rules after undo, and reserved paths stay refused" u4_udev_hand_rule_and_refusals
  expect U7 "sysctl goes live in 2 s, undo restores from disk, cut recovery cleans before, bad keys are refused" u7_sysctl_before_cut_and_refusals
  expect U7 "a module with its own sysctl works in one change, and /sys works now and via udev later" u7_module_with_its_sysctl_and_sys_value
  expect - "a module loads with options, says after a restart while loaded, keeps preloaded ones, and blocks modprobe (U8)" u8_module_option_block_and_preloaded
  expect U10 "a folder has owner and mode, 2 s age deletes only old files, bad ages and paths are refused, undo keeps it" u10_folder_age_and_undo
  expect U18 "a udev rule gives the agent a device with uaccess and starts an OnDemand service via SYSTEMD_WANTS" u18_uaccess_and_on_demand_wants
  expect - "a device starts an OnDemand service only when it appears (U2, partial)" u2_device_part
  expect - "a D-Bus policy with broken XML goes back (U2, partial)" u2_dbus_broken_xml_goes_back
  expect - "sshd_config replacement adds a port and refuses AllowUsers before switching (U2, partial)" u2_sshd_part
  expect - "check warnings that exit 0 are still refused for each live folder" silent_warnings_are_refused
  expect - "a hanging udev rule does not hold the lock forever" hanging_rule_does_not_hold_lock
  expect - "agos apply --base forwards --base to the target base program" base_flag_forwards_to_new_program
  expect - "a tools-only change starts no process of any live step" tools_only_starts_no_step
  expect - "live files, settings, modules, folders and rules survive a restart and undo restores sysctl" survives_restart
}
