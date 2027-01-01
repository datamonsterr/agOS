# shellcheck shell=bash disable=SC2154
# Changes of units of the base system, and what a stop, a switch and an undo do to services.
# shellcheck source=dev/tests/switch.bash
. dev/tests/switch.bash
steady='Service { name: "steady", run: "exec sleep infinity" }'

# Let only the first run fail or wait. A second run would finish successfully
# and be inactive, so checking a job like a daemon would refuse the switch.
base_job_untouched() ( # failed | activating
  local name=systemd-tmpfiles-clean mark=/run/agos-job-runs first='exit 23'
  local rule=/run/systemd/system/$name.service.d/00-test-job.conf
  [[ $1 == failed ]] || first='exec /run/current-system/sw/bin/sleep infinity'
  in_vm "sudo mkdir -p '${rule%/*}' && test ! -e '$rule' && sudo tee '$rule' >/dev/null" <<UNIT || return
[Service]
ExecStart=
ExecStart=/bin/sh -c 'if test -e $mark; then echo again >>$mark; exit 0; fi; echo first >$mark; $first'
UNIT
  trap 'in_vm "sudo systemctl stop $name; sudo systemctl reset-failed $name; sudo rm -f $mark $rule; sudo systemctl daemon-reload"' EXIT
  in_vm "sudo systemctl daemon-reload && [[ \$(systemctl show -P Type $name) == oneshot ]] &&
    sudo systemctl start --no-block $name || exit 1
    for i in {1..50}; do
      if [[ -s $mark && \$(systemctl show -P ActiveState $name) == $1 ]]; then exit 0; fi
      sleep 0.05
    done
    systemctl status $name
    exit 1" || return
  if config_units "$steady, Service { name: \"$name\", run: \"\", env: [EnvVar { name: \"TEST_JOB\", value: \"yes\" }] }" &&
    in_vm "test -f /run/current-system/units/$name.service.d/zz-agos.conf && [[ \$(systemctl show -P ActiveState $name) == $1 ]]" &&
    undo_within 1 &&
    in_vm "[[ \$(systemctl show -P ActiveState $name) == $1 && \$(sudo cat $mark) == first ]]"; then
    return 0
  fi
  in_vm "systemctl show -p ActiveState -p Result $name; sudo cat $mark"
  return 1
)

job_started() {
  in_vm "for i in {1..40}; do
    if [[ -f /var/lib/quietjob/starts && \$(wc -l </var/lib/quietjob/starts) == $1 ]]; then exit 0; fi
    sleep 0.1
  done; echo 'expected $1 starts'; exit 1"
}

on_fail_not_called_on_stop_switch_undo() {
  local quiet quiet_v2 quietjob quietjob_v2 hits hook
  quiet='Service { name: "quiet", run: "exec sleep infinity", on_fail: "echo AGOS_HOOK_QUIET id=$$MONITOR_INVOCATION_ID" }'
  quiet_v2='Service { name: "quiet", run: "exec sleep 999", on_fail: "echo AGOS_HOOK_QUIET id=$$MONITOR_INVOCATION_ID" }'
  # The second job fails after undo has released its lock. Both commands really start.
  quietjob='Service { name: "quietjob", run: "trap '\''exit 11'\'' TERM; echo $$INVOCATION_ID >> starts; sleep 999", when: .At { calendar: "2099-01-01 00:00:00" }, on_fail: "echo AGOS_HOOK_QUIET undo-job id=$$MONITOR_INVOCATION_ID" }'
  quietjob_v2=${quietjob/exit 11/sleep 0.8; exit 12}
  config_units "$steady, $quiet, $quietjob" || return
  hook=$(in_vm systemctl show -P OnFailure quiet) || return
  [[ -n $hook ]] || { echo "quiet.service has no OnFailure unit"; return 1; }
  in_vm 'sudo systemctl stop quiet && sudo systemctl start --no-block quietjob' || return
  job_started 1 || return
  config_units "$steady, $quiet_v2, $quietjob_v2" || return
  in_vm 'sudo systemctl start --no-block quietjob' || return
  job_started 2 || return
  undo_within 1 || return
  job_started 3 || return
  in_vm sleep 0.5 || return
  hits=$(in_vm 'sudo journalctl -b -o cat --no-pager | grep -c "^AGOS_HOOK_QUIET " || true') || return
  [[ $hits == 0 ]] || {
    echo "on_fail ran during stop/switch/undo: hits=$hits"
    in_vm 'sudo journalctl -b -o cat --no-pager --grep "^AGOS_HOOK_QUIET "'
    return 1
  }
  # Prove this same service does call on_fail when it crashes outside the activation lock.
  in_vm 'sudo systemctl kill -s KILL quiet
    for i in $(seq 1 20); do
      c=$(sudo journalctl -b -o cat --no-pager | grep -c "^AGOS_HOOK_QUIET " || true)
      [[ $c == 1 ]] && exit 0
      sleep 0.25
    done
    echo "on_fail did not fire when quiet crashed (hits=$c)"; exit 1' || return
  # A later manual stop that exits with an error must still call the hook for this very job.
  in_vm 'id=$(tail -n1 /var/lib/quietjob/starts)
    sudo systemctl stop quietjob
    for i in {1..30}; do
      if sudo journalctl -b -q -o cat --no-pager -u agos-failed@quietjob.service | grep -Fx "AGOS_HOOK_QUIET undo-job id=$id"; then
        sudo systemctl reset-failed quietjob
        exit
      fi
      sleep 0.1
    done
    echo "manual stop of quietjob missing its hook for $id"; exit 1'
}

