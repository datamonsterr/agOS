# shellcheck shell=bash disable=SC2034,SC2154
# shellcheck source=dev/tests/backup.bash
. dev/tests/backup.bash

two_first_copies() {
  local i name parts=
  make_ext4_mount /mnt/first 32 /run/first.img || return
  in_vm 'sudo mkdir /mnt/first/{1..5}' || return
  for i in {1..5}; do
    for name in db$i files$i; do
      parts+="$(backup_part "$name" '["/etc/hostname"]' "/mnt/first/$i"),"
      put_key "backup-$name" "RESTIC_PASSWORD=$bkp_pass"$'\n' || return
    done
  done
  config_backup "${parts%,}" || return
  in_vm 'sudo timeout 100 bash -se' <<'SH' | grep -Fx first-copies-ok
set -euo pipefail
for i in {1..5}; do
  units=("backup-db$i.service" "backup-files$i.service")
  systemctl start --no-block "${units[@]}"
  while systemctl show -P ActiveState "${units[@]}" | grep -q activating; do sleep 0.1; done
  if systemctl is-failed --quiet "${units[@]}"; then
    journalctl -b -u "${units[0]}" -u "${units[1]}" -o cat --no-pager >&2
    exit 1
  fi
  repo=/etc/backup/db$i
  "$repo" check --quiet
  "$repo" key list --json | jq -e 'length == 1'
  "$repo" snapshots --json | jq -e --arg i "$i" 'map(.tags) | sort == [["db"+$i],["files"+$i]]'
done
echo first-copies-ok
SH
}

tests() {
  know "${built[@]}" || return
  expect - "two simultaneous first copies leave one key and two snapshots in a healthy repository" two_first_copies
}
