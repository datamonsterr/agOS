# shellcheck shell=bash disable=SC2154
# Keys that a service sees in /run/agos/keys. Only the VM gets these test values.
# shellcheck source=dev/tests/keys.bash
. dev/tests/keys.bash

keyport='Service { name: "keyport", run: "cat \"$$CREDENTIALS_DIRECTORY/demo.key\" >seen.tmp && mv -f seen.tmp seen; exec python3 -m http.server 18099 --bind 127.0.0.1 --directory /etc/agos", packages: ["python3"], open_ports: [18099], keys: ["demo.key"] }'
keypath='Service { name: "keypath", run: "cat \"$$CREDENTIALS_DIRECTORY/demo.key\" >seen.tmp && mv -f seen.tmp seen; echo path >>runs", when: .OnChange { path: "/run/agos-key-watch/flag" }, keys: ["demo.key"] }'
envkey='Service { name: "envkey", run: "printf '\''%s'\'' \"$$MY_KEY_VAR\" >seen.tmp && mv -f seen.tmp seen; exec sleep infinity", keys: ["env.key"], more: "[Service]\nEnvironmentFile=/run/agos/keys/env.key\n" }'

no_needle_in_files() { # NEEDLE PATH...
  local needle=$1 rc=0
  shift
  grep -qF -- "$needle" "$@" || rc=$?
  case $rc in
    1) return 0 ;;
    0) echo "found secret value in $*"; return 1 ;;
    *) echo "grep failed with exit $rc on $*"; return 1 ;;
  esac
}

no_needle_in_vm_paths() { # NEEDLE PATH...
  local needle=$1
  shift
  printf '%s' "$needle" | in_vm "sudo bash -c 'set -euo pipefail
needle=\$(cat)
rc=0
grep -rqF -- \"\$needle\" \"\$@\" || rc=\$?
case \$rc in
  1) exit 0 ;;
  0) echo \"found secret value in \$*\"; exit 1 ;;
  *) echo \"grep failed with exit \$rc on \$*\"; exit 1 ;;
esac' _ $(printf '%q ' "$@")"
}

no_needle_in_vm_journal() { # NEEDLE
  printf '%s' "$1" | in_vm "sudo bash -c 'set -euo pipefail
needle=\$(cat)
jlog=\$(mktemp -p /run agos-jlog-XXXXXX)
trap \"rm -f \\\$jlog\" EXIT
journalctl -b --no-pager >\"\$jlog\"
rc=0
grep -qF -- \"\$needle\" \"\$jlog\" || rc=\$?
case \$rc in
  1) exit 0 ;;
  0) echo \"found secret value in journal\"; exit 1 ;;
  *) echo \"grep failed with exit \$rc on journal\"; exit 1 ;;
esac'"
}

missing_key_waits_and_check_names_both() {
  local check_out jlog_hook
  require_keys_dir || return
  in_vm 'sudo rm -rf /run/agos-key-watch && sudo install -d -m 1777 /run/agos-key-watch' || return
  drop_key demo.key || return
  drop_key other.key || return
  config_keys "$steady, $keysvc, $keyport, $keysock, $keypath" >"$state/apply-missing" 2>&1 || {
    echo "change with missing key was refused or rolled back"
    tail -n 20 "$state/apply-missing"
    return 1
  }
  never_started keysvc keyport keysock.service keypath.service || return
  in_vm 'sudo test ! -e /var/lib/keysvc/runs && sudo test ! -e /var/lib/keysock/runs && sudo test ! -e /var/lib/keypath/runs' || { echo "a waiting service ran without its key"; return 1; }
  in_vm '[[ $(systemctl is-active keysock.socket 2>/dev/null || true) != active && $(systemctl is-active keypath.path 2>/dev/null || true) != active ]]' || { echo "socket or path started without its key"; return 1; }
  in_vm 'echo trigger >/run/agos-key-watch/flag && sleep 1' || return
  never_started keypath.service || return
  jlog_hook=$(in_vm 'sudo journalctl -b -o cat --no-pager') || return
  no_match_text "$jlog_hook" "AGOS_HOOK_KEYSVC_MISSING" "journal" || return
  check_out=$(in_vm 'sudo agos-check') || { echo "agos-check failed with missing key"; return 1; }
  check_names_pair "$check_out" keysvc demo.key || return
  check_names_pair "$check_out" keyport demo.key || return
  check_names_pair "$check_out" keysock demo.key || return
  check_names_pair "$check_out" keypath demo.key || return
  local condition='ConditionPathExists=/run/agos/keys/demo.key' load='LoadCredential=demo.key:/run/agos/keys/demo.key'
  check_unit_has_lines keysvc.service "$load" "$condition" || return
  check_unit_has_lines keyport.service "$load" "$condition" || return
  check_unit_has_lines keysock.socket "$condition" || return
  check_unit_has_lines keypath.path "$condition" || return
}

