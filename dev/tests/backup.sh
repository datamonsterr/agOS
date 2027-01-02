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
  # Each try must fail. restic can end before it prints what ssh said, so the reason is not in the journal of each.
  for _ in 1 2 3; do
    if run_backup_unit badhk >/dev/null 2>&1; then
      echo "backup-badhk succeeded with wrong host_key"
      return 1
    fi
    ! unit_journal badhk | grep -iF 'host key verification failed' || break
  done
  unit_journal badhk | grep -qiF 'host key verification failed' || { unit_journal badhk; return 1; }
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

tests() {
  setup_backup_peer || return
  expect U31 "one folder with subfolder and a SQLite dump come back from a second machine via the timer" u31_folder_and_sqlite_from_peer
  expect - "a small change in 40 files makes a small copy" small_change_makes_small_copy
  expect - "a wrong host key fails and leaves the peer repository empty" wrong_host_key_fails
  expect - "a wrong password fails, calls on_fail, and agos-check names it" wrong_password_fails
}
