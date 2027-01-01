# shellcheck shell=bash disable=SC2034,SC2154
# Scheduled encrypted backups with restic: U31. dev/vm runs this.
# shellcheck source=dev/tests/backup.bash
. dev/tests/backup.bash

# Format a Blood call to backup(...).
backup_part() { # NAME FOLDERS_BLOOD TO [AT] [BEFORE] [HOST_KEY] [KEEP] [ON_FAIL]
  local name=$1 folders=$2 to=$3 at=${4:-daily} before=${5:-} hk=${6:-} keep=${7:---keep-daily 7 --keep-weekly 5 --keep-monthly 12} on_fail=${8:-}
  printf 'backup("%s", %s, %s, %s, %s, %s, %s, %s)' \
    "$name" "$folders" "$(blood_str "$to")" "$(blood_str "$at")" "$(blood_str "$before")" "$(blood_str "$hk")" "$(blood_str "$keep")" "$(blood_str "$on_fail")"
}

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
  # Wait for the timer itself to trigger the backup.
  in_vm "for ((i = 0; i < 150; i++)); do
    if sudo test -f $peer_dir/repo/config && [[ \$(sudo /etc/backup/peer snapshots --json 2>/dev/null | jq 'length' || echo 0) -ge 1 ]]; then exit 0; fi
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
  if run_backup_unit badhk >/dev/null 2>&1; then
    echo "backup-badhk succeeded with wrong host_key"
    return 1
  fi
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
  drop_ext4_mount /mnt/agos-bkp-share /run/agos-bkp-share.img || return
}

# --- exit 3 (missing source path) counts as failed, and the copy stays

exit_three_counts_as_failed_and_keeps_copy() {
  local part cnt
  in_vm "sudo install -d -m 0755 /srv/bkp-e3 && echo present | sudo tee /srv/bkp-e3/ok.txt >/dev/null && sudo rm -rf /srv/bkp-e3-missing" || return
  make_ext4_mount /mnt/agos-bkp-e3 32 /run/agos-bkp-e3.img || return
  part=$(backup_part e3 '["/srv/bkp-e3", "/srv/bkp-e3-missing"]' "/mnt/agos-bkp-e3")
  config_backup "$part" || return
  put_key backup-e3 "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  if run_backup_unit e3 >/dev/null 2>&1; then
    echo "backup-e3 succeeded despite missing source path (expected exit 3 failure)"
    return 1
  fi
  cnt=$(in_vm "sudo /etc/backup/e3 snapshots --json | jq 'length'") || return
  if [[ -z $cnt ]] || ((cnt < 1)); then
    echo "exit 3 copy was not kept (snapshots=$cnt)"
    return 1
  fi
  check_restored_file e3 /srv/bkp-e3/ok.txt "present" || return
  check_failed_and_agos_check e3 || return
  drop_ext4_mount /mnt/agos-bkp-e3 /run/agos-bkp-e3.img || return
}

# --- unmounted local target disk fails and writes nothing on /

unmounted_target_writes_nothing_on_root() {
  local part
  in_vm "sudo install -d -m 0755 /srv/bkp-local && echo local | sudo tee /srv/bkp-local/data.txt >/dev/null" || return
  part=$(backup_part local '["/srv/bkp-local"]' "/mnt/agos-bkp-disk")
  config_backup "$part" || return
  put_key backup-local "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  check_unmounted_disk_refused local /mnt/agos-bkp-disk || return
}

# --- full destination recovers via forget --prune --max-repack-size 0 and keeps newest good copy

full_destination_recovers() {
  local part sha3
  make_ext4_mount /mnt/agos-bkp-full 18 /run/agos-bkp-full.img || return
  in_vm "sudo bash -se" <<'SH'
set -euo pipefail
rm -rf /srv/bkp-full
install -d -m 0755 /srv/bkp-full
python3 -c 'import random; open("/srv/bkp-full/data.bin","wb").write(random.Random(2).randbytes(7*1024*1024))'
SH
  part=$(backup_part full '["/srv/bkp-full"]' "/mnt/agos-bkp-full" "daily" "" "" "--keep-last 1")
  config_backup "$part" || return
  put_key backup-full "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  run_backup_unit full || { unit_journal full; return 1; }
  # Add a second 7 MiB snapshot bypassing forget so ~1.2 MiB remains on the 18 MiB ext4.
  in_vm "sudo python3 -c 'import random; open(\"/srv/bkp-full/data.bin\",\"wb\").write(random.Random(3).randbytes(7*1024*1024))'" || return
  in_vm "sudo /etc/backup/full backup --tag full /srv/bkp-full" || return
  # 3 MiB cannot fit without forget --prune --max-repack-size 0 freeing the old 7 MiB pack.
  sha3=$(in_vm "sudo python3 -c 'import random; open(\"/srv/bkp-full/data.bin\",\"wb\").write(random.Random(4).randbytes(3*1024*1024))' && sudo sha256sum /srv/bkp-full/data.bin | awk '{print \$1}'") || return
  check_full_disk_recovers full /mnt/agos-bkp-full /srv/bkp-full/data.bin "$sha3" || return
  # 20 MiB cannot fit even after recovery; run fails and latest still restores the 3 MiB copy.
  in_vm "sudo python3 -c 'import random; open(\"/srv/bkp-full/data.bin\",\"wb\").write(random.Random(5).randbytes(20*1024*1024))'" || return
  if run_backup_unit full >/dev/null 2>&1; then
    echo "backup-full succeeded for a 20 MiB file on an 18 MiB disk"
    return 1
  fi
  in_vm "bash -se -- '$sha3'" <<'SH'
set -euo pipefail
want=$1
out=$(mktemp -d)
trap 'sudo rm -rf "$out"' EXIT
sudo /etc/backup/full restore latest --include /srv/bkp-full/data.bin --target "$out" >/dev/null
got=$(sudo sha256sum "$out/srv/bkp-full/data.bin" | awk '{print $1}')
[[ $got == "$want" ]] || { echo "newest good 3 MiB copy was lost after failed 20 MiB backup"; exit 1; }
SH
  drop_ext4_mount /mnt/agos-bkp-full /run/agos-bkp-full.img || return
}

