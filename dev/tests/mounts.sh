# shellcheck shell=bash disable=SC2034,SC2154
# Mounts: image, raw file, folder, LVM, RAID 1 (full, degraded, missing), dirty folder, RequiresMountsFor, busy forward/undo, failed mount.
builds=(test-mounts)

work_dir=/var/tmp/agos-mounts-test
try=$state/try

write_mounts() { # PARTS [PACKAGES]
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn mount_parts() -> Vec<Part> { [$1] }
EOF
  sed -i '0,/open_ports: .*/s//&, parts: mount_parts()/' "$try/config/machines.blood"
  if [[ -n ${2:-} ]]; then
    sed -i "0,/packages: .*/s//packages: $2/" "$try/config/machines.blood"
  fi
}

config_mounts() { write_mounts "$@" && apply "$try"; }

remote_bash() {
  in_vm 'f=$(mktemp /tmp/agos-mounts.XXXXXX) && cat >"$f" && sudo bash -euo pipefail "$f" </dev/null; r=$?; rm -f "$f"; exit "$r"'
}

tool_path() {
  local d dirs=()
  for d in "${built[0]}"/*; do
    [[ -d $d/bin ]] && dirs+=("$d/bin")
    [[ -d $d/sbin ]] && dirs+=("$d/sbin")
  done
  local IFS=:
  echo "${dirs[*]}:/run/current-system/sw/bin"
}

wait_mount_snippet() {
  cat <<'EOF'
wait_mount() {
  local dir=$1 secs=${2:-15} i unit
  for ((i = 0; i < secs * 5; i++)); do
    if mountpoint -q "$dir"; then return 0; fi
    sleep 0.2
  done
  unit=$(systemd-escape --path --suffix=mount "$dir")
  echo "not mounted after ${secs}s: $dir"
  systemctl status --no-pager "$unit" || true
  journalctl --no-pager -n 20 -u "$unit" || true
  return 1
}
EOF
}

prepare_disks() {
  local path
  know "${built[@]}" || return
  path=$(tool_path)
  remote_bash <<EOF
export PATH="$path"
rm -rf "$work_dir"
mkdir -p "$work_dir/src" "$work_dir/src2" "$work_dir/m"
echo "bind-\$((6 * 7))" >"$work_dir/src/token"
echo "bind2-\$((6 * 7))" >"$work_dir/src2/token"

# 1. Image file (ext4) with a loop device attached
truncate -s 32M "$work_dir/img.raw"
mkfs.ext4 -q -F "$work_dir/img.raw"
img_loop=\$(losetup --find --show "$work_dir/img.raw")
img_uuid=\$(blkid -s UUID -o value "\$img_loop")
mount "\$img_loop" "$work_dir/m"
echo "img-\$((6 * 7))" >"$work_dir/m/token"
umount "$work_dir/m"
echo "\$img_uuid" >"$work_dir/img.uuid"
echo "\$img_loop" >"$work_dir/img.loop"

# 2. Image file (ext4) without any attached loop device
truncate -s 32M "$work_dir/rawimg.raw"
mkfs.ext4 -q -F "$work_dir/rawimg.raw"
raw_loop=\$(losetup --find --show "$work_dir/rawimg.raw")
mount "\$raw_loop" "$work_dir/m"
echo "rawimg-\$((6 * 7))" >"$work_dir/m/token"
umount "$work_dir/m"
losetup -d "\$raw_loop"

# 3. LVM volume on a loop file: deactivate and re-attach so udev must activate it
truncate -s 48M "$work_dir/lvm.raw"
lvm_loop=\$(losetup --find --show "$work_dir/lvm.raw")
pvcreate -q "\$lvm_loop"
vgcreate -q agostest "\$lvm_loop"
lvcreate -q -L 24M -n data agostest
mkfs.ext4 -q -F /dev/agostest/data
mount /dev/agostest/data "$work_dir/m"
echo "lvm-\$((6 * 7))" >"$work_dir/m/token"
umount "$work_dir/m"
vgchange -an -q agostest
losetup -d "\$lvm_loop"
udevadm settle --timeout=5
lvm_loop=\$(losetup --find --show "$work_dir/lvm.raw")
udevadm settle --timeout=5
echo "\$lvm_loop" >"$work_dir/lvm.loop"

# 4. RAID 1 of two files
truncate -s 32M "$work_dir/raid1.raw"
truncate -s 32M "$work_dir/raid2.raw"
r1=\$(losetup --find --show "$work_dir/raid1.raw")
r2=\$(losetup --find --show "$work_dir/raid2.raw")
mdadm --create --quiet --metadata=1.2 --level=1 --raid-devices=2 --run --homehost=any --name=agostest /dev/md0 "\$r1" "\$r2"
mkfs.ext4 -q -F /dev/md0
mount /dev/md0 "$work_dir/m"
echo "raid-\$((6 * 7))" >"$work_dir/m/token"
umount "$work_dir/m"
raid_uuid=\$(mdadm --detail --export /dev/md0 | sed -n 's/^MD_UUID=//p')
mdadm --stop /dev/md0
udevadm settle --timeout=5
echo "\$raid_uuid" >"$work_dir/raid.uuid"
echo "\$r1" >"$work_dir/raid1.loop"
echo "\$r2" >"$work_dir/raid2.loop"
rmdir "$work_dir/m"
EOF
}

mount_image_folder_lvm_and_raid() {
  local img_uuid raid_uuid path old_id
  img_uuid=$(in_vm "cat $work_dir/img.uuid") || return
  raid_uuid=$(in_vm "cat $work_dir/raid.uuid") || return
  path=$(tool_path)
  config_mounts "
    raid(\"agostest\", \"$raid_uuid\"),
    Part {
      mounts: [
        Mount { to: \"/srv/img\", from: \"UUID=$img_uuid\", kind: \"ext4\" },
        Mount { to: \"/srv/bind\", from: \"$work_dir/src\" },
        Mount { to: \"/srv/lvm\", from: \"/dev/agostest/data\", kind: \"ext4\" },
        Mount { to: \"/srv/raid\", from: \"/dev/md/agostest\", kind: \"ext4\" },
      ],
      services: [
        Service { name: \"mount-user\", run: \"exec sleep infinity\", more: \"[Unit]\\nRequiresMountsFor=/srv/bind\\n\" },
      ],
    }
  " || return
  remote_bash <<EOF || return
export PATH="$path"
$(wait_mount_snippet)
for pair in "/srv/img:img-42" "/srv/bind:bind-42" "/srv/lvm:lvm-42" "/srv/raid:raid-42"; do
  dir=\${pair%%:*}
  want=\${pair#*:}
  wait_mount "\$dir" 15
  got=\$(cat "\$dir/token")
  if [[ \$got != "\$want" ]]; then echo "\$dir token=\$got want=\$want"; exit 1; fi
done
detail=\$(mdadm --detail /dev/md/agostest)
if ! grep -qE 'Active Devices[[:space:]]*:[[:space:]]*2$' <<<"\$detail"; then
  echo "expected 2 active devices in healthy RAID:"
  echo "\$detail"
  exit 1
fi
state=\$(systemctl show -P ActiveState mount-user.service)
if [[ \$state != active ]]; then echo "mount-user.service state=\$state want=active"; exit 1; fi
if grep -rFq -- '--incremental' /etc/udev/rules.d 2>/dev/null; then
  echo "found --incremental in /etc/udev/rules.d:"
  grep -rnF -- '--incremental' /etc/udev/rules.d || true
  exit 1
fi
EOF
  old_id=$(in_vm 'systemctl show -P InvocationID mount-user.service') || return
  [[ -n $old_id ]] || { echo "empty InvocationID for mount-user.service before change"; return 1; }

  # Changing a mount must bring back a service with RequiresMountsFor= on it.
  config_mounts "
    raid(\"agostest\", \"$raid_uuid\"),
    Part {
      mounts: [
        Mount { to: \"/srv/img\", from: \"UUID=$img_uuid\", kind: \"ext4\" },
        Mount { to: \"/srv/bind\", from: \"$work_dir/src2\" },
        Mount { to: \"/srv/lvm\", from: \"/dev/agostest/data\", kind: \"ext4\" },
        Mount { to: \"/srv/raid\", from: \"/dev/md/agostest\", kind: \"ext4\" },
      ],
      services: [
        Service { name: \"mount-user\", run: \"exec sleep infinity\", more: \"[Unit]\\nRequiresMountsFor=/srv/bind\\n\" },
      ],
    }
  " || return
  remote_bash <<EOF
$(wait_mount_snippet)
wait_mount /srv/bind 15
got=\$(cat /srv/bind/token)
if [[ \$got != bind2-42 ]]; then echo "/srv/bind token=\$got want=bind2-42"; exit 1; fi
for _ in \$(seq 1 50); do
  state=\$(systemctl show -P ActiveState mount-user.service)
  new_id=\$(systemctl show -P InvocationID mount-user.service)
  if [[ \$state == active && -n \$new_id && \$new_id != "$old_id" ]]; then exit 0; fi
  sleep 0.2
done
echo "mount-user.service was not restarted after /srv/bind changed: state=\$(systemctl show -P ActiveState mount-user.service) old=$old_id new=\$(systemctl show -P InvocationID mount-user.service)"
exit 1
EOF
}

mount_image_file_without_loop() {
  config_mounts "Part { mounts: [Mount { to: \"/srv/rawimg\", from: \"$work_dir/rawimg.raw\", kind: \"ext4\" }] }" || return
  remote_bash <<EOF
$(wait_mount_snippet)
wait_mount /srv/rawimg 15
got=\$(cat /srv/rawimg/token)
if [[ \$got != rawimg-42 ]]; then echo "/srv/rawimg token=\$got want=rawimg-42"; exit 1; fi
src=\$(findmnt -no SOURCE /srv/rawimg)
if [[ \$src != /dev/loop* ]]; then echo "/srv/rawimg source=\$src want /dev/loop*"; exit 1; fi
EOF
}

raid_degraded_with_one_file_missing() {
  local raid_uuid path
  raid_uuid=$(in_vm "cat $work_dir/raid.uuid") || return
  path=$(tool_path)
  config_mounts "" || return
  remote_bash <<EOF || return
export PATH="$path"
if mountpoint -q /srv/raid; then echo "/srv/raid is still mounted after removing it"; exit 1; fi
for dev in /dev/md/* /dev/md[0-9]*; do
  [[ -e \$dev ]] || continue
  u=\$(mdadm --detail --export "\$dev" 2>/dev/null | sed -n 's/^MD_UUID=//p' || true)
  if [[ \$u == "$raid_uuid" ]]; then mdadm --stop "\$dev"; fi
done
udevadm settle --timeout=5
losetup -d "\$(cat "$work_dir/raid2.loop")"
udevadm settle --timeout=5
if losetup -j "$work_dir/raid2.raw" | grep -q .; then
  echo "raid2.raw is still attached to a loop device:"
  losetup -j "$work_dir/raid2.raw"
  exit 1
fi
EOF
  config_mounts "
    raid(\"agostest\", \"$raid_uuid\"),
    Part { mounts: [Mount { to: \"/srv/raid\", from: \"/dev/md/agostest\", kind: \"ext4\" }] }
  " || return
  remote_bash <<EOF
export PATH="$path"
$(wait_mount_snippet)
wait_mount /srv/raid 15
check_degraded() {
  local detail
  detail=\$(mdadm --detail /dev/md/agostest)
  if ! grep -qi 'degraded' <<<"\$detail"; then
    echo "RAID is not degraded:"
    echo "\$detail"
    exit 1
  fi
  if ! grep -qE 'Active Devices[[:space:]]*:[[:space:]]*1$' <<<"\$detail"; then
    echo "expected 1 active device in degraded RAID:"
    echo "\$detail"
    exit 1
  fi
}
check_degraded
got=\$(cat /srv/raid/token)
if [[ \$got != raid-42 ]]; then echo "raid token=\$got want=raid-42"; exit 1; fi
check_degraded
EOF
}

raid_name_is_not_identity() {
  local a b first path before
  a=$(in_vm "cat $work_dir/raid.uuid") || return
  path=$(tool_path)
  first="raid(\"agostest\", \"$a\"), Part { mounts: [Mount { to: \"/srv/raid\", from: \"/dev/md/agostest\", kind: \"ext4\" }] }"
  # Simulate booting the same units with another array under that name.
  remote_bash <<EOF || return
export PATH="$path"
[[ \$(</srv/raid/token) == raid-42 ]]
systemctl stop srv-raid.mount raid-agostest.service
mdadm --detail --export /dev/md/agostest | grep -Fx MD_UUID=$a
mdadm --stop /dev/md/agostest
losetup -d "\$(cat "$work_dir/raid1.loop")"
udevadm settle --timeout=5
for i in 3 4; do
  truncate -s 32M "$work_dir/raid\$i.raw"
  losetup --find --show "$work_dir/raid\$i.raw" >"$work_dir/raid\$i.loop"
done
mdadm --create --quiet --metadata=1.2 --level=1 --raid-devices=2 --run --homehost=any --name=agostest /dev/md/agostest \
  "\$(cat "$work_dir/raid3.loop")" "\$(cat "$work_dir/raid4.loop")"
udevadm settle --timeout=5
mkfs.ext4 -q -F /dev/md/agostest
mkdir "$work_dir/m"
mount /dev/md/agostest "$work_dir/m"
echo other-42 >"$work_dir/m/token"
umount "$work_dir/m"
rmdir "$work_dir/m"
mdadm --detail --export /dev/md/agostest | sed -n 's/^MD_UUID=//p' >"$work_dir/other.uuid"
readlink -f /dev/md/agostest >"$work_dir/other.dev"
if systemctl start srv-raid.mount || mountpoint -q /srv/raid; then
  echo "mounted the other array"
  exit 1
fi
systemctl is-failed raid-agostest.service
EOF
  b=$(in_vm "cat $work_dir/other.uuid") || return
  [[ -n $b && $a != "$b" ]] || return 1
  config_mounts "" || return
  before=$(in_vm readlink /run/current-system) || return
  if in_vm 'sudo agos undo' </dev/null >"$state/raid-refused" 2>&1; then echo "undo accepted a different array"; return 1; fi
  grep -Fq /dev/md/agostest "$state/raid-refused" && [[ $(in_vm readlink /run/current-system) == "$before" ]] || return 1
  config_mounts "${first/$a/$b}" || return
  remote_bash <<EOF || return
$(wait_mount_snippet)
wait_mount /srv/raid 15
[[ \$(</srv/raid/token) == other-42 ]]
EOF
  before=$(in_vm readlink /run/current-system) || return
  if config_mounts "$first" >"$state/raid-refused" 2>&1; then echo "accepted a different live UUID"; return 1; fi
  grep -Fq /dev/md/agostest "$state/raid-refused" && [[ $(in_vm readlink /run/current-system) == "$before" ]] || return 1
  in_vm 'test "$(cat /srv/raid/token)" = other-42 && sudo agos undo' </dev/null || return
  remote_bash <<EOF
export PATH="$path"
! mountpoint -q /srv/raid || exit 1
mdadm --detail --export "\$(cat "$work_dir/other.dev")" | grep -Fx MD_UUID=$b
EOF
}

refuses_bad_and_nonempty_mounts() {
  local before
  before=$(in_vm readlink /run/current-system) || return
  remote_bash <<'EOF' || return
mkdir -p /srv/nonempty
echo keep >/srv/nonempty/blocker
EOF
  if config_mounts 'Part { mounts: [Mount { to: "/srv/nonempty", from: "/var/tmp/agos-mounts-test/src" }] }' >"$state/refused" 2>&1; then
    echo "accepted non-empty mount target"
    return 1
  fi
  grep -q '/srv/nonempty' "$state/refused" || { cat "$state/refused"; return 1; }
  if config_mounts 'Part { mounts: [Mount { to: "/etc", from: "/var/tmp/agos-mounts-test/src" }] }' >"$state/refused" 2>&1; then
    echo "accepted system folder /etc"
    return 1
  fi
  grep -q '/etc' "$state/refused" || { cat "$state/refused"; return 1; }
  if config_mounts 'Part { mounts: [Mount { to: "/etc/ssh", from: "/var/tmp/agos-mounts-test/src" }] }' >"$state/refused" 2>&1; then
    echo "accepted subpath /etc/ssh"
    return 1
  fi
  grep -q '/etc/ssh' "$state/refused" || { cat "$state/refused"; return 1; }
  if config_mounts 'Part { mounts: [Mount { to: "/srv/x", from: "/var/tmp/agos-mounts-test/src", options: "x-systemd.automount" }] }' >"$state/refused" 2>&1; then
    echo "accepted x-systemd.automount"
    return 1
  fi
  grep -q 'x-systemd' "$state/refused" || { cat "$state/refused"; return 1; }
  if config_mounts 'Part {
    mounts: [Mount { to: "/srv/missing-req", from: "UUID=00000000-0000-0000-0000-00000000cafe", kind: "ext4" }],
    services: [Service { name: "needs-missing", run: "exec sleep infinity", more: "[Unit]\nRequiresMountsFor=/srv/missing-req\n" }],
  }' >"$state/refused" 2>&1; then
    echo "accepted service with RequiresMountsFor on a missing mount"
    return 1
  fi
  grep -qE 'srv-missing\\x2dreq\.mount|/srv/missing-req' "$state/refused" || { cat "$state/refused"; return 1; }
  [[ $(in_vm readlink /run/current-system) == "$before" ]] || { echo "system changed after refusal"; return 1; }
  remote_bash <<'EOF' || return
rm -rf /srv/nonempty
EOF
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
  if config_mounts "" >"$state/foreign" 2>&1; then echo "removed a foreign mount"; return 1; fi
  grep -Fq /srv/foreign "$state/foreign" || return
  if in_vm 'sudo agos undo' </dev/null >"$state/foreign" 2>&1; then echo "undid a foreign mount"; return 1; fi
  grep -Fq /srv/foreign "$state/foreign" && [[ $(in_vm readlink /run/current-system) == "$before" ]] || return 1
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
  in_vm 'sudo systemctl start srv-local.mount; ! mountpoint -q /srv/local && test "$(cat /srv/local/.local)" = keep' || return
  in_vm 'sudo agos-check' >"$state/local-check" || return
  grep -Fq /srv/local "$state/local-check" || { cat "$state/local-check"; return 1; }
  config_mounts "" || return
  in_vm 'test "$(cat /srv/local/.local)" = keep'
}

busy_mount_forward_and_undo() {
  local img_uuid pid
  img_uuid=$(in_vm "cat $work_dir/img.uuid") || return
  config_mounts "Part { mounts: [Mount { to: \"/srv/img\", from: \"UUID=$img_uuid\", kind: \"ext4\" }] }" || return
  remote_bash <<EOF || return
$(wait_mount_snippet)
wait_mount /srv/img 15
sleep 300 </srv/img/token >/dev/null 2>&1 &
pid=\$!
echo "\$pid" >/run/agos-holder.pid
sleep 0.2
if ! kill -0 "\$pid" 2>/dev/null; then echo "holder exited"; exit 1; fi
EOF
  pid=$(in_vm cat /run/agos-holder.pid) || return
  config_mounts "" >"$state/fwd" 2>&1 || { cat "$state/fwd"; return 1; }
  grep -F '/srv/img' "$state/fwd" | grep -qF 'after a restart' || { echo "forward switch did not name /srv/img with 'after a restart'"; cat "$state/fwd"; return 1; }
  if ! grep -qE "(^|[^0-9])${pid}([^0-9]|$)" "$state/fwd"; then
    echo "forward switch did not name holder PID $pid"
    cat "$state/fwd"
    return 1
  fi
  remote_bash <<'EOF' || return
if ! mountpoint -q /srv/img; then echo "busy /srv/img was unmounted during forward switch"; exit 1; fi
EOF
  in_vm 'sudo agos undo' </dev/null >"$state/back" 2>&1 || { cat "$state/back"; return 1; }
  remote_bash <<'EOF' || return
pid=$(cat /run/agos-holder.pid)
kill "$pid" 2>/dev/null || true
for _ in $(seq 1 20); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
rm -f /run/agos-holder.pid
EOF
  config_mounts "" || return
  remote_bash <<'EOF' || return
if mountpoint -q /srv/img; then echo "/srv/img is still mounted after non-busy removal"; exit 1; fi
EOF

  # Undo direction when removing a busy mount.
  config_mounts "Part { mounts: [Mount { to: \"/srv/img\", from: \"UUID=$img_uuid\", kind: \"ext4\" }] }" || return
  remote_bash <<EOF || return
$(wait_mount_snippet)
wait_mount /srv/img 15
sleep 300 </srv/img/token >/dev/null 2>&1 &
pid=\$!
echo "\$pid" >/run/agos-holder.pid
sleep 0.2
if ! kill -0 "\$pid" 2>/dev/null; then echo "holder exited"; exit 1; fi
EOF
  pid=$(in_vm cat /run/agos-holder.pid) || return
  in_vm 'sudo agos undo' </dev/null >"$state/undo" 2>&1 || { cat "$state/undo"; return 1; }
  grep -F '/srv/img' "$state/undo" | grep -qF 'after a restart' || { echo "undo did not name /srv/img with 'after a restart'"; cat "$state/undo"; return 1; }
  if ! grep -qE "(^|[^0-9])${pid}([^0-9]|$)" "$state/undo"; then
    echo "undo did not name holder PID $pid"
    cat "$state/undo"
    return 1
  fi
  remote_bash <<'EOF' || return
if ! mountpoint -q /srv/img; then echo "busy /srv/img was unmounted during undo"; exit 1; fi
pid=$(cat /run/agos-holder.pid)
kill "$pid" 2>/dev/null || true
for _ in $(seq 1 20); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
rm -f /run/agos-holder.pid
EOF
  config_mounts "" || return
  remote_bash <<'EOF' || return
if mountpoint -q /srv/img; then echo "/srv/img is still mounted after non-busy cleanup"; exit 1; fi
EOF
}

missing_and_failed_mounts_and_dirty_folder() {
  local img_uuid raid_unit
  img_uuid=$(in_vm "cat $work_dir/img.uuid") || return
  config_mounts "
    raid(\"missingraid\", \"00000000:00000000:00000000:0000dead\"),
    Part { mounts: [
      Mount { to: \"/srv/bind\", from: \"$work_dir/src\" },
      Mount { to: \"/srv/missing\", from: \"UUID=00000000-0000-0000-0000-00000000dead\", kind: \"ext4\" },
      Mount { to: \"/srv/badfs\", from: \"UUID=$img_uuid\", kind: \"xfs\" },
      Mount { to: \"/srv/missingraid\", from: \"/dev/md/missingraid\", kind: \"ext4\" },
    ] }
  " || return
  raid_unit=$(in_vm 'grep -E "missingraid.*\.service$" /run/current-system/agos/mounts | head -n 1') || return
  [[ -n $raid_unit ]] || { echo "missingraid service unit not listed in agos/mounts"; return 1; }
  remote_bash <<'EOF' || return
for _ in $(seq 1 50); do
  if [[ $(systemctl show -P ActiveState srv-badfs.mount) == failed ]]; then break; fi
  sleep 0.2
done
got=$(systemctl show -P ActiveState srv-badfs.mount)
if [[ $got != failed ]]; then
  echo "srv-badfs.mount ActiveState=$got want=failed (test requires a real mount failure)"
  exit 1
fi
tmo=$(systemctl show -P JobRunningTimeoutUSec 'dev-disk-by\x2duuid-00000000\x2d0000\x2d0000\x2d0000\x2d00000000dead.device')
if [[ $tmo != 5s && $tmo != 5000000 ]]; then
  echo "missing device JobRunningTimeoutUSec=$tmo want=5s"
  exit 1
fi
EOF
  in_vm 'sudo agos-check' </dev/null >"$state/check-live" 2>&1 || { cat "$state/check-live"; return 1; }
  if grep -q '^FAIL .*no_failed_service' "$state/check-live"; then
    echo "agos-check counted failed/missing mounts as failed service"
    cat "$state/check-live"
    return 1
  fi
  for unit in srv-badfs.mount srv-missing.mount srv-missingraid.mount "$raid_unit"; do
    grep -qF "$unit" "$state/check-live" || {
      echo "agos-check did not name $unit"
      cat "$state/check-live"
      return 1
    }
  done

  # A program wrote into an already-configured missing mount folder; the next change must pass and name it.
  remote_bash <<'EOF' || return
mkdir -p /srv/missing
echo written >/srv/missing/dirty
EOF
  config_mounts "
    raid(\"missingraid\", \"00000000:00000000:00000000:0000dead\"),
    Part {
      mounts: [
        Mount { to: \"/srv/bind\", from: \"$work_dir/src\" },
        Mount { to: \"/home/agent/agos/firstboot\", from: \"$work_dir/src\" },
        Mount { to: \"/srv/missing\", from: \"UUID=00000000-0000-0000-0000-00000000dead\", kind: \"ext4\" },
        Mount { to: \"/srv/missingraid\", from: \"/dev/md/missingraid\", kind: \"ext4\" },
      ],
      services: [Service { name: \"after-dirty\", run: \"exec sleep infinity\" }],
    }
  " >"$state/dirty" 2>&1 || { cat "$state/dirty"; return 1; }
  grep -qE '(^|[^[:alnum:]_/-])/srv/missing([^[:alnum:]_/-]|$).*files|files.*(^|[^[:alnum:]_/-])/srv/missing([^[:alnum:]_/-]|$)' "$state/dirty" || {
    echo "switch did not name /srv/missing with files inside it"
    cat "$state/dirty"
    return 1
  }

  # The installer populates the config tree after composing the units and before the first boot.
  remote_bash <<EOF || return
$(wait_mount_snippet)
wait_mount /home/agent/agos/firstboot
systemctl stop home-agent-agos-firstboot.mount
! mountpoint -q /home/agent/agos/firstboot || exit 1
echo keep >/home/agent/agos/firstboot/machines.blood
sync -f /home/agent/agos/firstboot
EOF
  # Reboot with a real mount (/srv/bind) plus missing disk and missing RAID, and compare boot time to SSH against a control boot.
  local s missing_ms control_ms delta_ms limit_ms
  s=${EPOCHREALTIME/./}
  halt
  up "$(<"$state/vm")" || return
  missing_ms=$(((${EPOCHREALTIME/./} - s) / 1000))
  remote_bash <<EOF || return
$(wait_mount_snippet)
wait_mount /srv/bind 15
got=\$(cat /srv/bind/token)
if [[ \$got != bind-42 ]]; then echo "/srv/bind after reboot token=\$got want=bind-42"; exit 1; fi
if mountpoint -q /srv/missing; then echo "/srv/missing unexpectedly mounted"; exit 1; fi
if mountpoint -q /srv/missingraid; then echo "/srv/missingraid unexpectedly mounted"; exit 1; fi
systemctl start home-agent-agos-firstboot.mount
if mountpoint -q /home/agent/agos/firstboot; then
  systemctl status home-agent-agos-firstboot.mount
  echo "the mount covered local config"
  exit 1
fi
[[ \$(</home/agent/agos/firstboot/machines.blood) == keep ]]
EOF
  in_vm 'sudo agos-check' </dev/null >"$state/check" 2>&1 || { cat "$state/check"; return 1; }
  if grep -q '^FAIL .*no_failed_service' "$state/check"; then
    echo "agos-check counted missing mount or RAID as failed service after reboot"
    cat "$state/check"
    return 1
  fi
  for unit in srv-missing.mount srv-missingraid.mount "$raid_unit" /home/agent/agos/firstboot; do
    grep -qF "$unit" "$state/check" || {
      echo "agos-check after reboot did not name $unit"
      cat "$state/check"
      return 1
    }
  done
  in_vm 'sudo rm -rf /home/agent/agos/firstboot' || return
  config_mounts "" || return
  s=${EPOCHREALTIME/./}
  halt
  up "$(<"$state/vm")" || return
  control_ms=$(((${EPOCHREALTIME/./} - s) / 1000))
  delta_ms=$((missing_ms - control_ms))
  limit_ms=$((150 * ${AGOS_TIME_PERCENT:-100}))
  echo "--    boot to SSH: missing=${missing_ms} ms, control=${control_ms} ms (delta=${delta_ms} ms, limit ${limit_ms} ms)"
  ((delta_ms <= limit_ms)) || { echo "missing local devices delayed boot to SSH by ${delta_ms} ms (limit ${limit_ms} ms)"; return 1; }
}

cleanup_disks() {
  local path
  path=$(tool_path)
  remote_bash <<EOF || true
export PATH="$path"
for d in /srv/img /srv/rawimg /srv/bind /srv/lvm /srv/raid /srv/badfs; do
  if mountpoint -q "\$d"; then umount -l "\$d" 2>/dev/null || true; fi
done
for dev in /dev/md/* /dev/md[0-9]*; do
  [[ -e \$dev ]] && mdadm --stop "\$dev" 2>/dev/null || true
done
if vgs agostest >/dev/null 2>&1; then vgremove -f -q agostest 2>/dev/null || true; fi
for f in "$work_dir"/*.loop; do
  [[ -e \$f ]] && losetup -d "\$(cat "\$f")" 2>/dev/null || true
done
rm -rf "$work_dir" /srv/missing/dirty
EOF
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

tests() {
  expect - "prepare ext4 image, raw file, folder, LVM and RAID 1 loop files" prepare_disks
  expect - "image, folder, LVM and RAID 1 mount and RequiresMountsFor service restarts on change" mount_image_folder_lvm_and_raid
  expect - "image file without a pre-attached loop device mounts" mount_image_file_without_loop
  expect - "RAID 1 mounts degraded with one backing file missing" raid_degraded_with_one_file_missing
  expect - "a second array under the same name is refused on start, apply and undo" raid_name_is_not_identity
  expect - "non-empty folder, /etc, /etc/ssh, x-systemd and RequiresMountsFor on missing mount are refused" refuses_bad_and_nonempty_mounts
  expect - "undo and a manual start leave local files visible and name their folder" undo_leaves_local_files_visible
  expect - "apply, removal and undo leave foreign mounts untouched" foreign_mount_stays
  expect - "pre-failed external mount and swap units do not roll back a service-only apply" prefailed_external_units_do_not_roll_back_apply
  expect - "busy mount passes forward change and undo and names the holder PID" busy_mount_forward_and_undo
  expect - "failed mount, missing disk, missing RAID, dirty folder and mount survive reboot" missing_and_failed_mounts_and_dirty_folder
  cleanup_disks
  ((failed != 0)) || expect U20 "mounts behave as specified" true
  timed "mounts"
}