key_arrives_and_service_starts_within_5s() {
  local check_out rc=0
  require_keys_dir || return
  in_vm 'systemctl cat keysvc.service >/dev/null 2>&1' || { echo "keysvc is not configured (missing-key apply failed)"; return 1; }
  in_vm 'sudo rm -f /var/lib/keysock/runs /var/lib/keypath/runs /var/lib/keysock/seen /var/lib/keypath/seen' || return
  put_key demo.key harbor-lantern-one || return
  wait_for_seen keysvc harbor-lantern-one 5 || return
  wait_for_seen keyport harbor-lantern-one 5 || return
  in_vm 'for ((i = 0; i < 30; i++)); do
      if curl -fsS --max-time 1 http://127.0.0.1:18099/version | cmp -s - /etc/agos/version; then exit 0; fi
      sleep 0.1
    done
    echo "keyport did not serve on 18099 within 3s"
    exit 1' || return
  wait_for_state keysock.socket active || return
  wait_for_state keypath.path active || return
  in_vm 'sleep 0.5' || return
  never_started keysock.service keypath.service || return
  in_vm 'sudo test ! -e /var/lib/keysock/runs && sudo test ! -e /var/lib/keypath/runs' || { echo "keysock or keypath service started on key arrival before a trigger"; return 1; }
  in_vm 'cat /run/agos/keys/demo.key >/dev/null 2>&1' || rc=$?
  [[ $rc != 0 && $rc != 255 ]] || { echo "agent could read /run/agos/keys/demo.key directly (rc=$rc)"; return 1; }
  check_out=$(in_vm 'sudo agos-check') || { echo "agos-check failed after demo.key arrived"; return 1; }
  no_match_text "$check_out" "demo.key" "agos-check" || return
  in_vm 'exec 3<>/dev/tcp/127.0.0.1/18098 && exec 3<&- 3>&-' || { echo "could not connect to keysock on 18098"; return 1; }
  wait_for_file /var/lib/keysock/runs 5 || return
  wait_for_seen keysock harbor-lantern-one 5 || return
  in_vm 'echo after-arrival >/run/agos-key-watch/flag' || return
  wait_for_file /var/lib/keypath/runs 5 || return
  wait_for_seen keypath harbor-lantern-one 5 || return
}

job_waits_for_next_time() {
  local now t1 t2 t1_cal t2_cal job rem1 rem2 check_out
  require_keys_dir || return
  drop_key job.key || return
  now=$(in_vm date -u +%s) || return
  t1=$((now + 7))
  t2=$((now + 17))
  t1_cal=$(date -u -d "@$t1" '+%Y-%m-%d %H:%M:%S')
  t2_cal=$(date -u -d "@$t2" '+%Y-%m-%d %H:%M:%S')
  job="Service { name: \"keyjob\", run: \"cat \\\"\$\$CREDENTIALS_DIRECTORY/job.key\\\" >seen.tmp && mv -f seen.tmp seen; echo ran >>runs\", when: .At { calendar: \"$t1_cal\" }, keys: [\"job.key\"], more: \"[Timer]\\nOnCalendar=$t2_cal\\n\" }"
  config_keys "$steady, $keysvc, $job" >/dev/null || { echo "apply with missing job.key failed"; return 1; }
  rem1=$((t1 - $(in_vm date -u +%s)))
  ((rem1 >= 1)) || { echo "first timer fired before apply finished (remaining=${rem1}s)"; return 1; }
  never_started keyjob.service || return
  in_vm "while ((\$(date -u +%s) < $((t1 + 2)))); do sleep 0.2; done" || return
  never_started keyjob.service || return
  in_vm 'sudo test ! -e /var/lib/keyjob/runs' || { echo "keyjob ran while job.key was missing"; return 1; }
  check_out=$(in_vm 'sudo agos-check') || { echo "agos-check counted missing-key job as failed"; return 1; }
  check_names_pair "$check_out" keyjob job.key || return
  put_key job.key harbor-lantern-job-1 || return
  rem2=$((t2 - $(in_vm date -u +%s)))
  ((rem2 >= 4)) || { echo "too little time left before second timer (remaining=${rem2}s)"; return 1; }
  in_vm 'sleep 2' || return
  never_started keyjob.service || return
  in_vm 'sudo test ! -e /var/lib/keyjob/runs' || { echo "keyjob ran immediately when job.key arrived"; return 1; }
  wait_for_seen keyjob harbor-lantern-job-1 $((rem2 + 4)) || return
  in_vm '[[ $(sudo wc -l < /var/lib/keyjob/runs) == 1 ]]' || { echo "keyjob did not run exactly once at its next time"; return 1; }
}

