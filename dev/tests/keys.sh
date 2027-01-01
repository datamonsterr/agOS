# shellcheck shell=bash disable=SC2154
# Keys that a service sees in /run/agos/keys. Only the VM gets these test values.
try=$state/try
steady='Service { name: "steady", run: "exec sleep infinity" }'
otherkey='Service { name: "otherkey", run: "cat \"$$CREDENTIALS_DIRECTORY/other.key\" >seen.tmp && mv -f seen.tmp seen; exec sleep infinity", keys: ["other.key"] }'
keysvc='Service { name: "keysvc", run: "cat \"$$CREDENTIALS_DIRECTORY/demo.key\" >seen.tmp && mv -f seen.tmp seen; echo started >>runs; exec sleep infinity", keys: ["demo.key"], on_fail: "echo AGOS_HOOK_KEYSVC_MISSING" }'
keyport='Service { name: "keyport", run: "cat \"$$CREDENTIALS_DIRECTORY/demo.key\" >seen.tmp && mv -f seen.tmp seen; exec python3 -m http.server 18099 --bind 127.0.0.1 --directory /etc/agos", packages: ["python3"], open_ports: [18099], keys: ["demo.key"] }'
keysock='Service { name: "keysock", run: "cat \"$$CREDENTIALS_DIRECTORY/demo.key\" >seen.tmp && mv -f seen.tmp seen; echo sock >>runs; exec sleep infinity", when: .OnConnect {}, open_ports: [18098], keys: ["demo.key"] }'
keypath='Service { name: "keypath", run: "cat \"$$CREDENTIALS_DIRECTORY/demo.key\" >seen.tmp && mv -f seen.tmp seen; echo path >>runs", when: .OnChange { path: "/run/agos-key-watch/flag" }, keys: ["demo.key"] }'
envkey='Service { name: "envkey", run: "printf '\''%s'\'' \"$$MY_KEY_VAR\" >seen.tmp && mv -f seen.tmp seen; exec sleep infinity", keys: ["env.key"], more: "[Service]\nEnvironmentFile=/run/agos/keys/env.key\n" }'
trapsig='Service { name: "trapsig", run: "trap '\''exit 1'\'' TERM; cat \"$$CREDENTIALS_DIRECTORY/demo.key\" >seen.tmp && mv -f seen.tmp seen; sleep infinity & wait $$!", keys: ["demo.key"], on_fail: "echo AGOS_HOOK_TRAPSIG_RAN" }'

config_keys() { # SERVICES (Blood list items)
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn my_services() -> Vec<Service> { [$1] }
EOF
  sed -i '0,/open_ports: .*/s//open_ports: [], services: my_services()/' "$try/config/machines.blood"
  apply "$try"
}

require_keys_dir() {
  local owner_mode
  owner_mode=$(in_vm 'sudo test -d /run/agos/keys && sudo stat -c %U:%a /run/agos/keys') ||
    { echo "/run/agos/keys does not exist"; return 1; }
  [[ $owner_mode == root:700 ]] || { echo "/run/agos/keys is $owner_mode (want root:700)"; return 1; }
}

