# shellcheck shell=bash disable=SC2034,SC2154
# Scheduled encrypted backups with restic: U31. dev/vm runs this.
# shellcheck source=dev/tests/backup.bash
. dev/tests/backup.bash

# --- U31: folder (with subfolder), SQLite dump, timer, and restore from a second machine

u31_folder_and_sqlite_from_peer() {
  local hk part token dump_token now target target_cal
  token="bkp-file-$((6 * 7))-alpha"
  dump_token="bkp-row-$((7 * 9))-beta"
  hk=$(peer_host_key) || return
  in_vm "sudo bash -se" <<SH
set -euo pipefail
rm -rf /srv/bkp-src
install -d -m 0755 /srv/bkp-src/sub
printf '%s' '$token' >/srv/bkp-src/note.txt
printf 'nested-%s' '$token' >/srv/bkp-src/sub/deep.txt
python3 -c "
import sqlite3
c = sqlite3.connect('/srv/bkp-src/app.db')
c.execute('CREATE TABLE items (v TEXT)')
c.execute('INSERT INTO items VALUES (?)', ('$dump_token',))
c.commit()
c.close()
"
echo "src-ready"
SH
  require_keys_dir || return
  put_key backup-peer "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  put_key_file backup-peer-ssh "$peer_dir/client_ed25519" || return
  now=$(in_vm date -u +%s) || return
  target=$((now + 12))
  target_cal=$(date -u -d "@$target" '+%Y-%m-%d %H:%M:%S')
  # Bare `python3` in `before` proves Service.run adds /run/current-system/tools/bin to PATH.
  part=$(backup_part peer '["/srv/bkp-src"]' "sftp:agent@$peer_ip:$peer_dir/repo" "$target_cal" \
    "python3 -c 'import sqlite3; s=sqlite3.connect(\"/srv/bkp-src/app.db\"); open(\"/srv/bkp-src/dump.sql\",\"w\").write(\"\\n\".join(s.iterdump()))'" \
    "$hk")
  config_backup "$part" || return
  check_backup_wrapper peer "sftp:agent@$peer_ip:$peer_dir/repo" "$bkp_pass" || return
  # Wait for the timer to run the job and release the exclusive lock used by forget.
  in_vm "for ((i = 0; i < 150; i++)); do
    if sudo test -f $peer_dir/repo/config && [[ \$(systemctl show -P ActiveState backup-peer.service) == inactive ]] &&
        [[ \$(sudo /etc/backup/peer snapshots --json | jq 'length') -ge 1 ]]; then exit 0; fi
    sleep 0.2
  done
  echo 'timer did not run backup-peer within 30s'; exit 1" || { unit_journal peer; return 1; }
  check_restored_file peer /srv/bkp-src/note.txt "$token" || return
  check_restored_sqlite_dump peer /srv/bkp-src/dump.sql "$dump_token" || return
  check_restored_dir peer /srv/bkp-src || return
  in_vm "sudo rm -f /srv/bkp-src/note.txt /srv/bkp-src/dump.sql" || return
  check_restored_file peer /srv/bkp-src/note.txt "$token" || return
}

# --- small change makes a small copy (40 x 256 KiB, change one, --keep-last 9)

