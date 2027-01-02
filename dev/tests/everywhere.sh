# shellcheck shell=bash disable=SC2034,SC2154
# Environment variables everywhere via home.shell.env (U9).
# shellcheck source=dev/tests/everywhere.bash
. dev/tests/everywhere.bash

ew_special=$'q " $HOME #comment 100% b\\c\nline2'
ew_special_json=$(jq -Rn --arg s "$ew_special" '$s')
# shellcheck disable=SC2088
ew_tilde='~/sub/dir with space'
ew_tilde_json='"/home/agent/sub/dir with space"'
# shellcheck disable=SC2088
ew_shell_path='~/ew-only-shell-path'
user_mgr_pid=''

ew_services_blood() { # [JOINT_TAG]
  local joint_tag=${1:-v1}
  local keep_cmd reader_cmd override_cmd after_cmd joint_cmd
  keep_cmd=$(blood_str "python3 -c 'import os, time; open(\"/var/lib/ew-keep/state\", \"w\").write(str(os.getpid()) + \" \" + os.environ.get(\"EW_PLAIN\", \"\") + \"\\n\"); time.sleep(3600)'")
  reader_cmd=$(blood_str "python3 -c 'import json, os; out = open(\"/var/lib/ew-reader/out\", \"w\"); [out.write(k + \"=\" + json.dumps(os.environ.get(k)) + \"\\n\") for k in (\"EW_PLAIN\", \"EW_SPECIAL\", \"EW_TILDE\")]; out.write(\"EW_PATH=\" + json.dumps(os.environ.get(\"PATH\", \"\")) + \"\\nEW_DONE\\n\"); out.close()'")
  override_cmd=$(blood_str "python3 -c 'import json, os, time; open(\"/var/lib/ew-override/out\", \"w\").write(\"EW_PLAIN=\" + json.dumps(os.environ.get(\"EW_PLAIN\")) + \"\\nEW_DONE\\n\"); time.sleep(3600)'")
  after_cmd=$(blood_str "python3 -c 'import json, os, time; open(\"/var/lib/ew-after/out\", \"w\").write(\"EW_PLAIN=\" + json.dumps(os.environ.get(\"EW_PLAIN\")) + \"\\nEW_DONE\\n\"); time.sleep(3600)'")
  joint_cmd=$(blood_str "python3 -c 'import time; tag = \"$joint_tag\"; time.sleep(3600)'")
  cat <<EOF
    Service {
      name: "ew-keep"
      packages: ["python3"]
      run: $keep_cmd
    },
    Service {
      name: "ew-reader"
      when: .OnDemand
      packages: ["python3"]
      run: $reader_cmd
    },
    Service {
      name: "ew-override"
      packages: ["python3"]
      env: [EnvVar { name: "EW_PLAIN", value: "from-service" }]
      run: $override_cmd
    },
    Service {
      name: "ew-after"
      when: .OnDemand
      packages: ["python3"]
      run: $after_cmd
    },
    Service {
      name: "ew-joint"
      packages: ["python3"]
      run: $joint_cmd
    }
EOF
}

