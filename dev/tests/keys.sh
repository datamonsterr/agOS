# shellcheck shell=bash disable=SC2154
# Keys that a service sees in /run/agos/keys (part of U30; U30 prints "-" until S7 delivers).
try=$state/try
steady='Service { name: "steady", run: "exec sleep infinity" }'
otherkey='Service { name: "otherkey", run: "cat \"$$CREDENTIALS_DIRECTORY/other.key\" >seen; exec sleep infinity", keys: ["other.key"] }'
keysvc='Service { name: "keysvc", run: "cat \"$$CREDENTIALS_DIRECTORY/demo.key\" >seen; echo started >>runs; exec sleep infinity", keys: ["demo.key"], on_fail: "echo AGOS_HOOK_KEYSVC_MISSING" }'
keysock='Service { name: "keysock", run: "echo sock >>runs; exec sleep infinity", when: .OnConnect {}, keys: ["demo.key"], more: "[Socket]\nListenStream=127.0.0.1:18098\n" }'
keypath='Service { name: "keypath", run: "echo path >>runs; exec sleep infinity", when: .OnChange { path: "/run/agos-key-watch/flag" }, keys: ["demo.key"] }'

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

never_started() { # UNIT
  local ts
  ts=$(in_vm "systemctl show -P ExecMainStartTimestampMonotonic '$1'") || return
  [[ $ts == 0 ]] || { echo "$1 ExecMainStartTimestampMonotonic=$ts (expected 0)"; return 1; }
}

system() { in_vm readlink /run/current-system; }

wait_for_seen() { # SERVICE WANT TIMEOUT_SECS
  local svc=$1 want=$2 secs=$3
  in_vm "for ((i = 0; i < $((secs * 10)); i++)); do
      if sudo test -e '/var/lib/$svc/seen' && [[ \$(sudo cat '/var/lib/$svc/seen') == '$want' ]]; then exit 0; fi
      sleep 0.1
    done
    echo '$svc did not see $want within ${secs}s (has: '\$(sudo cat '/var/lib/$svc/seen' 2>/dev/null || echo missing)')'
    exit 1"
}

missing_key_waits_and_check_names_both() {
  local mode owner check_out
  in_vm 'sudo rm -rf /run/agos-key-watch && sudo install -d -m 1777 /run/agos-key-watch' || return
  if in_vm 'sudo test -d /run/agos/keys'; then
    mode=$(in_vm 'sudo stat -c %a /run/agos/keys') || return
    owner=$(in_vm 'sudo stat -c %U /run/agos/keys') || return
    [[ $mode == 700 && $owner == root ]] || { echo "/run/agos/keys is $owner:$mode (want root:700)"; return 1; }
    drop_key demo.key || return
    drop_key other.key || return
  else
    echo "/run/agos/keys does not exist"
    return 1
  fi
  config_keys "$steady, $keysvc, $keysock, $keypath" >"$state/apply-missing" 2>&1 || {
    echo "change with missing key was refused or rolled back"
    tail -n 20 "$state/apply-missing"
    return 1
  }
  never_started keysvc || return
  never_started keysock.service || return
  never_started keypath.service || return
  in_vm '! sudo test -e /var/lib/keysvc/runs && ! sudo test -e /var/lib/keysock/runs && ! sudo test -e /var/lib/keypath/runs' || { echo "a waiting service ran without its key"; return 1; }
  in_vm '! systemctl is-active keysock.socket && ! systemctl is-active keypath.path' || { echo "socket or path started without its key"; return 1; }
  in_vm 'echo trigger >/run/agos-key-watch/flag && sleep 1' || return
  never_started keypath.service || return
  in_vm '[[ $(sudo journalctl -b -o cat --no-pager | grep -c "^AGOS_HOOK_KEYSVC_MISSING$" || true) == 0 ]]' || { echo "on_fail ran while key was missing"; return 1; }
  check_out=$(in_vm 'sudo agos-check') || { echo "agos-check failed with missing key"; return 1; }
  { echo "$check_out" | grep -q 'keysvc' && echo "$check_out" | grep -q 'demo.key'; } || {
    echo "agos-check did not name both keysvc and demo.key:"
    echo "$check_out"
    return 1
  }
  in_vm 'systemctl cat keysvc.service' | grep -q 'LoadCredential=demo.key:/run/agos/keys/demo.key' || { echo "keysvc.service lacks LoadCredential"; return 1; }
  in_vm 'systemctl cat keysvc.service' | grep -q 'ConditionPathExists=/run/agos/keys/demo.key' || { echo "keysvc.service lacks ConditionPathExists"; return 1; }
  in_vm 'systemctl cat keysock.socket' | grep -q 'ConditionPathExists=/run/agos/keys/demo.key' || { echo "keysock.socket lacks ConditionPathExists"; return 1; }
  in_vm 'systemctl cat keypath.path' | grep -q 'ConditionPathExists=/run/agos/keys/demo.key' || { echo "keypath.path lacks ConditionPathExists"; return 1; }
}