user_slice_limit() {
  local limit before svc
  limit='cat /sys/fs/cgroup/user.slice/user-1000.slice/memory.max'
  before=$(in_vm "$limit") || return
  [[ -n $before && $before != 4294967296 ]] || return 1
  svc='Service { name: "user-1000.slice", run: "", more: "[Slice]\nMemoryMax=4G\n" }'
  config_units "$steady, $svc" || return
  [[ $(in_vm "$limit") == 4294967296 ]] || { echo "missing limit on user-1000.slice"; return 1; }
  config_units "$steady" && [[ $(in_vm "$limit") == "$before" ]]
}

undo_within_s3_3() {
  local base_max now_max before pid added
  config_units "$steady" || return
  before=$(system) || return
  pid=$(in_vm systemctl show -P MainPID steady) || return
  base_max=$(in_vm systemctl show -P MemoryMax nix-daemon) || return
  [[ -n $base_max && $base_max != 536870912 ]] || { echo "unexpected base nix-daemon MemoryMax=$base_max"; return 1; }
  added='Service { name: "nix-daemon", run: "", more: "[Service]\nMemoryMax=536870912\n" },
    Service { name: "undowatch", run: "true", when: .OnChange { path: "/run/undo.flag" } },
    Service { name: "undosock", run: "true", when: .OnConnect {}, more: "[Socket]\nListenStream=/run/undo.sock\n" },
    Service { name: "undojob", run: "true", when: .At { calendar: "2099-01-01 00:00:00" } },
    Service { name: "undoapp", run: "echo $$WORD > word; exec sleep infinity", on_fail: "echo failed", env: [EnvVar { name: "WORD", value: "here" }], files: [File { path: "/etc/undoapp/note", text: "yes" }] }'
  config_units "$steady, $added" || return
  now_max=$(in_vm systemctl show -P MemoryMax nix-daemon) || return
  [[ $now_max == 536870912 ]] || { echo "nix-daemon MemoryMax=$now_max (want 536870912)"; return 1; }
  in_vm 'for unit in undoapp.service undowatch.path undosock.socket undojob.timer; do systemctl is-active "$unit" || exit 1; done
    test -S /run/undo.sock && grep -Fx here /var/lib/undoapp/word && grep -Fx yes /etc/undoapp/note &&
    systemctl cat agos-failed@undoapp.service >/dev/null' || return
  undo_within 1 || return
  now_max=$(in_vm systemctl show -P MemoryMax nix-daemon) || return
  [[ $now_max == "$base_max" ]] || { echo "nix-daemon MemoryMax=$now_max after undo (want $base_max)"; return 1; }
  [[ $(system) == "$before" && $(in_vm systemctl show -P MainPID steady) == "$pid" ]] &&
    in_vm 'test ! -e /run/undo.sock && test ! -e /etc/undoapp/note &&
      [[ -z $(systemctl list-units --all --plain --no-legend "undo*" "agos-failed@undo*") ]] &&
      ! systemctl cat agos-failed@undoapp.service >/dev/null 2>&1'
}

refuse_manual_stop() {
  local before
  before=$(in_vm 'systemctl is-active --quiet systemd-tmpfiles-setup &&
    [[ $(systemctl show -P RefuseManualStop systemd-tmpfiles-setup) == yes ]] &&
    systemctl show -P InvocationID systemd-tmpfiles-setup') || return
  [[ -n $before ]] || return 1
  config_units "$steady, Service { name: \"systemd-tmpfiles-setup\", run: \"\", env: [EnvVar { name: \"AGOS_DEFERRED\", value: \"yes\" }] }" >"$state/protected" 2>&1 ||
    { cat "$state/protected"; return 1; }
  cat "$state/protected"
  grep -q 'systemd-tmpfiles-setup.service.*restart' "$state/protected" &&
    in_vm test -f /run/current-system/units/systemd-tmpfiles-setup.service.d/zz-agos.conf &&
    [[ $(in_vm systemctl show -P InvocationID systemd-tmpfiles-setup) == "$before" ]]
}

keep_base_processes() {
  local first bus login
  bus='Service { name: "dbus", run: "", env: [EnvVar { name: "AGOS_DEFERRED", value: "yes" }] }'
  login=${bus/dbus/systemd-logind}
  first=$(in_vm 'systemctl show -P MainPID dbus systemd-logind') || return
  [[ $(grep -cE '^[1-9][0-9]*$' <<<"$first") == 2 ]] || { echo "missing base PID: $first"; return 1; }
  config_units "$steady, $bus, $login" >"$state/deferred" 2>&1 || { cat "$state/deferred"; return 1; }
  cat "$state/deferred"
  [[ $(in_vm 'systemctl show -P MainPID dbus systemd-logind') == "$first" ]] || { echo "a protected service restarted"; return 1; }
  grep -q 'dbus.service.*restart' "$state/deferred" && grep -q 'systemd-logind.service.*restart' "$state/deferred" &&
    in_vm 'for name in dbus systemd-logind; do test -f /run/current-system/units/$name.service.d/zz-agos.conf || exit 1; done'
}

tests() {
  config_units "$steady" >/dev/null
  expect - "a drop-in leaves a failed base job for its next run" base_job_untouched failed
  expect - "a drop-in leaves a running base job alone" base_job_untouched activating
  expect U32 "a stop, a switch and an undo do not call on_fail" on_fail_not_called_on_stop_switch_undo
  expect - "a user-UID.slice drop-in changes the live limit and removal restores it" user_slice_limit
  expect U32 "undo takes changes back within the time of S3.3" undo_within_s3_3
  expect - "drop-ins for dbus and logind wait for a restart and say so" keep_base_processes
  expect - "a drop-in with RefuseManualStop waits for a restart and is named" refuse_manual_stop
}
