# shellcheck shell=bash disable=SC2034,SC2154
# Silent SFTP server timeout for U31 backup (split from backup.sh to stay under 3 min per CI job).
# shellcheck source=dev/tests/backup.bash
. dev/tests/backup.bash

silent_server_ends_run() {
  local hk part
  hk=$(peer_host_key) || return
  in_vm "sudo install -d -m 0755 /srv/bkp-silent && echo hello | sudo tee /srv/bkp-silent/a.txt >/dev/null" || return
  part=$(printf 'backup("silent", ["/srv/bkp-silent"], %s, "daily", "", %s)' \
    "$(blood_str "sftp:agent@$peer_ip:$peer_dir/repo")" "$(blood_str "$hk")")
  config_backup "$part" || return
  require_keys_dir || return
  put_key backup-silent "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
  put_key_file backup-silent-ssh "$peer_dir/client_ed25519" || return
  check_backup_wrapper silent "sftp:agent@$peer_ip:$peer_dir/repo" "$bkp_pass" || return
  in_vm "sudo bash -se" <<'SH'
set -euo pipefail
grep -qF 'BatchMode=yes' /etc/backup/silent || { echo "missing BatchMode=yes"; exit 1; }
grep -qF 'ServerAliveInterval=30' /etc/backup/silent || { echo "missing ServerAliveInterval=30"; exit 1; }
grep -qF 'ServerAliveCountMax=4' /etc/backup/silent || { echo "missing ServerAliveCountMax=4"; exit 1; }
SH
  check_silent_server_ends silent || return
}

tests() {
  setup_backup_peer || return
  expect - "a silent server ends the backup run with keepalive timeouts" silent_server_ends_run
}