env_file_key_as_variable() {
  local check_out
  require_keys_dir || return
  drop_key env.key || return
  config_keys "$steady, $envkey" >/dev/null || { echo "apply with missing env.key failed"; return 1; }
  never_started envkey || return
  check_out=$(in_vm 'sudo agos-check') || { echo "agos-check failed with missing env.key"; return 1; }
  check_names_pair "$check_out" envkey env.key || return
  put_key env.key $'MY_KEY_VAR=harbor-lantern-env-1\n' || return
  wait_for_seen envkey harbor-lantern-env-1 5 || return
  put_key env.key $'MY_KEY_VAR=harbor-lantern-env-2\n' || return
  wait_for_seen envkey harbor-lantern-env-2 5 || return
}

key_example() {
  local example check_out
  example=$(sed -n '/^### Service keys$/,/^```$/p' docs/src/content/docs/reference/config-schema.md |
    sed '1,/^```blood$/d; $d') || return
  put_key token harbor-lantern-first || return
  drop_key client.env || return
  config_keys "$example" || return
  check_out=$(in_vm 'sudo agos check') || return
  check_names_pair "$check_out" key-check client.env || return
  in_vm 'sudo systemctl start key-check' || return
  never_started key-check || return
  put_key client.env $'TOKEN=harbor-lantern-first\n' || return
  never_started key-check || return
  in_vm 'sudo systemctl start key-check' || return
  put_key token harbor-lantern-second || return
  in_vm '! sudo systemctl start key-check && [[ $(systemctl show -P ExecMainStatus key-check) == 1 ]]' ||
    { echo "key-check did not report the mismatch"; return 1; }
  put_key client.env $'TOKEN=harbor-lantern-second\n' || return
  in_vm 'sudo systemctl start key-check'
}

key_pids() { in_vm systemctl show -P MainPID keysvc otherkey steady | paste -sd' '; }

new_value_restarts_only_users_of_that_key() {
  local pids pid_k1 pid_k2 pid_k3 pid_o1 pid_o2 pid_o3 pid_s1 pid_s2 pid_s3
  require_keys_dir || return
  put_key other.key harbor-lantern-other || return
  put_key demo.key harbor-lantern-one || return
  config_keys "$steady, $keysvc, $otherkey" >/dev/null || return
  wait_for_seen keysvc harbor-lantern-one 5 || return
  wait_for_seen otherkey harbor-lantern-other 5 || return
  pids=$(key_pids) || return
  read -r pid_k1 pid_o1 pid_s1 <<<"$pids"
  [[ $pid_k1 -gt 0 && $pid_o1 -gt 0 && $pid_s1 -gt 0 ]] || { echo "bad PIDs: keysvc=$pid_k1 otherkey=$pid_o1 steady=$pid_s1"; return 1; }
  put_key demo.key harbor-lantern-two || return
  wait_for_seen keysvc harbor-lantern-two 5 || return
  in_vm sleep 0.5 || return
  pids=$(key_pids) || return
  read -r pid_k2 pid_o2 pid_s2 <<<"$pids"
  echo "--    new value PIDs: keysvc $pid_k1->$pid_k2 otherkey $pid_o1->$pid_o2 steady $pid_s1->$pid_s2"
  [[ $pid_k2 -gt 0 && $pid_k2 != "$pid_k1" ]] || { echo "keysvc PID did not change on new value: $pid_k1 -> $pid_k2"; return 1; }
  [[ $pid_o2 == "$pid_o1" ]] || { echo "otherkey PID changed: $pid_o1 -> $pid_o2"; return 1; }
  [[ $pid_s2 == "$pid_s1" ]] || { echo "steady PID changed: $pid_s1 -> $pid_s2"; return 1; }
  put_key demo.key harbor-lantern-two || return
  wait_for_pid_change keysvc "$pid_k2" 5 || return
  in_vm sleep 0.5 || return
  pids=$(key_pids) || return
  read -r pid_k3 pid_o3 pid_s3 <<<"$pids"
  echo "--    same value PIDs: keysvc $pid_k2->$pid_k3 otherkey $pid_o2->$pid_o3 steady $pid_s2->$pid_s3"
  [[ $pid_k3 -gt 0 && $pid_k3 != "$pid_k2" ]] || { echo "keysvc PID did not change on same value: $pid_k2 -> $pid_k3"; return 1; }
  [[ $pid_o3 == "$pid_o2" ]] || { echo "otherkey PID changed on same value: $pid_o2 -> $pid_o3"; return 1; }
  [[ $pid_s3 == "$pid_s2" ]] || { echo "steady PID changed on same value: $pid_s2 -> $pid_s3"; return 1; }
}

