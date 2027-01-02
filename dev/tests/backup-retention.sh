# shellcheck shell=bash disable=SC2034,SC2154
# shellcheck source=dev/tests/backup.bash
. dev/tests/backup.bash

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

# --- before fails: nothing is copied and no new snapshot appears

before_failure_copies_nothing() {
  local part before_cnt after_cnt
  in_vm "sudo install -d -m 0755 /srv/bkp-pre && echo ok | sudo tee /srv/bkp-pre/a.txt >/dev/null" || return
  make_ext4_mount /mnt/agos-bkp-pre 32 /run/agos-bkp-pre.img || return
  part=$(backup_part pre '["/srv/bkp-pre"]' "/mnt/agos-bkp-pre" "daily" "echo first")
  config_backup "$part" || return
  put_key backup-pre "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  run_backup_unit pre || { unit_journal pre; return 1; }
  before_cnt=$(in_vm "sudo /etc/backup/pre snapshots --json | jq 'length'") || return
  part=$(backup_part pre '["/srv/bkp-pre"]' "/mnt/agos-bkp-pre" "daily" "exit 42")
  config_backup "$part" || return
  if run_backup_unit pre >/dev/null 2>&1; then
    echo "backup-pre succeeded even though before failed"
    return 1
  fi
  part=$(backup_part pre '["/srv/bkp-pre"]' "/mnt/agos-bkp-pre" "daily" "false; echo too late")
  config_backup "$part" || return
  if run_backup_unit pre >/dev/null 2>&1; then
    echo "the last command in before hid an earlier failure"
    return 1
  fi
  after_cnt=$(in_vm "sudo /etc/backup/pre snapshots --json | jq 'length'") || return
  [[ -n $before_cnt && $before_cnt == "$after_cnt" ]] || {
    echo "snapshot count changed when before failed: $before_cnt -> $after_cnt"
    return 1
  }
  drop_ext4_mount /mnt/agos-bkp-pre /run/agos-bkp-pre.img || return
}

# --- two machines / tags in one repository stay untouched on forget --keep-last 1

two_hosts_and_tags_keep_copies() {
  local part other_host_id other_tag_id ids
  in_vm "sudo install -d -m 0755 /srv/bkp-share && echo share | sudo tee /srv/bkp-share/a.txt >/dev/null" || return
  make_ext4_mount /mnt/agos-bkp-share 32 /run/agos-bkp-share.img || return
  part=$(backup_part share '["/srv/bkp-share"]' "/mnt/agos-bkp-share" "daily" "" "" "--keep-last 1")
  config_backup "$part" || return
  put_key backup-share "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  run_backup_unit share || { unit_journal share; return 1; }
  other_host_id=$(in_vm "sudo /etc/backup/share backup --host other-machine --tag share --json /srv/bkp-share | jq -r 'select(.message_type==\"summary\").snapshot_id'") || return
  other_tag_id=$(in_vm "sudo /etc/backup/share backup --tag othertag --json /srv/bkp-share | jq -r 'select(.message_type==\"summary\").snapshot_id'") || return
  [[ -n $other_host_id && -n $other_tag_id ]] || { echo "could not create other host/tag snapshots"; return 1; }
  in_vm "echo second | sudo tee /srv/bkp-share/a.txt >/dev/null" || return
  run_backup_unit share || { unit_journal share; return 1; }
  ids=$(in_vm "sudo /etc/backup/share snapshots --json | jq -r '.[].id'") || return
  if ! grep -qxF -- "$other_host_id" <<<"$ids"; then echo "other host snapshot $other_host_id was deleted"; return 1; fi
  if ! grep -qxF -- "$other_tag_id" <<<"$ids"; then echo "other tag snapshot $other_tag_id was deleted"; return 1; fi
  [[ $(wc -l <<<"$ids") == 3 ]] || { echo "--keep-last 1 should leave one local copy and both other copies"; return 1; }
  drop_ext4_mount /mnt/agos-bkp-share /run/agos-bkp-share.img || return
}

# --- exit 3 (missing source path) counts as failed, and the copy stays

