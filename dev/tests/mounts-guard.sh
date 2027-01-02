# shellcheck shell=bash disable=SC2034,SC2154
# shellcheck source=dev/tests/mounts.bash
. dev/tests/mounts.bash
work_dir=/var/tmp/agos-bind-test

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

foreign_mount_stays() {
  local before part="Part { mounts: [Mount { to: \"/srv/foreign\", from: \"$work_dir/src\" }] }"
  before=$(in_vm readlink /run/current-system) || return
  in_vm "sudo mkdir /srv/foreign && sudo mount --bind $work_dir/src2 /srv/foreign" || return
  if config_mounts "$part" >"$state/foreign" 2>&1; then
    echo "accepted an occupied mount target"
    return 1
  fi
  grep -Fq /srv/foreign "$state/foreign" && [[ $(in_vm readlink /run/current-system) == "$before" ]] || return 1
  in_vm 'test "$(cat /srv/foreign/token)" = bind2-42 && sudo umount /srv/foreign' || return
  config_mounts "$part" || return
  before=$(in_vm readlink /run/current-system) || return
  remote_bash <<EOF || return
$(wait_mount_snippet)
wait_mount /srv/foreign
[[ \$(</srv/foreign/token) == bind-42 ]]
systemctl stop srv-foreign.mount
mount --bind "$work_dir/src2" /srv/foreign
EOF
  refuses_replacement /srv/foreign "$before" || return
  in_vm 'test "$(cat /srv/foreign/token)" = bind2-42 && sudo umount /srv/foreign' || return
  config_mounts ""
}

undo_leaves_local_files_visible() {
  config_mounts "Part { mounts: [Mount { to: \"/srv/local\", from: \"$work_dir/src\" }] }" || return
  remote_bash <<EOF || return
$(wait_mount_snippet)
wait_mount /srv/local
[[ \$(</srv/local/token) == bind-42 ]]
EOF
  config_mounts "" || return
  remote_bash <<'EOF' || return
! mountpoint -q /srv/local || exit 1
echo keep >/srv/local/.local
EOF
  in_vm 'sudo agos undo' </dev/null >"$state/local-undo" 2>&1 || { cat "$state/local-undo"; return 1; }
  grep -Fq /srv/local "$state/local-undo" || { cat "$state/local-undo"; return 1; }
  in_vm '! sudo systemctl start srv-local.mount && ! mountpoint -q /srv/local && test "$(cat /srv/local/.local)" = keep' || return
  in_vm 'sudo agos-check' >"$state/local-check" || return
  grep -Fq /srv/local "$state/local-check" || { cat "$state/local-check"; return 1; }
  config_mounts "" || return
  in_vm 'test "$(cat /srv/local/.local)" = keep'
}

prefailed_external_units_do_not_roll_back_apply() {
  config_mounts "" || return
  remote_bash <<'EOF' || return
mkdir -p /run/systemd/system /var/tmp/agos-ext-empty
cat >'/run/systemd/system/var-tmp-agos\x2dext\x2dempty.mount' <<'UNIT'
[Mount]
What=/var/tmp/agos-ext-not-a-fs
Where=/var/tmp/agos-ext-empty
Type=ext4
UNIT
cat >'/run/systemd/system/var-tmp-agos\x2dext\x2dswap.swap' <<'UNIT'
[Swap]
What=/var/tmp/agos-ext-swap
UNIT
: >/var/tmp/agos-ext-not-a-fs
: >/var/tmp/agos-ext-swap
systemctl daemon-reload
systemctl start 'var-tmp-agos\x2dext\x2dempty.mount' 2>/dev/null || true
systemctl start 'var-tmp-agos\x2dext\x2dswap.swap' 2>/dev/null || true
[[ $(systemctl show -P ActiveState 'var-tmp-agos\x2dext\x2dempty.mount') == failed ]]
[[ $(systemctl show -P ActiveState 'var-tmp-agos\x2dext\x2dswap.swap') == failed ]]
EOF
  local status=0
  config_mounts 'Part { services: [Service { name: "plain-svc", run: "exec sleep infinity" }] }' || status=$?
  remote_bash <<'EOF' || true
rm -f '/run/systemd/system/var-tmp-agos\x2dext\x2dempty.mount' '/run/systemd/system/var-tmp-agos\x2dext\x2dswap.swap' \
  /var/tmp/agos-ext-not-a-fs /var/tmp/agos-ext-swap
rmdir /var/tmp/agos-ext-empty 2>/dev/null || true
systemctl daemon-reload
systemctl reset-failed 'var-tmp-agos\x2dext\x2dempty.mount' 'var-tmp-agos\x2dext\x2dswap.swap' 2>/dev/null || true
EOF
  ((status == 0)) || return "$status"
  in_vm 'systemctl is-active plain-svc.service' </dev/null
}

refuses_bind_alias() {
  remote_bash <<EOF || return
mkdir -p $work_dir/{src,src2}
echo bind-42 >$work_dir/src/token
echo bind2-42 >$work_dir/src2/token
ln -s $work_dir/src2 $work_dir/alias
EOF
  if config_mounts "Part { mounts: [Mount { to: \"/srv/alias\", from: \"$work_dir/alias\" }] }" >"$state/alias" 2>&1; then
    echo "accepted a bind from a symlink"
    return 1
  fi
  grep -Fq "$work_dir/alias" "$state/alias" &&
    in_vm 'test ! -e /srv/alias/token'
}

tests() {
  expect - "a bind source cannot be a symlink" refuses_bind_alias
  expect - "undo and a manual start leave local files visible and name their folder" undo_leaves_local_files_visible
  expect - "apply, removal and undo leave foreign mounts untouched" foreign_mount_stays
  expect - "pre-failed external mount and swap units do not roll back a service-only apply" prefailed_external_units_do_not_roll_back_apply
  expect - "a writer cannot run over local files at boot or on undo" writer_needs_mount
}