put_key() { # NAME VALUE
  printf '%s' "$2" | in_vm "sudo bash -c 'set -euo pipefail
    [[ -d /run/agos/keys ]] || { echo \"/run/agos/keys does not exist\"; exit 1; }
    tmp=\$(mktemp -p /run agos-key-XXXXXX)
    trap \"rm -f \\\$tmp\" EXIT
    cat >\"\$tmp\"
    chmod 0600 \"\$tmp\"
    mv -f \"\$tmp\" \"/run/agos/keys/$1\"'"
}

drop_key() { # NAME
  in_vm "sudo rm -f '/run/agos/keys/$1'"
}

never_started() { # UNIT...
  in_vm "for unit in $*; do
    ts=\$(systemctl show -P ExecMainStartTimestampMonotonic \"\$unit\") || exit 1
    [[ \$ts == 0 ]] || { echo \"\$unit ExecMainStartTimestampMonotonic=\$ts (expected 0)\"; exit 1; }
  done"
}

system() { in_vm readlink /run/current-system; }

check_names_pair() { # TEXT SERVICE KEY
  awk -v svc="$2" -v key="$3" '
    index($0, key) > 0 && ($0 ~ ("(^|[^A-Za-z0-9_-])" svc "(\\.(service|socket|path|timer))?([^A-Za-z0-9_-]|$)")) { found = 1 }
    END { exit found ? 0 : 1 }
  ' <<<"$1" || {
    echo "agos-check has no single line naming both $2 and $3:"
    echo "$1"
    return 1
  }
}

no_match_text() { # TEXT NEEDLE LABEL
  local rc=0
  grep -qF -- "$2" <<<"$1" || rc=$?
  case $rc in
    1) return 0 ;;
    0) echo "$3 unexpectedly contained $2"; return 1 ;;
    *) echo "grep failed with exit $rc checking $3"; return 1 ;;
  esac
}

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

wait_for_seen() { # SERVICE WANT TIMEOUT_SECS
  local svc=$1 want=$2 secs=$3
  in_vm "for ((i = 0; i < $((secs * 10)); i++)); do
      if sudo test -e '/var/lib/$svc/seen' && [[ \$(sudo cat '/var/lib/$svc/seen') == '$want' ]]; then exit 0; fi
      sleep 0.1
    done
    echo '$svc did not see $want within ${secs}s (has: '\$(sudo cat '/var/lib/$svc/seen' 2>/dev/null || echo missing)')'
    exit 1"
}

wait_for_state() { # UNIT STATE [PROPERTY]
  local unit=$1 want=$2 property=${3:-ActiveState}
  in_vm "for ((i = 0; i < 50; i++)); do
      got=\$(systemctl show -P '$property' '$unit') || exit 1
      [[ \$got != '$want' ]] || exit 0
      sleep 0.1
    done
    echo '$unit did not reach $property=$want (got: '\$got')'
    exit 1"
}

wait_for_file() { # PATH TIMEOUT_SECS
  local path=$1 secs=$2
  in_vm "for ((i = 0; i < $((secs * 10)); i++)); do
      if sudo test -s '$path'; then exit 0; fi
      sleep 0.1
    done
    echo '$path was not written within ${secs}s'
    exit 1"
}

wait_for_pid_change() { # UNIT OLD_PID TIMEOUT_SECS
  local unit=$1 old=$2 secs=$3
  in_vm "for ((i = 0; i < $((secs * 10)); i++)); do
      pid=\$(systemctl show -P MainPID '$unit') || exit 1
      if [[ \$pid -gt 0 && \$pid != '$old' ]]; then exit 0; fi
      sleep 0.1
    done
    echo '$unit PID did not change from $old within ${secs}s (now: '\$(systemctl show -P MainPID '$unit')')'
    exit 1"
}

