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
  expect - "two simultaneous first copies leave one key and two snapshots in a healthy repository" two_first_copies
  expect - "a backup named unfinished keeps its tag and leaves other partial copies alone" unfinished_as_name
}
