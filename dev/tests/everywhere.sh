# shellcheck shell=bash disable=SC2154
# Environment variables everywhere (U9).
# shellcheck source=dev/tests/everywhere.bash
. dev/tests/everywhere.bash

ew_services_blood() {
  local keep_cmd reader_cmd override_cmd
  keep_cmd=$(blood_str "python3 -c 'import os, time; open(\"/var/lib/ew-keep/state\", \"w\").write(str(os.getpid()) + \" \" + os.environ.get(\"EW_PLAIN\", \"\") + \"\\n\"); time.sleep(3600)'")
  reader_cmd=$(blood_str "python3 -c 'import json, os; out = open(\"/var/lib/ew-reader/out\", \"w\"); [out.write(k + \"=\" + json.dumps(os.environ.get(k)) + \"\\n\") for k in (\"EW_PLAIN\", \"EW_SPECIAL\")]; out.write(\"EW_DONE\\n\"); out.close()'")
  override_cmd=$(blood_str "python3 -c 'import json, os; open(\"/var/lib/ew-override/out\", \"w\").write(\"EW_PLAIN=\" + json.dumps(os.environ.get(\"EW_PLAIN\")) + \"\\nEW_DONE\\n\")'")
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
      when: .OnDemand
      packages: ["python3"]
      env: [EnvVar { name: "EW_PLAIN", value: "from-service" }]
      run: $override_cmd
    }
EOF
}

ew_env_part() { # [PLAIN_VAL SPECIAL_VAL]
  local svcs env_block=''
  svcs=$(ew_services_blood)
  if (($# == 2)); then
    local p s
    p=$(blood_str "$1")
    s=$(blood_str "$2")
    env_block="env: [
    EnvVar { name: \"EW_PLAIN\", value: $p },
    EnvVar { name: \"EW_SPECIAL\", value: $s },
  ]"
  fi
  cat <<EOF
Part {
  $env_block
  services: [$svcs]
}
EOF
}

u9_env_everywhere_and_undo() {
  local special='a $HOME 100% b\c'
  local special_json
  special_json=$(jq -Rn --arg s "$special" '$s')
  local keep_pid_before keep_pid_after apply_out undo_out svc_out before keep_env

  # Apply initial env values and check all six environments.
  config_ew "$(ew_env_part "plain-42" "$special")" || return
  ew_check_table 'EW_PLAIN="plain-42"' "EW_SPECIAL=$special_json" || return

  # Service.env wins over global env.
  svc_out=$(in_vm 'sudo rm -f /var/lib/ew-override/out && sudo systemctl start ew-override.service && for _ in $(seq 1 50); do if sudo grep -Fxq EW_DONE /var/lib/ew-override/out 2>/dev/null; then break; fi; sleep 0.1; done && sudo cat /var/lib/ew-override/out' </dev/null 2>&1) || { echo "ew-override failed: $svc_out"; return 1; }
  ew_expect_env "service-override" "$svc_out" 'EW_PLAIN="from-service"' || return

  keep_pid_before=$(ew_main_pid ew-keep.service) || return

  # Update value: running services keep their PID and old env; agos apply names them.
  write_ew_config "$(ew_env_part "plain-84" "$special")" || return
  apply_out=$(apply "$try" 2>&1) || { echo "second apply failed:"; printf '%s\n' "$apply_out"; return 1; }
  if ! grep -q "ew-keep" <<<"$apply_out"; then
    echo "agos apply did not name running service ew-keep with old env:"
    printf '%s\n' "$apply_out"
    return 1
  fi

  keep_pid_after=$(ew_main_pid ew-keep.service) || return
  [[ $keep_pid_after == "$keep_pid_before" ]] || { echo "ew-keep restarted: pid $keep_pid_before -> $keep_pid_after"; return 1; }
  keep_env=$(in_vm "sudo tr '\\0' '\\n' </proc/$keep_pid_after/environ" </dev/null) || return
  if ! grep -Fxq "EW_PLAIN=plain-42" <<<"$keep_env"; then
    echo "ew-keep lost its old EW_PLAIN=plain-42:"
    printf '%s\n' "$keep_env"
    return 1
  fi

  # New processes across all six places see the updated value and exact literal special value.
  ew_check_table 'EW_PLAIN="plain-84"' "EW_SPECIAL=$special_json" || return

  # Refusals happen before switching and leave the system unchanged.
  before=$(system) || return
  [[ -n $before ]] || return
  if config_ew 'Part { env: [EnvVar { name: "LD_PRELOAD", value: "/tmp/x.so" }] }' >"$state/refused" 2>&1; then
    echo "LD_PRELOAD should have been refused"
    return 1
  fi
  if ! grep -qiE 'reserved|Service\.env' "$state/refused"; then
    echo "unexpected refusal message for LD_PRELOAD:"
    cat "$state/refused"
    return 1
  fi
  if config_ew 'Part { env: [EnvVar { name: "EW_BAD", value: "a #comment" }] }' >"$state/refused" 2>&1; then
    echo "value with # should have been refused"
    return 1
  fi
  if grep -q 'so this machine is back on' "$state/refused"; then
    echo "bad env rolled back instead of refusing before switch"
    cat "$state/refused"
    return 1
  fi
  [[ $(system) == "$before" ]] || { echo "system changed after refused env"; return 1; }

  # Undo goes back to plain-42 and warns that user services keep the variable until restart.
  undo_out=$(in_vm 'agos undo' </dev/null 2>&1) || { echo "undo failed: $undo_out"; return 1; }
  if ! grep -qiE 'restart|user' <<<"$undo_out"; then
    echo "agos undo did not mention user services keeping the variable until restart:"
    printf '%s\n' "$undo_out"
    return 1
  fi

  # Removing env removes EW_PLAIN and EW_SPECIAL from all six places after a restart.
  config_ew "$(ew_env_part)" || return
  ew_rm_box ewbox || return
  halt
  up "$(<"$state/vm")" || return
  ew_check_table 'EW_PLAIN=null' 'EW_SPECIAL=null' || return
  ew_rm_box ewbox || return
}

tests() {
  expect U9 "env values with \$, %, space and \\ work across login, ssh, sudo, services and box; PIDs stay; undo and refusals work" u9_env_everywhere_and_undo
}
