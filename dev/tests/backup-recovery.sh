# shellcheck shell=bash disable=SC2034,SC2154
# Backup failure, recovery, and restart tests for U31.
# shellcheck source=dev/tests/backup.bash
. dev/tests/backup.bash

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

full_disk_with_nothing_to_forget() {
  make_ext4_mount /mnt/space 60 /run/space.img || return
  config_backup 'backup("space", ["/srv/space"], "/mnt/space")' || return
  put_key backup-space "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  in_vm 'sudo bash -se' <<'SH' || return
set -euo pipefail
mkdir /srv/space
dd if=/dev/urandom of=/srv/space/data bs=1M count=1 status=none
systemctl start backup-space.service
good=$(/etc/backup/space snapshots --json | jq -er '.[0].id')
dd if=/dev/urandom of=/srv/space/data bs=1M count=120 status=none
if systemctl start backup-space.service; then echo "120 MiB fit on a 60 MiB disk"; exit 1; fi
journalctl -b -u backup-space.service -o cat --no-pager | grep -F 'no space left'
/etc/backup/space snapshots --json | jq -e --arg id "$good" 'map(.id) == [$id]'
# The next copy fits only if restic reclaims data left without a snapshot.
read -r blocks bytes < <(stat -f -c '%f %S' /mnt/space)
((blocks * bytes < 35 * 1024 * 1024)) || { echo "too much space left to exercise recovery"; exit 1; }
dd if=/dev/urandom of=/srv/space/data bs=1M count=35 status=none
SH
  run_backup_unit space || { unit_journal space; return 1; }
  check_restored_dir space /srv/space || return
  drop_ext4_mount /mnt/space /run/space.img || return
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

unusable_snapshot_id() {
  local part
  make_ext4_mount /mnt/summary 32 /run/summary.img || return
  part=$(backup_part summary '["/etc/hostname"]' /mnt/summary)
  config_backup "$part" || return
  put_key backup-summary "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  in_vm 'sudo bash -se' <<'SH' | grep -Fx unfinished
set -euo pipefail
# Run the real backup but damage its summary on the way back to the service.
mv /etc/backup/summary /run/real-backup
cat >/etc/backup/summary <<'WRAPPER'
#!/bin/sh
set -eu
if [ "$1" = backup ]; then
  summary=$(/run/real-backup "$@")
  printf '%s\n' "$summary" | jq -c -f /run/damage
else
  exec /run/real-backup "$@"
fi
WRAPPER
chmod 755 /etc/backup/summary
for filter in 'del(.snapshot_id)' '.snapshot_id = "latest"'; do
  echo "$filter" >/run/damage
  if systemctl start backup-summary.service; then echo "completed a backup without a valid ID" >&2; exit 1; fi
  journalctl -b -u backup-summary.service -o cat --no-pager | grep -F 'snapshot ID'
done
/run/real-backup snapshots --json | jq -e 'length == 2 and all(.[]; .tags | index("unfinished"))'
echo unfinished
SH
}

tests() {
  setup_backup_peer || return
  expect - "a full destination recovers and keeps the newest good copy" full_destination_recovers
  expect - "a full disk recovers with default retention and no snapshot to forget" full_disk_with_nothing_to_forget
  expect - "a silent server ends the run after login and before connect" silent_server_timeouts
  expect - "SIGKILL in backup and in prune recovers on the next run" sigkill_in_backup_and_prune_recovers
  expect - "a missing or invalid snapshot ID leaves the copy unfinished" unusable_snapshot_id
}