two_rapid_values_keep_the_last() {
  local gap sleep_s gap_ms settle
  require_keys_dir || return
  for gap in 20 100 200 400; do
    printf -v sleep_s '0.%03d' "$gap"
    gap_ms=$(in_vm "sudo bash -s -- '$gap' '$sleep_s'" <<'SH'
set -euo pipefail
gap=$1
sleep_s=$2
t1=$(mktemp -p /run agos-key-XXXXXX)
t2=$(mktemp -p /run agos-key-XXXXXX)
trap 'rm -f "$t1" "$t2"' EXIT
# Write t2 first so its mtime is strictly older than t1 while its ctime after mv is newer.
printf '%s' "harbor-lantern-r${gap}-b" >"$t2"
sleep 0.01
printf '%s' "harbor-lantern-r${gap}-a" >"$t1"
chmod 0600 "$t1" "$t2"
[[ $t1 -nt $t2 ]] || { echo "expected t1 mtime newer than t2" >&2; exit 1; }
s=${EPOCHREALTIME/./}
mv -f "$t1" /run/agos/keys/demo.key
sleep "$sleep_s"
mv -f "$t2" /run/agos/keys/demo.key
echo $(((${EPOCHREALTIME/./} - s) / 1000))
SH
    ) || return
    echo "--    two writes gap target=${gap}ms actual=${gap_ms}ms"
    if ((gap == 20)); then
      [[ -n $gap_ms && $gap_ms -lt 100 ]] || { echo "first two writes took ${gap_ms}ms (>= 100ms)"; return 1; }
    fi
    wait_for_seen keysvc "harbor-lantern-r${gap}-b" 5 || return
    settle=0.5
    ((gap != 400)) || settle=1
    [[ $(in_vm "sleep $settle && sudo cat /var/lib/keysvc/seen") == "harbor-lantern-r${gap}-b" ]] || {
      echo "keysvc did not keep last value harbor-lantern-r${gap}-b"
      return 1
    }
  done
}

restart_without_key_then_with_it() {
  local check_out
  require_keys_dir || return
  config_keys "$steady, $keysvc, $otherkey" >/dev/null || { echo "could not set default config before restart"; return 1; }
  # halt cuts the power. Persist the deletion so an old marker cannot look like a new run.
  in_vm 'sudo rm -f /var/lib/keysvc/seen /var/lib/otherkey/seen && sync -f /var/lib' || return
  halt
  up "$(<"$state/vm")" || return
  require_keys_dir || return
  in_vm 'sudo test ! -e /run/agos/keys/demo.key' || { echo "/run/agos/keys/demo.key survived restart"; return 1; }
  never_started keysvc otherkey || return
  in_vm 'sudo test ! -e /var/lib/keysvc/seen' || { echo "keysvc wrote seen without demo.key after restart"; return 1; }
  check_out=$(in_vm 'sudo agos-check') || { echo "agos-check failed after restart without key"; return 1; }
  check_names_pair "$check_out" keysvc demo.key || return
  check_names_pair "$check_out" otherkey other.key || return
  put_key demo.key harbor-lantern-after-boot || return
  wait_for_seen keysvc harbor-lantern-after-boot 5 || return
  check_out=$(in_vm 'sudo agos-check') || { echo "agos-check failed after demo.key arrived post-restart"; return 1; }
  no_match_text "$check_out" "demo.key" "agos-check after demo.key arrived" || return
  check_names_pair "$check_out" otherkey other.key || return
}