check_unit_has_lines() { # UNIT LINE...
  local unit=$1 line text
  shift
  text=$(in_vm "systemctl cat '$unit'") || { echo "could not read $unit"; return 1; }
  for line in "$@"; do
    grep -qxF -- "$line" <<<"$text" || { echo "$unit lacks line: $line"; return 1; }
  done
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

key_arrives_before_check() {
  # Make the delivery part of the switch, after the condition failed and before agos-check.
  local deliver='Service {
    name: "deliver", user: .Root,
    run: "until [ \"$$(systemctl show -P ConditionResult keysvc)\" = no ]; do sleep 0.05; done; mv /run/agos-key-for-switch /run/agos/keys/demo.key",
    more: "[Service]\nType=oneshot\nRemainAfterExit=yes\nRestart=no\nTimeoutStartSec=5s\n"
  }'
  drop_key demo.key || return
  printf %s harbor-lantern-in-switch | in_vm 'sudo sh -c "umask 077; cat >/run/agos-key-for-switch"' || return
  config_keys "$steady, $keysvc, $deliver" || return
  wait_for_seen keysvc harbor-lantern-in-switch 5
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

key_during_watcher_exit() {
  # Move the last file after the watcher's final scan, while the path is still disarmed.
  in_vm 'sudo bash -s' <<'SH'
set -euo pipefail
dir=/run/systemd/system/agos-keys.service.d
tmp=$(mktemp -d -p /run)
mkdir "$dir"
trap 'rm -rf "$dir" "$tmp"; systemctl daemon-reload' EXIT
cat >"$dir/late-key.conf" <<UNIT
[Service]
ExecStartPost=/bin/sh -c 'if test -f $tmp/last; then mv $tmp/last /run/agos/keys/demo.key; fi'
UNIT
systemctl daemon-reload
umask 077
printf %s harbor-lantern-last >"$tmp/last"
printf %s harbor-lantern-first >"$tmp/first"
mv "$tmp/first" /run/agos/keys/demo.key
for ((i = 0; i < 50; i++)); do
  if [[ ! -e $tmp/last && $(</var/lib/keysvc/seen) == harbor-lantern-last ]]; then exit 0; fi
  sleep 0.1
done
[[ $(</run/agos/keys/demo.key) == harbor-lantern-last ]] || { echo "the final rename did not run"; exit 1; }
echo "the last key was missed when the watcher exited"
exit 1
SH
}

failed_start_does_not_block_rotation() {
  local broken='Service {
    name: "bad-start", run: "exit 1", keys: ["demo.key"],
    more: "[Service]\nType=oneshot\nRestart=no\n"
  }'
  drop_key demo.key || return
  config_keys "$steady, $keysvc, $broken" >/dev/null || return
  in_vm 'systemctl is-active --quiet keysvc && [[ $(systemctl show -P ConditionResult bad-start) == no ]]' || return
  put_key demo.key harbor-lantern-replacement || return
  wait_for_seen keysvc harbor-lantern-replacement 5 || return
  wait_for_state bad-start failed || return
  in_vm 'sudo systemctl reset-failed bad-start' || return
  wait_for_state agos-keys.service inactive
}

key_during_start() {
  local starting='Service {
    name: "starting", when: .OnDemand, keys: ["demo.key"],
    run: "cat \"$$CREDENTIALS_DIRECTORY/demo.key\" >seen; sleep 3; systemd-notify --ready; exec sleep infinity",
    more: "[Service]\nType=notify\nNotifyAccess=all\n"
  }'
  local retry='Service {
    name: "retrykey", keys: ["retry.key"],
    run: "test -s \"$$CREDENTIALS_DIRECTORY/retry.key\" || exit 1; cat \"$$CREDENTIALS_DIRECTORY/retry.key\" >seen; exec sleep infinity",
    more: "[Service]\nRestartSec=30s\n"
  }'
  local slow='Service {
    name: "slowkey", keys: ["slow.key"], run: "exec sleep 30",
    more: "[Service]\nType=oneshot\nRestart=no\n"
  }'
  config_keys "$steady, $starting, $retry, $slow, $keysock" || return
  in_vm 'sudo systemctl --no-block start starting' || return
  wait_for_seen starting harbor-lantern-replacement 5 || return
  in_vm '[[ $(systemctl show -P ActiveState starting) == activating ]]' || return
  put_key demo.key harbor-lantern-start || return
  wait_for_seen starting harbor-lantern-start 5
}

key_during_retry() {
  put_key retry.key '' || return
  wait_for_state retrykey auto-restart SubState || return
  put_key retry.key harbor-lantern-retry || return
  wait_for_seen retrykey harbor-lantern-retry 5
}

slow_start_releases_lock() {
  local pid rc=0
  put_key slow.key harbor-lantern-slow || return
  wait_for_state slowkey activating || return
  pid=$(in_vm 'systemctl show -P MainPID slowkey') || return
  put_key slow.key harbor-lantern-again || return
  in_vm "sudo flock -w 2 /run/agos-activate.lock true && sleep 0.5 &&
    [[ $pid -gt 0 && \$(systemctl show -P MainPID slowkey) == $pid ]]" || rc=1
  in_vm 'sudo systemctl stop slowkey' || return
  ((rc == 0)) || { echo "the key watcher blocked a switch or restarted a running oneshot"; return 1; }
}

