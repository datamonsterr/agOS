# shellcheck shell=bash disable=SC2154
# User services, sockets, timers, overrides, on_fail and manager handling (H10) in a real VM.
# shellcheck source=dev/tests/home-session.bash
. dev/tests/home-session.bash

user_service_env_and_isolation() {
  local probe='Service {
        name: "session-probe"
        run: "printf \"pwd=%s\\nh5=%s\\nuid=%s\\n\" \"$$(pwd)\" \"$$TEST_H5_VAR\" \"$$(id -u)\" >~/.local/state/session-probe; busctl --user status >/dev/null && echo bus=ok >>~/.local/state/session-probe || echo bus=fail >>~/.local/state/session-probe; podman --remote info >/dev/null 2>&1 && echo podman=ok >>~/.local/state/session-probe || echo podman=fail >>~/.local/state/session-probe; sleep infinity"
    }'
  apply_session "$(user_svc_body 'EnvVar { name: "TEST_H5_VAR", value: "from-h5" }' "$probe")" || return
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

  apply_session "$(user_svc_body 'EnvVar { name: "TEST_H5_VAR", value: "v1" }' "$svc_a_one, $svc_b, $tick, $sock")" || return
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

  apply_session "$(user_svc_body 'EnvVar { name: "TEST_H5_VAR", value: "v1" }' "$svc_a_two, $svc_b, $tick, $sock")" || return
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
  apply_session "$(user_svc_body 'EnvVar { name: "TEST_H5_VAR", value: "v2" }' "$svc_a_two, $svc_b, $tick, $sock")" || return
  pids_after=$(user_pids svc-a.service svc-b.service) || return
  reloads_after=$(reload_count) || return
  echo "pids before-h5=$pids_before after-h5=$pids_after reloads $reloads_before->$reloads_after"
  [[ $pids_after == "$pids_before" && $reloads_after == "$reloads_before" ]] || {
    echo "unexpected reload or restart on H5 change: pids $pids_before -> $pids_after, reloads $reloads_before -> $reloads_after"
    return 1
  }
  check_vm H5_UPDATED '
    set -eu
    [[ $(systemd-run --user --quiet --wait --collect --pipe printenv TEST_H5_VAR) == v2 ]]
    echo H5_UPDATED
  ' || return

  reloads_before=$reloads_after
  apply_session "$(user_svc_body 'EnvVar { name: "TEST_H5_VAR", value: "v2" }' "$svc_a_two, $svc_b, $tick, $sock")" "" 'File { path: "/etc/agos-session-bump", text: "1\n" }' || return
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
    systemd-run --user --quiet --wait --collect --pipe bash -c '\''[[ ! -v TEST_H5_VAR ]]'\''
    echo H5_REMOVED
  '
}

agent_stop_journal_and_disable() {
  local svc='Service { name: "svc-a", run: "echo SVC_A_JOURNAL_LINE; sleep infinity", env: [EnvVar { name: "VER", value: "two" }] }'
  apply_session "$(user_svc_body 'EnvVar { name: "TEST_H5_VAR", value: "v2" }' "$svc")" || return
  check_vm AGENT_CTRL_OK '
    set -eu
    journalctl --user-unit svc-a.service --no-pager | grep -q SVC_A_JOURNAL_LINE || { echo "missing SVC_A_JOURNAL_LINE in journalctl --user-unit svc-a.service"; exit 1; }
    systemctl --user stop svc-a.service
    [[ $(systemctl --user show -P ActiveState svc-a.service) == inactive ]]
    systemctl --user disable svc-a.service
    echo AGENT_CTRL_OK
  ' || return
  apply_session "$(user_svc_body 'EnvVar { name: "TEST_H5_VAR", value: "v2" }' "$svc")" "" 'File { path: "/etc/agos-session-bump", text: "2\n" }' || return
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
  check_vm OLD_TEXT_OK '
    set -eu
    for _ in {1..50}; do
      systemctl --user is-active --quiet svc-a.service && grep -Fxq old-good ~/.local/state/svc-a-text 2>/dev/null && break
      sleep 0.1
    done
    if ! systemctl --user is-active --quiet svc-a.service; then
      echo "svc-a.service did not become active within 5 s after undo ($(systemctl --user show -P ActiveState svc-a.service 2>/dev/null || echo unknown))"
      exit 1
    fi
    grep -Fxq old-good ~/.local/state/svc-a-text
    echo OLD_TEXT_OK
  ' || return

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
    # A restart can pass through active between two calls. Wait for the longer retry delay.
    for _ in {1..80}; do
      state=$(systemctl --user show -p ActiveState,SubState,NRestarts flaky-act.service)
      if [[ $state == *ActiveState=activating* && $state == *SubState=auto-restart* &&
            $state =~ NRestarts=([0-9]+) && ${BASH_REMATCH[1]} -ge 2 ]]; then exit 0; fi
      sleep 0.1
    done
    echo "flaky-act.service did not enter its retry delay: $state"
    exit 1
  ' </dev/null || return
  apply_session "$(user_svc_body '' "$good, $flaky, $flaky_act")" "" 'File { path: "/etc/agos-session-bump", text: "4\n" }' >"$state/out-broken" 2>&1 || { cat "$state/out-broken"; return 1; }
  grep -Fq "flaky.service was already failed" "$state/out-broken" || { echo "previously failed service was not named:"; cat "$state/out-broken"; return 1; }
  grep -Fq "flaky-act.service was already activating" "$state/out-broken" || { echo "previously activating service was not named:"; cat "$state/out-broken"; return 1; }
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
}