# --- silent server after login and before connect

silent_server_timeouts() {
  local hk part
  hk=$(peer_host_key) || return
  in_vm "sudo bash -se" <<'SH'
set -euo pipefail
rm -rf /srv/bkp-silent /run/agos-bkp-peer/repo-silent
install -d -m 0755 /srv/bkp-silent
install -d -m 0755 -o agent -g users /run/agos-bkp-peer/repo-silent
python3 -c 'import random; open("/srv/bkp-silent/data.bin","wb").write(random.Random(8).randbytes(4*1024*1024))'
SH
  part=$(backup_part silent '["/srv/bkp-silent"]' "sftp:agent@$peer_ip:$peer_dir/repo-silent" "daily" "" "$hk")
  config_backup "$part" || return
  put_key backup-silent "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  put_key_file backup-silent-ssh "$peer_dir/client_ed25519" || return
  check_backup_wrapper silent "sftp:agent@$peer_ip:$peer_dir/repo-silent" "$bkp_pass" || return
  in_vm "sudo bash -se" <<'SH'
set -euo pipefail
for opt in BatchMode=yes ConnectTimeout=30 ServerAliveInterval=30 ServerAliveCountMax=4 StrictHostKeyChecking=yes; do
  grep -qF "$opt" /etc/backup/silent || { echo "missing $opt"; exit 1; }
done
SH
  check_silent_after_login silent || return
  check_silent_before_connect silent || return
}

# --- SIGKILL during backup and prune recovers on next run

sigkill_in_backup_and_prune_recovers() {
  local part sha6 sha7
  make_ext4_mount /mnt/agos-bkp-kill 64 /run/agos-bkp-kill.img || return
  in_vm "sudo bash -se" <<'SH'
set -euo pipefail
rm -rf /srv/bkp-kill
install -d -m 0755 /srv/bkp-kill
python3 -c 'import random; open("/srv/bkp-kill/big.bin","wb").write(random.Random(5).randbytes(16*1024*1024))'
SH
  part=$(backup_part kill '["/srv/bkp-kill"]' "/mnt/agos-bkp-kill" "daily" "" "" "--keep-last 1")
  config_backup "$part" || return
  put_key backup-kill "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  run_backup_unit kill || { unit_journal kill; return 1; }
  sha6=$(in_vm "sudo python3 -c 'import random; open(\"/srv/bkp-kill/big.bin\",\"wb\").write(random.Random(6).randbytes(16*1024*1024))' && sudo sha256sum /srv/bkp-kill/big.bin | awk '{print \$1}'") || return
  check_sigkill_and_recover kill backup /mnt/agos-bkp-kill /srv/bkp-kill/big.bin "$sha6" || return
  sha7=$(in_vm "sudo python3 -c 'import random; open(\"/srv/bkp-kill/big.bin\",\"wb\").write(random.Random(7).randbytes(16*1024*1024))' && sudo sha256sum /srv/bkp-kill/big.bin | awk '{print \$1}'") || return
  check_sigkill_and_recover kill prune /mnt/agos-bkp-kill /srv/bkp-kill/big.bin "$sha7" || return
  drop_ext4_mount /mnt/agos-bkp-kill /run/agos-bkp-kill.img || return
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
  in_vm "sudo rm -f /var/lib/backup-keepold/made && sudo sync /mnt/agos-bkp-persist /mnt/agos-bkp-gone /var/lib" || return

  halt
  up "$(<"$state/vm")" || return

  in_vm "sudo mkdir -p /mnt/agos-bkp-persist /mnt/agos-bkp-gone && sudo mount -o loop /var/lib/agos-bkp-persist.img /mnt/agos-bkp-persist && sudo mount -o loop /var/lib/agos-bkp-gone.img /mnt/agos-bkp-gone" || return
  in_vm "sudo test ! -e /var/lib/backup-keepold/made" || { echo "marker unexpectedly came back after restart"; return 1; }
  put_key backup-keepold "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  put_key backup-gone "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  run_backup_unit keepold || { unit_journal keepold; return 1; }
  check_no_marker_keeps_repo keepold "$old_id" || return
  # Separate backup whose marker was written by the feature itself: removing the repo must fail with "the repository is gone".
  check_missing_repo_with_marker gone /mnt/agos-bkp-gone || return
  drop_ext4_mount /mnt/agos-bkp-persist /var/lib/agos-bkp-persist.img || return
  drop_ext4_mount /mnt/agos-bkp-gone /var/lib/agos-bkp-gone.img || return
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
  expect - "the disk of to is not mounted: an error, and nothing is written on /" unmounted_target_writes_nothing_on_root
  expect - "a full destination recovers and keeps the newest good copy" full_destination_recovers
  expect - "a silent server ends the run after login and before connect" silent_server_timeouts
  expect - "SIGKILL in backup and in prune recovers on the next run" sigkill_in_backup_and_prune_recovers
  expect - "a switch and undo never touch copies, and a missing key waits" switch_undo_and_missing_key
  expect - "a restart without the marker keeps the old repository, and a gone repo with the marker fails" restart_without_marker_keeps_repo
}
