# shellcheck shell=bash disable=SC2154
# User services, sockets, timers (H10) and profile steps (H14) in a real VM.
# shellcheck source=dev/tests/switch.bash
. dev/tests/switch.bash

apply_session() { # BODY [MACHINE_SERVICES_CSV] [EXTRA_FILES_CSV]
  local body=$1 msvcs=${2:-} files=${3:-}
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/session_test.blood" <<EOF
$body

pub fn test_services() -> Vec<Service> { [$msvcs] }
pub fn test_files() -> Vec<File> { [$files] }
EOF
  sed -i '0,/open_ports: .*/s//open_ports: [], services: test_services(), files: test_files(), home: test_home()/' "$try/config/machines.blood"
  apply "$try"
}

check_vm() { # MARKER SCRIPT
  local marker=$1 out
  out=$(in_vm "$2" </dev/null 2>&1) || { printf '%s\n' "$out"; return 1; }
  grep -Fxq "$marker" <<<"$out" || { echo "missing marker $marker in output:"; printf '%s\n' "$out"; return 1; }
}

user_svc_body() { # EXTRA_ENV [EXTRA_SERVICES] [STEPS]
  local h5=$1 more=${2:-} steps=${3:-}
  cat <<EOF
namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.shell.env = [$h5]
    h.services = [$more]
    h.steps = [$steps]
    h
}
EOF
}

user_service_env_and_isolation() {
  local probe='Service {
        name: "session-probe"
        run: "printf \"pwd=%s\\nh5=%s\\nuid=%s\\n\" \"$$(pwd)\" \"$$AGOS_H5_VAR\" \"$$(id -u)\" >~/.local/state/session-probe; busctl --user status >/dev/null && echo bus=ok >>~/.local/state/session-probe || echo bus=fail >>~/.local/state/session-probe; podman --remote info >/dev/null 2>&1 && echo podman=ok >>~/.local/state/session-probe || echo podman=fail >>~/.local/state/session-probe; sleep infinity"
    }'
  apply_session "$(user_svc_body 'EnvVar { name: "AGOS_H5_VAR", value: "from-h5" }' "$probe")" || return
  check_vm SESSION_ENV_OK '
    set -eu
    [[ -L /run/systemd/user && $(readlink /run/systemd/user) == /run/current-system/home/units ]] || { echo "/run/systemd/user is not a link to /run/current-system/home/units"; exit 1; }
    ! find ~/.config/systemd/user -maxdepth 2 -name "session-probe*" 2>/dev/null | grep -q .
    for _ in $(seq 1 50); do [[ -s ~/.local/state/session-probe ]] && grep -q podman= ~/.local/state/session-probe && break; sleep 0.1; done
    cat ~/.local/state/session-probe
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
    echo SESSION_ENV_OK
  '
}

reload_count() {
  in_vm 'systemctl --user show -P ReloadCount' </dev/null
}

