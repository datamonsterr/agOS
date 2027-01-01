# shellcheck shell=bash disable=SC2034,SC2154
# Scheduled encrypted backups with restic: U31. dev/vm runs this.
# shellcheck source=dev/tests/backup.bash
. dev/tests/backup.bash

# Helper: format a Blood call to backup(...)
backup_part() { # NAME FOLDERS_BLOOD TO [AT] [BEFORE] [HOST_KEY] [KEEP]
  local name=$1 folders=$2 to=$3 at=${4:-daily} before=${5:-} hk=${6:-} keep=${7:---keep-daily 7 --keep-weekly 5 --keep-monthly 12}
  printf 'backup("%s", %s, %s, %s, %s, %s, %s)' \
    "$name" "$folders" "$(blood_str "$to")" "$(blood_str "$at")" "$(blood_str "$before")" "$(blood_str "$hk")" "$(blood_str "$keep")"
}

# --- U31: one file and a SQLite dump come back from a second machine

u31_folder_and_sqlite_from_peer() {
  local hk part token dump_token
  token="bkp-file-$((6 * 7))-alpha"
  dump_token="bkp-row-$((7 * 9))-beta"
  hk=$(peer_host_key) || return
  in_vm "sudo bash -se" <<SH
set -euo pipefail
rm -rf /srv/bkp-src
install -d -m 0755 /srv/bkp-src
printf '%s' '$token' >/srv/bkp-src/note.txt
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
  part=$(backup_part peer '["/srv/bkp-src"]' "sftp:agent@$peer_ip:$peer_dir/repo" "daily" \
    "/run/current-system/tools/bin/python3 -c 'import sqlite3; s=sqlite3.connect(\"/srv/bkp-src/app.db\"); open(\"/srv/bkp-src/dump.sql\",\"w\").write(\"\\n\".join(s.iterdump()))'" \
    "$hk")
  config_backup "$part" || return
  require_keys_dir || return
  put_key backup-peer "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  put_key_file backup-peer-ssh "$peer_dir/client_ed25519" || return
  check_backup_wrapper peer "sftp:agent@$peer_ip:$peer_dir/repo" "$bkp_pass" || return
  run_backup_unit peer || { unit_journal peer; return 1; }
  check_restored_file peer /srv/bkp-src/note.txt "$token" || return
  in_vm "bash -se" <<SH
set -euo pipefail
out=\$(mktemp -d)
trap 'sudo rm -rf "\$out"' EXIT
sudo /etc/backup/peer restore latest --include /srv/bkp-src/dump.sql --target "\$out" >/dev/null
grep -qF '$dump_token' "\$out/srv/bkp-src/dump.sql"
echo "dump-ok"
SH
  # Opposite: a missing file does not come back, and the repo lives on the peer.
  in_vm "sudo test -f $peer_dir/repo/config" || { echo "repo missing on peer"; return 1; }
  in_vm "sudo rm -f /srv/bkp-src/note.txt /srv/bkp-src/dump.sql" || return
  check_restored_file peer /srv/bkp-src/note.txt "$token" || return
}

# --- small change makes a small copy

small_change_makes_small_copy() {
  local hk part
  hk=$(peer_host_key) || return
  in_vm "sudo bash -se" <<'SH'
set -euo pipefail
rm -rf /srv/bkp-delta
install -d -m 0755 /srv/bkp-delta
python3 -c 'import random; open("/srv/bkp-delta/blob.bin","wb").write(random.Random(1).randbytes(2*1024*1024))'
SH
  part=$(backup_part delta '["/srv/bkp-delta"]' "sftp:agent@$peer_ip:$peer_dir/repo-delta" "daily" "" "$hk")
  in_vm "sudo install -d -m 0755 -o agent -g users $peer_dir/repo-delta" || return
  config_backup "$part" || return
  put_key backup-delta "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  put_key_file backup-delta-ssh "$peer_dir/client_ed25519" || return
  run_backup_unit delta || { unit_journal delta; return 1; }
  check_small_delta delta /srv/bkp-delta/blob.bin "$peer_dir/repo-delta" || return
}

# --- wrong password fails, calls on_fail, and agos-check names it