small_change_makes_small_copy() {
  local hk part
  hk=$(peer_host_key) || return
  in_vm "sudo bash -se" <<'SH'
set -euo pipefail
rm -rf /srv/bkp-delta
install -d -m 0755 /srv/bkp-delta
install -d -m 0755 -o agent -g users /run/agos-bkp-peer/repo-delta
python3 -c '
import random
r = random.Random(1)
for i in range(40):
    open(f"/srv/bkp-delta/f{i:02d}.bin", "wb").write(r.randbytes(256 * 1024))
'
SH
  part=$(backup_part delta '["/srv/bkp-delta"]' "sftp:agent@$peer_ip:$peer_dir/repo-delta" "daily" "" "$hk" "--keep-last 9")
  config_backup "$part" || return
  put_key backup-delta "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  put_key_file backup-delta-ssh "$peer_dir/client_ed25519" || return
  run_backup_unit delta || { unit_journal delta; return 1; }
  check_small_delta delta /srv/bkp-delta /srv/bkp-delta/f07.bin "$peer_dir/repo-delta" || return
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

# --- wrong host key fails and leaves peer repository empty

wrong_host_key_fails() {
  local bad_hk part left
  bad_hk=$(wrong_peer_host_key) || return
  in_vm "sudo bash -se" <<'SH'
set -euo pipefail
rm -rf /srv/bkp-hk /run/agos-bkp-peer/repo-hk
install -d -m 0755 /srv/bkp-hk
install -d -m 0755 -o agent -g users /run/agos-bkp-peer/repo-hk
echo hk >/srv/bkp-hk/data.txt
SH
  part=$(backup_part badhk '["/srv/bkp-hk"]' "sftp:agent@$peer_ip:$peer_dir/repo-hk" "daily" "" "$bad_hk")
  config_backup "$part" || return
  put_key backup-badhk "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  put_key_file backup-badhk-ssh "$peer_dir/client_ed25519" || return
  check_backup_wrapper badhk "sftp:agent@$peer_ip:$peer_dir/repo-hk" "$bkp_pass" || return
  if run_backup_unit badhk >/dev/null 2>&1; then
    echo "backup-badhk succeeded with wrong host_key"
    return 1
  fi
  unit_journal badhk | grep -iF 'host key verification failed' || return
  left=$(in_vm "sudo find $peer_dir/repo-hk -mindepth 1 -print") || return
  [[ -z $left ]] || { echo "wrong host_key wrote to peer repo: $left"; return 1; }
}

# --- wrong password fails, calls on_fail, and agos-check names it

wrong_password_fails() {
  local hk part fail_file=/run/bkp-fail-wrong
  hk=$(peer_host_key) || return
  in_vm "sudo bash -se" <<'SH'
set -euo pipefail
rm -rf /srv/bkp-wrong /run/agos-bkp-peer/repo-wrong
install -d -m 0755 /srv/bkp-wrong
echo seed >/srv/bkp-wrong/data.txt
install -d -m 0755 -o agent -g users /run/agos-bkp-peer/repo-wrong
SH
  part=$(backup_part wrong '["/srv/bkp-wrong"]' "sftp:agent@$peer_ip:$peer_dir/repo-wrong" "daily" "" "$hk" "--keep-daily 7" "cat >$fail_file")
  config_backup "$part" || return
  put_key backup-wrong "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  put_key_file backup-wrong-ssh "$peer_dir/client_ed25519" || return
  run_backup_unit wrong || { unit_journal wrong; return 1; }
  check_wrong_password_fails wrong "$bkp_wrong_pass" "$fail_file" || return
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
  local part first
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
  # A partial copy must not take one of the two places reserved for finished copies.
  in_vm "sudo mkdir /srv/bkp-e3-missing && echo last | sudo tee /srv/bkp-e3/ok.txt >/dev/null" || return
  run_backup_unit e3 || { unit_journal e3; return 1; }
  check_restored_file e3 /srv/bkp-e3/ok.txt "last" || return
  in_vm "sudo /etc/backup/e3 snapshots --json | jq -r '.[].id' | grep -Fxq '$first'" || {
    echo "the incomplete copy displaced a good one under --keep-last 2"
    return 1
  }
  drop_ext4_mount /mnt/agos-bkp-e3 /run/agos-bkp-e3.img || return
}

tests() {
  setup_backup_peer || return
  expect U31 "one folder with subfolder and a SQLite dump come back from a second machine via the timer" u31_folder_and_sqlite_from_peer
  expect - "a small change in 40 files makes a small copy" small_change_makes_small_copy
  expect - "a password with special characters and a folder with space and quote work" special_chars_in_password_and_folder
  expect - "a wrong host key fails and leaves the peer repository empty" wrong_host_key_fails
  expect - "a wrong password fails, calls on_fail, and agos-check names it" wrong_password_fails
  expect - "when before fails nothing is copied" before_failure_copies_nothing
  expect - "snapshots of another host or tag stay untouched on forget --keep-last 1" two_hosts_and_tags_keep_copies
  expect - "exit 3 counts as failed and keeps the copy" exit_three_counts_as_failed_and_keeps_copy
}
