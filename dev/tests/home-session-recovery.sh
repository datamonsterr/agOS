# shellcheck shell=bash disable=SC2154
# Recovering profile steps and user services across cuts, undo and restart.
# shellcheck source=dev/tests/home-session.bash
. dev/tests/home-session.bash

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
  apply_session "$(user_svc_body '' '' "$full")" >"$state/full-out" 2>&1 || {
    in_vm 'sudo umount ~/.local/state/agos/steps 2>/dev/null || true' </dev/null || true
    cat "$state/full-out"
    return 1
  }
  check_vm FULL_DISK_OK '
    set -eu
    sleep 0.5
    if test -e /tmp/full-disk-step-ran; then echo "step ran despite full disk"; exit 1; fi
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

steps_after_missed_start() {
  local step='Step { name: "missed", run: "echo kept >>~/.local/state/missed" }'
  # The list changes while the unit is already installed. The new default sticks, but its start fails.
  prepare_session "$(user_svc_body '' '' "$step")" || return
  tar -C "$try" -c workspace.blood config schema compose | in_vm '
    set -eu
    rm -rf agos
    mkdir agos
    tar -C agos -xm
    systemctl --user --runtime mask agos-steps.service
    trap "systemctl --user --runtime unmask agos-steps.service" EXIT
    agos apply agos/config </dev/null
    grep -q "^missed " /nix/var/nix/profiles/system/home/steps
    test ! -e ~/.local/state/missed
  ' || return
  apply "$try" || return
  check_vm STEP_REPAIRED '
    set -eu
    for _ in {1..40}; do [[ -s ~/.local/state/agos/steps/missed ]] && break; sleep 0.1; done
    [[ $(cat ~/.local/state/missed) == kept ]]
    test ! -e /run/agos-steps
    echo STEP_REPAIRED
  '
}

# Another SSH login (including agos-guard) can start user@ itself. Keep the exit, switch and
# observation in one login, and hold the guard's look lock while a trial is running.
apply_after_exit() { # EXPECTED_STATE BODY [MACHINE_SERVICES_CSV] [EXTRA_FILES_CSV]
  local expected=$1
  shift
  prepare_session "$@" || return
  tar -C "$try" -c workspace.blood config schema compose | in_vm '
    set -eu
    rm -rf agos
    mkdir agos
    tar -C agos -xm
    run=(bash -eu -c '\''
      systemctl --user exit
      for _ in $(seq 50); do [[ $(systemctl show -P ActiveState user@1000.service) == inactive ]] && break; sleep 0.1; done
      [[ $(systemctl show -P ActiveState user@1000.service) == inactive ]] || { echo "user manager never stopped"; exit 1; }
      timeout 25 agos apply agos/config </dev/null
      st=$(systemctl show -P ActiveState user@1000.service)
      echo "user@1000.service=$st"
      [[ $st == "$1" ]]
    '\'' _ '"$expected"')
    if sudo test -e /run/agos-guard/trial.json; then
      sudo flock -w 30 -o /run/agos-guard/locks/outside runuser -u agent -- env HOME="$HOME" USER="$USER" PATH="$PATH" XDG_RUNTIME_DIR="/run/user/$UID" "${run[@]}"
    else
      "${run[@]}"
    fi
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

job_ends_during_switch() {
  # Machine services start after the snapshot and before the user manager reloads.
  # Release the timer's job then and wait for it to exit.
  local job='Service {
        name: "tick"
        when: .At { calendar: "2099-01-01" }
        more: "[Timer]\nOnActiveSec=1ms\n"
        run: "until test -e /tmp/finish-tick; do sleep 0.02; done"
    }'
  local peer='Service { name: "peer", run: "sleep infinity" }'
  local wait_job='Service {
        name: "wait-for-tick"
        run: "touch /tmp/finish-tick; export XDG_RUNTIME_DIR=/run/user/1000; until test \"$$(systemctl --user show -P ActiveState tick.service)\" = inactive; do sleep 0.02; done"
        more: "[Service]\nType=oneshot\nRemainAfterExit=yes\nRestart=no\nTimeoutStartSec=5s\n"
    }'
  apply_session "$(user_svc_body '' "$job, $peer")" || return
  check_vm TICK_RUNNING '
    set -eu
    for _ in {1..50}; do
      [[ $(systemctl --user show -P ActiveState tick.service) == activating ]] && break
      sleep 0.1
    done
    [[ $(systemctl --user show -P ActiveState tick.service) == activating ]]
    echo TICK_RUNNING
  ' || return
  apply_session "$(user_svc_body '' '')" "$wait_job" || return
  check_vm TICK_REMOVED '
    set -eu
    test -e /tmp/finish-tick
    [[ $(systemctl --user show -P ActiveState tick.timer) == inactive ]]
    [[ $(systemctl --user show -P ActiveState peer.service) == inactive ]]
    [[ /run/current-system -ef /nix/var/nix/profiles/system ]]
    echo TICK_REMOVED
  '
}