key_arrives_and_service_starts_within_5s() {
  in_vm 'sudo test -d /run/agos/keys' || { echo "/run/agos/keys does not exist"; return 1; }
  in_vm 'systemctl cat keysvc.service >/dev/null 2>&1' || { echo "keysvc is not configured (missing-key apply failed)"; return 1; }
  put_key demo.key harbor-lantern-one || return
  wait_for_seen keysvc harbor-lantern-one 5 || return
  in_vm '! cat /run/agos/keys/demo.key >/dev/null 2>&1' || { echo "agent could read /run/agos/keys/demo.key directly"; return 1; }
  in_vm 'out=$(sudo agos-check) && ! grep -q "demo.key" <<<"$out"' || { echo "agos-check still reports demo.key missing after arrival"; return 1; }
}

job_waits_for_next_time() {
  local now target target_cal job remaining
  in_vm 'sudo test -d /run/agos/keys' || { echo "/run/agos/keys does not exist"; return 1; }
  drop_key job.key || return
  now=$(in_vm date -u +%s) || return
  target=$((now + 15))
  target_cal=$(date -u -d "@$target" '+%Y-%m-%d %H:%M:%S')
  job="Service { name: \"keyjob\", run: \"cat \\\"\$\$CREDENTIALS_DIRECTORY/job.key\\\" >seen; echo ran >>runs\", when: .At { calendar: \"$target_cal\" }, keys: [\"job.key\"] }"
  config_keys "$steady, $keysvc, $job" >/dev/null || { echo "apply with missing job.key failed"; return 1; }
  never_started keyjob.service || return
  put_key job.key harbor-lantern-job-1 || return
  remaining=$((target - $(in_vm date -u +%s)))
  ((remaining >= 4)) || { echo "too little time left before timer (remaining=${remaining}s)"; return 1; }
  in_vm 'sleep 3' || return
  never_started keyjob.service || { echo "keyjob ran immediately when job.key arrived"; return 1; }
  in_vm '! sudo test -e /var/lib/keyjob/runs' || { echo "keyjob wrote runs before its next time"; return 1; }
  wait_for_seen keyjob harbor-lantern-job-1 $((remaining + 4)) || return
  in_vm '[[ $(sudo wc -l < /var/lib/keyjob/runs) == 1 ]]' || { echo "keyjob did not run exactly once at its next time"; return 1; }
}

