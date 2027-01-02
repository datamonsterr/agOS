# shellcheck shell=bash disable=SC2034,SC2154
# shellcheck source=dev/tests/backup.bash
. dev/tests/backup.bash

copy_during_restore() {
  local part
  make_ext4_mount /mnt/reading 32 /run/reading.img || return
  in_vm 'sudo dd if=/dev/urandom of=/srv/book bs=1M count=4 status=none' || return
  part=$(backup_part reading '["/srv/book"]' /mnt/reading daily "" "" "--keep-last 2")
  config_backup "$part" || return
  put_key backup-reading "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  run_backup_unit reading || { unit_journal reading; return 1; }
  in_vm 'sudo timeout 40 bash -se' <<'SH' | grep -Fx restore-and-copy-ok
set -euo pipefail
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
/etc/backup/reading restore latest --limit-download 512 --target "$out" &
reader=$!
until compgen -G '/mnt/reading/locks/*' >/dev/null; do kill -0 "$reader"; sleep 0.05; done
rc=0
systemctl start backup-reading.service || rc=$?
wait "$reader"
cmp /srv/book "$out/srv/book"
if ((rc != 0)); then
  journalctl -b -u backup-reading.service -o cat --no-pager >&2
  exit 1
fi
/etc/backup/reading snapshots --json | jq -e 'map(.tags) == [["reading"],["reading"]]'
echo restore-and-copy-ok
SH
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

# --- special characters in password and folder path

special_chars_in_password_and_folder() {
  local part special_pass folder tok
  special_pass="p a\$s'w\"ord-42"
  folder="/srv/bkp sp'ace"
  tok="special-ok-$((6 * 7))"
  in_vm "sudo rm -rf \"$folder\" && sudo install -d -m 0755 \"$folder\" && printf '%s' '$tok' | sudo tee \"$folder/it.txt\" >/dev/null" || return
  make_ext4_mount /mnt/agos-bkp-spec 32 /run/agos-bkp-spec.img || return
  part=$(backup_part spec "[$(blood_str "$folder")]" "/mnt/agos-bkp-spec")
  config_backup "$part" || return
  put_key backup-spec "RESTIC_PASSWORD=$special_pass"$'\n' || return
  run_backup_unit spec || { unit_journal spec; return 1; }
  check_restored_file spec "$folder/it.txt" "$tok" || return
  drop_ext4_mount /mnt/agos-bkp-spec /run/agos-bkp-spec.img || return
}

tests() {
  know "${built[@]}" || return
  expect - "a backup waits for a slow restore to release the repository" copy_during_restore
  expect - "a new disk gets a copy under the same name, then its disappearance is an error" new_target_with_same_name
  expect - "a password with special characters and a folder with space and quote work" special_chars_in_password_and_folder
}