wrong_password_fails() {
  local hk part
  hk=$(peer_host_key) || return
  in_vm "sudo bash -se" <<'SH'
set -euo pipefail
rm -rf /srv/bkp-wrong
install -d -m 0755 /srv/bkp-wrong
echo seed >/srv/bkp-wrong/data.txt
install -d -m 0755 -o agent -g users /run/agos-bkp-peer/repo-wrong
SH
  part=$(backup_part wrong '["/srv/bkp-wrong"]' "sftp:agent@$peer_ip:$peer_dir/repo-wrong" "daily" "" "$hk")
  config_backup "$part" || return
  put_key backup-wrong "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  put_key_file backup-wrong-ssh "$peer_dir/client_ed25519" || return
  run_backup_unit wrong || { unit_journal wrong; return 1; }
  check_wrong_password_fails wrong "$bkp_wrong_pass" || return
  check_on_fail_ran wrong || return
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

# --- full destination recovers via forget --prune --max-repack-size 0

full_destination_recovers() {
  local part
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
  # Add a second 7 MiB snapshot bypassing forget so the 18 MiB disk is full with an expired copy.
  in_vm "sudo python3 -c 'import random; open(\"/srv/bkp-full/data.bin\",\"wb\").write(random.Random(3).randbytes(7*1024*1024))'" || return
  in_vm "sudo /etc/backup/full backup --tag full /srv/bkp-full" || return
  # Overwrite with a 1 MiB file so after forget --prune --max-repack-size 0 frees the old 7 MiB pack, the retry fits.
  in_vm "sudo python3 -c 'import random; open(\"/srv/bkp-full/data.bin\",\"wb\").write(random.Random(4).randbytes(1*1024*1024))'" || return
  check_full_disk_recovers full /mnt/agos-bkp-full || return
  check_repo_snapshots_count full 1 || return
  drop_ext4_mount /mnt/agos-bkp-full /run/agos-bkp-full.img || return
}

# --- SIGKILL during backup and prune recovers on next run

sigkill_in_backup_and_prune_recovers() {
  local part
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
  in_vm "sudo python3 -c 'import random; open(\"/srv/bkp-kill/big.bin\",\"wb\").write(random.Random(6).randbytes(16*1024*1024))'" || return
  check_sigkill_and_recover kill backup /mnt/agos-bkp-kill || return
  in_vm "sudo python3 -c 'import random; open(\"/srv/bkp-kill/big.bin\",\"wb\").write(random.Random(7).randbytes(16*1024*1024))'" || return
  check_sigkill_and_recover kill prune /mnt/agos-bkp-kill || return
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
  # Remove backup part then undo: repo must stay untouched.
  config_backup "" || return
  undo_within 1 || return
  after_snaps=$(in_vm "sudo /etc/backup/keep snapshots --json | jq -r '.[].id' | sort") || return
  [[ $before_snaps == "$after_snaps" ]] || { echo "switch/undo modified snapshots"; return 1; }
  # Missing key: agos-check still passes and names waiting backup service and key.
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

# --- restart without marker keeps old repository; gone repo with marker errors

restart_without_marker_keeps_repo() {
  local persist_part old_id
  in_vm "sudo install -d -m 0755 /srv/bkp-persist && echo keepold | sudo tee /srv/bkp-persist/data.txt >/dev/null" || return
  make_ext4_mount /mnt/agos-bkp-persist 32 /var/lib/agos-bkp-persist.img || return
  persist_part=$(backup_part keepold '["/srv/bkp-persist"]' "/mnt/agos-bkp-persist")
  config_backup "$persist_part" || return
  put_key backup-keepold "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  run_backup_unit keepold || { unit_journal keepold; return 1; }
  old_id=$(in_vm "sudo /etc/backup/keepold snapshots --json | jq -r '.[0].id'") || return
  [[ -n $old_id && $old_id != null ]] || { echo "no snapshot id before restart"; return 1; }
  in_vm "sudo rm -f /var/lib/backup-keepold/made && sudo sync /mnt/agos-bkp-persist /var/lib" || return

  halt
  up "$(<"$state/vm")" || return

  in_vm "sudo mkdir -p /mnt/agos-bkp-persist && sudo mount -o loop /var/lib/agos-bkp-persist.img /mnt/agos-bkp-persist" || return
  in_vm "sudo test ! -e /var/lib/backup-keepold/made" || { echo "marker unexpectedly came back after restart"; return 1; }
  put_key backup-keepold "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  run_backup_unit keepold || { unit_journal keepold; return 1; }
  check_no_marker_keeps_repo keepold "$old_id" || return
  # Opposite: with marker present, a vanished repository must fail with "the repository is gone".
  in_vm "sudo install -d -m 0755 /var/lib/backup-keepold && sudo touch /var/lib/backup-keepold/made" || return
  check_missing_repo_with_marker keepold /mnt/agos-bkp-persist || return
  drop_ext4_mount /mnt/agos-bkp-persist /var/lib/agos-bkp-persist.img || return
}

tests() {
  setup_backup_peer || return
  expect U31 "one file and a SQLite dump come back from a second machine" u31_folder_and_sqlite_from_peer
  expect - "a small change makes a small copy" small_change_makes_small_copy
  expect - "a wrong password fails and agos-check names it" wrong_password_fails
  expect - "the disk of to is not mounted: an error, and nothing is written on /" unmounted_target_writes_nothing_on_root
  expect - "a full destination recovers and keeps the newest good copy" full_destination_recovers
  expect - "SIGKILL in backup and in prune recovers on the next run" sigkill_in_backup_and_prune_recovers
  expect - "a switch and undo never touch copies, and a missing key waits" switch_undo_and_missing_key
  expect - "a restart without the marker keeps the old repository, and a gone repo with the marker fails" restart_without_marker_keeps_repo
}
