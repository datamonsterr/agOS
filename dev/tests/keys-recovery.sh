# shellcheck shell=bash disable=SC2154
# Failures, races, switches and undo for service keys. Only the VM gets these test values.
# shellcheck source=dev/tests/keys.bash
. dev/tests/keys.bash

trapsig='Service { name: "trapsig", run: "trap '\''exit 1'\'' TERM; cat \"$$CREDENTIALS_DIRECTORY/demo.key\" >seen.tmp && mv -f seen.tmp seen; sleep infinity & wait $$!", keys: ["demo.key"], on_fail: "echo AGOS_HOOK_TRAPSIG_RAN" }'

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
  local remain='Service {
    name: "remainkey", keys: ["remain.key"],
    run: "cat \"$$CREDENTIALS_DIRECTORY/remain.key\" >seen.tmp && mv -f seen.tmp seen; sleep 3",
    more: "[Service]\nType=oneshot\nRemainAfterExit=yes\nRestart=no\n"
  }'
  local retryoneshot='Service {
    name: "retryoneshot", keys: ["retry-one.key"],
    run: "test -s \"$$CREDENTIALS_DIRECTORY/retry-one.key\" || exit 1; cat \"$$CREDENTIALS_DIRECTORY/retry-one.key\" >seen.tmp && mv -f seen.tmp seen",
    more: "[Service]\nType=oneshot\nRestart=on-failure\nRestartSec=30s\n"
  }'
  drop_key retry.key || return
  drop_key slow.key || return
  drop_key remain.key || return
  drop_key retry-one.key || return
  config_keys "$steady, $starting, $retry, $slow, $remain, $retryoneshot, $keysock" || return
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

oneshot_remain_after_exit_key_during_start() {
  put_key remain.key harbor-lantern-remain-1 || return
  wait_for_seen remainkey harbor-lantern-remain-1 5 || return
  in_vm '[[ $(systemctl show -P ActiveState remainkey) == activating ]]' || return
  put_key remain.key harbor-lantern-remain-2 || return
  wait_for_seen remainkey harbor-lantern-remain-2 6 || return
  wait_for_state remainkey active
}

oneshot_key_during_retry() {
  local rc=0
  put_key retry-one.key '' || return
  wait_for_state retryoneshot auto-restart SubState || return
  put_key retry-one.key harbor-lantern-retry-one || return
  wait_for_seen retryoneshot harbor-lantern-retry-one 5 || rc=$?
  ((rc == 0)) || in_vm 'sudo systemctl stop retryoneshot' || true
  return "$rc"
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
release=$(mktemp -u -p /run agos-lock-release-XXXXXX)
flock -x /run/agos-activate.lock bash -c "while [[ ! -e $release ]]; do sleep 0.05; done" &
holder=$!
trap 'touch "$release" 2>/dev/null || true; wait "$holder" 2>/dev/null || true; rm -f "$release"' EXIT
for ((i = 0; i < 40; i++)); do
  if ! flock -n -x /run/agos-activate.lock true; then break; fi
  sleep 0.05
done
if flock -n -x /run/agos-activate.lock true; then echo "exclusive lock was not acquired"; exit 1; fi
tmp=$(mktemp -p /run agos-key-XXXXXX)
trap 'rm -f "$tmp"; touch "$release" 2>/dev/null || true; wait "$holder" 2>/dev/null || true; rm -f "$release"' EXIT
printf '%s' harbor-lantern-lock-x >"$tmp"
chmod 0600 "$tmp"
mv -f "$tmp" /run/agos/keys/demo.key
for ((i = 0; i < 40; i++)); do
  if [[ $(systemctl show -P ActiveState agos-keys.service) == activating ]]; then break; fi
  sleep 0.05
done
[[ $(systemctl show -P ActiveState agos-keys.service) == activating ]] || { echo "agos-keys.service did not wait for exclusive lock"; exit 1; }
sleep 0.5
got=$(cat /var/lib/keysvc/seen)
[[ $got == harbor-lantern-lock-0 ]] || { echo "key updated while exclusive lock was held (got: $got)"; exit 1; }
SH
  wait_for_seen keysvc harbor-lantern-lock-x 5 || return
  # Shared lock must NOT block agos-keys.service.
  in_vm 'sudo bash -s' <<'SH'
set -euo pipefail
flock -s /run/agos-activate.lock sleep 10 &
holder=$!
trap 'kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true' EXIT
for ((i = 0; i < 40; i++)); do
  if ! flock -n -x /run/agos-activate.lock true; then break; fi
  sleep 0.05
done
if flock -n -x /run/agos-activate.lock true; then echo "shared lock was not acquired"; exit 1; fi
tmp=$(mktemp -p /run agos-key-XXXXXX)
trap 'rm -f "$tmp"; kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true' EXIT
printf '%s' harbor-lantern-lock-s >"$tmp"
chmod 0600 "$tmp"
mv -f "$tmp" /run/agos/keys/demo.key
ok=0
for ((i = 0; i < 25; i++)); do
  if [[ $(cat /var/lib/keysvc/seen) == harbor-lantern-lock-s ]]; then ok=1; break; fi
  sleep 0.1
done
kill -0 "$holder" 2>/dev/null || { echo "shared lock exited before check finished"; exit 1; }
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
  in_vm 'sudo rm -f /var/lib/keysvc/seen && sudo systemctl restart keysvc' || return
  in_vm '[[ $(systemctl is-active keysvc 2>/dev/null || true) == inactive ]] && [[ $(systemctl show -P ConditionResult keysvc) == no ]] && sudo test ! -e /var/lib/keysvc/seen' || {
    echo "keysvc did not wait on restart after demo.key was removed"
    return 1
  }
  put_key demo.key harbor-lantern-rm-2 || return
  wait_for_seen keysvc harbor-lantern-rm-2 5 || return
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

tests() {
  expect - "a key delivered after the start was skipped and before agos check keeps the change" key_arrives_before_check
  expect - "the last key arrives after the final scan while the watcher is exiting" key_during_watcher_exit
  expect - "when one service fails to start the other still gets the new key" failed_start_does_not_block_rotation
  expect - "a service that has read its key but has not signalled ready gets a replacement" key_during_start
  expect - "a service waiting to retry gets the replacement key within 5 s" key_during_retry
  expect - "a running oneshot leaves the switch lock free and is not restarted" slow_start_releases_lock
  expect - "a oneshot with RemainAfterExit=yes whose key changes while it starts ends with the new key" oneshot_remain_after_exit_key_during_start
  expect - "a oneshot waiting to retry gets the replacement key within 5 s" oneshot_key_during_retry
  expect - "a socket that failed with its key gone listens again when the key returns" failed_socket_resumes
  expect - "a key restart of a service that exits 1 on TERM does not call on_fail" key_update_with_trap_term_skips_on_fail
  expect - "a key arriving during a switch waits for the lock shared" key_arrives_during_switch_waits_for_shared_lock
  expect - "switching to a changed base leaves a waiting key watcher alone" waiting_during_base_switch
  expect - "removing a key keeps the service running, and its next start waits" removed_key_keeps_running_next_start_waits
  expect - "an undo leaves the newest key value" undo_leaves_newest_value
}
