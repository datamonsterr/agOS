# shellcheck shell=bash disable=SC2034,SC2154
# Mounts: image, folder, LVM, RAID 1 (full and degraded), missing disk across boot, busy forward/undo.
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
  local p d dirs=()
  for d in "${built[0]}"/*; do
    [[ -d $d/bin ]] && dirs+=("$d/bin")
    [[ -d $d/sbin ]] && dirs+=("$d/sbin")
  done
  local IFS=:
  echo "${dirs[*]}:/run/current-system/sw/bin"
}

prepare_disks() {
  local path
  know "${built[@]}" || return
  path=$(tool_path)
  remote_bash <<EOF | grep -Fx disks-ready || return
export PATH="$path"
rm -rf "$work_dir"
mkdir -p "$work_dir/src"
echo "bind-\$((6 * 7))" >"$work_dir/src/token"

# 1. Image file (ext4)
truncate -s 32M "$work_dir/img.raw"
mkfs.ext4 -q -F "$work_dir/img.raw"
img_loop=\$(losetup --find --show "$work_dir/img.raw")
img_uuid=\$(blkid -s UUID -o value "\$img_loop")
mkdir -p "$work_dir/m"
mount "\$img_loop" "$work_dir/m"
echo "img-\$((6 * 7))" >"$work_dir/m/token"
umount "$work_dir/m"
echo "\$img_uuid" >"$work_dir/img.uuid"
echo "\$img_loop" >"$work_dir/img.loop"

# 2. LVM volume on a loop file
truncate -s 48M "$work_dir/lvm.raw"
lvm_loop=\$(losetup --find --show "$work_dir/lvm.raw")
pvcreate -q "\$lvm_loop"
vgcreate -q agostest "\$lvm_loop"
lvcreate -q -L 24M -n data agostest
mkfs.ext4 -q -F /dev/agostest/data
mount /dev/agostest/data "$work_dir/m"
echo "lvm-\$((6 * 7))" >"$work_dir/m/token"
umount "$work_dir/m"
echo "\$lvm_loop" >"$work_dir/lvm.loop"

# 3. RAID 1 of two files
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
echo "\$raid_uuid" >"$work_dir/raid.uuid"
echo "\$r1" >"$work_dir/raid1.loop"
echo "\$r2" >"$work_dir/raid2.loop"
rmdir "$work_dir/m"
echo disks-ready
EOF
}

mount_image_folder_lvm_and_raid() {
  local img_uuid raid_uuid
  img_uuid=$(in_vm "cat $work_dir/img.uuid") || return
  raid_uuid=$(in_vm "cat $work_dir/raid.uuid") || return
  config_mounts "
    raid(\"agostest\", \"$raid_uuid\"),
    Part { mounts: [
      Mount { to: \"/srv/img\", from: \"/dev/disk/by-uuid/$img_uuid\", kind: \"ext4\" },
      Mount { to: \"/srv/bind\", from: \"$work_dir/src\" },
      Mount { to: \"/srv/lvm\", from: \"/dev/agostest/data\", kind: \"ext4\" },
      Mount { to: \"/srv/raid\", from: \"/dev/md/agostest\", kind: \"ext4\" },
    ] }
  " || return
  remote_bash <<'EOF' | grep -Fx all-mounted || return
for pair in "/srv/img:img-42" "/srv/bind:bind-42" "/srv/lvm:lvm-42" "/srv/raid:raid-42"; do
  dir=${pair%%:*}
  want=${pair#*:}
  if ! mountpoint -q "$dir"; then echo "not mounted: $dir"; exit 1; fi
  got=$(cat "$dir/token")
  if [[ $got != "$want" ]]; then echo "$dir token=$got want=$want"; exit 1; fi
done
echo all-mounted
EOF
}

raid_degraded_with_one_file_missing() {
  local raid_uuid path
  raid_uuid=$(in_vm "cat $work_dir/raid.uuid") || return
  path=$(tool_path)
  config_mounts "" || return
  remote_bash <<EOF | grep -Fx degraded-detached || return
export PATH="$path"
if mountpoint -q /srv/raid; then umount /srv/raid; fi
if [[ -e /dev/md/agostest ]]; then mdadm --stop /dev/md/agostest; fi
if [[ -e /dev/md0 ]]; then mdadm --stop /dev/md0; fi
losetup -d "\$(cat "$work_dir/raid2.loop")"
echo degraded-detached
EOF
  config_mounts "
    raid(\"agostest\", \"$raid_uuid\"),
    Part { mounts: [Mount { to: \"/srv/raid\", from: \"/dev/md/agostest\", kind: \"ext4\" }] }
  " || return
  remote_bash <<'EOF' | grep -Fx degraded-ok || return
if ! mountpoint -q /srv/raid; then echo "degraded raid not mounted"; exit 1; fi
got=$(cat /srv/raid/token)
if [[ $got != raid-42 ]]; then echo "raid token=$got want=raid-42"; exit 1; fi
echo degraded-ok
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
  if config_mounts 'Part { mounts: [Mount { to: "/srv/x", from: "/var/tmp/agos-mounts-test/src", options: "x-systemd.automount" }] }' >"$state/refused" 2>&1; then
    echo "accepted x-systemd.automount"
    return 1
  fi
  grep -q 'x-systemd' "$state/refused" || { cat "$state/refused"; return 1; }
  [[ $(in_vm readlink /run/current-system) == "$before" ]] || { echo "system changed after refusal"; return 1; }
  remote_bash <<'EOF' || return
rm -rf /srv/nonempty
EOF
}

busy_mount_forward_and_undo() {
  local img_uuid
  img_uuid=$(in_vm "cat $work_dir/img.uuid") || return
  config_mounts "Part { mounts: [Mount { to: \"/srv/img\", from: \"/dev/disk/by-uuid/$img_uuid\", kind: \"ext4\" }] }" || return
  remote_bash <<'EOF' | grep -Fx busy-held || return
if ! mountpoint -q /srv/img; then echo "/srv/img is not mounted"; exit 1; fi
exec -a agos-holder sleep 300 </srv/img/token >/dev/null 2>&1 &
echo $! >/run/agos-holder.pid
sleep 0.2
if ! kill -0 "$(cat /run/agos-holder.pid)" 2>/dev/null; then echo "holder exited"; exit 1; fi
echo busy-held
EOF
  config_mounts "" >"$state/fwd" 2>&1 || { cat "$state/fwd"; return 1; }
  grep -q 'after a restart' "$state/fwd" || { echo "forward switch did not say 'after a restart'"; cat "$state/fwd"; return 1; }
  if ! grep -qE 'agos-holder|sleep' "$state/fwd"; then
    echo "forward switch did not name the program using the mount"
    cat "$state/fwd"
    return 1
  fi
  in_vm 'sudo agos undo' </dev/null >"$state/back" 2>&1 || { cat "$state/back"; return 1; }
  in_vm 'sudo kill "$(cat /run/agos-holder.pid)" 2>/dev/null || true; sudo rm -f /run/agos-holder.pid' </dev/null || return
  # Undo direction when removing a busy mount.
  config_mounts "" || return
  config_mounts "Part { mounts: [Mount { to: \"/srv/img\", from: \"/dev/disk/by-uuid/$img_uuid\", kind: \"ext4\" }] }" || return
  remote_bash <<'EOF' | grep -Fx busy-undo-held || return
if ! mountpoint -q /srv/img; then echo "/srv/img is not mounted"; exit 1; fi
exec -a agos-holder-undo sleep 300 </srv/img/token >/dev/null 2>&1 &
echo $! >/run/agos-holder.pid
sleep 0.2
if ! kill -0 "$(cat /run/agos-holder.pid)" 2>/dev/null; then echo "holder exited"; exit 1; fi
echo busy-undo-held
EOF
  in_vm 'sudo agos undo' </dev/null >"$state/undo" 2>&1 || { cat "$state/undo"; return 1; }
  grep -q 'after a restart' "$state/undo" || { echo "undo did not say 'after a restart'"; cat "$state/undo"; return 1; }
  if ! grep -qE 'agos-holder-undo|sleep' "$state/undo"; then
    echo "undo did not name the program using the mount"
    cat "$state/undo"
    return 1
  fi
  in_vm 'sudo kill "$(cat /run/agos-holder.pid)" 2>/dev/null || true; sudo rm -f /run/agos-holder.pid' </dev/null || return
}

missing_disk_boots_and_check_names_it() {
  config_mounts 'Part { mounts: [Mount { to: "/srv/missing", from: "/dev/disk/by-uuid/00000000-0000-0000-0000-00000000dead", kind: "ext4" }] }' || return
  halt
  up "$(<"$state/vm")" || return
  in_vm 'sudo agos-check' </dev/null >"$state/check" 2>&1 || { cat "$state/check"; return 1; }
  if grep -q '^FAIL .*no_failed_service' "$state/check"; then
    echo "agos-check counted missing mount as failed service"
    cat "$state/check"
    return 1
  fi
  grep -q 'srv-missing.mount' "$state/check" || {
    echo "agos-check did not name srv-missing.mount"
    cat "$state/check"
    return 1
  }
}

cleanup_disks() {
  local path
  path=$(tool_path)
  remote_bash <<EOF || true
export PATH="$path"
for d in /srv/img /srv/bind /srv/lvm /srv/raid; do
  if mountpoint -q "\$d"; then umount -l "\$d" 2>/dev/null || true; fi
done
if [[ -e /dev/md/agostest ]]; then mdadm --stop /dev/md/agostest 2>/dev/null || true; fi
if vgs agostest >/dev/null 2>&1; then vgremove -f -q agostest 2>/dev/null || true; fi
for f in "$work_dir"/*.loop; do
  [[ -e \$f ]] && losetup -d "\$(cat "\$f")" 2>/dev/null || true
done
rm -rf "$work_dir"
EOF
}

tests() {
  expect - "prepare ext4 image, folder, LVM and RAID 1 loop files" prepare_disks
  expect - "image, folder, LVM and RAID 1 mount with their own tokens" mount_image_folder_lvm_and_raid
  expect - "RAID 1 mounts with one backing file missing" raid_degraded_with_one_file_missing
  expect - "non-empty folder, system folder and x-systemd options are refused" refuses_bad_and_nonempty_mounts
  expect - "busy mount passes forward change and undo and names the program" busy_mount_forward_and_undo
  expect - "missing disk is kept, machine boots without it, and agos-check names it" missing_disk_boots_and_check_names_it
  cleanup_disks
  timed "mounts"
}
