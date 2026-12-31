# Switches this machine to a system and keeps it only if agos-check passes.
#   agos-activate /nix/store/...-nixos-system-...
# Until the check passes, a restart still starts the old system.
[[ -e /etc/agos/version ]] || { echo "agos-activate: this is not an agOS machine" >&2; exit 2; }
new=$(realpath "${1:?usage: agos-activate SYSTEM}")
# The new system can cut the connection of the caller. Going back must still work, so nothing here
# depends on somebody listening: programs write to a file, and a failed message is ignored.
trap '' HUP PIPE
log=/run/agos-activate.log
say() { echo "agos-activate: $*" 2>/dev/null || true; }
exec 9>/run/agos-activate.lock
flock 9
old=$(realpath /run/current-system)
default=$(realpath /nix/var/nix/profiles/system)
known=$(systemctl list-units --failed --plain --no-legend | cut -d' ' -f1)
: >"$log"

# The new system brings its own check, because it knows its own tools.
try() {
  timeout 60 "$new/bin/switch-to-configuration" test &&
    AGOS_KNOWN_FAILED=$known timeout 60 "$new/sw/bin/agos-check" &&
    nix-env --profile /nix/var/nix/profiles/system --set "$new" &&
    timeout 60 "$new/bin/switch-to-configuration" boot
}
if try >>"$log" 2>&1; then
  say "now on $new"
  # agOS never changes a running kernel.
  [[ $(realpath /run/booted-system/kernel) == $(realpath "$new/kernel") ]] || say "restart needed for the new kernel"
else
  timeout 60 "$old/bin/switch-to-configuration" test >>"$log" 2>&1 || true
  if [[ $(realpath /nix/var/nix/profiles/system) != "$default" ]]; then
    { nix-env --profile /nix/var/nix/profiles/system --set "$default" && "$default/bin/switch-to-configuration" boot; } >>"$log" 2>&1 || true
  fi
  cat "$log" 2>/dev/null || true
  say "$new failed, so this machine is back on $old"
  exit 1
fi
