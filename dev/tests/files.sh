# shellcheck shell=bash disable=SC2154
# Files in /etc with owner and mode, kernel settings, modules, folders, udev rules and D-Bus.
# U8 stays "-" because CI-built modules and firmware are not in this slice.
# The three missing parts of U2 (device, D-Bus, sshd_config) stay "-" here because units.sh holds
# the other parts of U2; combine both before reporting U2.
try=$state/try

config_files() { # PARTS [PACKAGES]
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
  apply "$try"
}

stage_config() { # PARTS PACKAGES
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn my_parts() -> Vec<Part> { [$1] }
EOF
  sed -i "0,/open_ports: .*/s//&, parts: my_parts()/; 0,/packages: .*/s//packages: $2/" "$try/config/machines.blood"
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
    strace -f -e trace=execve -o \"\$log\" agos-activate \"$1\" >/dev/null
    awk '\''
      /execve\\(/ && /\"\\/run\\/current-system\\.new\"/ && /\"\\/run\\/current-system\"/ { mv = 1; next }
      mv && /execve\\(/ && /agos-check/ { check = 1; exit }
      mv && /execve\\(/ { count++ }
      END { if (!mv || !check) exit 2; print count + 0 }
    '\'' \"\$log\"'"
}

system() { in_vm readlink /run/current-system; }

blood_str() { # VALUE -> escaped Blood string literal content
  python3 -c 'import json, sys; print(json.dumps(sys.argv[1]))' "$1"
}

u4_mode_owner_and_change() {
  local part_600 part_640
  part_600='Part { files: [File { path: "/etc/agos-file-test/secret.conf", text: "top\n", mode: "0600", owner: "agent", group: "users" }, File { path: "/etc/agos-file-test/plain.conf", text: "open\n" }] }'
  part_640='Part { files: [File { path: "/etc/agos-file-test/secret.conf", text: "top\n", mode: "0640", owner: "agent", group: "users" }, File { path: "/etc/agos-file-test/plain.conf", text: "open\n" }] }'
  config_files "$part_600" || return
  in_vm '[[ $(stat -c "%U %G %a" /etc/agos-file-test/secret.conf) == "agent users 600" ]] &&
    [[ ! -L /etc/agos-file-test/secret.conf ]] &&
    [[ $(cat /etc/agos-file-test/secret.conf) == "top" ]] &&
    [[ -L /etc/agos-file-test/plain.conf ]] &&
    [[ $(readlink /etc/agos-file-test/plain.conf) == /etc/static/* ]]' || return
  config_files "$part_640" || return
  in_vm '[[ $(stat -c "%U %G %a" /etc/agos-file-test/secret.conf) == "agent users 640" ]]' || return
  undo_within 1 || return
  in_vm '[[ $(stat -c "%U %G %a" /etc/agos-file-test/secret.conf) == "agent users 600" ]]' || return
  config_files "" || return
  in_vm '! test -e /etc/agos-file-test/secret.conf && ! test -e /etc/agos-file-test/plain.conf'
}

u4_replace_sshd_and_rollback() {
  local base_sshd good_sshd bad_sshd before
  base_sshd=$(in_vm cat /etc/ssh/sshd_config) || return
  good_sshd=$(blood_str "${base_sshd}"$'\nPort 2222\n') || return
  bad_sshd=$(blood_str "${base_sshd}"$'\nInvalidAgosOption yes\n') || return
  in_vm '! ss -Hlt "sport = :2222" | grep -q .' || return
  config_files "Part { files: [File { path: \"/etc/ssh/sshd_config\", text: $good_sshd }] }" || return
  in_vm 'ss -Hlt "sport = :2222" | grep -q .' || return
  before=$(system) || return
  ! config_files "Part { files: [File { path: \"/etc/ssh/sshd_config\", text: $bad_sshd }] }" >"$state/refused" 2>&1 || return
  [[ $(system) == "$before" ]] && in_vm 'ss -Hlt "sport = :2222" | grep -q . && ssh -o BatchMode=yes -o ConnectTimeout=3 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -p 22 agent@localhost true 2>&1 | grep -q "Permission denied (publickey)"' || return
  undo_within 1 || return
  in_vm '! ss -Hlt "sport = :2222" | grep -q .'
}

u4_udev_next_to_base_and_refusals() {
  local before marker
  before=$(system) || return
  config_files 'Part { files: [File { path: "/etc/udev/rules.d/99-agos-note.rules", text: "# agos note\n" }] }' || return
  in_vm 'test -e /etc/udev/rules.d/99-agos-note.rules &&
    test -e /etc/udev/rules.d/00-path.rules &&
    test -e /etc/udev/rules.d/73-seat-late.rules' || return
  ! config_files 'Part { files: [File { path: "/etc/sudoers.d/99-agos", text: "agent ALL=(ALL) NOPASSWD: ALL\n" }] }' >"$state/refused" 2>&1 || return
  grep -q 'sudoers' "$state/refused" && [[ $(system) == "$before" ]] || return
  marker="PRIVATE ""KEY-----"
  ! config_files "Part { files: [File { path: \"/etc/agos-file-test/key\", text: \"${marker}\n\", mode: \"0600\" }] }" >"$state/refused" 2>&1 || return
  ! grep -qF "$marker" "$state/refused" && [[ $(system) == "$before" ]]
}

u7_sysctl_and_undo_and_refuse_wrong_key() {
  local orig target before start ms bad
  orig=$(in_vm cat /proc/sys/vm/swappiness) || return
  target=13
  [[ $orig != "$target" ]] || target=14
  start=${EPOCHREALTIME/./}
  config_files "sysctl(\"vm.swappiness\", \"$target\")" || return
  ms=$(((${EPOCHREALTIME/./} - start) / 1000))
  echo "--    sysctl apply: $ms ms"
  [[ $(in_vm cat /proc/sys/vm/swappiness) == "$target" ]] || return
  in_vm "sudo grep -q 'vm\\.swappiness' /var/lib/agos/values-before" || return
  ((ms <= 20 * ${AGOS_TIME_PERCENT:-100})) || return
  undo_within 1 || return
  [[ $(in_vm cat /proc/sys/vm/swappiness) == "$orig" ]] || return
  in_vm "! sudo grep -q 'vm\\.swappiness' /var/lib/agos/values-before 2>/dev/null" || return
  before=$(system) || return
  for bad in agos.no.such.key net.ipv4.route.flush vm.drop_caches; do
    ! config_files "sysctl(\"$bad\", \"1\")" >"$state/refused" 2>&1 || return
    grep -qF "$bad" "$state/refused" && [[ $(system) == "$before" && $(in_vm cat /proc/sys/vm/swappiness) == "$orig" ]] || return
  done
}

u7_sys_value_now_and_later() {
  local orig target
  orig=$(in_vm cat /sys/block/vda/queue/read_ahead_kb) || return
  target=256
  [[ $orig != "$target" ]] || target=512
  in_vm 'sudo ip link del agostest0 2>/dev/null || true; sudo ip link del agosother0 2>/dev/null || true' || return
  config_files "sys_value(\"/sys/block/vda/queue/read_ahead_kb\", \"$target\"), sys_value(\"/sys/class/net/agostest0/tx_queue_len\", \"1234\")" || return
  [[ $(in_vm cat /sys/block/vda/queue/read_ahead_kb) == "$target" ]] || return
  in_vm 'sudo ip link add agostest0 type dummy && sudo ip link add agosother0 type dummy && sudo udevadm settle --timeout=5 &&
    [[ $(cat /sys/class/net/agostest0/tx_queue_len) == 1234 ]] &&
    [[ $(cat /sys/class/net/agosother0/tx_queue_len) != 1234 ]]' || return
  in_vm 'sudo ip link del agostest0; sudo ip link del agosother0'
}

u8_module_option_block_and_refuse() {
  local before
  in_vm '! test -d /sys/module/dummy && sudo modprobe dummy numdummies=0 && sudo modprobe -r dummy' || return
  config_files 'module("dummy", "numdummies=2")' || return
  in_vm 'test -d /sys/module/dummy && ip link show dummy0 >/dev/null && ip link show dummy1 >/dev/null' || return
  undo_within 1 || return
  in_vm '! test -d /sys/module/dummy' || return
  config_files 'no_module("dummy")' || return
  in_vm '! sudo modprobe dummy 2>/dev/null && ! test -d /sys/module/dummy' || return
  before=$(system) || return
  ! config_files 'module("agos_no_such_module_xyz")' >"$state/refused" 2>&1 || return
  grep -q 'agos_no_such_module_xyz' "$state/refused" && [[ $(system) == "$before" ]]
}

u10_folder_clean_and_undo() {
  local before
  in_vm 'sudo rm -rf /srv/agos-dir-test /srv/agos-dir-keep && ! test -e /srv/agos-dir-test' || return
  config_files 'folder("/srv/agos-dir-test", "agent", "0750", "1d"), folder("/srv/agos-dir-keep", "agent", "0750")' || return
  in_vm '[[ $(stat -c "%U %a" /srv/agos-dir-test) == "agent 750" ]] &&
    [[ $(stat -c "%U %a" /srv/agos-dir-keep) == "agent 750" ]] &&
    touch -d "3 days ago" /srv/agos-dir-test/old /srv/agos-dir-keep/old &&
    touch /srv/agos-dir-test/new' || return
  # A switch only creates; it must not delete old files.
  config_files 'folder("/srv/agos-dir-test", "agent", "0750", "1d"), folder("/srv/agos-dir-keep", "agent", "0750"), Part { files: [File { path: "/etc/agos-file-test/tick", text: "1\n" }] }' || return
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

u18_uaccess_text_and_wants_and_package() {
  local rule wants svc
  in_vm 'test -e /dev/loop0 && test -e /dev/loop1 && ! test -r /dev/loop0 && ! test -r /dev/loop1' || return
  rule='ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="loop0", TAG+="uaccess"'
  wants='ACTION=="add", SUBSYSTEM=="net", KERNEL=="agosdev0", TAG+="systemd", ENV{SYSTEMD_WANTS}+="dev-seen.service"'
  svc='Service { name: "dev-seen", run: "echo seen >> seen", when: .At { calendar: "2099-01-01 00:00:00" } }'
  in_vm 'sudo ip link del agosdev0 2>/dev/null || true' || return
  config_files "Part { services: [$svc], files: [File { path: \"/etc/udev/rules.d/99-agos-loop.rules\", text: $(blood_str "$rule"$'\n') }, File { path: \"/etc/udev/rules.d/99-agos-wants.rules\", text: $(blood_str "$wants"$'\n') }] }" || return
  in_vm 'grep -qF "TAG==\"uaccess\", GROUP=\"users\"" /etc/udev/rules.d/* &&
    test -r /dev/loop0 &&
    ! test -r /dev/loop1 &&
    [[ $(systemctl show -P NInvocations dev-seen.service) == 0 ]] &&
    sudo ip link add agosdev0 type dummy &&
    for _ in $(seq 1 50); do [[ $(systemctl show -P NInvocations dev-seen.service) -ge 1 ]] && break; sleep 0.1; done &&
    [[ $(systemctl show -P NInvocations dev-seen.service) -ge 1 ]] &&
    sudo test -s /var/lib/dev-seen/seen' || return
  in_vm 'sudo ip link del agosdev0' || return
  undo_within 1 || return
  in_vm '! test -r /dev/loop0'
}

u2_device_part() {
  local wants svc
  wants='ACTION=="add", SUBSYSTEM=="net", KERNEL=="agosu2", TAG+="systemd", ENV{SYSTEMD_WANTS}+="u2-dev.service"'
  svc='Service { name: "u2-dev", run: "echo triggered >> hit", when: .At { calendar: "2099-01-01 00:00:00" } }'
  in_vm 'sudo ip link del agosu2 2>/dev/null || true' || return
  config_files "Part { services: [$svc], files: [File { path: \"/etc/udev/rules.d/99-agos-u2.rules\", text: $(blood_str "$wants"$'\n') }] }" || return
  in_vm '[[ $(systemctl show -P NInvocations u2-dev.service) == 0 ]] &&
    sudo ip link add agosu2 type dummy &&
    for _ in $(seq 1 50); do [[ $(systemctl show -P NInvocations u2-dev.service) -ge 1 ]] && break; sleep 0.1; done &&
    [[ $(systemctl show -P NInvocations u2-dev.service) -ge 1 ]] &&
    sudo test -s /var/lib/u2-dev/hit' || return
  in_vm 'sudo ip link del agosu2'
}

u2_dbus_part() {
  local policy service
  policy='<busconfig><policy context="default"><allow send_destination="org.agos.Test"/></policy></busconfig>'
  service=$'[D-BUS Service]\nName=org.agos.Test\nExec=/bin/sh -c "touch /run/agos-u2-dbus; sleep 1"\nUser=root\n'
  in_vm 'sudo rm -f /run/agos-u2-dbus && ! sudo busctl call org.agos.Test / org.freedesktop.DBus.Peer Ping 2>/dev/null && ! test -e /run/agos-u2-dbus' || return
  config_files "Part { files: [File { path: \"/etc/dbus-1/system.d/org.agos.Test.conf\", text: $(blood_str "$policy"$'\n') }, File { path: \"/etc/dbus-1/system-services/org.agos.Test.service\", text: $(blood_str "$service") }] }" || return
  in_vm 'sudo busctl call --timeout=3 org.agos.Test / org.freedesktop.DBus.Peer Ping >/dev/null 2>&1 || true
    for _ in $(seq 1 30); do test -e /run/agos-u2-dbus && break; sleep 0.1; done
    test -e /run/agos-u2-dbus' || return
  undo_within 1 || return
  in_vm 'sudo rm -f /run/agos-u2-dbus && ! sudo busctl call org.agos.Test / org.freedesktop.DBus.Peer Ping 2>/dev/null && ! test -e /run/agos-u2-dbus'
}

u2_sshd_part() {
  local base_sshd good_sshd bad_sshd before
  base_sshd=$(in_vm cat /etc/ssh/sshd_config) || return
  good_sshd=$(blood_str "${base_sshd}"$'\nPort 2223\n') || return
  bad_sshd=$(blood_str "${base_sshd}"$'\nAllowUsers no_such_user\n') || return
  config_files "Part { files: [File { path: \"/etc/ssh/sshd_config\", text: $good_sshd }] }" || return
  in_vm 'ss -Hlt "sport = :2223" | grep -q .' || return
  before=$(system) || return
  ! config_files "Part { files: [File { path: \"/etc/ssh/sshd_config\", text: $bad_sshd }] }" >"$state/refused" 2>&1 || return
  [[ $(system) == "$before" ]] && in_vm 'ss -Hlt "sport = :2223" | grep -q .'
}

tools_only_starts_no_step() {
  local base_part sys_part tools_new live_new tools_count live_count
  base_part='sysctl("vm.swappiness", "13"), folder("/srv/agos-dir-test", "agent", "0750", "1d")'
  sys_part='sysctl("vm.swappiness", "14"), folder("/srv/agos-dir-test", "agent", "0750", "1d")'
  config_files "$base_part" '["strace", "hello"]' >/dev/null || return
  tools_new=$(stage_config "$base_part" '["strace", "hello", "jq"]') || return
  tools_count=$(count_switch_execs "$tools_new") || return
  live_new=$(stage_config "$sys_part" '["strace", "hello", "jq"]') || return
  live_count=$(count_switch_execs "$live_new") || return
  echo "--    switch execve count: tools-only=$tools_count sysctl-change=$live_count"
  ((live_count > 0 && tools_count == 0))
}

survives_restart() {
  local base_sshd good_sshd rule wants svc policy service all orig_swap target_swap
  config_files "" || return
  orig_swap=$(in_vm cat /proc/sys/vm/swappiness) || return
  target_swap=13
  [[ $orig_swap != "$target_swap" ]] || target_swap=14
  base_sshd=$(in_vm cat /etc/ssh/sshd_config) || return
  good_sshd=$(blood_str "${base_sshd}"$'\nPort 2222\n') || return
  rule='ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="loop0", TAG+="uaccess"'
  wants='ACTION=="add", SUBSYSTEM=="net", KERNEL=="agosdev0", TAG+="systemd", ENV{SYSTEMD_WANTS}+="dev-seen.service"'
  svc='Service { name: "dev-seen", run: "echo seen >> seen", when: .At { calendar: "2099-01-01 00:00:00" } }'
  policy='<busconfig><policy context="default"><allow send_destination="org.agos.Test"/></policy></busconfig>'
  service=$'[D-BUS Service]\nName=org.agos.Test\nExec=/bin/sh -c "touch /run/agos-u2-dbus; sleep 1"\nUser=root\n'
  all="sysctl(\"vm.swappiness\", \"$target_swap\"), sys_value(\"/sys/block/vda/queue/read_ahead_kb\", \"256\"), sys_value(\"/sys/class/net/agostest0/tx_queue_len\", \"1234\"), module(\"dummy\", \"numdummies=2\"), folder(\"/srv/agos-dir-test\", \"agent\", \"0750\", \"1d\"), Part { services: [$svc], files: [File { path: \"/etc/agos-file-test/secret.conf\", text: \"top\n\", mode: \"0600\", owner: \"agent\", group: \"users\" }, File { path: \"/etc/ssh/sshd_config\", text: $good_sshd }, File { path: \"/etc/udev/rules.d/99-agos-loop.rules\", text: $(blood_str "$rule"$'\n') }, File { path: \"/etc/udev/rules.d/99-agos-wants.rules\", text: $(blood_str "$wants"$'\n') }, File { path: \"/etc/dbus-1/system.d/org.agos.Test.conf\", text: $(blood_str "$policy"$'\n') }, File { path: \"/etc/dbus-1/system-services/org.agos.Test.service\", text: $(blood_str "$service") }] }"
  config_files "$all" || return
  halt
  up "$(<"$state/vm")" || return
  in_vm "agos-check &&
    [[ \$(readlink /etc/static) == /run/current-system/etc ]] &&
    systemctl is-active systemd-sysctl systemd-modules-load &&
    [[ \$(stat -c '%U %G %a' /etc/agos-file-test/secret.conf) == 'agent users 600' ]] &&
    ss -Hlt 'sport = :2222' | grep -q . &&
    test -e /etc/udev/rules.d/00-path.rules &&
    [[ \$(cat /proc/sys/vm/swappiness) == $target_swap ]] &&
    sudo grep -q 'vm\\.swappiness' /var/lib/agos/values-before &&
    [[ \$(cat /sys/block/vda/queue/read_ahead_kb) == 256 ]] &&
    test -d /sys/module/dummy && ip link show dummy0 >/dev/null && ip link show dummy1 >/dev/null &&
    [[ \$(stat -c '%U %a' /srv/agos-dir-test) == 'agent 750' ]] &&
    test -r /dev/loop0 && ! test -r /dev/loop1 &&
    sudo ip link add agostest0 type dummy &&
    sudo ip link add agosdev0 type dummy &&
    sudo udevadm settle --timeout=5 &&
    [[ \$(cat /sys/class/net/agostest0/tx_queue_len) == 1234 ]] &&
    for _ in \$(seq 1 50); do [[ \$(systemctl show -P NInvocations dev-seen.service) -ge 1 ]] && break; sleep 0.1; done &&
    [[ \$(systemctl show -P NInvocations dev-seen.service) -ge 1 ]]" || return
  # Undo after restart restores the saved sysctl value and clears its line from disk.
  undo_within 1 || return
  [[ $(in_vm cat /proc/sys/vm/swappiness) == "$orig_swap" ]] &&
    in_vm "! sudo grep -q 'vm\\.swappiness' /var/lib/agos/values-before 2>/dev/null"
}

tests() {
  expect U4 "a file of the agent has mode, owner and group, and a change of only mode goes live" u4_mode_owner_and_change
  expect U4 "replacing sshd_config adds a port, and a broken one goes back" u4_replace_sshd_and_rollback
  expect U4 "a file sits next to those of the base in udev/rules.d, and sudoers and keys are refused" u4_udev_next_to_base_and_refusals
  expect U7 "sysctl goes live in 2 s, undo restores it in 1 s, and a wrong key is refused" u7_sysctl_and_undo_and_refuse_wrong_key
  expect U7 "a value in /sys applies now and when its device appears later" u7_sys_value_now_and_later
  expect - "a module loads with an option, a blocked one fails modprobe, and a wrong name is refused (U8)" u8_module_option_block_and_refuse
  expect U10 "a folder has owner and mode, the timer deletes old files, and undo keeps it" u10_folder_clean_and_undo
  expect U18 "a udev rule gives the agent a device with uaccess and starts a service via SYSTEMD_WANTS" u18_uaccess_text_and_wants_and_package
  expect - "a device starts a service when it appears (U2, partial)" u2_device_part
  expect - "D-Bus policy and activation files activate a service (U2, partial)" u2_dbus_part
  expect - "sshd_config replacement adds a port and rolls back when broken (U2, partial)" u2_sshd_part
  expect - "a tools-only change starts no process of any live step" tools_only_starts_no_step
  expect - "live files, settings, modules, folders and rules survive a restart with /etc/static" survives_restart
}