new_value_restarts_only_users_of_that_key() {
  local pid_k1 pid_k2 pid_o1 pid_o2 pid_s1 pid_s2
  in_vm 'sudo test -d /run/agos/keys' || { echo "/run/agos/keys does not exist"; return 1; }
  put_key other.key harbor-lantern-other || return
  put_key demo.key harbor-lantern-one || return
  config_keys "$steady, $keysvc, $otherkey" >/dev/null || return
  wait_for_seen keysvc harbor-lantern-one 5 || return
  wait_for_seen otherkey harbor-lantern-other 5 || return
  pid_k1=$(in_vm systemctl show -P MainPID keysvc) || return
  pid_o1=$(in_vm systemctl show -P MainPID otherkey) || return
  pid_s1=$(in_vm systemctl show -P MainPID steady) || return
  [[ $pid_k1 -gt 0 && $pid_o1 -gt 0 && $pid_s1 -gt 0 ]] || { echo "bad PIDs: keysvc=$pid_k1 otherkey=$pid_o1 steady=$pid_s1"; return 1; }
  put_key demo.key harbor-lantern-two || return
  wait_for_seen keysvc harbor-lantern-two 5 || return
  in_vm sleep 0.5 || return
  pid_k2=$(in_vm systemctl show -P MainPID keysvc) || return
  pid_o2=$(in_vm systemctl show -P MainPID otherkey) || return
  pid_s2=$(in_vm systemctl show -P MainPID steady) || return
  echo "--    PIDs: keysvc $pid_k1->$pid_k2 otherkey $pid_o1->$pid_o2 steady $pid_s1->$pid_s2"
  [[ $pid_k2 -gt 0 && $pid_k2 != "$pid_k1" ]] || { echo "keysvc PID did not change: $pid_k1 -> $pid_k2"; return 1; }
  [[ $pid_o2 == "$pid_o1" ]] || { echo "otherkey PID changed: $pid_o1 -> $pid_o2"; return 1; }
  [[ $pid_s2 == "$pid_s1" ]] || { echo "steady PID changed: $pid_s1 -> $pid_s2"; return 1; }
}

