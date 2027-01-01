# shellcheck shell=bash disable=SC2154
# Boot the combined settings once, then undo the change.
# shellcheck source=dev/tests/files.bash
. dev/tests/files.bash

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
    ! sudo grep -F 'module:' /var/lib/agos/before &&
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
    in_vm 'test -d /sys/module/br_netfilter && ip link show agosdev0 && ip link show dummy1' &&
    in_vm "! sudo grep -q 'vm/swappiness\\|vm\\.swappiness' /var/lib/agos/before 2>/dev/null"
}

# After a start, nothing has switched yet. The cleaner of systemd runs 15 minutes later and asks for the lock of a
# switch. When that makes the file, G6 finds it and takes it for what a box left.
lock_is_there_from_the_start() {
  halt
  up "$(<"$state/vm")" || return
  in_vm 'look() { sudo stat -c "%a %U %G, inode %i" /run/agos-activate.lock 2>&1 || true; }
    before=$(look) && echo "after the start: $before" &&
    sudo systemctl start systemd-tmpfiles-clean.service &&
    after=$(look) && echo "after the cleaner: $after" &&
    [[ $before == "600 root root, "* && $after == "$before" ]]'
}

tests() {
  expect - "the lock of a switch is there from the start of the machine" lock_is_there_from_the_start
  expect - "live files, settings, modules, folders and rules survive a restart and undo restores sysctl" survives_restart
}