failed_socket_resumes() {
  drop_key demo.key || return
  in_vm 'exec 3<>/dev/tcp/127.0.0.1/18098 && exec 3<&- 3>&-' || return
  wait_for_state keysock.socket failed || return
  put_key demo.key harbor-lantern-socket || return
  wait_for_state keysock.socket active || return
  in_vm '[[ $(systemctl show -P ActiveState keysock.service) == inactive ]] &&
    exec 3<>/dev/tcp/127.0.0.1/18098 && exec 3<&- 3>&-' || return
  wait_for_seen keysock harbor-lantern-socket 5
}

key_update_with_trap_term_skips_on_fail() {
  local pid1 pid2 jlog_hook
  require_keys_dir || return
  put_key demo.key harbor-lantern-trap-old || return
  config_keys "$steady, $trapsig" >/dev/null || { echo "apply with trapsig failed"; return 1; }
  wait_for_seen trapsig harbor-lantern-trap-old 5 || return
  pid1=$(in_vm systemctl show -P MainPID trapsig) || return
  [[ $pid1 -gt 0 ]] || { echo "bad trapsig PID: $pid1"; return 1; }
  put_key demo.key harbor-lantern-trap-new || return
  wait_for_seen trapsig harbor-lantern-trap-new 5 || return
  wait_for_pid_change trapsig "$pid1" 5 || return
  in_vm sleep 1.5 || return
  jlog_hook=$(in_vm 'sudo journalctl -b -o cat --no-pager') || return
  no_match_text "$jlog_hook" "AGOS_HOOK_TRAPSIG_RAN" "journal after key restart" || return
  # A crash without the key must skip the hook and leave its hourly allowance intact.
  drop_key demo.key || return
  in_vm 'sudo bash -s' <<'SH' || return
set -euo pipefail
hook=agos-failed@trapsig.service
before=$(systemctl show -P ConditionTimestampMonotonic "$hook")
pid=$(systemctl show -P MainPID trapsig)
((pid > 0))
kill -TERM "$pid"
for ((i = 0; i < 50; i++)); do
  if (( $(systemctl show -P ConditionTimestampMonotonic "$hook") > before )); then
    [[ $(systemctl show -P ConditionResult "$hook") == no && ! -e /run/agos-hour-trapsig ]] || exit 1
    [[ $(systemctl show -P Result "$hook") == success ]] ||
      { echo "the hook tried to load the missing key"; exit 1; }
    exit 0
  fi
  sleep 0.1
done
echo "systemd did not check the failure hook"
exit 1
SH
  put_key demo.key harbor-lantern-trap-returned || return
  wait_for_seen trapsig harbor-lantern-trap-returned 5 || return
  pid2=$(in_vm systemctl show -P MainPID trapsig) || return
  [[ $pid2 -gt 0 ]] || { echo "bad trapsig PID: $pid2"; return 1; }
  in_vm "sudo kill -TERM '$pid2'" || return
  in_vm 'for ((i = 0; i < 50; i++)); do
      if sudo journalctl -b -o cat --no-pager | grep -qxF "AGOS_HOOK_TRAPSIG_RAN"; then exit 0; fi
      sleep 0.1
    done
    echo "on_fail did not run when trapsig exited 1 on TERM outside agos-keys"
    exit 1' || return
  in_vm 'sudo systemctl reset-failed trapsig 2>/dev/null || true' || return
}