two_rapid_values_keep_the_last() {
  local gap_ms
  in_vm 'sudo test -d /run/agos/keys' || { echo "/run/agos/keys does not exist"; return 1; }
  gap_ms=$(in_vm 'sudo bash -c '\''set -euo pipefail
    t1=$(mktemp -p /run agos-key-XXXXXX)
    t2=$(mktemp -p /run agos-key-XXXXXX)
    trap "rm -f \$t1 \$t2" EXIT
    printf "%s" harbor-lantern-a >"$t1"
    printf "%s" harbor-lantern-b >"$t2"
    chmod 0600 "$t1" "$t2"
    s=${EPOCHREALTIME/./}
    mv -f "$t1" /run/agos/keys/demo.key
    sleep 0.02
    mv -f "$t2" /run/agos/keys/demo.key
    echo $(((${EPOCHREALTIME/./} - s) / 1000))'\''') || return
  echo "--    two writes gap: $gap_ms ms"
  [[ -n $gap_ms && $gap_ms -lt 100 ]] || { echo "two writes took ${gap_ms}ms (>= 100ms)"; return 1; }
  wait_for_seen keysvc harbor-lantern-b 5 || return
  in_vm sleep 1 || return
  [[ $(in_vm sudo cat /var/lib/keysvc/seen) == harbor-lantern-b ]] || { echo "keysvc did not keep last value harbor-lantern-b"; return 1; }
}

restart_without_key_then_with_it() {
  local check_out
  in_vm 'sudo test -d /run/agos/keys' || { echo "/run/agos/keys does not exist"; return 1; }
  config_keys "$steady, $keysvc, $otherkey" >/dev/null || { echo "could not set default config before restart"; return 1; }
  in_vm 'sudo rm -f /var/lib/keysvc/seen /var/lib/otherkey/seen' || return
  halt
  up "$(<"$state/vm")" || return
  in_vm 'sudo test -d /run/agos/keys && [[ $(sudo stat -c %a /run/agos/keys) == 700 ]] && ! sudo test -e /run/agos/keys/demo.key' || { echo "/run/agos/keys missing, wrong mode, or not empty after restart"; return 1; }
  never_started keysvc || return
  never_started otherkey || return
  in_vm '! sudo test -e /var/lib/keysvc/seen' || { echo "keysvc wrote seen without demo.key after restart"; return 1; }
  check_out=$(in_vm 'sudo agos-check') || { echo "agos-check failed after restart without key"; return 1; }
  { echo "$check_out" | grep -q 'keysvc' && echo "$check_out" | grep -q 'demo.key'; } || { echo "agos-check did not name keysvc and demo.key after restart"; return 1; }
  put_key demo.key harbor-lantern-after-boot || return
  wait_for_seen keysvc harbor-lantern-after-boot 5 || return
  check_out=$(in_vm 'sudo agos-check') || { echo "agos-check failed after demo.key arrived post-restart"; return 1; }
  { ! grep -q 'demo.key' <<<"$check_out" && grep -q 'other.key' <<<"$check_out"; } || { echo "unexpected agos-check output after demo.key arrived: $check_out"; return 1; }
}

undo_leaves_newest_value() {
  local before after extra
  in_vm 'sudo test -d /run/agos/keys' || { echo "/run/agos/keys does not exist"; return 1; }
  put_key demo.key harbor-lantern-undo-old || return
  wait_for_seen keysvc harbor-lantern-undo-old 5 || return
  before=$(system) || return
  extra='Service { name: "extra", run: "exec sleep infinity" }'
  config_keys "$steady, $keysvc, $otherkey, $extra" >/dev/null || return
  put_key demo.key harbor-lantern-undo-new || return
  wait_for_seen keysvc harbor-lantern-undo-new 5 || return
  undo_within 1 || return
  after=$(system) || return
  [[ -n $before && $after == "$before" ]] || { echo "undo did not return to $before (got $after)"; return 1; }
  [[ $(in_vm sudo cat /run/agos/keys/demo.key) == harbor-lantern-undo-new ]] || { echo "undo changed /run/agos/keys/demo.key"; return 1; }
  [[ $(in_vm sudo cat /var/lib/keysvc/seen) == harbor-lantern-undo-new ]] || { echo "keysvc no longer sees harbor-lantern-undo-new after undo"; return 1; }
}

secret_value_not_in_units_store_journal_or_messages() {
  local canary canary_svc cur
  canary=harbor-lantern-canary-7419
  in_vm 'sudo test -d /run/agos/keys' || { echo "/run/agos/keys does not exist"; return 1; }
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
  in_vm 'sudo agos-check' >"$state/canary-check" 2>&1 || true
  in_vm 'sudo systemctl reset-failed canary 2>/dev/null || true' || return
  cur=$(system) || return
  ! grep -Fq "$canary" "$state/canary-apply" "$state/canary-check" || { echo "canary value appeared in captured messages"; return 1; }
  printf '%s\n' "$canary" | in_vm "sudo bash -c 'set -euo pipefail
    needle=\$(cat)
    ! grep -rnIF -- \"\$needle\" \"$cur/units\" \"$cur/agos\" \"$cur/files\" 2>/dev/null || { echo \"found in store/units\"; exit 1; }
    ! grep -F -- \"\$needle\" /run/agos-activate.log 2>/dev/null || { echo \"found in activate log\"; exit 1; }
    ! journalctl -b --no-pager | grep -qF -- \"\$needle\" || { echo \"found in journal\"; exit 1; }'"
}

tests() {
  config_keys "$steady" >/dev/null
  # U30 stays "-" until S7 delivers keys into /run/agos/keys.
  expect - "without the key the change is kept, service waits, on_fail is quiet, and agos check names both" missing_key_waits_and_check_names_both
  expect - "when the key arrives the service runs within 5 s" key_arrives_and_service_starts_within_5s
  expect - "a job does not run when its key arrives, only at its next time" job_waits_for_next_time
  expect - "a new value changes the PID of who uses it and of nobody else" new_value_restarts_only_users_of_that_key
  expect - "two new values within 0.1 s leave the last one running" two_rapid_values_keep_the_last
  expect - "a restart without the key waits, then runs when the key arrives" restart_without_key_then_with_it
  expect - "an undo leaves the newest key value" undo_leaves_newest_value
  expect - "the key value is in no unit, store path, journal or message, also after on_fail" secret_value_not_in_units_store_journal_or_messages
}
