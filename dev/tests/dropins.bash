# shellcheck shell=bash disable=SC2154,SC2034
# The daemon of Nix and its socket, for dropins and dropin-recovery.
# shellcheck source=dev/tests/switch.bash
. dev/tests/switch.bash
steady='Service { name: "steady", run: "exec sleep infinity" }'

daemon_ready() {
  in_vm 'sudo systemctl reset-failed nix-daemon.service nix-daemon.socket &&
    sudo systemctl start nix-daemon.socket && sudo systemctl start nix-daemon.service'
}

daemon_at_limit() {
  in_vm 'for i in {1..60}; do
      if [[ $(systemctl show -P Result nix-daemon.socket) == service-start-limit-hit ]] &&
        [[ $(systemctl show -P Result nix-daemon.service) == start-limit-hit ]]; then exit 0; fi
      sleep 0.05
    done
    systemctl show -p ActiveState -p Result nix-daemon.service nix-daemon.socket
    exit 1'
}

daemon_restored() {
  in_vm 'test ! -e /run/current-system/units/nix-daemon.service.d/zz-agos.conf &&
    [[ /nix/var/nix/profiles/system -ef /run/current-system ]] &&
    systemctl is-active nix-daemon.service && systemctl is-active nix-daemon.socket'
}

reject_change() { # SERVICES
  local before
  before=$(system) || return
  if config_units "$1, Service { name: \"refused\", run: \"exit 42\" }" >"$state/refused" 2>&1; then
    echo "accepted a broken service"
    return 1
  fi
  cat "$state/refused"
  grep -Fq "refused.service does not run" "$state/refused" &&
    grep -Fq "so this machine is back on $before" "$state/refused" &&
    [[ $(system) == "$before" && $(in_vm cat /run/agos-live) == "$before" ]]
}
