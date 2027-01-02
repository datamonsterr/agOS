# shellcheck shell=bash disable=SC2034,SC2154
# A trial changes both a running image and the time of the next backup.
# shellcheck source=dev/tests/guard.sh
. dev/tests/guard.sh
# shellcheck source=dev/tests/container.bash
. dev/tests/container.bash
builds=(restic)

services_live() { # VERSION DATE
  ctr_check_info host "${CTR_REG%:*}" "$CTR_PORT_OPEN" "$1" "$1" || return
  in_vm 'systemctl is-active --quiet backup-data.timer && systemctl show -P NextElapseUSecRealtime backup-data.timer' |
    grep -F "$2"
}

services_go_back() {
  local before trial first second
  know "${built[@]}" || return
  prepare_containers || return
  first=$(date -u -d '+2 days' '+%F 12:00:00')
  second=$(date -u -d '+3 days' '+%F 12:00:00')
  apply_ctr_config "$(ctr_part_app "$DIGEST_V1" v1), backup(\"data\", [\"$CTR_DATA_DIR\"], \"/srv/backups\", \"$first\")" || return
  services_live v1 "$first" && trusted || return
  before=$(system) || return
  apply_ctr_config "$(ctr_part_app "$DIGEST_V2" v2), backup(\"data\", [\"$CTR_DATA_DIR\"], \"/srv/backups\", \"$second\")" || return
  services_live v2 "$second" || return
  trial=$(system) || return
  [[ $trial != "$before" && $(default) == "$trial" ]] || return 1
  # Only after the new system passed its own check. The old image must work offline.
  in_vm 'sudo test -s /run/agos-guard/trial.json && sudo systemctl stop agos-ctr-reg.service' || return
  later 'sleep 1; systemctl stop sshd.service' || return
  comes_back 90 && sshd_starts && as_before "$before" || return
  went_back | grep -F "$trial went back to $before: " || return
  in_vm '! systemctl is-active --quiet agos-ctr-reg.service' && services_live v1 "$first"
}

tests() {
  like_a_machine
  expect - "the guard restores the old container offline and the previous backup timer" whole services_go_back
}