secret_value_not_in_units_store_journal_or_messages() {
  local canary canary_svc cur prefix rc=0
  canary=harbor-lantern-canary-7419
  require_keys_dir || return
  drop_key canary.key || return
  canary_svc='Service { name: "canary", run: "len=$$(wc -c <\"$$CREDENTIALS_DIRECTORY/canary.key\"); echo \"$$len\" >len; sleep 0.7; exit 7", keys: ["canary.key"], on_fail: "echo \"AGOS_HOOK_CANARY_RAN len=$$(wc -c <\"$$CREDENTIALS_DIRECTORY/canary.key\")\"", more: "[Service]\nRestart=no\n" }'
  config_keys "$steady, $canary_svc" >"$state/canary-apply" 2>&1 || { echo "apply with missing canary.key failed"; tail -n 15 "$state/canary-apply"; return 1; }
  put_key canary.key "$canary" || return
  in_vm 'for ((i = 0; i < 60; i++)); do
      if sudo journalctl -b -o cat --no-pager | grep -q "^AGOS_HOOK_CANARY_RAN "; then exit 0; fi
      sleep 0.1
    done
    echo "canary did not crash and call on_fail"; exit 1' || return
  in_vm '[[ $(sudo cat /var/lib/canary/len) == 26 ]]' || { echo "canary did not read expected 26-byte key"; return 1; }
  in_vm 'sudo journalctl -b -o cat --no-pager | grep -Fx "AGOS_HOOK_CANARY_RAN len=26"' || { echo "on_fail did not read expected 26-byte key"; return 1; }
  in_vm 'sudo agos-check' >"$state/canary-check" 2>&1 || rc=$?
  if [[ $rc != 1 ]] || ! grep -qF 'canary.service does not run' "$state/canary-check"; then
    echo "agos-check did not report the failed canary service"
    return 1
  fi
  in_vm 'sudo systemctl reset-failed canary 2>/dev/null || true' || return
  cur=$(system) || return
  no_needle_in_files "$canary" "$state/canary-apply" "$state/canary-check" || return
  # Search text and binary files. An unreadable path must also fail the check.
  in_vm 'sudo rm -rf /run/agos-needle-probe && sudo install -d -m 0700 /run/agos-needle-probe' || return
  for prefix in '' '\0'; do
    printf '%b%s' "$prefix" "$canary" | in_vm 'sudo tee /run/agos-needle-probe/planted >/dev/null' || return
    rc=0
    no_needle_in_vm_paths "$canary" /run/agos-needle-probe >/dev/null 2>&1 || rc=$?
    [[ $rc == 1 ]] || { echo "path search missed a planted value (rc=$rc)"; return 1; }
  done
  in_vm 'sudo rm -rf /run/agos-needle-probe' || return
  rc=0
  no_needle_in_vm_paths "$canary" /run/agos-needle-missing >/dev/null 2>&1 || rc=$?
  [[ $rc == 1 ]] || { echo "path search passed on a missing path (rc=$rc)"; return 1; }
  no_needle_in_vm_paths "$canary" "$cur/" /etc/systemd || return
  if in_vm 'sudo test -e /run/agos-activate.log'; then
    no_needle_in_vm_paths "$canary" /run/agos-activate.log || return
  fi
  no_needle_in_vm_journal "$canary" || return
}

tests() {
  expect - "without the key the change is kept, service waits, on_fail is quiet, and agos check names both" missing_key_waits_and_check_names_both
  expect - "when the key arrives services, socket and path start within 5 s, and triggered services run" key_arrives_and_service_starts_within_5s
  expect - "a job whose time comes while missing skips it, stays ok, and runs at its next time" job_waits_for_next_time
  expect - "a key read via EnvironmentFile gives the service its variable and updates on change" env_file_key_as_variable
  expect U30 "the reference service reads a file and a variable by name and sees both replacements" key_example
  expect - "a new value or the same value changes the PID of who uses it and of nobody else" new_value_restarts_only_users_of_that_key
  expect - "two new values within 0.1 s and across restart gaps leave the last one running" two_rapid_values_keep_the_last
  expect - "a restart without the key waits, then runs when the key arrives" restart_without_key_then_with_it
  expect - "the key value is in no unit, store path, journal or message, also after on_fail" secret_value_not_in_units_store_journal_or_messages
}