user_services_sockets_timers_and_restart() {
  local svc_a_one='Service { name: "svc-a", run: "echo \"$$VER:$$$$\" >~/.local/state/svc-a; sleep infinity", env: [EnvVar { name: "VER", value: "one" }] }'
  local svc_a_two=${svc_a_one//one/two}
  local svc_b='Service { name: "svc-b", run: "sleep infinity" }'
  local tick='Service { name: "tick", run: "date +%s%N >>~/.local/state/tick-times", when: .At { calendar: "*:*:0/1" } }'
  local sock='Service { name: "sock-echo", packages: ["python3"], run: "python3 -c \"import socket; f=socket.socket(fileno=3); c,_=f.accept(); c.sendall(b'\''SOCK_OK\\n'\''); c.close()\"", when: .OnConnect {}, more: "[Socket]\nListenStream=127.0.0.1:18091\n" }'

  apply_session "$(user_svc_body 'EnvVar { name: "AGOS_H5_VAR", value: "v1" }' "$svc_a_one, $svc_b, $tick, $sock")" || return
  check_vm H10_INITIAL_OK '
    set -eu
    systemctl --user is-active svc-a.service svc-b.service tick.timer sock-echo.socket
    for _ in $(seq 1 40); do [[ $(grep -c . ~/.local/state/tick-times 2>/dev/null || true) -ge 2 ]] && break; sleep 0.1; done
    [[ $(grep -c . ~/.local/state/tick-times) -ge 2 ]]
    [[ $(curl -s --max-time 2 http://127.0.0.1:18091 || true) == SOCK_OK ]] || [[ $(timeout 2 python3 -c "import socket; s=socket.create_connection((\"127.0.0.1\",18091),2); print(s.recv(64).decode().strip())") == SOCK_OK ]]
    grep -q "^one:" ~/.local/state/svc-a
    echo H10_INITIAL_OK
  ' || return

  local pids_before pids_after reloads_before reloads_after
  pids_before=$(in_vm 'systemctl --user show -P MainPID svc-a.service svc-b.service | paste -sd" "' </dev/null) || return
  [[ $pids_before =~ ^[1-9][0-9]*\ [1-9][0-9]*$ ]] || { echo "invalid pids: $pids_before"; return 1; }

  apply_session "$(user_svc_body 'EnvVar { name: "AGOS_H5_VAR", value: "v1" }' "$svc_a_two, $svc_b, $tick, $sock")" || return
  pids_after=$(in_vm 'systemctl --user show -P MainPID svc-a.service svc-b.service | paste -sd" "' </dev/null) || return
  echo "pids before=$pids_before after-env=$pids_after"
  [[ ${pids_after% *} != "${pids_before% *}" && ${pids_after#* } == "${pids_before#* }" ]] || return
  check_vm SVC_A_TWO 'set -eu; grep -q "^two:" ~/.local/state/svc-a; echo SVC_A_TWO' || return

  pids_before=$pids_after
  apply_session "$(user_svc_body 'EnvVar { name: "AGOS_H5_VAR", value: "v2" }' "$svc_a_two, $svc_b, $tick, $sock")" || return
  pids_after=$(in_vm 'systemctl --user show -P MainPID svc-a.service svc-b.service | paste -sd" "' </dev/null) || return
  echo "pids before-h5=$pids_before after-h5=$pids_after"
  [[ $pids_after == "$pids_before" ]] || return

  reloads_before=$(reload_count) || return
  apply_session "$(user_svc_body 'EnvVar { name: "AGOS_H5_VAR", value: "v2" }' "$svc_a_two, $svc_b, $tick, $sock")" "" 'File { path: "/etc/agos-session-bump", text: "1\n" }' || return
  pids_after=$(in_vm 'systemctl --user show -P MainPID svc-a.service svc-b.service | paste -sd" "' </dev/null) || return
  reloads_after=$(reload_count) || return
  [[ $pids_after == "$pids_before" && $reloads_after == "$reloads_before" ]] || {
    echo "unexpected reload or restart: pids $pids_before -> $pids_after, reloads $reloads_before -> $reloads_after"
    return 1
  }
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
  ! apply_session "$(user_svc_body '' "$manual")" >"$state/refused" 2>&1 || { echo "expected refusal with 'move it aside':"; cat "$state/refused"; return 1; }
  if ! grep -q "move it aside" "$state/refused" || [[ $(system) != "$before" ]]; then cat "$state/refused"; return 1; fi

  in_vm 'set -eu; ln -sf /dev/null ~/.config/systemd/user/manual.service' </dev/null || return
  ! apply_session "$(user_svc_body '' "$manual")" >"$state/refused" 2>&1 || { echo "expected refusal for mask with 'move it aside':"; cat "$state/refused"; return 1; }
  if ! grep -q "move it aside" "$state/refused" || [[ $(system) != "$before" ]]; then cat "$state/refused"; return 1; fi

  in_vm 'rm -f ~/.config/systemd/user/manual.service' </dev/null || return
  apply_session "$(user_svc_body '' "$manual")" || return
  check_vm OURS_OK 'set -eu; for _ in $(seq 1 30); do [[ -s ~/.local/state/manual ]] && break; sleep 0.1; done; grep -Fxq ours ~/.local/state/manual; echo OURS_OK' || return

  in_vm 'set -eu; printf "[Service]\nExecStart=/bin/sh -c '\''echo theirs >~/.local/state/manual; sleep infinity'\''\n" >~/.config/systemd/user/manual.service; systemctl --user daemon-reload; systemctl --user restart manual.service' </dev/null || return
  apply_session "$(user_svc_body '' "${manual//ours/ours-v2}")" >"$state/out-override" 2>&1 || { cat "$state/out-override"; return 1; }
  grep -q "manual" "$state/out-override" || { echo "override was not named:"; cat "$state/out-override"; return 1; }
  check_vm THEIRS_STAYS 'set -eu; grep -Fxq theirs ~/.local/state/manual; echo THEIRS_STAYS' || return

  in_vm 'rm -f ~/.config/systemd/user/manual.service' </dev/null || return
  apply_session "$(user_svc_body '' "${manual//ours/ours-v2}")" "" 'File { path: "/etc/agos-session-bump", text: "3\n" }' || return
  check_vm OURS_BACK 'set -eu; grep -Fxq ours-v2 ~/.local/state/manual; echo OURS_BACK'
}

user_service_failure_and_broken() {
  local good='Service { name: "svc-a", run: "echo old-good >~/.local/state/svc-a-text; sleep infinity" }'
  local bad='Service { name: "svc-a", run: "echo boom-home; exit 3" }'
  apply_session "$(user_svc_body '' "$good")" || return
  local before
  before=$(system)
  ! apply_session "$(user_svc_body '' "$bad")" >"$state/refused" 2>&1 || { echo "expected failure with 'boom-home':"; cat "$state/refused"; return 1; }
  if ! grep -q "boom-home" "$state/refused" || ! grep -q "so this machine is back on $before" "$state/refused" || [[ $(system) != "$before" ]]; then cat "$state/refused"; return 1; fi
  check_vm OLD_TEXT_OK 'set -eu; systemctl --user is-active svc-a.service; grep -Fxq old-good ~/.local/state/svc-a-text; echo OLD_TEXT_OK' || return

  local flaky='Service { name: "flaky", run: "test ! -e /tmp/agos-flaky-fail || exit 3; sleep infinity" }'
  in_vm 'rm -f /tmp/agos-flaky-fail' </dev/null || return
  apply_session "$(user_svc_body '' "$good, $flaky")" || return
  in_vm 'set -eu; touch /tmp/agos-flaky-fail; systemctl --user restart flaky.service || true; for _ in $(seq 1 40); do [[ $(systemctl --user show -P ActiveState flaky.service) == failed ]] && break; sleep 0.1; done; systemctl --user is-failed flaky.service' </dev/null || return
  apply_session "$(user_svc_body '' "$good, $flaky")" "" 'File { path: "/etc/agos-session-bump", text: "4\n" }' >"$state/out-broken" 2>&1 || { cat "$state/out-broken"; return 1; }
  grep -q "flaky" "$state/out-broken" || { echo "previously broken service was not named:"; cat "$state/out-broken"; return 1; }
  in_vm 'rm -f /tmp/agos-flaky-fail' </dev/null || return
}

user_service_refusals() {
  local before
  before=$(system)
  for bad in \
    'Service { name: "agos-box-clean", run: "sleep 60" }' \
    'Service { name: "bad-user", run: "sleep 60", user: .Root }' \
    'Service { name: "bad-port", run: "sleep 60", open_ports: [8099] }' \
    'Service { name: "bad-run", run: "" }'; do
    ! apply_session "$(user_svc_body '' "$bad")" >"$state/refused" 2>&1 || { echo "was accepted: $bad"; return 1; }
    if ! grep -q "that is a service of the machine" "$state/refused" || [[ $(system) != "$before" ]]; then cat "$state/refused"; return 1; fi
  done
}

user_manager_exit_and_stop() {
  local svc='Service { name: "svc-a", run: "echo mgr-ok >~/.local/state/mgr; sleep infinity" }'
  in_vm 'systemctl --user exit || true; sleep 0.5' </dev/null || return
  apply_session "$(user_svc_body '' "$svc")" || return
  check_vm MGR_BACK 'set -eu; systemctl --user is-active svc-a.service; grep -Fxq mgr-ok ~/.local/state/mgr; echo MGR_BACK' || return

  # Prepare a previous generation with an unrelated /etc file so undo can run while frozen.
  apply_session "$(user_svc_body '' "$svc")" "" 'File { path: "/etc/agos-undo-target", text: "undo-me\n" }' || return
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
  timeout 25 apply_session "$(user_svc_body '' "${svc//mgr-ok/mgr-frozen}")" >"$state/frozen-apply" 2>&1 || rc=$?
  if ((rc == 0)) || [[ $(system) != "$before" ]]; then
    in_vm 'sudo kill -CONT "$(cat ~/.local/state/frozen-mgr)" 2>/dev/null || true' </dev/null || true
    cat "$state/frozen-apply"
    return 1
  fi
  local undo_rc=0
  timeout 30 in_vm 'agos undo' </dev/null >"$state/frozen-undo" 2>&1 || undo_rc=$?
  in_vm 'sudo kill -CONT "$(cat ~/.local/state/frozen-mgr)" 2>/dev/null || true; rm -f ~/.local/state/frozen-mgr' </dev/null || true
  ((undo_rc == 0)) || { cat "$state/frozen-undo"; return 1; }
  [[ $(in_vm 'test ! -e /etc/agos-undo-target && echo UNDONE' </dev/null) == UNDONE ]] || return
  apply_session "$(user_svc_body '' "${svc//mgr-ok/mgr-thawed}")" || return
  check_vm MGR_THAWED 'set -eu; grep -Fxq mgr-thawed ~/.local/state/mgr; echo MGR_THAWED'
}

step_runs_once_and_reports_failure() {
  local s1='Step { name: "count-step", run: "test -e /tmp/agos-step-ok || { echo STEP_FAIL_LINE; exit 1; }; echo run >>~/.local/state/step-count", reads: [".config/step-input"] }'
  local s2=${s1/echo run/echo run2}
  in_vm 'rm -f ~/.local/state/step-count ~/.local/state/agos/steps/count-step; touch /tmp/agos-step-ok' </dev/null || return

  local body
  body=$(cat <<EOF
namespace fleet
pub fn test_home() -> Home {
    let h = empty_home()
    h.files = [HomeFile { path: ".config/step-input", text: "v1\n", run: false }, HomeFile { path: ".config/other", text: "a\n", run: false }]
    h.steps = [$s1]
    h
}
EOF
)
  apply_session "$body" >"$state/step-out" 2>&1 || { cat "$state/step-out"; return 1; }
  grep -q "steps run: count-step, see agos check" "$state/step-out" || { echo "missing 'steps run: count-step, see agos check':"; cat "$state/step-out"; return 1; }
  check_vm STEP_1 'set -eu; for _ in $(seq 1 40); do [[ -s ~/.local/state/agos/steps/count-step ]] && break; sleep 0.1; done; [[ $(wc -l <~/.local/state/step-count) == 1 ]]; echo STEP_1' || return

  # No change: does not run again.
  apply_session "$body" || return
  check_vm STEP_STILL_1 'set -eu; sleep 0.5; [[ $(wc -l <~/.local/state/step-count) == 1 ]]; echo STEP_STILL_1' || return

  # Unrelated file change: does not run again.
  apply_session "${body/text: \"a\\n\"/text: \"b\\n\"}" || return
  check_vm STEP_UNRELATED_1 'set -eu; sleep 0.5; [[ $(wc -l <~/.local/state/step-count) == 1 ]]; echo STEP_UNRELATED_1' || return

  # File in reads changes: runs again.
  apply_session "${body/text: \"v1\\n\"/text: \"v2\\n\"}" || return
  check_vm STEP_READ_2 'set -eu; for _ in $(seq 1 40); do [[ $(wc -l <~/.local/state/step-count) == 2 ]] && break; sleep 0.1; done; [[ $(wc -l <~/.local/state/step-count) == 2 ]]; echo STEP_READ_2' || return

  # Failing step: apply succeeds and agos check names it with its last lines.
  in_vm 'rm -f /tmp/agos-step-ok' </dev/null || return
  local fail_body=${body/text: \"v1\\n\"/text: \"v2\\n\"}
  fail_body=${fail_body/"$s1"/"$s2"}
  apply_session "$fail_body" >"$state/step-fail-out" 2>&1 || { cat "$state/step-fail-out"; return 1; }
  grep -q "steps run: count-step, see agos check" "$state/step-fail-out" || { cat "$state/step-fail-out"; return 1; }
  check_vm STEP_FAIL_REPORTED '
    set -eu
    for _ in $(seq 1 40); do
      out=$(sudo agos-check 2>&1 || true)
      if grep -q "count-step" <<<"$out" && grep -q "STEP_FAIL_LINE" <<<"$out"; then break; fi
      sleep 0.1
    done
    out=$(sudo agos-check 2>&1 || true)
    echo "$out"
    grep -q "count-step" <<<"$out"
    grep -q "STEP_FAIL_LINE" <<<"$out"
    [[ $(systemctl --user show -P Restart agos-steps.service) == on-failure ]]
    echo STEP_FAIL_REPORTED
  ' || return

  # Fix sentinel and restart agos-steps: succeeds and clears check report.
  in_vm 'set -eu; touch /tmp/agos-step-ok; systemctl --user restart agos-steps.service' </dev/null || return
  check_vm STEP_RECOVERED '
    set -eu
    for _ in $(seq 1 40); do [[ $(wc -l <~/.local/state/step-count) == 3 ]] && break; sleep 0.1; done
    [[ $(wc -l <~/.local/state/step-count) == 3 ]]
    out=$(sudo agos-check 2>&1 || true)
    ! grep -q "STEP_FAIL_LINE" <<<"$out"
    echo STEP_RECOVERED
  '
}

steps_order_and_no_overlap() {
  local first='Step { name: "first", run: "test ! -e /tmp/step-lock && touch /tmp/step-lock; echo first-start >>~/.local/state/step-order; sleep 0.5; echo first-end >>~/.local/state/step-order; rm -f /tmp/step-lock; exit 1" }'
  local second='Step { name: "second", run: "test ! -e /tmp/step-lock || { echo OVERLAP >>~/.local/state/step-order; exit 2; }; echo second-start >>~/.local/state/step-order; echo second-end >>~/.local/state/step-order" }'
  in_vm 'rm -f /tmp/step-lock ~/.local/state/step-order' </dev/null || return
  apply_session "$(user_svc_body '' '' "$first, $second")" || return
  check_vm ORDER_OK '
    set -eu
    for _ in $(seq 1 50); do grep -q second-end ~/.local/state/step-order 2>/dev/null && break; sleep 0.1; done
    cat ~/.local/state/step-order
    ! grep -q OVERLAP ~/.local/state/step-order
    [[ $(paste -sd"," ~/.local/state/step-order) == first-start,first-end,second-start,second-end ]]
    echo ORDER_OK
  '
}

steps_async_refused_and_undo() {
  local slow='Step { name: "slow-step", run: "sleep 10; echo done >~/.local/state/slow-done" }'
  in_vm 'rm -f ~/.local/state/slow-done' </dev/null || return
  local start=${EPOCHREALTIME/./} elapsed_ms
  apply_session "$(user_svc_body '' '' "$slow")" >"$state/slow-out" 2>&1 || { cat "$state/slow-out"; return 1; }
  elapsed_ms=$(((${EPOCHREALTIME/./} - start) / 1000))
  echo "--    slow step apply: ${elapsed_ms} ms"
  ((elapsed_ms < 6000)) || { echo "apply waited for the 10 s step (${elapsed_ms} ms)"; return 1; }
  grep -q "steps run: slow-step, see agos check" "$state/slow-out" || { echo "missing 'steps run: slow-step, see agos check':"; cat "$state/slow-out"; return 1; }
  check_vm SLOW_DONE 'set -eu; for _ in $(seq 1 150); do [[ -s ~/.local/state/slow-done ]] && break; sleep 0.1; done; grep -Fxq done ~/.local/state/slow-done; echo SLOW_DONE' || return

  # Refused system never runs its step.
  local refused='Step { name: "refused-step", run: "touch /tmp/refused-step-ran" }'
  in_vm 'rm -f /tmp/refused-step-ran' </dev/null || return
  ! apply_session "$(user_svc_body '' '' "$refused")" 'Service { name: "boom-sys", run: "exit 3" }' >"$state/refused" 2>&1 || { cat "$state/refused"; return 1; }
  check_vm REFUSED_NO_STEP 'set -eu; sleep 0.5; test ! -e /tmp/refused-step-ran; echo REFUSED_NO_STEP' || return

  # Undo reruns the previous step whose hash is not the last one that succeeded.
  local s_old='Step { name: "undo-step", run: "echo old >>~/.local/state/undo-step" }'
  local s_new='Step { name: "undo-step", run: "echo new >>~/.local/state/undo-step" }'
  in_vm 'rm -f ~/.local/state/undo-step' </dev/null || return
  apply_session "$(user_svc_body '' '' "$s_old")" || return
  check_vm UNDO_STEP_1 'set -eu; for _ in $(seq 1 40); do [[ -s ~/.local/state/undo-step ]] && break; sleep 0.1; done; [[ $(paste -sd"," ~/.local/state/undo-step) == old ]]; echo UNDO_STEP_1' || return
  apply_session "$(user_svc_body '' '' "$s_new")" || return
  check_vm UNDO_STEP_2 'set -eu; for _ in $(seq 1 40); do [[ $(wc -l <~/.local/state/undo-step) == 2 ]] && break; sleep 0.1; done; [[ $(paste -sd"," ~/.local/state/undo-step) == old,new ]]; echo UNDO_STEP_2' || return
  in_vm 'agos undo' </dev/null || return
  check_vm UNDO_STEP_3 'set -eu; for _ in $(seq 1 40); do [[ $(wc -l <~/.local/state/undo-step) == 3 ]] && break; sleep 0.1; done; [[ $(paste -sd"," ~/.local/state/undo-step) == old,new,old ]]; echo UNDO_STEP_3'
}

steps_full_disk_and_cut() {
  # Full disk on ~/.local/state/agos/steps prevents the step from executing.
  local full='Step { name: "full-step", run: "touch /tmp/full-disk-step-ran" }'
  in_vm '
    set -eu
    rm -f /tmp/full-disk-step-ran
    mkdir -p ~/.local/state/agos/steps
    sudo mount -t tmpfs -o size=64k,mode=0755,uid=1000,gid=100 tmpfs ~/.local/state/agos/steps
    dd if=/dev/zero of=~/.local/state/agos/steps/.fill bs=1k count=64 2>/dev/null || true
  ' </dev/null || return
  apply_session "$(user_svc_body '' '' "$full")" >"$state/full-out" 2>&1 || true
  check_vm FULL_DISK_OK '
    set -eu
    sleep 0.5
    test ! -e /tmp/full-disk-step-ran || { echo "step ran despite full disk"; exit 1; }
    sudo umount ~/.local/state/agos/steps
    systemctl --user start agos-steps.service
    for _ in $(seq 1 40); do test -e /tmp/full-disk-step-ran && break; sleep 0.1; done
    test -e /tmp/full-disk-step-ran || { echo "step did not run after freeing disk"; exit 1; }
    echo FULL_DISK_OK
  ' || { in_vm 'sudo umount ~/.local/state/agos/steps 2>/dev/null || true' </dev/null || true; return 1; }

  # Cut in the middle lets the step run again and leaves no new hash until success.
  local cut='Step { name: "cut-step", run: "echo start >>~/.local/state/cut-step; sleep 5; echo done >>~/.local/state/cut-step" }'
  in_vm 'rm -f ~/.local/state/cut-step ~/.local/state/agos/steps/cut-step' </dev/null || return
  apply_session "$(user_svc_body '' '' "$cut")" || return
  check_vm CUT_RERUN_OK '
    set -eu
    for _ in $(seq 1 40); do grep -q start ~/.local/state/cut-step 2>/dev/null && break; sleep 0.1; done
    grep -q start ~/.local/state/cut-step || { echo "cut-step never started"; exit 1; }
    systemctl --user kill -s KILL agos-steps.service
    sleep 0.3
    test ! -s ~/.local/state/agos/steps/cut-step || { echo "cut-step hash was written before completion"; exit 1; }
    systemctl --user start agos-steps.service
    for _ in $(seq 1 100); do grep -q done ~/.local/state/cut-step 2>/dev/null && break; sleep 0.1; done
    [[ $(grep -c start ~/.local/state/cut-step) == 2 ]]
    test -s ~/.local/state/agos/steps/cut-step
    echo CUT_RERUN_OK
  '
}

survives_restart_without_login() {
  local svc='Service { name: "boot-svc", run: "sleep infinity" }'
  local step='Step { name: "boot-step", run: "echo boot >>~/.local/state/boot-step" }'
  local probe='Service {
        name: "boot-probe"
        user: .Root
        run: "sessions=$$(loginctl list-sessions --no-legend | wc -l); user=$$(systemctl show -P ActiveState user@1000.service || true); svc=; for _ in $$(seq 1 50); do svc=$$(runuser -u agent -- env XDG_RUNTIME_DIR=/run/user/1000 systemctl --user show -P ActiveState boot-svc.service 2>/dev/null || true); [ \"$$svc\" = active ] && break; sleep 0.1; done; printf \"sessions=%s\\nuser=%s\\nsvc=%s\\n\" \"$$sessions\" \"$$user\" \"$$svc\" >probe"
        more: "[Unit]\nBefore=sshd.service\nAfter=user@1000.service\n[Service]\nType=oneshot\nRemainAfterExit=yes\nRestart=no\n"
    }'
  in_vm 'rm -f ~/.local/state/boot-step' </dev/null || return
  apply_session "$(user_svc_body '' "$svc" "$step")" "$probe" || return
  check_vm BEFORE_REBOOT 'set -eu; for _ in $(seq 1 40); do [[ -s ~/.local/state/boot-step ]] && break; sleep 0.1; done; [[ $(wc -l <~/.local/state/boot-step) == 1 ]]; echo BEFORE_REBOOT' || return

  halt
  up "$(<"$state/vm")" || return
  check_vm BOOT_NO_LOGIN_OK '
    set -eu
    sudo cat /var/lib/boot-probe/probe
    sudo grep -Fxq "sessions=0" /var/lib/boot-probe/probe
    sudo grep -Fxq "svc=active" /var/lib/boot-probe/probe
    sleep 0.5
    [[ $(wc -l <~/.local/state/boot-step) == 1 ]]
    echo BOOT_NO_LOGIN_OK
  '
}

undo_removes_user_services() {
  check_vm BOOT_SVC_WAS_ACTIVE 'set -eu; systemctl --user is-active boot-svc.service; echo BOOT_SVC_WAS_ACTIVE' || return
  apply_session "$(user_svc_body '' '')" || return
  check_vm UNDO_CLEAN '
    set -eu
    ! systemctl --user is-active boot-svc.service
    echo UNDO_CLEAN
  ' || return
  in_vm 'agos undo' </dev/null || return
  check_vm UNDO_RESTORED 'set -eu; systemctl --user is-active boot-svc.service; echo UNDO_RESTORED'
}

tests() {
  expect - "H10 user service runs in home folder with session bus, H5 env, Podman socket and no agos.slice" user_service_env_and_isolation
  expect H10 "runs services, sockets and timers of the user, and starts them again when their settings change" user_services_sockets_timers_and_restart
  expect - "H10 agent can stop, read logs and disable user service without root; next apply starts it" agent_stop_journal_and_disable
  expect - "H10 ~/.config/systemd/user wins, refuses new service, ignores later override, restores when deleted" user_override_wins
  expect - "H10 user service failures refuse change and restore old text; previously broken service is named" user_service_failure_and_broken
  expect - "H10 refuses base user unit name, user!=Agent, open_ports and empty run" user_service_refusals
  expect - "H10 systemctl --user exit is restarted, and kill -STOP refuses apply while undo continues" user_manager_exit_and_stop
  expect H14 "runs a program once after a change of the profile, and says so when it fails" step_runs_once_and_reports_failure
  expect - "H14 two steps run in order without overlap even when the first fails" steps_order_and_no_overlap
  expect - "H14 step of 10 s does not delay switch; refused system never runs step; undo reruns old step" steps_async_refused_and_undo
  expect - "H14 full disk prevents step from running; cut mid-step lets it run again" steps_full_disk_and_cut
  expect - "H10 H14 after restart without login: user service runs and succeeded step does not rerun" survives_restart_without_login
  expect - "H10 undo removes user services" undo_removes_user_services
}
