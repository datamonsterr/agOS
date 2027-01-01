# shellcheck shell=bash disable=SC2154
# User services, sockets, timers, overrides, on_fail and manager handling (H10) in a real VM.
# shellcheck source=dev/tests/home-session.bash
. dev/tests/home-session.bash

user_service_env_and_isolation() {
  local probe='Service {
        name: "session-probe"
        run: "printf \"pwd=%s\\nh5=%s\\nuid=%s\\n\" \"$$(pwd)\" \"$$AGOS_H5_VAR\" \"$$(id -u)\" >~/.local/state/session-probe; busctl --user status >/dev/null && echo bus=ok >>~/.local/state/session-probe || echo bus=fail >>~/.local/state/session-probe; podman --remote info >/dev/null 2>&1 && echo podman=ok >>~/.local/state/session-probe || echo podman=fail >>~/.local/state/session-probe; sleep infinity"
    }'
  apply_session "$(user_svc_body 'EnvVar { name: "AGOS_H5_VAR", value: "from-h5" }' "$probe")" || return
  check_vm SESSION_ENV_OK '
    set -eu
    [[ -L /run/systemd/user && $(readlink /run/systemd/user) == /run/current-system/home/units ]] || { echo "/run/systemd/user is not a link to /run/current-system/home/units"; exit 1; }
    if find ~/.config/systemd/user -maxdepth 2 -name "session-probe*" 2>/dev/null | grep -q .; then
      echo "unexpected session-probe unit under ~/.config/systemd/user"
      exit 1
    fi
    for _ in $(seq 1 50); do [[ -s ~/.local/state/session-probe ]] && grep -q podman= ~/.local/state/session-probe && break; sleep 0.1; done
    cat ~/.local/state/session-probe || { journalctl --user-unit session-probe.service --no-pager -n 10 -o cat; exit 1; }
    grep -Fxq "pwd=/home/agent" ~/.local/state/session-probe
    grep -Fxq "h5=from-h5" ~/.local/state/session-probe
    grep -Fxq "bus=ok" ~/.local/state/session-probe
    grep -Fxq "podman=ok" ~/.local/state/session-probe
    cg=$(systemctl --user show -P ControlGroup session-probe.service)
    echo "cgroup=$cg"
    [[ $cg == /user.slice/* && $cg != *agos.slice* ]]
    slice=$(systemctl --user show -P Slice session-probe.service)
    echo "slice=$slice"
    [[ $slice != agos.slice ]]
    unit_file=/run/systemd/user/session-probe.service
    if grep -qE "^(After=.*(network\.target|agos-home\.service)|WorkingDirectory=)" "$unit_file"; then
      echo "unexpected base-unit line in $unit_file:"
      grep -E "^(After=|WorkingDirectory=)" "$unit_file"
      exit 1
    fi
    after=$(systemctl show -P After user@1000.service)
    echo "user@.service After=$after"
    grep -qw agos-home.service <<<"$after" || { echo "user@1000.service does not come after agos-home.service"; exit 1; }
    timeout=$(systemctl show -P TimeoutStartUSec agos-home.service)
    echo "agos-home.service TimeoutStartUSec=$timeout"
    [[ $timeout == 30s ]] || { echo "expected agos-home.service TimeoutStartSec=30, got $timeout"; exit 1; }
    echo SESSION_ENV_OK
  '
}

user_services_sockets_timers_and_restart() {
  local svc_a_one='Service { name: "svc-a", run: "echo \"$$VER:$$$$\" >~/.local/state/svc-a; sleep infinity", env: [EnvVar { name: "VER", value: "one" }] }'
  local svc_a_two=${svc_a_one//one/two}
  local svc_b='Service { name: "svc-b", run: "sleep infinity" }'
  local tick='Service { name: "tick", run: "date +%s%N >>~/.local/state/tick-times", when: .At { calendar: "*:*:0/1" } }'
  local sock='Service { name: "sock-echo", packages: ["python3"], run: "python3 -c \"import socket; f=socket.socket(fileno=3); c,_=f.accept(); c.recv(1024); c.sendall(b'\''HTTP/1.0 200 OK'\'' + bytes([13,10,13,10]) + b'\''SOCK_OK'\'' + bytes([10])); c.close()\"", when: .OnConnect {}, more: "[Socket]\nListenStream=127.0.0.1:18091\n" }'

  apply_session "$(user_svc_body 'EnvVar { name: "AGOS_H5_VAR", value: "v1" }' "$svc_a_one, $svc_b, $tick, $sock")" || return
  check_vm H10_INITIAL_OK '
    set -eu
    systemctl --user is-active svc-a.service svc-b.service tick.timer sock-echo.socket
    for _ in $(seq 1 40); do [[ $(grep -c . ~/.local/state/tick-times 2>/dev/null || true) -ge 2 ]] && break; sleep 0.1; done
    [[ $(grep -c . ~/.local/state/tick-times) -ge 2 ]]
    [[ $(curl -fsS --max-time 2 http://127.0.0.1:18091) == SOCK_OK ]]
    grep -q "^one:" ~/.local/state/svc-a
    echo H10_INITIAL_OK
  ' || return

  local pids_before pids_after reloads_before reloads_after
  pids_before=$(user_pids svc-a.service svc-b.service) || return
  [[ $pids_before =~ ^[1-9][0-9]*\ [1-9][0-9]*$ ]] || { echo "invalid pids: [$pids_before]"; return 1; }
  reloads_before=$(reload_count) || return

  apply_session "$(user_svc_body 'EnvVar { name: "AGOS_H5_VAR", value: "v1" }' "$svc_a_two, $svc_b, $tick, $sock")" || return
  pids_after=$(user_pids svc-a.service svc-b.service) || return
  reloads_after=$(reload_count) || return
  echo "pids before=$pids_before after-env=$pids_after reloads $reloads_before->$reloads_after"
  [[ $pids_after =~ ^[1-9][0-9]*\ [1-9][0-9]*$ ]] || { echo "invalid pids: [$pids_after]"; return 1; }
  [[ ${pids_after% *} != "${pids_before% *}" && ${pids_after#* } == "${pids_before#* }" ]] || return
  ((reloads_after == reloads_before + 1)) || {
    echo "expected exactly 1 daemon-reload on unit change: $reloads_before -> $reloads_after"
    in_vm 'sudo journalctl -b _PID="$(systemctl show -P MainPID user@1000.service)" -o cat --no-pager | grep -i reload | tail'
    return 1
  }
  check_vm SVC_A_TWO 'set -eu; grep -q "^two:" ~/.local/state/svc-a; echo SVC_A_TWO' || return

  pids_before=$pids_after
  reloads_before=$reloads_after
  apply_session "$(user_svc_body 'EnvVar { name: "AGOS_H5_VAR", value: "v2" }' "$svc_a_two, $svc_b, $tick, $sock")" || return
  pids_after=$(user_pids svc-a.service svc-b.service) || return
  reloads_after=$(reload_count) || return
  echo "pids before-h5=$pids_before after-h5=$pids_after reloads $reloads_before->$reloads_after"
  [[ $pids_after == "$pids_before" && $reloads_after == "$reloads_before" ]] || {
    echo "unexpected reload or restart on H5 change: pids $pids_before -> $pids_after, reloads $reloads_before -> $reloads_after"
    return 1
  }
  check_vm H5_UPDATED '
    set -eu
    [[ $(systemd-run --user --quiet --wait --collect --pipe printenv AGOS_H5_VAR) == v2 ]]
    echo H5_UPDATED
  ' || return

  reloads_before=$reloads_after
  apply_session "$(user_svc_body 'EnvVar { name: "AGOS_H5_VAR", value: "v2" }' "$svc_a_two, $svc_b, $tick, $sock")" "" 'File { path: "/etc/agos-session-bump", text: "1\n" }' || return
  pids_after=$(user_pids svc-a.service svc-b.service) || return
  reloads_after=$(reload_count) || return
  [[ $pids_after == "$pids_before" && $reloads_after == "$reloads_before" ]] || {
    echo "unexpected reload or restart on unrelated change: pids $pids_before -> $pids_after, reloads $reloads_before -> $reloads_after"
    return 1
  }
  apply_session "$(user_svc_body '' "$svc_a_two, $svc_b, $tick, $sock")" || return
  [[ $(user_pids svc-a.service svc-b.service) == "$pids_after" ]] || return
  check_vm H5_REMOVED '
    set -eu
    systemd-run --user --quiet --wait --collect --pipe bash -c '\''[[ ! -v AGOS_H5_VAR ]]'\''
    echo H5_REMOVED
  '
}

agent_stop_journal_and_disable() {
  local svc='Service { name: "svc-a", run: "echo SVC_A_JOURNAL_LINE; sleep infinity", env: [EnvVar { name: "VER", value: "two" }] }'
  apply_session "$(user_svc_body 'EnvVar { name: "AGOS_H5_VAR", value: "v2" }' "$svc")" || return
  check_vm AGENT_CTRL_OK '
    set -eu
    journalctl --user-unit svc-a.service --no-pager | grep -q SVC_A_JOURNAL_LINE || { echo "missing SVC_A_JOURNAL_LINE in journalctl --user-unit svc-a.service"; exit 1; }
    systemctl --user stop svc-a.service
    [[ $(systemctl --user show -P ActiveState svc-a.service) == inactive ]]
    systemctl --user disable svc-a.service
    echo AGENT_CTRL_OK
  ' || return
  apply_session "$(user_svc_body 'EnvVar { name: "AGOS_H5_VAR", value: "v2" }' "$svc")" "" 'File { path: "/etc/agos-session-bump", text: "2\n" }' || return
  check_vm RESTARTED_OK 'set -eu; systemctl --user is-active svc-a.service; echo RESTARTED_OK'
}

user_override_wins() {
  local before manual='Service { name: "manual", run: "echo ours >~/.local/state/manual; sleep infinity" }'
  before=$(system)
  in_vm 'set -eu; mkdir -p ~/.config/systemd/user; printf "[Service]\nExecStart=/bin/sh -c '\''echo theirs >~/.local/state/manual; sleep infinity'\''\n" >~/.config/systemd/user/manual.service' </dev/null || return
  if apply_session "$(user_svc_body '' "$manual")" >"$state/refused" 2>&1; then
    echo "expected refusal with 'move it aside':"
    cat "$state/refused"
    return 1
  fi
  if ! grep -q "move it aside" "$state/refused" || grep -q "so this machine is back on" "$state/refused" || [[ $(system) != "$before" ]]; then
    cat "$state/refused"
    return 1
  fi

  in_vm 'set -eu; ln -sf /dev/null ~/.config/systemd/user/manual.service' </dev/null || return
  if apply_session "$(user_svc_body '' "$manual")" >"$state/refused" 2>&1; then
    echo "expected refusal for mask with 'move it aside':"
    cat "$state/refused"
    return 1
  fi
  if ! grep -q "move it aside" "$state/refused" || grep -q "so this machine is back on" "$state/refused" || [[ $(system) != "$before" ]]; then
    cat "$state/refused"
    return 1
  fi

  in_vm 'rm -f ~/.config/systemd/user/manual.service' </dev/null || return
  apply_session "$(user_svc_body '' "$manual")" || return
  check_vm OURS_OK 'set -eu; for _ in $(seq 1 30); do [[ -s ~/.local/state/manual ]] && break; sleep 0.1; done; grep -Fxq ours ~/.local/state/manual; echo OURS_OK' || return

  local inv_before inv_after
  in_vm 'set -eu; printf "[Service]\nExecStart=/bin/sh -c '\''echo theirs >~/.local/state/manual; sleep infinity'\''\n" >~/.config/systemd/user/manual.service; systemctl --user daemon-reload; systemctl --user restart manual.service' </dev/null || return
  inv_before=$(in_vm 'systemctl --user show -P InvocationID manual.service' </dev/null) || return
  [[ -n $inv_before ]] || { echo "empty InvocationID for manual.service"; return 1; }
  apply_session "$(user_svc_body '' "${manual//ours/ours-v2}")" >"$state/out-override" 2>&1 || { cat "$state/out-override"; return 1; }
  grep -q "manual" "$state/out-override" || { echo "override was not named:"; cat "$state/out-override"; return 1; }
  inv_after=$(in_vm 'systemctl --user show -P InvocationID manual.service' </dev/null) || return
  [[ $inv_after == "$inv_before" ]] || { echo "their unit was restarted: InvocationID $inv_before -> $inv_after"; return 1; }
  check_vm THEIRS_STAYS 'set -eu; grep -Fxq theirs ~/.local/state/manual; echo THEIRS_STAYS' || return

  in_vm 'rm -f ~/.config/systemd/user/manual.service' </dev/null || return
  apply_session "$(user_svc_body '' "${manual//ours/ours-v2}")" "" 'File { path: "/etc/agos-session-bump", text: "3\n" }' || return
  check_vm OURS_BACK 'set -eu; grep -Fxq ours-v2 ~/.local/state/manual; echo OURS_BACK'
}

restore_timer_job() {
  local svc='Service { name: "future", run: "touch ~/.local/state/too-early", when: .At { calendar: "2040-01-01" } }'
  apply_session "$(user_svc_body '' "$svc")" || return
  in_vm '
    set -eu
    mkdir -p ~/.config/systemd/user
    job=$HOME/.config/systemd/user/future.service
    printf "[Service]\nType=oneshot\nExecStart=/run/current-system/sw/bin/true\n" >"$job"
    systemctl --user daemon-reload
    [[ $(systemctl --user show -P FragmentPath future.service) == "$job" ]]
    rm "$job"
  ' </dev/null || return
  apply_session "$(user_svc_body '' "$svc")" "" 'File { path: "/etc/agos-timer-bump", text: "1\n" }' || return
  check_vm TIMER_RESTORED '
    set -eu
    systemctl --user is-active future.timer
    [[ $(systemctl --user show -P FragmentPath future.service) -ef /run/systemd/user/future.service ]]
    test ! -e ~/.local/state/too-early
    echo TIMER_RESTORED
  '
}

user_service_on_fail() {
  local boom_v1='Service { name: "boom", run: "echo BOOM_JOURNAL_TOKEN; trap '\''exit 11'\'' TERM; sleep 60 & wait", on_fail: "id=$$MONITOR_INVOCATION_ID; { printf '\''HOOK_START id=%s\\n'\'' \"$$id\"; cat; } >>~/.local/state/boom-hook" }'
  local boom_v2=${boom_v1/sleep 60/sleep 61}
  in_vm 'rm -f ~/.local/state/boom-hook' </dev/null || return
  apply_session "$(user_svc_body '' "$boom_v1")" || return
  apply_session "$(user_svc_body '' "$boom_v2")" || return
  check_vm ON_FAIL_QUIET_ON_SWITCH '
    set -eu
    sleep 0.5
    if [[ -e ~/.local/state/boom-hook ]] && grep -q "^HOOK_START " ~/.local/state/boom-hook; then
      echo "on_fail ran during switch:"
      cat ~/.local/state/boom-hook
      exit 1
    fi
    echo ON_FAIL_QUIET_ON_SWITCH
  ' || return

  check_vm ON_FAIL_CRASH_AND_HOUR '
    set -eu
    systemctl --user is-active boom.service
    id=$(systemctl --user show -P InvocationID boom.service)
    [[ -n $id ]] || { echo "empty InvocationID for boom.service"; exit 1; }
    for _ in $(seq 1 30); do journalctl --user-unit boom.service --no-pager | grep -q BOOM_JOURNAL_TOKEN && break; sleep 0.1; done
    systemctl --user kill -s KILL boom.service
    for _ in $(seq 1 40); do
      if [[ -s ~/.local/state/boom-hook ]] && grep -Fxq "HOOK_START id=$id" ~/.local/state/boom-hook; then break; fi
      sleep 0.1
    done
    grep -Fxq "HOOK_START id=$id" ~/.local/state/boom-hook || { echo "missing HOOK_START for $id:"; cat ~/.local/state/boom-hook 2>/dev/null || true; exit 1; }
    grep -q "BOOM_JOURNAL_TOKEN" ~/.local/state/boom-hook || { echo "on_fail did not read journal:"; cat ~/.local/state/boom-hook; exit 1; }
    [[ $(grep -c "^HOOK_START " ~/.local/state/boom-hook) == 1 ]]
    # Crash a second time within the same hour: the hook must not run again.
    for _ in $(seq 1 40); do
      cur=$(systemctl --user show -P InvocationID boom.service)
      [[ -n $cur && $cur != "$id" && $(systemctl --user show -P ActiveState boom.service) == active ]] && break
      sleep 0.1
    done
    cur=$(systemctl --user show -P InvocationID boom.service)
    [[ -n $cur && $cur != "$id" ]] || { echo "boom.service did not restart after kill"; exit 1; }
    systemctl --user kill -s KILL boom.service
    sleep 1.5
    hits=$(grep -c "^HOOK_START " ~/.local/state/boom-hook)
    [[ $hits == 1 ]] || { echo "on_fail ran more than once in an hour ($hits):"; cat ~/.local/state/boom-hook; exit 1; }
    echo ON_FAIL_CRASH_AND_HOUR
  '
}

hook_lock_is_busy() {
  local svc='Service { name: "watch", run: "sleep infinity", on_fail: "true" }'
  apply_session "$(user_svc_body '' "$svc")" || return
  if in_vm 'flock -s /run/agos-session.lock agos apply agos/config' </dev/null >"$state/busy" 2>&1; then
    echo "the switch went on while the hook lock was held"
    return 1
  fi
  grep -F "agos-session: could not lock" "$state/busy" || { cat "$state/busy"; return 1; }
}

user_service_failure_and_broken() {
  local good='Service { name: "svc-a", run: "echo old-good >~/.local/state/svc-a-text; sleep infinity" }'
  local bad='Service { name: "svc-a", run: "echo boom-home; exit 3" }'
  apply_session "$(user_svc_body '' "$good")" || return
  local before
  before=$(system)
  if apply_session "$(user_svc_body '' "$bad")" >"$state/refused" 2>&1; then
    echo "expected failure with 'boom-home':"
    cat "$state/refused"
    return 1
  fi
  if ! grep -q "boom-home" "$state/refused" || ! grep -q "so this machine is back on $before" "$state/refused" || [[ $(system) != "$before" ]]; then
    cat "$state/refused"
    return 1
  fi
  check_vm OLD_TEXT_OK 'set -eu; systemctl --user is-active svc-a.service; grep -Fxq old-good ~/.local/state/svc-a-text; echo OLD_TEXT_OK' || return

  local flaky='Service { name: "flaky", run: "test ! -e /tmp/agos-flaky-fail || exit 3; sleep infinity", more: "[Service]\nRestart=no\n" }'
  local flaky_act='Service { name: "flaky-act", run: "test ! -e /tmp/agos-flaky-fail || exit 3; sleep infinity" }'
  in_vm 'rm -f /tmp/agos-flaky-fail' </dev/null || return
  apply_session "$(user_svc_body '' "$good, $flaky, $flaky_act")" || return
  in_vm '
    set -eu
    touch /tmp/agos-flaky-fail
    systemctl --user restart flaky.service flaky-act.service || true
    for _ in $(seq 1 40); do
      [[ $(systemctl --user show -P ActiveState flaky.service) == failed ]] && break
      sleep 0.1
    done
    systemctl --user is-failed flaky.service
    for _ in $(seq 1 40); do
      st=$(systemctl --user show -P ActiveState flaky-act.service)
      nr=$(systemctl --user show -P NRestarts flaky-act.service)
      [[ $st == activating && $nr -ge 1 ]] && break
      sleep 0.1
    done
    [[ $(systemctl --user show -P ActiveState flaky-act.service) == activating ]]
  ' </dev/null || return
  apply_session "$(user_svc_body '' "$good, $flaky, $flaky_act")" "" 'File { path: "/etc/agos-session-bump", text: "4\n" }' >"$state/out-broken" 2>&1 || { cat "$state/out-broken"; return 1; }
  grep -q "flaky" "$state/out-broken" || { echo "previously failed service was not named:"; cat "$state/out-broken"; return 1; }
  grep -q "flaky-act" "$state/out-broken" || { echo "previously activating service was not named:"; cat "$state/out-broken"; return 1; }
  in_vm 'rm -f /tmp/agos-flaky-fail' </dev/null || return
}

user_service_refusals() {
  local before
  before=$(system)
  in_vm 'test -e /etc/systemd/user/podman.service -o -e /etc/systemd/user/podman.socket' </dev/null || { echo "base lacks podman user unit"; return 1; }

  if apply_session "$(user_svc_body '' 'Service { name: "agos-box-clean", run: "sleep 60" }')" >"$state/refused" 2>&1; then
    echo "was accepted: agos-box-clean"
    return 1
  fi
  if ! grep -q "agos-" "$state/refused" || grep -q "that is a service of the machine" "$state/refused" || grep -q "so this machine is back on" "$state/refused" || [[ $(system) != "$before" ]]; then
    cat "$state/refused"
    return 1
  fi

  for bad in \
    'Service { name: "podman", run: "sleep 60" }' \
    'Service { name: "bad-user", run: "sleep 60", user: .Root }' \
    'Service { name: "bad-port", run: "sleep 60", open_ports: [8099] }' \
    'Service { name: "bad-ports", run: "sleep 60", ports: [Port { number: 8099 }] }' \
    'Service { name: "bad-keys", run: "sleep 60", keys: ["api"] }' \
    'Service { name: "bad-files", run: "sleep 60", files: [File { path: "/etc/agos-no", text: "x" }] }' \
    'Service { name: "bad-run", run: "" }'; do
    if apply_session "$(user_svc_body '' "$bad")" >"$state/refused" 2>&1; then
      echo "was accepted: $bad"
      return 1
    fi
    if ! grep -q "that is a service of the machine" "$state/refused" || grep -q "so this machine is back on" "$state/refused" || [[ $(system) != "$before" ]]; then
      cat "$state/refused"
      return 1
    fi
  done
}

invalid_user_unit() {
  local before invalid='Service { name: "typo", run: "sleep 60", more: "[Service]\nBadSetting=yes\n" }'
  before=$(system) || return
  if apply_session "$(user_svc_body '' "$invalid")" >"$state/refused" 2>&1; then
    echo "systemd warning accepted"
    return 1
  fi
  if ! grep -q BadSetting "$state/refused" || grep -q "so this machine is back on" "$state/refused" || [[ $(system) != "$before" ]]; then
    cat "$state/refused"
    return 1
  fi
}

# Another SSH login can start user@ itself. Keep the exit, switch and observation in one login.
apply_after_exit() { # EXPECTED_STATE BODY [MACHINE_SERVICES_CSV] [EXTRA_FILES_CSV]
  local expected=$1
  shift
  prepare_session "$@" || return
  tar -C "$try" -c workspace.blood config schema compose | in_vm '
    set -eu
    rm -rf agos
    mkdir agos
    tar -C agos -xm
    systemctl --user exit
    for _ in $(seq 50); do [[ $(systemctl show -P ActiveState user@1000.service) == inactive ]] && break; sleep 0.1; done
    [[ $(systemctl show -P ActiveState user@1000.service) == inactive ]] || { echo "user manager never stopped"; exit 1; }
    timeout 25 agos apply agos/config </dev/null
    st=$(systemctl show -P ActiveState user@1000.service)
    echo "user@1000.service=$st"
    [[ $st == '"$expected"' ]]
  '
}

user_manager_exit_and_stop() {
  local svc_v1='Service { name: "svc-a", run: "echo mgr-v1 >~/.local/state/mgr; sleep infinity" }'
  local svc_v2='Service { name: "svc-a", run: "echo mgr-v2 >~/.local/state/mgr; sleep infinity" }'
  local svc_v3='Service { name: "svc-a", run: "echo mgr-v3 >~/.local/state/mgr; sleep infinity" }'
  apply_after_exit active "$(user_svc_body '' "$svc_v1")" || return
  check_vm MGR_BACK 'set -eu; systemctl --user is-active svc-a.service; grep -Fxq mgr-v1 ~/.local/state/mgr; echo MGR_BACK' || return

  # Prepare a second generation with a changed user service and /etc file so undo touches user systemd.
  apply_session "$(user_svc_body '' "$svc_v2")" "" 'File { path: "/etc/agos-undo-target", text: "undo-me\n" }' || return
  local before
  before=$(system)
  in_vm '
    set -eu
    mgr=$(systemctl show -P MainPID user@1000.service)
    [[ $mgr -gt 0 ]]
    sudo kill -STOP "$mgr"
    echo "$mgr" >~/.local/state/frozen-mgr
  ' </dev/null || return

  local rc=0
  apply_session_limit 25 "$(user_svc_body '' "$svc_v3")" "" 'File { path: "/etc/agos-undo-target", text: "undo-me\n" }' >"$state/frozen-apply" 2>&1 || rc=$?
  if ((rc == 0 || rc == 124 || rc == 127)) || [[ $(system) != "$before" ]]; then
    in_vm 'sudo kill -CONT "$(cat ~/.local/state/frozen-mgr)" 2>/dev/null || true' </dev/null || true
    echo "unexpected frozen apply rc=$rc (system=$(system), expected=$before):"
    cat "$state/frozen-apply"
    return 1
  fi
  if grep -q "so this machine is back on" "$state/frozen-apply" || ! grep -qF "user manager failed or gave no answer" "$state/frozen-apply"; then
    in_vm 'sudo kill -CONT "$(cat ~/.local/state/frozen-mgr)" 2>/dev/null || true' </dev/null || true
    echo "frozen apply did not refuse cleanly before switch:"
    cat "$state/frozen-apply"
    return 1
  fi
  [[ $(in_vm 'wc -l </run/agos-live' </dev/null) == 1 ]] || {
    in_vm 'sudo kill -CONT "$(cat ~/.local/state/frozen-mgr)" 2>/dev/null || true' </dev/null || true
    echo "/run/agos-live should have 1 line after refusal"
    return 1
  }

  # Undo gen2 -> gen1 across a user service change while frozen: other steps finish, error is named, agos-live keeps both.
  local undo_rc=0
  in_vm 'timeout 30 agos undo </dev/null' </dev/null >"$state/frozen-undo" 2>&1 || undo_rc=$?
  local undo_live
  undo_live=$(in_vm 'wc -l </run/agos-live' </dev/null) || undo_live=0
  in_vm 'sudo kill -CONT "$(cat ~/.local/state/frozen-mgr)" 2>/dev/null || true; rm -f ~/.local/state/frozen-mgr' </dev/null || true
  if ((undo_rc != 0)) || ! grep -qF "user manager failed or gave no answer" "$state/frozen-undo"; then
    echo "frozen undo failed or did not name the user manager (rc=$undo_rc):"
    cat "$state/frozen-undo"
    return 1
  fi
  [[ $(in_vm 'test ! -e /etc/agos-undo-target && echo UNDONE' </dev/null) == UNDONE ]] || return
  [[ $undo_live == 2 ]] || { echo "expected /run/agos-live to keep both systems (got $undo_live lines)"; return 1; }

  # Next apply after thaw repairs the rest.
  apply_session "$(user_svc_body '' "$svc_v1")" || return
  check_vm MGR_THAWED 'set -eu; grep -Fxq mgr-v1 ~/.local/state/mgr; [[ $(wc -l </run/agos-live) == 1 ]]; echo MGR_THAWED' || return

  # Unrelated change while frozen with home services: succeeds and names the silent manager.
  in_vm '
    set -eu
    mgr=$(systemctl show -P MainPID user@1000.service)
    [[ $mgr -gt 0 ]]
    sudo kill -STOP "$mgr"
    echo "$mgr" >~/.local/state/frozen-mgr
  ' </dev/null || return
  local rel_rc=0
  apply_session_limit 25 "$(user_svc_body '' "$svc_v1")" "" 'File { path: "/etc/agos-silent-bump", text: "ok\n" }' >"$state/frozen-unrelated" 2>&1 || rel_rc=$?
  in_vm 'sudo kill -CONT "$(cat ~/.local/state/frozen-mgr)" 2>/dev/null || true; rm -f ~/.local/state/frozen-mgr' </dev/null || true
  if ((rel_rc != 0)) || ! grep -qF "user manager failed or gave no answer" "$state/frozen-unrelated"; then
    echo "unrelated change while manager frozen failed or did not name it (rc=$rel_rc):"
    cat "$state/frozen-unrelated"
    return 1
  fi
  [[ $(in_vm 'test -f /etc/agos-silent-bump && echo LIVE' </dev/null) == LIVE ]] || return

  # Without home services, an unrelated switch does not start or call the user manager.
  apply_session "$(user_svc_body '' '')" || return
  apply_after_exit inactive "$(user_svc_body '' '')" "" 'File { path: "/etc/agos-no-svc-bump", text: "1\n" }' || return
  check_vm NO_USER_MGR_CALL '
    set -eu
    test -f /etc/agos-no-svc-bump
    echo NO_USER_MGR_CALL
  '
}

slow_stop_on_undo() {
  local old='Service { name: "restored", run: "sleep infinity" }'
  local slow='Service { name: "slow", run: "trap '\''sleep 7; exit 0'\'' TERM; sleep infinity & wait" }'
  apply_session "$(user_svc_body '' "$old")" || return
  apply_session "$(user_svc_body '' "$slow")" || return
  undo_within 1 || return
  check_vm RESTORED '
    set -eu
    for _ in {1..30}; do systemctl --user is-active --quiet restored.service && break; sleep 0.1; done
    systemctl --user is-active restored.service
    [[ $(systemctl --user show -P ActiveState slow.service) == deactivating ]]
    echo RESTORED
  '
}

survives_restart_without_login() {
  local svc='Service { name: "boot-svc", run: "sleep infinity" }'
  local probe
  probe=$(boot_probe_service 'svc=; for _ in $$(seq 1 50); do svc=$$(runuser -u agent -- env XDG_RUNTIME_DIR=/run/user/1000 systemctl --user show -P ActiveState boot-svc.service 2>/dev/null || true); [ \"$$svc\" = active ] && break; sleep 0.1; done; extra=\"svc=$$svc\"')
  apply_session "$(user_svc_body '' "$svc")" "$probe" || return

  halt
  up "$(<"$state/vm")" || return
  check_vm BOOT_NO_LOGIN_OK '
    set -eu
    sudo cat /var/lib/boot-probe/probe
    sudo grep -Fxq "sessions=0" /var/lib/boot-probe/probe
    sudo grep -Fxq "svc=active" /var/lib/boot-probe/probe
    echo BOOT_NO_LOGIN_OK
  '
}

undo_removes_user_services() {
  check_vm BOOT_SVC_WAS_ACTIVE 'set -eu; systemctl --user is-active boot-svc.service; echo BOOT_SVC_WAS_ACTIVE' || return
  apply_session "$(user_svc_body '' '')" || return
  check_vm UNDO_CLEAN '
    set -eu
    if systemctl --user is-active --quiet boot-svc.service; then
      echo "boot-svc.service still active after removal"
      exit 1
    fi
    echo UNDO_CLEAN
  ' || return
  undo_within 1 || return
  check_vm UNDO_RESTORED 'set -eu; systemctl --user is-active boot-svc.service; echo UNDO_RESTORED'
}

first_home_unit() {
  # An older release did not create the link at boot.
  apply_session "$(user_svc_body '' '')" || return
  in_vm '
    set -eu
    [[ $(readlink /run/systemd/user) == /run/current-system/home/units ]]
    sudo unlink /run/systemd/user
    systemctl --user daemon-reload
  ' </dev/null || return
  apply_session "$(user_svc_body '' 'Service { name: "first", run: "sleep infinity" }')" || return
  check_vm FIRST_UNIT '
    set -eu
    [[ $(readlink /run/systemd/user) == /run/current-system/home/units ]]
    systemctl --user is-active first.service
    echo FIRST_UNIT
  '
}

tests() {
  # The test programs write their observations here. A fresh home can have no state yet.
  in_vm 'mkdir -p ~/.local/state' </dev/null || return
  expect - "H10 user service runs in home folder with session bus, H5 env, Podman socket, no agos.slice and user@ ordering" user_service_env_and_isolation
  expect H10 "runs services, sockets and timers of the user, and starts them again when their settings change" user_services_sockets_timers_and_restart
  expect - "H10 agent can stop, read logs and disable user service without root; next apply starts it" agent_stop_journal_and_disable
  expect - "H10 ~/.config/systemd/user wins, refuses new service, ignores later override, restores when deleted" user_override_wins
  expect - "H10 removing a personal timer job restores the profile job without running it" restore_timer_job
  expect - "H10 user on_fail runs once an hour with journal output and not during a switch" user_service_on_fail
  expect - "H10 apply explains why it cannot lock out a running failure hook" hook_lock_is_busy
  expect - "H10 user service failures refuse change and restore old text; previously broken or activating services are named" user_service_failure_and_broken
  expect - "H10 refuses agos- prefix, base user unit, user!=Agent, open_ports, files and empty run" user_service_refusals
  expect - "H10 a warning from systemd about a user unit refuses the change before switching" invalid_user_unit
  expect - "H10 systemctl --user exit is restarted, kill -STOP refuses service change while unrelated change and undo go on" user_manager_exit_and_stop
  expect - "H10 undo restores other services while a slow one is still stopping" slow_stop_on_undo
  expect - "H10 after restart without login: user service runs with zero user sessions" survives_restart_without_login
  expect - "H10 undo removes user services" undo_removes_user_services
  expect - "H10 the first unit works on a machine booted without the user link" first_home_unit
}
