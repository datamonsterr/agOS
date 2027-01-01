# shellcheck shell=bash disable=SC2154
# A failed daemon or a bad drop-in.
# shellcheck source=dev/tests/dropins.bash
. dev/tests/dropins.bash

broken_dropin_goes_back() { # SERVICE SETTINGS
  local before status=0
  before=$(system) || return
  in_vm 'sudo systemctl start nix-daemon && systemctl is-active nix-daemon && systemctl is-active nix-daemon.socket' || return
  config_units "$steady, Service { name: \"nix-daemon\", run: \"\", more: \"[Service]\\nRestart=always\\nRestartSec=1\\n$1\\n\" }" >"$state/dropin" 2>&1 || status=$?
  cat "$state/dropin"
  if ((status == 0)); then
    echo "kept a broken nix-daemon drop-in"
    in_vm "sudo agos-activate '$before' && sudo systemctl restart nix-daemon"
    return 1
  fi
  grep -F "so this machine is back on $before" "$state/dropin" &&
    [[ $(system) == "$before" ]] && in_vm 'systemctl is-active nix-daemon && systemctl is-active nix-daemon.socket &&
      ! test -e /run/current-system/units/nix-daemon.service.d/zz-agos.conf'
}

unrelated_base_failure() {
  daemon_ready || return
  in_vm 'sudo systemctl kill -s KILL nix-daemon.service || exit 1
    for i in {1..30}; do systemctl is-failed --quiet nix-daemon.service && exit 0; sleep 0.05; done
    exit 1' || return
  config_units "$steady" hello && in_vm systemctl is-failed nix-daemon.service && daemon_ready
}

# A fault outside the agOS config survives every restart, even after rollback.
failed_before_dropin() ( # add | undo | remove | reject
  local before rule=/run/systemd/system/nix-daemon.service.d/00-test-failure.conf
  local dropin='Service { name: "nix-daemon", run: "", env: [EnvVar { name: "HARMLESS", value: "yes" }] }'
  local file=/run/current-system/units/nix-daemon.service.d/zz-agos.conf
  daemon_ready && config_units "$steady" || return
  before=$(system) || return
  if [[ $1 == undo || $1 == remove ]]; then config_units "$steady, $dropin" || return; fi
  in_vm "sudo mkdir -p '${rule%/*}' && test ! -e '$rule' && sudo tee '$rule' >/dev/null" <<'UNIT' || return
[Unit]
StartLimitIntervalSec=0
[Service]
Restart=no
ExecStartPre=/bin/sh -c 'exit 76'
UNIT
  trap 'in_vm "sudo rm $rule && sudo systemctl daemon-reload" && daemon_ready' EXIT
  in_vm 'sudo systemctl daemon-reload && ! sudo systemctl restart nix-daemon && systemctl is-failed nix-daemon' || return
  case $1 in
    add) config_units "$steady, $dropin" && in_vm test -f "$file" ;;
    undo) in_vm agos undo && [[ $(system) == "$before" ]] && in_vm test ! -e "$file" ;;
    remove) config_units "$steady" && in_vm test ! -e "$file" ;;
    reject)
      reject_change "$steady, $dropin" && in_vm test ! -e "$file" &&
        config_units "$steady" hello && in_vm hello && in_vm agos undo && [[ $(system) == "$before" ]]
      ;;
  esac || return
  in_vm 'systemctl is-failed nix-daemon && [[ /nix/var/nix/profiles/system -ef /run/current-system ]]'
)

# The hash order of these particular names happens to put the socket first even
# in a single invocation. Check the two actual calls, independently of that order.
socket_before_daemon() {
  in_vm sudo bash -se <<'TRACE'
log=$(mktemp)
trap 'rm -f "$log"' EXIT
strace -f -s 512 -e trace=execve -o "$log" agos undo
awk '
  /execve\(.*\["systemctl", "(start|restart)"/ && / = 0$/ {
    print
    if (/"nix-daemon\.socket"/) socket = NR
    if (/"nix-daemon\.service"/) service = NR
  }
  END { exit !(socket && socket < service) }
' "$log"
TRACE
}

# Let the drop-in pass its check, then fail each new start until the socket fails too.
repair_after_limit() { # undo | order | apply, [TOOL]
  local dropin='Service { name: "nix-daemon", run: "", more: "[Unit]\nStartLimitIntervalSec=60s\nStartLimitBurst=3\n[Service]\nRestart=always\nRestartSec=50ms\nExecStartPre=/bin/sh -c '\''test ! -e /run/deny-daemon'\''\n" }'
  daemon_ready && config_units "$steady, $dropin" "${2:-}" || return
  in_vm 'sudo touch /run/deny-daemon && ! sudo systemctl restart nix-daemon' || return
  daemon_at_limit || return
  if [[ $1 == undo ]]; then
    undo_within 1 || return
  elif [[ $1 == order ]]; then
    socket_before_daemon || return
  else
    # An existing failure must not veto an unrelated change of tools.
    config_units "$steady, $dropin" hello && daemon_at_limit || return
    config_units "$steady" || return
  fi
  in_vm sudo rm /run/deny-daemon && daemon_restored
}

tests() {
  config_units "$steady" >/dev/null
  expect - "a base service that cannot start with its drop-in comes back" broken_dropin_goes_back "ExecStartPre=/bin/sh -c 'exit 42'"
  expect - "a base service that loops after startup also comes back" broken_dropin_goes_back "RuntimeMaxSec=150ms"
  expect - "hitting a service start limit also restores its socket" broken_dropin_goes_back "RuntimeMaxSec=150ms\\n[Unit]\\nStartLimitIntervalSec=30s\\nStartLimitBurst=2"
  expect - "an unrelated base failure does not block a change of tools" unrelated_base_failure
  expect - "a lasting base failure allows a new drop-in" failed_before_dropin add
  expect - "a lasting base failure allows undo of a drop-in" failed_before_dropin undo
  expect - "a lasting base failure allows removing a drop-in" failed_before_dropin remove
  expect - "a lasting base failure allows rollback of a rejected drop-in and the next change" failed_before_dropin reject
  expect - "undo repairs a daemon and its socket after a late start limit" repair_after_limit undo
  expect - "undo starts the socket in its own call before the daemon" repair_after_limit order strace
  expect - "removing a drop-in repairs a daemon and its socket after a late start limit" repair_after_limit apply
}
