# shellcheck shell=bash disable=SC2034,SC2154
# shellcheck source=dev/tests/backup.bash
. dev/tests/backup.bash

# --- unmounted local target disk fails and writes nothing on /

unmounted_target_writes_nothing_on_root() {
  local part
  in_vm "sudo install -d -m 0755 /srv/bkp-local && echo local | sudo tee /srv/bkp-local/data.txt >/dev/null" || return
  part=$(backup_part local '["/srv/bkp-local"]' "/mnt/agos-bkp-disk")
  config_backup "$part" || return
  put_key backup-local "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  check_unmounted_disk_refused local /mnt/agos-bkp-disk || return
}

new_target_with_same_name() {
  local disk part
  in_vm "echo first | sudo tee /srv/record >/dev/null" || return
  put_key backup-move "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  for disk in first second; do
    make_ext4_mount "/mnt/$disk" 32 "/run/$disk.img" || return
    part=$(backup_part move '["/srv/record"]' "/mnt/$disk")
    config_backup "$part" || return
    run_backup_unit move || { unit_journal move; return 1; }
    check_restored_file move /srv/record first || return
  done
  check_missing_repo_with_marker move /mnt/second || return
  drop_ext4_mount /mnt/first /run/first.img || return
  drop_ext4_mount /mnt/second /run/second.img || return
}

missing_target_folder() {
  local part
  make_ext4_mount /mnt/missing 32 /run/missing.img || return
  part=$(backup_part missing '["/etc/hostname"]' /mnt/missing/repo)
  config_backup "$part" || return
  put_key backup-missing "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  if run_backup_unit missing >/dev/null 2>&1; then echo "backup created a missing folder"; return 1; fi
  unit_journal missing | grep -F '/mnt/missing/repo does not exist' || { unit_journal missing; return 1; }
  drop_ext4_mount /mnt/missing /run/missing.img || return
}

# --- missing key waits, switch and undo never touch copies

switch_undo_and_missing_key() {
  local part before_snaps after_snaps
  in_vm "sudo install -d -m 0755 /srv/bkp-keep && echo keep | sudo tee /srv/bkp-keep/data.txt >/dev/null" || return
  make_ext4_mount /mnt/agos-bkp-keep 32 /run/agos-bkp-keep.img || return
  part=$(backup_part keep '["/srv/bkp-keep"]' "/mnt/agos-bkp-keep")
  config_backup "$part" || return
  put_key backup-keep "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  run_backup_unit keep || { unit_journal keep; return 1; }
  before_snaps=$(in_vm "sudo /etc/backup/keep snapshots --json | jq -r '.[].id' | sort") || return
  [[ -n $before_snaps ]] || { echo "no snapshot before switch"; return 1; }
  config_backup "" || return
  undo_within 1 || return
  after_snaps=$(in_vm "sudo /etc/backup/keep snapshots --json | jq -r '.[].id' | sort") || return
  [[ $before_snaps == "$after_snaps" ]] || { echo "switch/undo modified snapshots"; return 1; }
  drop_key backup-keep || return
  local out
  out=$(in_vm "sudo agos-check") || { echo "agos-check failed when backup key was missing"; return 1; }
  if ! grep -qF "backup-keep" <<<"$out"; then
    echo "agos-check did not mention waiting backup-keep:"
    echo "$out"
    return 1
  fi
  drop_ext4_mount /mnt/agos-bkp-keep /run/agos-bkp-keep.img || return
}

# --- restart without marker keeps old repository; separate gone repo fails without touching marker

restart_without_marker_keeps_repo() {
  local persist_part gone_part old_id
  in_vm "sudo install -d -m 0755 /srv/bkp-persist && echo keepold | sudo tee /srv/bkp-persist/data.txt >/dev/null" || return
  make_ext4_mount /mnt/agos-bkp-persist 32 /var/lib/agos-bkp-persist.img || return
  make_ext4_mount /mnt/agos-bkp-gone 32 /var/lib/agos-bkp-gone.img || return
  persist_part=$(backup_part keepold '["/srv/bkp-persist"]' "/mnt/agos-bkp-persist")
  gone_part=$(backup_part gone '["/srv/bkp-persist"]' "/mnt/agos-bkp-gone")
  config_backup "$persist_part, $gone_part" || return
  put_key backup-keepold "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  put_key backup-gone "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  run_backup_unit keepold || { unit_journal keepold; return 1; }
  run_backup_unit gone || { unit_journal gone; return 1; }
  old_id=$(in_vm "sudo /etc/backup/keepold snapshots --json | jq -r '.[0].id'") || return
  [[ -n $old_id && $old_id != null ]] || { echo "no snapshot id before restart"; return 1; }
  in_vm "sudo rm -f /var/lib/backup-keepold/made && sudo sync" || return

  halt
  up "$(<"$state/vm")" || return

  in_vm "sudo mkdir -p /mnt/agos-bkp-persist /mnt/agos-bkp-gone && sudo mount -o loop /var/lib/agos-bkp-persist.img /mnt/agos-bkp-persist && sudo mount -o loop /var/lib/agos-bkp-gone.img /mnt/agos-bkp-gone" || return
  in_vm "sudo test ! -e /var/lib/backup-keepold/made" || { echo "marker unexpectedly came back after restart"; return 1; }
  put_key backup-keepold "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  put_key backup-gone "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  run_backup_unit keepold || { unit_journal keepold; return 1; }
  check_no_marker_keeps_repo keepold "$old_id" || return
  in_vm "sudo test -e /var/lib/backup-keepold/made" || { echo "the recovered repository has no marker"; return 1; }
  # Separate backup whose marker was written by the feature itself: removing the repo must fail with "the repository is gone".
  check_missing_repo_with_marker gone /mnt/agos-bkp-gone || return
  drop_ext4_mount /mnt/agos-bkp-persist /var/lib/agos-bkp-persist.img || return
  drop_ext4_mount /mnt/agos-bkp-gone /var/lib/agos-bkp-gone.img || return
}

tests() {
  know "${built[@]}" || return
  expect - "the disk of to is not mounted: an error, and nothing is written on /" unmounted_target_writes_nothing_on_root
  expect - "a missing target folder on a mounted disk is reported by name" missing_target_folder
  expect - "a new disk gets a copy under the same name, then its disappearance is an error" new_target_with_same_name
  expect - "a switch and undo never touch copies, and a missing key waits" switch_undo_and_missing_key
  expect - "a restart without the marker keeps the old repository, and a gone repo with the marker fails" restart_without_marker_keeps_repo
}