refused_stop_goes_back() {
  local before svc='Service { name: "stay", run: "sleep infinity" }'
  local manual='Service { name: "stay", run: "sleep infinity", when: .OnDemand, more: "[Unit]\nRefuseManualStop=yes\n" }'
  apply_session "$(user_svc_body '' "$svc")" || return
  before=$(system) || return
  if apply_session "$(user_svc_body '' "$manual")" >"$state/refused" 2>&1; then return 1; fi
  cat "$state/refused"
  grep -Fq "user manager failed or timed out on stop" "$state/refused" &&
    grep -Fq "so this machine is back on $before" "$state/refused" &&
    [[ $(system) == "$before" ]] && in_vm 'systemctl --user is-active stay.service'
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

boot_service_probe() {
  boot_probe_service 'svc=; for _ in $$(seq 1 50); do svc=$$(runuser -u agent -- env XDG_RUNTIME_DIR=/run/user/1000 systemctl --user show -P ActiveState boot-svc.service 2>/dev/null || true); [ \"$$svc\" = active ] && break; sleep 0.1; done; extra=\"svc=$$svc\"'
}

survives_restart_without_login() {
  local svc='Service { name: "boot-svc", run: "sleep infinity" }'
  apply_session "$(user_svc_body '' "$svc")" "$(boot_service_probe)" || return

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
  local before after
  check_vm BOOT_SVC_WAS_ACTIVE 'set -eu; systemctl --user is-active boot-svc.service; echo BOOT_SVC_WAS_ACTIVE' || return
  # Time only the change to the home profile. The machine probe must keep running.
  before=$(in_vm 'systemctl show -P InvocationID boot-probe.service' </dev/null) || return
  [[ -n $before ]] || { echo "empty InvocationID for boot-probe.service"; return 1; }
  apply_session "$(user_svc_body '' '')" "$(boot_service_probe)" || return
  check_vm UNDO_CLEAN '
    set -eu
    if systemctl --user is-active --quiet boot-svc.service; then
      echo "boot-svc.service still active after removal"
      exit 1
    fi
    echo UNDO_CLEAN
  ' || return
  undo_within 1 || return
  check_vm UNDO_RESTORED '
    set -eu
    for _ in {1..50}; do systemctl --user is-active --quiet boot-svc.service && break; sleep 0.1; done
    if ! systemctl --user is-active --quiet boot-svc.service; then
      echo "boot-svc.service did not become active within 5 s after undo ($(systemctl --user show -P ActiveState boot-svc.service 2>/dev/null || echo unknown))"
      exit 1
    fi
    echo UNDO_RESTORED
  ' || return
  after=$(in_vm 'systemctl show -P InvocationID boot-probe.service' </dev/null) || return
  [[ $before == "$after" ]] || { echo "boot-probe.service changed: $before -> $after"; return 1; }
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
  expect - "H14 full disk prevents step from running; cut mid-step lets it run again" steps_full_disk_and_cut
  expect - "H14 the same apply starts steps missed after keeping a change" steps_after_missed_start
  expect - "H10 systemctl --user exit is restarted, kill -STOP refuses service change while unrelated change and undo go on" user_manager_exit_and_stop
  expect - "H10 a removed timer stops even when its job ends during the switch" job_ends_during_switch
  expect - "H10 a refused stop still takes the machine back" refused_stop_goes_back
  expect - "H10 undo restores other services while a slow one is still stopping" slow_stop_on_undo
  expect - "H10 after restart without login: user service runs with zero user sessions" survives_restart_without_login
  expect - "H10 undo removes user services" undo_removes_user_services
  expect - "H10 the first unit works on a machine booted without the user link" first_home_unit
}
