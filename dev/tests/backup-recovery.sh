# shellcheck shell=bash disable=SC2034,SC2154
# Backup failure, recovery, and restart tests for U31 (split from backup.sh so each job stays under 3 min).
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
  setup_backup_peer || return
  expect - "the disk of to is not mounted: an error, and nothing is written on /" unmounted_target_writes_nothing_on_root
  expect - "a full destination recovers and keeps the newest good copy" full_destination_recovers
  expect - "a silent server ends the run after login and before connect" silent_server_timeouts
  expect - "SIGKILL in backup and in prune recovers on the next run" sigkill_in_backup_and_prune_recovers
  expect - "a switch and undo never touch copies, and a missing key waits" switch_undo_and_missing_key
  expect - "a restart without the marker keeps the old repository, and a gone repo with the marker fails" restart_without_marker_keeps_repo
}
