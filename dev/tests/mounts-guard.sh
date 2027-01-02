# shellcheck shell=bash disable=SC2034,SC2154
# shellcheck source=dev/tests/mounts.bash
. dev/tests/mounts.bash

writer_blocked() {
  remote_bash <<'SH'
systemctl is-active sshd.service
if systemctl start mount-writer.service || systemctl is-active --quiet mount-writer.service; then
  echo "writer ran without its mount"
  exit 1
fi
! mountpoint -q /srv/guard || exit 1
[[ $(</srv/guard/.local) == keep && ! -e /srv/guard/written ]]
SH
}

writer_needs_mount() {
  in_vm 'sudo mkdir /var/tmp/guard-source' || return
  config_mounts 'Part {
    mounts: [Mount { to: "/srv/guard", from: "/var/tmp/guard-source" }],
    services: [Service { name: "mount-writer", user: .Root, run: "echo ok >/srv/guard/written; exec sleep infinity", more: "[Unit]\nRequiresMountsFor=/srv/guard\n" }],
  }' || return
  remote_bash <<'SH' || return
[[ $(</var/tmp/guard-source/written) == ok ]]
systemctl stop srv-guard.mount
! mountpoint -q /srv/guard || exit 1
echo keep >/srv/guard/.local
sync -f /srv/guard
SH
  halt
  up "$(<"$state/vm")" || return
  writer_blocked || return
  config_mounts "" || return
  in_vm 'sudo agos undo' </dev/null || return
  writer_blocked
}

tests() {
  expect - "a writer cannot run over local files at boot or on undo" writer_needs_mount
}
