# shellcheck shell=bash disable=SC2154
# File replacements, folders and a restart with all live settings.
# shellcheck source=dev/tests/files.bash
. dev/tests/files.bash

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

file_in_the_way() {
  local before
  before=$(system) || return
  in_vm 'sudo mkdir /etc/agos-blocked && echo mine | sudo tee /etc/agos-blocked/note' || return
  ! config_files 'Part { files: [File { path: "/etc/agos-blocked", text: "new" }], services: [Service { name: "not-started", run: "touch started; exec sleep infinity" }] }' >"$state/refused" 2>&1 || return
  grep -qE 'could not|may fail' "$state/refused" && [[ $(system) == "$before" ]] &&
    in_vm 'grep -x mine /etc/agos-blocked/note && ! sudo test -e /var/lib/not-started/started'
}

u10_folder_age_and_undo() {
  local before
  in_vm 'sudo rm -rf /srv/agos-dir-test /srv/agos-dir-keep && ! test -e /srv/agos-dir-test' || return
  config_files 'folder("/srv/agos-dir-test", "agent", "0750", "2s"), folder("/srv/agos-dir-keep", "agent", "0750")' || return
  in_vm '[[ $(stat -c "%U %a" /srv/agos-dir-test) == "agent 750" ]] &&
    [[ $(stat -c "%U %a" /srv/agos-dir-keep) == "agent 750" ]] &&
    touch /srv/agos-dir-test/old /srv/agos-dir-keep/old &&
    sleep 3' || return
  # A switch only creates; it must not delete old files.
  config_files 'folder("/srv/agos-dir-test", "agent", "0750", "2s"), folder("/srv/agos-dir-keep", "agent", "0750"), Part { files: [File { path: "/etc/agos-file-test/tick", text: "1\n" }] }' || return
  in_vm 'test -e /srv/agos-dir-test/old &&
    sudo flock -n /run/agos-activate.lock systemctl start systemd-tmpfiles-clean.service &&
    test -e /srv/agos-dir-test/old &&
    touch /srv/agos-dir-test/new &&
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

survives_restart() {
  local base_sshd good_sshd rule sys_rule wants svc all orig_swap target_swap
  config_files "" || return
  orig_swap=$(in_vm cat /proc/sys/vm/swappiness) || return
  target_swap=13
  [[ $orig_swap != "$target_swap" ]] || target_swap=14
  base_sshd=$(in_vm cat /etc/ssh/sshd_config) || return
  good_sshd=$(blood_str "${base_sshd}"$'\nPort 2222\n') || return
  rule=$(loop_rule)
  sys_rule='ACTION=="add", SUBSYSTEM=="net", KERNEL=="agostest0", ATTR{tx_queue_len}="1234"'
  wants='ACTION=="add", SUBSYSTEM=="net", KERNEL=="agosdev0", TAG+="systemd", ENV{SYSTEMD_WANTS}+="dev-seen.service"'
  svc='Service { name: "dev-seen", run: "echo seen >> seen; exec sleep infinity", when: .OnDemand }'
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
  expect U4 "a directory with a local file blocks a replacement before the new service starts" file_in_the_way
  expect U10 "a folder has owner and mode, 2 s age deletes only old files, bad ages and paths are refused, undo keeps it" u10_folder_age_and_undo
  expect - "sshd_config replacement adds a port and refuses AllowUsers before switching (U2, partial)" u2_sshd_part
  expect - "live files, settings, modules, folders and rules survive a restart and undo restores sysctl" survives_restart
}
