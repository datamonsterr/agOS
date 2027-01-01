# shellcheck shell=bash disable=SC2154
# Profile steps (H14) in a real VM.
# shellcheck source=dev/tests/home-session.bash
. dev/tests/home-session.bash

profile_example() {
  local body
  body=$(cat <<'EOF'
namespace fleet
pub fn test_home() -> Home {
    let h = empty_home()
    h.shell.env = [EnvVar { name: "SSH_AUTH_SOCK", value: "~/.local/state/agent.sock" }]
    h.services = [Service { name: "key-agent", run: "mkdir -p ~/.local/state; if test -S \"$$SSH_AUTH_SOCK\"; then rm -f \"$$SSH_AUTH_SOCK\"; fi; exec ssh-agent -D -a \"$$SSH_AUTH_SOCK\"" }]
    h.git.email = "agent@example.com"
    h.steps = [Step { name: "git-email", run: "git config user.email >~/.local/state/git-email", reads: [".gitconfig"] }]
    h
}
EOF
)
  apply_session "$body" || return
  check_vm PROFILE_EXAMPLE '
    set -eu
    systemctl --user is-active key-agent.service
    [[ -S $SSH_AUTH_SOCK && $SSH_AUTH_SOCK == "$HOME/.local/state/agent.sock" ]]
    for _ in {1..40}; do [[ -s ~/.local/state/agos/steps/git-email ]] && break; sleep 0.1; done
    grep -Fxq agent@example.com ~/.local/state/git-email
    pid=$(systemctl --user show -P MainPID key-agent.service)
    systemctl --user kill --signal=KILL key-agent.service
    for _ in {1..50}; do
      next=$(systemctl --user show -P MainPID key-agent.service)
      [[ $next -gt 0 && $next != "$pid" ]] && ssh-add -l 2>&1 | grep -q "no identities" && break
      sleep 0.1
    done
    [[ $next -gt 0 && $next != "$pid" ]]
    ssh-add -l 2>&1 | grep -q "no identities"
    echo PROFILE_EXAMPLE
  '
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

  # Taken out and put back with the same hash: counts as done.
  apply_session "${body/"$s1"/}" || return
  apply_session "$body" || return
  check_vm STEP_OUT_AND_BACK_1 'set -eu; sleep 0.5; [[ $(wc -l <~/.local/state/step-count) == 1 ]]; echo STEP_OUT_AND_BACK_1' || return

  # File in reads changes: runs again.
  apply_session "${body/text: \"v1\\n\"/text: \"v2\\n\"}" || return
  check_vm STEP_READ_2 'set -eu; for _ in $(seq 1 40); do [[ $(wc -l <~/.local/state/step-count) == 2 ]] && break; sleep 0.1; done; [[ $(wc -l <~/.local/state/step-count) == 2 ]]; echo STEP_READ_2' || return

  # Failing step: apply succeeds, sudo agos-check exits 0 and names it with its last lines.
  in_vm 'rm -f /tmp/agos-step-ok' </dev/null || return
  local fail_body=${body/text: \"v1\\n\"/text: \"v2\\n\"}
  fail_body=${fail_body/"$s1"/"$s2"}
  apply_session "$fail_body" >"$state/step-fail-out" 2>&1 || { cat "$state/step-fail-out"; return 1; }
  grep -q "steps run: count-step, see agos check" "$state/step-fail-out" || { cat "$state/step-fail-out"; return 1; }
  check_vm STEP_FAIL_REPORTED '
    set -eu
    out=""
    for _ in $(seq 1 40); do
      out=$(sudo agos-check 2>&1)
      if grep -q "count-step" <<<"$out" && grep -q "STEP_FAIL_LINE" <<<"$out"; then break; fi
      sleep 0.1
    done
    echo "$out"
    grep -q "count-step" <<<"$out"
    grep -q "STEP_FAIL_LINE" <<<"$out"
    [[ $(systemctl --user show -P Restart agos-steps.service) == on-failure ]]
    echo STEP_FAIL_REPORTED
  ' || return

  # Next apply still passes while the step fails.
  apply_session "${fail_body/text: \"a\\n\"/text: \"c\\n\"}" || return

  # Fix sentinel and restart agos-steps: succeeds and clears check report.
  in_vm 'set -eu; touch /tmp/agos-step-ok; systemctl --user restart agos-steps.service' </dev/null || return
  check_vm STEP_RECOVERED '
    set -eu
    for _ in $(seq 1 40); do [[ $(wc -l <~/.local/state/step-count) == 3 ]] && break; sleep 0.1; done
    [[ $(wc -l <~/.local/state/step-count) == 3 ]]
    out=$(sudo agos-check 2>&1)
    if grep -q "STEP_FAIL_LINE" <<<"$out"; then
      echo "STEP_FAIL_LINE still reported:"
      echo "$out"
      exit 1
    fi
    echo STEP_RECOVERED
  '
}

step_reads_git_folder_and_ignore() {
  local body
  body=$(cat <<'EOF'
namespace fleet
pub fn test_home() -> Home {
    let h = empty_home()
    h.git.name = "Agent"
    h.git.email = "a@example.com"
    h.git.ignore = ["*.tmp"]
    h.git.folders = [GitFolder { folder: "~/work", name: "Work", email: "w1@example.com", signing: .Off, settings: [] }]
    h.steps = [
        Step { name: "git-cfg", run: "echo cfg >>~/.local/state/git-cfg-count", reads: [".gitconfig"] },
        Step { name: "git-ign", run: "echo ign >>~/.local/state/git-ign-count", reads: [".config/git/ignore"] },
    ]
    h
}
EOF
)
  in_vm 'rm -f ~/.local/state/git-cfg-count ~/.local/state/git-ign-count ~/.local/state/agos/steps/git-cfg ~/.local/state/agos/steps/git-ign' </dev/null || return
  apply_session "$body" || return
  check_vm GIT_STEPS_1 '
    set -eu
    for _ in $(seq 1 40); do [[ -s ~/.local/state/agos/steps/git-cfg && -s ~/.local/state/agos/steps/git-ign ]] && break; sleep 0.1; done
    [[ $(wc -l <~/.local/state/git-cfg-count) == 1 && $(wc -l <~/.local/state/git-ign-count) == 1 ]]
    echo GIT_STEPS_1
  ' || return

  # Changing a git folder email changes git/folder-0, so a step reading .gitconfig must rerun.
  apply_session "${body/w1@example.com/w2@example.com}" || return
  check_vm GIT_FOLDER_RERUN '
    set -eu
    for _ in $(seq 1 40); do [[ $(wc -l <~/.local/state/git-cfg-count) == 2 ]] && break; sleep 0.1; done
    [[ $(wc -l <~/.local/state/git-cfg-count) == 2 ]]
    [[ $(wc -l <~/.local/state/git-ign-count) == 1 ]]
    echo GIT_FOLDER_RERUN
  ' || return

  # Changing git.ignore reruns only the step reading .config/git/ignore.
  local ign_body=${body/w1@example.com/w2@example.com}
  ign_body=${ign_body/\*.tmp/\*.bak}
  apply_session "$ign_body" || return
  check_vm GIT_IGNORE_RERUN '
    set -eu
    for _ in $(seq 1 40); do [[ $(wc -l <~/.local/state/git-ign-count) == 2 ]] && break; sleep 0.1; done
    [[ $(wc -l <~/.local/state/git-ign-count) == 2 ]]
    [[ $(wc -l <~/.local/state/git-cfg-count) == 2 ]]
    echo GIT_IGNORE_RERUN
  '
}

step_writes_before_success() {
  local step='Step { name: "write", run: "echo ready >~/.local/state/written" }'
  prepare_session "$(user_svc_body '' '' "$step")" || return
  sed -i 's/"uv",/"uv", "strace",/' "$try/config/machines.blood" || return
  apply "$try" || return
  check_vm STEP_SYNC '
    set -eu
    systemctl --user start agos-steps.service
    work=$(mktemp -d)
    strace -qq -e trace=sync,rename -o "$work/calls" /run/current-system/agos/run-steps "$work"
    cat "$work/calls"
    test -s "$work/write"
    awk '\''/^sync\(\).* = 0/ { synced=1 } /^rename\(.*\/write".* = 0/ && synced { saved=1 } END { exit !saved }'\'' "$work/calls"
    echo STEP_SYNC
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
    if grep -q OVERLAP ~/.local/state/step-order; then echo "steps overlapped"; exit 1; fi
    [[ $(paste -sd"," ~/.local/state/step-order) == first-start,first-end,second-start,second-end ]]
    echo ORDER_OK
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

steps_async_change_refused_and_undo() {
  local slow='Step { name: "slow-step", run: "sleep 10; echo done >~/.local/state/slow-done" }'
  in_vm 'rm -f ~/.local/state/slow-done' </dev/null || return
  local start=${EPOCHREALTIME/./} elapsed_ms
  apply_session "$(user_svc_body '' '' "$slow")" >"$state/slow-out" 2>&1 || { cat "$state/slow-out"; return 1; }
  elapsed_ms=$(((${EPOCHREALTIME/./} - start) / 1000))
  echo "--    slow step apply: ${elapsed_ms} ms"
  ((elapsed_ms < 6000)) || { echo "apply waited for the 10 s step (${elapsed_ms} ms)"; return 1; }
  grep -q "steps run: slow-step, see agos check" "$state/slow-out" || { echo "missing 'steps run: slow-step, see agos check':"; cat "$state/slow-out"; return 1; }
  check_vm SLOW_DONE 'set -eu; for _ in $(seq 1 150); do [[ -s ~/.local/state/slow-done ]] && break; sleep 0.1; done; grep -Fxq done ~/.local/state/slow-done; echo SLOW_DONE' || return

  # A second change while agos-steps is still running must still run after the first finishes.
  local run1='Step { name: "overlap-one", run: "echo first-start >>~/.local/state/overlap-steps; sleep 4; echo first-end >>~/.local/state/overlap-steps" }'
  local run2='Step { name: "overlap-two", run: "echo second-ran >>~/.local/state/overlap-steps" }'
  in_vm 'rm -f ~/.local/state/overlap-steps ~/.local/state/agos/steps/overlap-one ~/.local/state/agos/steps/overlap-two' </dev/null || return
  apply_session "$(user_svc_body '' '' "$run1")" || return
  check_vm OVERLAP_STARTED 'set -eu; for _ in $(seq 1 40); do grep -q first-start ~/.local/state/overlap-steps 2>/dev/null && break; sleep 0.1; done; grep -q first-start ~/.local/state/overlap-steps; echo OVERLAP_STARTED' || return
  apply_session "$(user_svc_body '' '' "$run1, $run2")" || return
  check_vm OVERLAP_SECOND_RAN '
    set -eu
    for _ in $(seq 1 120); do grep -q second-ran ~/.local/state/overlap-steps 2>/dev/null && break; sleep 0.1; done
    cat ~/.local/state/overlap-steps
    [[ $(grep -c "^first-start$" ~/.local/state/overlap-steps) == 1 ]]
    [[ $(paste -sd"," ~/.local/state/overlap-steps) == first-start,first-end,second-ran ]]
    echo OVERLAP_SECOND_RAN
  ' || return

  # Refused system never runs its step.
  local refused='Step { name: "refused-step", run: "touch /tmp/refused-step-ran" }'
  in_vm 'rm -f /tmp/refused-step-ran' </dev/null || return
  if apply_session "$(user_svc_body '' '' "$refused")" 'Service { name: "boom-sys", run: "exit 3" }' >"$state/refused" 2>&1; then
    echo "expected refusal for boom-sys:"
    cat "$state/refused"
    return 1
  fi
  check_vm REFUSED_NO_STEP 'set -eu; sleep 0.5; test ! -e /tmp/refused-step-ran; echo REFUSED_NO_STEP' || return

  # Undo reruns the previous step whose hash is not the last one that succeeded.
  local s_old='Step { name: "undo-step", run: "echo old >>~/.local/state/undo-step" }'
  local s_new='Step { name: "undo-step", run: "echo new >>~/.local/state/undo-step" }'
  in_vm 'rm -f ~/.local/state/undo-step' </dev/null || return
  apply_session "$(user_svc_body '' '' "$s_old")" || return
  check_vm UNDO_STEP_1 'set -eu; for _ in $(seq 1 40); do [[ -s ~/.local/state/undo-step ]] && break; sleep 0.1; done; [[ $(paste -sd"," ~/.local/state/undo-step) == old ]]; echo UNDO_STEP_1' || return
  apply_session "$(user_svc_body '' '' "$s_new")" || return
  check_vm UNDO_STEP_2 'set -eu; for _ in $(seq 1 40); do [[ $(wc -l <~/.local/state/undo-step) == 2 ]] && break; sleep 0.1; done; [[ $(paste -sd"," ~/.local/state/undo-step) == old,new ]]; echo UNDO_STEP_2' || return
  undo_within 1 || return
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

steps_survive_restart_without_login() {
  local s_done='Step { name: "boot-step", run: "echo boot >>~/.local/state/boot-step" }'
  local s_missing='Step { name: "missing-boot-step", run: "echo boot >>~/.local/state/missing-boot-count" }'
  local probe
  probe=$(boot_probe_service 'for _ in $$(seq 1 80); do if test -s /home/agent/.local/state/agos/steps/missing-boot-step; then extra=steps=ready; break; fi; sleep 0.1; done')
  in_vm 'rm -f ~/.local/state/boot-step ~/.local/state/missing-boot-count ~/.local/state/agos/steps/boot-step ~/.local/state/agos/steps/missing-boot-step' </dev/null || return
  apply_session "$(user_svc_body '' '' "$s_done, $s_missing")" "$probe" || return
  check_vm BEFORE_REBOOT '
    set -eu
    for _ in $(seq 1 40); do [[ -s ~/.local/state/agos/steps/boot-step && -s ~/.local/state/agos/steps/missing-boot-step ]] && break; sleep 0.1; done
    [[ $(wc -l <~/.local/state/boot-step) == 1 ]]
    [[ $(wc -l <~/.local/state/missing-boot-count) == 1 ]]
    for _ in $(seq 1 40); do
      st=$(systemctl --user show -P ActiveState agos-steps.service)
      [[ $st != activating && $st != active ]] && break
      sleep 0.1
    done
    # Remove the second step hash so it must run at boot, while boot-step stays done.
    rm -f ~/.local/state/agos/steps/missing-boot-step
    sync -f ~
    echo BEFORE_REBOOT
  ' || return

  halt
  up "$(<"$state/vm")" || return
  check_vm BOOT_STEPS_OK '
    set -eu
    sudo cat /var/lib/boot-probe/probe
    sudo grep -Fxq "sessions=0" /var/lib/boot-probe/probe
    sudo grep -Fxq "steps=ready" /var/lib/boot-probe/probe
    for _ in $(seq 1 80); do
      [[ -s ~/.local/state/agos/steps/missing-boot-step ]] && [[ $(wc -l <~/.local/state/missing-boot-count 2>/dev/null || echo 0) == 2 ]] && break
      sleep 0.1
    done
    wc -l ~/.local/state/{boot-step,missing-boot-count}
    [[ $(wc -l <~/.local/state/missing-boot-count) == 2 ]]
    test -s ~/.local/state/agos/steps/missing-boot-step
    [[ $(wc -l <~/.local/state/boot-step) == 1 ]]
    echo BOOT_STEPS_OK
  '
}

tests() {
  expect - "H10 H14 an SSH agent and a step that reads Git settings" profile_example
  expect H14 "runs a program once after a change of the profile, and says so when it fails" step_runs_once_and_reports_failure
  expect - "H14 step reading .gitconfig reruns when git folder email changes; .config/git/ignore stays separate" step_reads_git_folder_and_ignore
  expect - "H14 save step output on disk before recording success" step_writes_before_success
  expect - "H14 two steps run in order without overlap even when the first fails" steps_order_and_no_overlap
  expect - "H14 the same apply starts steps missed after keeping a change" steps_after_missed_start
  expect - "H14 step of 10 s does not delay switch; change while running still runs; refused system skips step; undo reruns old step" steps_async_change_refused_and_undo
  expect - "H14 full disk prevents step from running; cut mid-step lets it run again" steps_full_disk_and_cut
  expect - "H14 after restart without login: finished step does not rerun and missing step runs at boot" steps_survive_restart_without_login
}