exit_three_counts_as_failed_and_keeps_copy() {
  local part first i partials
  in_vm "sudo install -d -m 0755 /srv/bkp-e3 /srv/bkp-e3-missing && echo first | sudo tee /srv/bkp-e3/ok.txt >/dev/null" || return
  make_ext4_mount /mnt/agos-bkp-e3 32 /run/agos-bkp-e3.img || return
  part=$(backup_part e3 '["/srv/bkp-e3", "/srv/bkp-e3-missing"]' "/mnt/agos-bkp-e3" daily "" "" "--keep-last 2")
  config_backup "$part" || return
  put_key backup-e3 "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  run_backup_unit e3 || { unit_journal e3; return 1; }
  first=$(in_vm "sudo /etc/backup/e3 snapshots --json | jq -er '.[0].id'") || return
  in_vm "sudo rmdir /srv/bkp-e3-missing && echo present | sudo tee /srv/bkp-e3/ok.txt >/dev/null" || return
  if run_backup_unit e3 >/dev/null 2>&1; then
    echo "backup-e3 succeeded despite missing source path (expected exit 3 failure)"
    return 1
  fi
  in_vm "systemctl show -P ExecMainStatus backup-e3.service | grep -qx 3" || { unit_journal e3; return 1; }
  check_repo_snapshots_count e3 2 || return
  check_restored_file e3 /srv/bkp-e3/ok.txt "present" || return
  check_failed_and_agos_check e3 || return
  for i in 2 3 4; do
    if run_backup_unit e3 >/dev/null 2>&1; then echo "incomplete copy $i succeeded"; return 1; fi
    in_vm "systemctl show -P ExecMainStatus backup-e3.service | grep -qx 3" || { unit_journal e3; return 1; }
  done
  partials=$(in_vm 'sudo /etc/backup/e3 snapshots --json') || return
  # A partial copy must not take one of the two places reserved for finished copies.
  in_vm "sudo mkdir /srv/bkp-e3-missing && echo last | sudo tee /srv/bkp-e3/ok.txt >/dev/null" || return
  run_backup_unit e3 || { unit_journal e3; return 1; }
  check_restored_file e3 /srv/bkp-e3/ok.txt "last" || return
  in_vm "sudo /etc/backup/e3 snapshots --json | jq -r '.[].id' | grep -Fxq '$first'" || {
    echo "the incomplete copy displaced a good one under --keep-last 2"
    return 1
  }
  jq -e 'length == 3 and (map(select(.tags | index("unfinished"))) | length == 2)' <<<"$partials" || {
    echo "expected one good and two unfinished snapshots before recovery, got $(jq 'map(.tags)' <<<"$partials")"
    return 1
  }
  in_vm "sudo /etc/backup/e3 snapshots --json | jq -e 'length == 4 and (map(select(.tags | index(\"unfinished\"))) | length == 2)'" || {
    echo "expected two good and two unfinished snapshots after recovery"
    return 1
  }
  drop_ext4_mount /mnt/agos-bkp-e3 /run/agos-bkp-e3.img || return
}

unfinished_as_name() {
  local part
  make_ext4_mount /mnt/named 32 /run/named.img || return
  part=$(backup_part unfinished '["/etc/hostname"]' /mnt/named daily "" "" "--keep-last 1")
  config_backup "$part" || return
  put_key backup-unfinished "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  run_backup_unit unfinished || { unit_journal unfinished; return 1; }
  in_vm 'sudo bash -se' <<'SH' | grep -Fx isolated
set -euo pipefail
repo=/etc/backup/unfinished
"$repo" backup --quiet --tag other --tag unfinished /etc/hostname
"$repo" backup --quiet --tag other --tag unfinished /etc/hostname
systemctl start backup-unfinished.service
"$repo" snapshots --json | jq -e 'map(.tags) | if length == 3 and all(.[]; index("unfinished"))
  and (map(select(index("other"))) | length == 2) then true else error(tostring) end'
echo isolated
SH
}

tests() {
  know "${built[@]}" || return
  expect - "a password with special characters and a folder with space and quote work" special_chars_in_password_and_folder
  expect - "when before fails nothing is copied" before_failure_copies_nothing
  expect - "snapshots of another host or tag stay untouched on forget --keep-last 1" two_hosts_and_tags_keep_copies
  expect - "exit 3 counts as failed and keeps the copy" exit_three_counts_as_failed_and_keeps_copy
  expect - "a backup named unfinished keeps its tag and leaves other partial copies alone" unfinished_as_name
}