waiting_during_base_switch() {
  # Ask the real switch program what it would do if the watcher command changed.
  in_vm 'sudo bash -s' <<'SH'
set -euo pipefail
next=$(mktemp -d)
trap 'rm -rf "$next"' EXIT
cur=/run/current-system
units=$next/etc/systemd/system
mkdir -p "$units"
ln -s "$cur/init-interface-version" "$next"
ln -s "$cur/etc/fstab" "$next/etc"
ln -s "$cur/etc/systemd/system.conf" "$next/etc/systemd"
ln -s "$cur"/etc/systemd/system/* "$units"
rm "$units/agos-keys.service"
sed 's|^ExecStart=|ExecStart=/run/current-system/sw/bin/env |' "$cur/etc/systemd/system/agos-keys.service" >"$units/agos-keys.service"
sed "s|^export TOPLEVEL=.*|export TOPLEVEL=$next|" "$cur/bin/switch-to-configuration" >"$next/switch"
exec 9>/run/agos-activate.lock
flock 9
systemctl --no-block start agos-keys.service
for ((i = 0; i < 50; i++)); do
  [[ $(systemctl show -P MainPID agos-keys.service) == 0 ]] || break
  sleep 0.1
done
[[ $(systemctl show -P ActiveState agos-keys.service) == activating ]]
plan=$(bash "$next/switch" dry-activate 9>&- 2>&1) || { echo "$plan"; exit 1; }
grep -F agos-keys.service <<<"$plan"
grep -q '^would NOT stop .*agos-keys\.service' <<<"$plan"
SH
}

key_arrives_during_switch_waits_for_shared_lock() {
  require_keys_dir || return
  put_key demo.key harbor-lantern-lock-0 || return
  config_keys "$steady, $keysvc" >/dev/null || return
  wait_for_seen keysvc harbor-lantern-lock-0 5 || return
  # Exclusive lock blocks agos-keys.service until the switch finishes.
  in_vm 'sudo bash -s' <<'SH' || return
set -euo pipefail
flock -x /run/agos-activate.lock sleep 2.5 &
holder=$!
sleep 0.2
tmp=$(mktemp -p /run agos-key-XXXXXX)
trap 'rm -f "$tmp"' EXIT
printf '%s' harbor-lantern-lock-x >"$tmp"
chmod 0600 "$tmp"
mv -f "$tmp" /run/agos/keys/demo.key
sleep 1
got=$(cat /var/lib/keysvc/seen)
[[ $got == harbor-lantern-lock-0 ]] || { echo "key updated while exclusive lock was held (got: $got)"; kill "$holder" 2>/dev/null || true; wait "$holder" || true; exit 1; }
wait "$holder"
SH
  wait_for_seen keysvc harbor-lantern-lock-x 5 || return
  # Shared lock must NOT block agos-keys.service.
  in_vm 'sudo bash -s' <<'SH'
set -euo pipefail
flock -s /run/agos-activate.lock sleep 4 &
holder=$!
sleep 0.2
tmp=$(mktemp -p /run agos-key-XXXXXX)
trap 'rm -f "$tmp"' EXIT
printf '%s' harbor-lantern-lock-s >"$tmp"
chmod 0600 "$tmp"
mv -f "$tmp" /run/agos/keys/demo.key
ok=0
for ((i = 0; i < 25; i++)); do
  if [[ $(cat /var/lib/keysvc/seen) == harbor-lantern-lock-s ]]; then ok=1; break; fi
  sleep 0.1
done
kill -0 "$holder" 2>/dev/null || { echo "shared lock exited before check finished"; wait "$holder" || true; exit 1; }
kill "$holder" 2>/dev/null || true
wait "$holder" 2>/dev/null || true
((ok == 1)) || { echo "agos-keys.service blocked on a shared lock"; exit 1; }
SH
}

removed_key_keeps_running_next_start_waits() {
  local pid1
  require_keys_dir || return
  put_key demo.key harbor-lantern-rm-1 || return
  wait_for_seen keysvc harbor-lantern-rm-1 5 || return
  pid1=$(in_vm systemctl show -P MainPID keysvc) || return
  [[ $pid1 -gt 0 ]] || { echo "bad keysvc PID: $pid1"; return 1; }
  drop_key demo.key || return
  [[ $(in_vm "sleep 1 && systemctl is-active --quiet keysvc && systemctl show -P MainPID keysvc") == "$pid1" ]] ||
    { echo "keysvc stopped or changed PID when demo.key was removed"; return 1; }
  in_vm 'sudo rm -f /var/lib/keysvc/seen && sudo systemctl restart keysvc && sleep 0.5' || return
  in_vm '[[ $(systemctl is-active keysvc 2>/dev/null || true) == inactive ]] && [[ $(systemctl show -P ConditionResult keysvc) == no ]] && sudo test ! -e /var/lib/keysvc/seen' || {
    echo "keysvc did not wait on restart after demo.key was removed"
    return 1
  }
  put_key demo.key harbor-lantern-rm-2 || return
  wait_for_seen keysvc harbor-lantern-rm-2 5 || return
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

undo_leaves_newest_value() {
  local before after extra
  require_keys_dir || return
  put_key demo.key harbor-lantern-undo-old || return
  wait_for_seen keysvc harbor-lantern-undo-old 5 || return
  before=$(system) || return
  extra='Service { name: "extra", run: "exec sleep infinity" }'
  config_keys "$steady, $keysvc, $otherkey, $extra" || return
  put_key demo.key harbor-lantern-undo-new || return
  wait_for_seen keysvc harbor-lantern-undo-new 5 || return
  undo_within 1 || return
  after=$(system) || return
  [[ -n $before && $after == "$before" ]] || { echo "undo did not return to $before (got $after)"; return 1; }
  [[ $(in_vm sudo cat /run/agos/keys/demo.key) == harbor-lantern-undo-new ]] || { echo "undo changed /run/agos/keys/demo.key"; return 1; }
  [[ $(in_vm sudo cat /var/lib/keysvc/seen) == harbor-lantern-undo-new ]] || { echo "keysvc no longer sees harbor-lantern-undo-new after undo"; return 1; }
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
  config_keys "$steady" >/dev/null
  expect - "without the key the change is kept, service waits, on_fail is quiet, and agos check names both" missing_key_waits_and_check_names_both
  expect - "when the key arrives services, socket and path start within 5 s, and triggered services run" key_arrives_and_service_starts_within_5s
  expect - "a job whose time comes while missing skips it, stays ok, and runs at its next time" job_waits_for_next_time
  expect - "a key read via EnvironmentFile gives the service its variable and updates on change" env_file_key_as_variable
  expect U30 "the reference service reads a file and a variable by name and sees both replacements" key_example
  expect - "a key delivered after the start was skipped and before agos check keeps the change" key_arrives_before_check
  expect - "a new value or the same value changes the PID of who uses it and of nobody else" new_value_restarts_only_users_of_that_key
  expect - "two new values within 0.1 s and across restart gaps leave the last one running" two_rapid_values_keep_the_last
  expect - "the last key arrives after the final scan while the watcher is exiting" key_during_watcher_exit
  expect - "when one service fails to start the other still gets the new key" failed_start_does_not_block_rotation
  expect - "a service that has read its key but has not signalled ready gets a replacement" key_during_start
  expect - "a service waiting to retry gets the replacement key within 5 s" key_during_retry
  expect - "a running oneshot leaves the switch lock free and is not restarted" slow_start_releases_lock
  expect - "a socket that failed with its key gone listens again when the key returns" failed_socket_resumes
  expect - "a key restart of a service that exits 1 on TERM does not call on_fail" key_update_with_trap_term_skips_on_fail
  expect - "a key arriving during a switch waits for the lock shared" key_arrives_during_switch_waits_for_shared_lock
  expect - "switching to a changed base leaves a waiting key watcher alone" waiting_during_base_switch
  expect - "removing a key keeps the service running, and its next start waits" removed_key_keeps_running_next_start_waits
  expect - "a restart without the key waits, then runs when the key arrives" restart_without_key_then_with_it
  expect - "an undo leaves the newest key value" undo_leaves_newest_value
  expect - "the key value is in no unit, store path, journal or message, also after on_fail" secret_value_not_in_units_store_journal_or_messages
}
