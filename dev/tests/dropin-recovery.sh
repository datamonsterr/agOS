# shellcheck shell=bash disable=SC2154
# A bad drop-in after a cut during activation, and a system from the boot menu.
# shellcheck source=dev/tests/dropins.bash
. dev/tests/dropins.bash

retry_cut_dropin() { # With a start limit, or between automatic restarts.
  local before limit='StartLimitIntervalSec=60s\nStartLimitBurst=2' delay=50ms
  if [[ ${1:-} == loop ]]; then limit=StartLimitIntervalSec=0; delay=1s; fi
  before=$(system) || return
  daemon_ready || return
  write_units "$steady, Service { name: \"nix-daemon\", run: \"\", more: \"[Unit]\\n$limit\\n[Service]\\nRestart=always\\nRestartSec=$delay\\nRuntimeMaxSec=150ms\\n\" }" || return
  cut_switch check || return
  if [[ ${1:-} == loop ]]; then
    in_vm 'for i in {1..50}; do [[ $(systemctl show -P SubState nix-daemon) == auto-restart ]] && exit 0; sleep 0.05; done; exit 1' || return
  else daemon_at_limit || return; fi
  if [[ ${1:-} == other ]]; then
    write_units "$steady, Service { name: \"after-cut\", run: \"exit 42\" }" || return
    tar -C "$try" -c config | in_vm "tar -C agos -xm" || return
  fi
  if in_vm agos apply agos/config >"$state/retry" 2>&1; then
    cat "$state/retry"
    echo "retry kept a broken drop-in"
    return 1
  fi
  cat "$state/retry"
  [[ ${1:-} != other ]] || grep -q "after-cut.service does not run" "$state/retry" || return 1
  grep -F "so this machine is back on $before" "$state/retry" &&
    [[ $(system) == "$before" ]] && daemon_restored
}

boot_menu_rollback() {
  local older default
  config_units "$steady" || return
  older=$(system) || return
  config_units "$steady, Service { name: \"nix-daemon\", run: \"\", more: \"[Service]\\nMemoryMax=512M\\n\" }" || return
  default=$(system) || return
  [[ $older != "$default" ]] || return 1
  halt
  up "$(<"$state/vm")" "" "$older" || return
  in_vm "[[ /run/booted-system -ef $older && /run/current-system -ef $older && /nix/var/nix/profiles/system -ef $default ]]" &&
    reject_change "$steady" &&
    in_vm "[[ /nix/var/nix/profiles/system -ef $default ]] && systemctl is-active steady"
}

tests() {
  config_units "$steady" >/dev/null
  expect - "retry after a cut in agos-check rejects the broken drop-in and restores the daemon and socket" retry_cut_dropin
  expect - "retry after a cut also rejects a drop-in between automatic restarts" retry_cut_dropin loop
  expect - "a different bad config after a cut returns to the last default" retry_cut_dropin other
  expect - "a refused change returns to the system chosen in the boot menu" boot_menu_rollback
}