ew_env_blood() { # [PLAIN_VAL SPECIAL_VAL TILDE_VAL] [ORDER=normal|reverse]
  local order=${4:-normal}
  if (($# < 3)); then
    echo ""
    return
  fi
  local p s t
  p=$(blood_str "$1")
  s=$(blood_str "$2")
  t=$(blood_str "$3")
  if [[ $order == reverse ]]; then
    cat <<EOF
EnvVar { name: "EW_TILDE", value: $t },
EnvVar { name: "EW_SPECIAL", value: $s },
EnvVar { name: "EW_PLAIN", value: $p },
EOF
  else
    cat <<EOF
EnvVar { name: "EW_PLAIN", value: $p },
EnvVar { name: "EW_SPECIAL", value: $s },
EnvVar { name: "EW_TILDE", value: $t },
EOF
  fi
}

ew_part_blood() { # [JOINT_TAG] [EXTRA_FILES]
  local svcs files=${2:-}
  svcs=$(ew_services_blood "${1:-v1}")
  cat <<EOF
Part {
  services: [$svcs]
  files: [$files]
}
EOF
}

ew_user_probe() { # EXPECT_ARGS...
  local keys=() arg out qkeys="" k qpy pycmd
  for arg in "$@"; do keys+=("${arg%%=*}"); done
  for k in "${keys[@]}"; do qkeys+=" $(printf '%q' "$k")"; done
  qpy=$(printf '%q' "$ew_probe_py")
  pycmd="python3 -c $qpy$qkeys"
  out=$(in_vm "systemd-run --user --quiet --wait --pipe --collect -- $pycmd" </dev/null 2>&1) || { echo "user-service failed: $out"; return 1; }
  ew_expect_env "user-service" "$out" "$@" || return 1
}

ew_proc_has_env() { # UNIT KEY=VALUE
  local unit=$1 want=$2 pid
  pid=$(ew_main_pid "$unit") || return 1
  in_vm "sudo cat /proc/$pid/environ | tr '\\0' '\\n' | grep -Fxq -- $(printf '%q' "$want")" </dev/null
}

ew_snapshot_pids() {
  remote_bash <<'SH'
systemctl list-units --type=service --state=running --plain --no-legend --no-pager |
  awk '{print $1}' |
  while read -r unit; do
    pid=$(systemctl show -P MainPID "$unit" 2>/dev/null || echo 0)
    if [[ $pid =~ ^[1-9][0-9]*$ ]]; then
      printf '%s=%s\n' "$unit" "$pid"
    fi
  done | sort
SH
}

u9_values_six_places() {
  local env_b path_b live_before live_after sudo_path svc_out pid_now
  user_mgr_pid=$(ew_main_pid user@1000.service) || return
  env_b=$(ew_env_blood "plain-42" "$ew_special" "$ew_tilde")
  path_b=$(blood_str "$ew_shell_path")
  config_ew "$(ew_part_blood)" "" "" "$env_b" "$path_b" || return

  pid_now=$(ew_main_pid user@1000.service) || return
  [[ $pid_now == "$user_mgr_pid" ]] || { echo "user@1000.service restarted on add: $user_mgr_pid -> $pid_now"; return 1; }

  ew_check_table 'EW_PLAIN="plain-42"' "EW_SPECIAL=$ew_special_json" "EW_TILDE=$ew_tilde_json" || return

  # home.shell.path is only for shells and user services, not sudo or config services.
  sudo_path=$(in_vm 'sudo printenv PATH' </dev/null 2>&1) || { echo "sudo PATH failed: $sudo_path"; return 1; }
  if grep -q 'ew-only-shell-path' <<<"$sudo_path"; then
    echo "home.shell.path leaked into sudo PATH: $sudo_path"
    return 1
  fi
  svc_out=$(in_vm 'sudo cat /var/lib/ew-reader/out' </dev/null 2>&1) || { echo "reading ew-reader/out failed: $svc_out"; return 1; }
  if grep -q 'ew-only-shell-path' <<<"$svc_out"; then
    echo "home.shell.path leaked into config service PATH: $svc_out"
    return 1
  fi

  # Same values in another order keep agos/live identical (no live step).
  live_before=$(in_vm 'cat /run/current-system/agos/live' </dev/null) || return
  env_b=$(ew_env_blood "plain-42" "$ew_special" "$ew_tilde" reverse)
  config_ew "$(ew_part_blood)" "" "" "$env_b" "$path_b" || return
  live_after=$(in_vm 'cat /run/current-system/agos/live' </dev/null) || return
  [[ $live_before == "$live_after" ]] || {
    echo "reordering env vars changed agos/live:"
    printf 'before:\n%s\nafter:\n%s\n' "$live_before" "$live_after"
    return 1
  }
}

u9_service_env_wins() {
  local svc_out
  svc_out=$(in_vm 'for _ in $(seq 1 50); do if sudo grep -Fxq EW_DONE /var/lib/ew-override/out 2>/dev/null; then break; fi; sleep 0.1; done && sudo cat /var/lib/ew-override/out' </dev/null 2>&1) || { echo "ew-override failed: $svc_out"; return 1; }
  ew_expect_env "service-override" "$svc_out" 'EW_PLAIN="from-service"' || return
}

u9_change_keeps_pids_and_names() {
  local pids_before pids_after apply_out env_b path_b unit pid before_pid apply_ms svc_out
  # nix-daemon is socket-activated; start it so its MainPID is verified across the reload.
  in_vm 'sudo systemctl start nix-daemon.service' </dev/null || return
  pids_before=$(ew_snapshot_pids) || return
  for unit in ew-keep.service ew-override.service ew-joint.service nix-daemon.service user@1000.service; do
    if ! grep -q "^${unit}=" <<<"$pids_before"; then
      echo "expected $unit to be running before env change:"
      printf '%s\n' "$pids_before"
      return 1
    fi
  done

  env_b=$(ew_env_blood "plain-84" "$ew_special" "$ew_tilde")
  path_b=$(blood_str "$ew_shell_path")
  write_ew_config "$(ew_part_blood)" "" "" "$env_b" "$path_b" || return
  apply_out=$(apply "$try" 2>&1) || { echo "second apply failed:"; printf '%s\n' "$apply_out"; return 1; }
  apply_ms=$(sed -nE 's/^--    agos apply: ([0-9]+) ms$/\1/p' <<<"$apply_out" | tail -n 1)
  [[ $apply_ms =~ ^[0-9]+$ ]] || { echo "missing agos apply timing in output"; return 1; }
  echo "--    agos apply (env change): $apply_ms ms"
  ((apply_ms <= 20 * ${AGOS_TIME_PERCENT:-100})) || { echo "env apply exceeded S3.1 limit: ${apply_ms} ms"; return 1; }

  if ! grep -q "ew-keep" <<<"$apply_out"; then
    echo "agos apply did not name running service ew-keep with old env:"
    printf '%s\n' "$apply_out"
    return 1
  fi
  if grep -q "ew-override" <<<"$apply_out"; then
    echo "agos apply named ew-override even though Service.env overrides EW_PLAIN:"
    printf '%s\n' "$apply_out"
    return 1
  fi
  if grep '^agos-activate: running services still have old environment values' <<<"$apply_out" | grep -q "user@1000.service"; then
    echo "agos apply falsely named user@1000.service:"
    printf '%s\n' "$apply_out"
    return 1
  fi

  pids_after=$(ew_snapshot_pids) || return
  while IFS='=' read -r unit before_pid; do
    [[ -n $unit ]] || continue
    pid=$(sed -n "s/^${unit}=//p" <<<"$pids_after")
    if [[ $pid != "$before_pid" ]]; then
      echo "service $unit restarted across env change: pid $before_pid -> ${pid:-MISSING}"
      return 1
    fi
  done <<<"$pids_before"

  if ! ew_proc_has_env ew-keep.service "EW_PLAIN=plain-42"; then
    echo "ew-keep lost its old EW_PLAIN=plain-42"
    return 1
  fi

  ew_check_table 'EW_PLAIN="plain-84"' "EW_SPECIAL=$ew_special_json" "EW_TILDE=$ew_tilde_json" || return

  # Start ew-after now so it stays running with plain-84; undo back to plain-42 must name it.
  svc_out=$(in_vm 'sudo rm -f /var/lib/ew-after/out && sudo systemctl start ew-after.service && for _ in $(seq 1 50); do if sudo grep -Fxq EW_DONE /var/lib/ew-after/out 2>/dev/null; then break; fi; sleep 0.1; done && sudo cat /var/lib/ew-after/out' </dev/null 2>&1) || { echo "ew-after failed: $svc_out"; return 1; }
  ew_expect_env "service-after" "$svc_out" 'EW_PLAIN="plain-84"' || return
}

u9_refused_names() {
  local before var
  before=$(system) || return
  [[ -n $before ]] || return
  for var in LD_PRELOAD HOME NIX_CONFIG NIX_CONF_DIR NIX_USER_CONF_FILES __AGOS_TEST AGOS_LOCKED REMOTE_ADDR XDG_RUNTIME_DIR; do
    if config_ew "$(ew_part_blood)" "" "" "EnvVar { name: \"$var\", value: \"x\" }" >"$state/refused" 2>&1; then
      echo "$var should have been refused"
      return 1
    fi
    if ! grep -q "$var" "$state/refused" || ! grep -qiE 'reserved|not allowed|systemd' "$state/refused"; then
      echo "unexpected refusal message for $var:"
      cat "$state/refused"
      return 1
    fi
    if grep -q 'so this machine is back on' "$state/refused"; then
      echo "$var rolled back instead of refusing before switch:"
      cat "$state/refused"
      return 1
    fi
  done
  if config_ew "$(ew_part_blood)" "" "" 'EnvVar { name: "EW_CR", value: "a\rb" }' >"$state/refused" 2>&1; then
    echo "carriage return value should have been refused"
    return 1
  fi
  if ! grep -qiE 'carriage return|control' "$state/refused" || grep -q 'so this machine is back on' "$state/refused"; then
    echo "unexpected refusal message for carriage return:"
    cat "$state/refused"
    return 1
  fi
  [[ $(system) == "$before" ]] || { echo "system changed after refused env"; return 1; }
}

u9_undo_six_places() {
  local undo_out undo_ms pid_now
  undo_out=$(in_vm 's=${EPOCHREALTIME/./}; agos undo 2>&1; r=$?; echo "__UNDO_MS__:$(((${EPOCHREALTIME/./} - s) / 1000))"; exit $r' </dev/null) || { echo "undo failed: $undo_out"; return 1; }
  undo_ms=$(sed -nE 's/^__UNDO_MS__:([0-9]+)$/\1/p' <<<"$undo_out" | tail -n 1)
  [[ $undo_ms =~ ^[0-9]+$ ]] || { echo "missing undo timing"; return 1; }
  echo "--    undo (env change): $undo_ms ms"
  ((undo_ms <= 10 * ${AGOS_TIME_PERCENT:-100})) || { echo "env undo exceeded S3.3 limit: ${undo_ms} ms"; return 1; }

  pid_now=$(ew_main_pid user@1000.service) || return
  [[ $pid_now == "$user_mgr_pid" ]] || { echo "user@1000.service restarted on undo: $user_mgr_pid -> $pid_now"; return 1; }

  if ! grep -q "ew-after" <<<"$undo_out"; then
    echo "agos undo did not name ew-after (still running with plain-84):"
    printf '%s\n' "$undo_out"
    return 1
  fi
  if grep -q "ew-keep" <<<"$undo_out"; then
    echo "agos undo named ew-keep even though its value already matches plain-42:"
    printf '%s\n' "$undo_out"
    return 1
  fi
  if grep -q "ew-override" <<<"$undo_out"; then
    echo "agos undo named ew-override even though Service.env overrides EW_PLAIN:"
    printf '%s\n' "$undo_out"
    return 1
  fi
  ew_check_table 'EW_PLAIN="plain-42"' "EW_SPECIAL=$ew_special_json" "EW_TILDE=$ew_tilde_json" || return
}

u9_joint_sshd_and_service_restart() {
  local base_sshd good_sshd sshd_before joint_before reload_before env_b path_b apply_out undo_out sshd_after joint_after reload_after sshd_start
  base_sshd=$(in_vm cat /etc/ssh/sshd_config </dev/null) || return
  good_sshd=$(blood_str "${base_sshd}"$'\n# ew-joint\n')
  sshd_before=$(ew_main_pid sshd.service) || return
  joint_before=$(ew_main_pid ew-joint.service) || return
  reload_before=$(in_vm 'systemctl show -P UnitsLoadTimestampMonotonic' </dev/null) || return

  env_b=$(ew_env_blood "plain-99" "$ew_special" "$ew_tilde")
  path_b=$(blood_str "$ew_shell_path")
  write_ew_config "$(ew_part_blood v2 "File { path: \"/etc/ssh/sshd_config\", text: $good_sshd }")" "" "" "$env_b" "$path_b" || return
  apply_out=$(apply "$try" 2>&1) || { echo "joint apply failed:"; printf '%s\n' "$apply_out"; return 1; }

  sshd_after=$(ew_main_pid sshd.service) || return
  joint_after=$(ew_main_pid ew-joint.service) || return
  reload_after=$(in_vm 'systemctl show -P UnitsLoadTimestampMonotonic' </dev/null) || return
  sshd_start=$(in_vm 'systemctl show -P ExecMainStartTimestampMonotonic sshd.service' </dev/null) || return
  [[ $sshd_after != "$sshd_before" ]] || { echo "sshd.service did not restart"; return 1; }
  [[ $joint_after != "$joint_before" ]] || { echo "ew-joint.service did not restart"; return 1; }
  ((reload_after > reload_before && sshd_start >= reload_after)) || {
    echo "sshd.service started ($sshd_start) before daemon-reload finished ($reload_after; was $reload_before)"
    return 1
  }
  ew_proc_has_env ew-joint.service "EW_PLAIN=plain-99" || { echo "restarted ew-joint.service did not get EW_PLAIN=plain-99"; return 1; }
  grep -q "ew-keep" <<<"$apply_out" || { echo "joint apply did not name unchanged ew-keep:"; printf '%s\n' "$apply_out"; return 1; }
  ! grep -q "sshd.service" <<<"$apply_out" || { echo "joint apply falsely named restarted sshd.service:"; printf '%s\n' "$apply_out"; return 1; }
  ! grep -q "ew-joint" <<<"$apply_out" || { echo "joint apply falsely named restarted ew-joint:"; printf '%s\n' "$apply_out"; return 1; }

  reload_before=$reload_after
  sshd_before=$sshd_after
  undo_out=$(in_vm 'agos undo' </dev/null 2>&1) || { echo "joint undo failed: $undo_out"; return 1; }
  sshd_after=$(ew_main_pid sshd.service) || return
  reload_after=$(in_vm 'systemctl show -P UnitsLoadTimestampMonotonic' </dev/null) || return
  sshd_start=$(in_vm 'systemctl show -P ExecMainStartTimestampMonotonic sshd.service' </dev/null) || return
  [[ $sshd_after != "$sshd_before" ]] || { echo "sshd.service did not restart on undo"; return 1; }
  ((reload_after > reload_before && sshd_start >= reload_after)) || {
    echo "undone sshd.service started ($sshd_start) before daemon-reload finished ($reload_after; was $reload_before)"
    return 1
  }
  ew_proc_has_env ew-joint.service "EW_PLAIN=plain-42" || { echo "undone ew-joint.service did not get EW_PLAIN=plain-42"; return 1; }
  ! grep -q "sshd.service" <<<"$undo_out" || { echo "joint undo falsely named restarted sshd.service:"; printf '%s\n' "$undo_out"; return 1; }
  ! grep -q "ew-joint" <<<"$undo_out" || { echo "joint undo falsely named restarted ew-joint:"; printf '%s\n' "$undo_out"; return 1; }
  ! grep -q "ew-keep" <<<"$undo_out" || { echo "joint undo falsely named matching ew-keep:"; printf '%s\n' "$undo_out"; return 1; }
}

u9_undo_waits_for_lock() {
  local env_b path_b before out
  before=$(system) || return
  env_b=$(ew_env_blood "plain-77" "$ew_special" "$ew_tilde")
  path_b=$(blood_str "$ew_shell_path")
  config_ew "$(ew_part_blood)" "" "" "$env_b" "$path_b" || return

  out=$(remote_bash sudo <<'SH'
set -euo pipefail
log=/tmp/ew-lock-order
rm -f "$log" /tmp/ew-lock-held
(
  exec 9>/run/agos-activate.lock
  flock 9
  : >/tmp/ew-lock-held
  sleep 1.5
  echo RELEASED >>"$log"
) &
holder=$!
for _ in $(seq 1 50); do [[ -e /tmp/ew-lock-held ]] && break; sleep 0.05; done
[[ -e /tmp/ew-lock-held ]] || { echo "holder did not acquire lock"; exit 1; }
AGOS_LOCKED=1 agos undo >/dev/null 2>&1
echo UNDO_DONE >>"$log"
wait "$holder"
cat "$log"
rm -f "$log" /tmp/ew-lock-held
SH
  ) || { echo "lock test failed: $out"; return 1; }
  [[ $out == $'RELEASED\nUNDO_DONE' ]] || { echo "undo advanced while lock was held: $out"; return 1; }
  [[ $(system) == "$before" ]] || { echo "undo did not restore previous system after lock release"; return 1; }
}

u9_boot_remove_undo_and_overrides() {
  local uoverride_cmd uoverride_svc post_pid pid_now out
  uoverride_cmd=$(blood_str "python3 -c 'import json, os; p = os.path.expanduser(\"~/.local/state/ew-uoverride.out\"); os.makedirs(os.path.dirname(p), exist_ok=True); open(p, \"w\").write(\"EW_PLAIN=\" + json.dumps(os.environ.get(\"EW_PLAIN\")) + \"\\nEW_DONE\\n\")'")
  uoverride_svc="Service { name: \"ew-uoverride\", when: .OnDemand, packages: [\"python3\"], env: [EnvVar { name: \"EW_PLAIN\", value: \"from-user-service\" }], run: $uoverride_cmd }"

  # Generation N-1 has no EW_PLAIN; generation N has EW_PLAIN=plain-42 + user service override.
  config_ew "$(ew_part_blood)" "" "" "" "" "$uoverride_svc" || return
  config_ew "$(ew_part_blood)" "" "" 'EnvVar { name: "EW_PLAIN", value: "plain-42" }' "" "$uoverride_svc" || return

  # Boot with EW_PLAIN active so PID 1 spawns user@1000.service while DefaultEnvironment has EW_PLAIN.
  halt
  up "$(<"$state/vm")" || return
  post_pid=$(ew_main_pid user@1000.service) || return
  ew_user_probe 'EW_PLAIN="plain-42"' || return

  # Personal environment.d overrides home.shell.env, and user Service.env overrides both.
  in_vm 'mkdir -p ~/.config/environment.d && printf "EW_PLAIN=from-personal\n" >~/.config/environment.d/90-ew-personal.conf && systemctl --user daemon-reload' </dev/null || return
  ew_user_probe 'EW_PLAIN="from-personal"' || return
  out=$(in_vm 'rm -f ~/.local/state/ew-uoverride.out && systemctl --user start ew-uoverride.service && for _ in $(seq 1 50); do grep -Fxq EW_DONE ~/.local/state/ew-uoverride.out 2>/dev/null && break; sleep 0.1; done && cat ~/.local/state/ew-uoverride.out' </dev/null 2>&1) || { echo "ew-uoverride failed: $out"; return 1; }
  ew_expect_env "user-service-override" "$out" 'EW_PLAIN="from-user-service"' || return
  in_vm 'rm -f ~/.config/environment.d/90-ew-personal.conf && systemctl --user daemon-reload' </dev/null || return

  # Undo back to empty generation WITHOUT reboot: user@1000.service keeps its PID and EW_PLAIN is gone.
  in_vm 'agos undo' </dev/null >/dev/null || return
  pid_now=$(ew_main_pid user@1000.service) || return
  [[ $pid_now == "$post_pid" ]] || { echo "user@1000.service restarted on post-boot undo: $post_pid -> $pid_now"; return 1; }
  ew_user_probe 'EW_PLAIN=null' || return

  # Personal override still wins after undo; removing it restores absence.
  in_vm 'printf "EW_PLAIN=from-personal\n" >~/.config/environment.d/90-ew-personal.conf && systemctl --user daemon-reload' </dev/null || return
  ew_user_probe 'EW_PLAIN="from-personal"' || return
  in_vm 'rm -f ~/.config/environment.d/90-ew-personal.conf && systemctl --user daemon-reload' </dev/null || return
  ew_user_probe 'EW_PLAIN=null' || return

  # Re-apply EW_PLAIN and remove it via apply WITHOUT reboot: user@1000.service keeps PID and EW_PLAIN clears.
  config_ew "$(ew_part_blood)" "" "" 'EnvVar { name: "EW_PLAIN", value: "plain-42" }' || return
  ew_user_probe 'EW_PLAIN="plain-42"' || return
  config_ew "$(ew_part_blood)" || return
  pid_now=$(ew_main_pid user@1000.service) || return
  [[ $pid_now == "$post_pid" ]] || { echo "user@1000.service restarted on remove: $post_pid -> $pid_now"; return 1; }
  ew_user_probe 'EW_PLAIN=null' || return
}

u9_removed_after_restart() {
  ew_rm_box ewbox || return
  halt
  up "$(<"$state/vm")" || return
  ew_check_table 'EW_PLAIN=null' 'EW_SPECIAL=null' 'EW_TILDE=null' || return
  ew_rm_box ewbox || return
}

tests() {
  ew_id_failed=0
  expect - "values in all six places" ew_track u9_values_six_places
  expect - "Service.env wins" ew_track u9_service_env_wins
  expect - "a change: same PIDs, old value, and its name" ew_track u9_change_keeps_pids_and_names
  expect - "refused names" ew_track u9_refused_names
  expect - "undo in all six" ew_track u9_undo_six_places
  expect - "joint sshd and service restart use new env without false stale warning" ew_track u9_joint_sshd_and_service_restart
  expect - "undo waits while activation lock is held" ew_track u9_undo_waits_for_lock
  expect - "booted var clears on remove and undo without restart, personal and user service overrides win" ew_track u9_boot_remove_undo_and_overrides
  expect - "taken out, after a restart" ew_track u9_removed_after_restart
  expect U9 "home.shell.env works across all six places, keeps PIDs, refuses reserved names, undoes, and clears on restart" id_ok
}
