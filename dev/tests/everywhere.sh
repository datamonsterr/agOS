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

ew_services_blood() {
  local keep_cmd reader_cmd override_cmd after_cmd
  keep_cmd=$(blood_str "python3 -c 'import os, time; open(\"/var/lib/ew-keep/state\", \"w\").write(str(os.getpid()) + \" \" + os.environ.get(\"EW_PLAIN\", \"\") + \"\\n\"); time.sleep(3600)'")
  reader_cmd=$(blood_str "python3 -c 'import json, os; out = open(\"/var/lib/ew-reader/out\", \"w\"); [out.write(k + \"=\" + json.dumps(os.environ.get(k)) + \"\\n\") for k in (\"EW_PLAIN\", \"EW_SPECIAL\", \"EW_TILDE\")]; out.write(\"EW_PATH=\" + json.dumps(os.environ.get(\"PATH\", \"\")) + \"\\nEW_DONE\\n\"); out.close()'")
  override_cmd=$(blood_str "python3 -c 'import json, os, time; open(\"/var/lib/ew-override/out\", \"w\").write(\"EW_PLAIN=\" + json.dumps(os.environ.get(\"EW_PLAIN\")) + \"\\nEW_DONE\\n\"); time.sleep(3600)'")
  after_cmd=$(blood_str "python3 -c 'import json, os, time; open(\"/var/lib/ew-after/out\", \"w\").write(\"EW_PLAIN=\" + json.dumps(os.environ.get(\"EW_PLAIN\")) + \"\\nEW_DONE\\n\"); time.sleep(3600)'")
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

ew_part_blood() {
  local svcs
  svcs=$(ew_services_blood)
  cat <<EOF
Part {
  services: [$svcs]
}
EOF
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
  local env_b path_b live_before live_after sudo_path svc_out
  env_b=$(ew_env_blood "plain-42" "$ew_special" "$ew_tilde")
  path_b=$(blood_str "$ew_shell_path")
  config_ew "$(ew_part_blood)" "" "" "$env_b" "$path_b" || return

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
  local pids_before pids_after keep_pid_after apply_out keep_env env_b path_b unit pid before_pid
  # nix-daemon is socket-activated; start it so its MainPID is verified across the reload.
  in_vm 'sudo systemctl start nix-daemon.service' </dev/null || return
  pids_before=$(ew_snapshot_pids) || return
  for unit in ew-keep.service ew-override.service nix-daemon.service; do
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

  pids_after=$(ew_snapshot_pids) || return
  while IFS='=' read -r unit before_pid; do
    [[ -n $unit ]] || continue
    pid=$(sed -n "s/^${unit}=//p" <<<"$pids_after")
    if [[ $pid != "$before_pid" ]]; then
      echo "service $unit restarted across env change: pid $before_pid -> ${pid:-MISSING}"
      return 1
    fi
  done <<<"$pids_before"

  keep_pid_after=$(ew_main_pid ew-keep.service) || return
  keep_env=$(in_vm "sudo tr '\\0' '\\n' </proc/$keep_pid_after/environ" </dev/null) || return
  if ! grep -Fxq "EW_PLAIN=plain-42" <<<"$keep_env"; then
    echo "ew-keep lost its old EW_PLAIN=plain-42:"
    printf '%s\n' "$keep_env"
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
  for var in LD_PRELOAD HOME NIX_CONFIG NIX_CONF_DIR NIX_USER_CONF_FILES __AGOS_TEST; do
    if config_ew "$(ew_part_blood)" "" "" "EnvVar { name: \"$var\", value: \"x\" }" >"$state/refused" 2>&1; then
      echo "$var should have been refused"
      return 1
    fi
    if ! grep -q "$var" "$state/refused" || ! grep -qiE 'reserved|not allowed' "$state/refused"; then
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
  [[ $(system) == "$before" ]] || { echo "system changed after refused env"; return 1; }
}

u9_undo_six_places() {
  local undo_out
  undo_out=$(in_vm 'agos undo' </dev/null 2>&1) || { echo "undo failed: $undo_out"; return 1; }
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

u9_removed_after_restart() {
  config_ew "$(ew_part_blood)" || return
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
  expect - "taken out, after a restart" ew_track u9_removed_after_restart
  expect U9 "home.shell.env works across all six places, keeps PIDs, refuses reserved names, undoes, and clears on restart" id_ok
}
