# Switches this machine to a system and keeps it only if agos-check passes.
#   agos-activate SYSTEM     a store path
#   agos-activate --undo     the system before. It passed the check once, so there is no new check
# Until the check passes, a restart still starts the old system.
[[ $EUID == 0 ]] || exec sudo -n "$0" "$@"
[[ -e /etc/agos/version ]] || { echo "agos-activate: this is not an agOS machine" >&2; exit 2; }
what=${1:?usage: agos-activate SYSTEM}
# The new system can cut the connection of the caller. Going back must still work, so nothing here
# depends on somebody listening: programs write to a file, and a failed message is ignored.
trap '' HUP PIPE
log=/run/agos-activate.log
say() { echo "agos-activate: $*" 2>/dev/null || true; }
# agos-apply has the lock already, in the same file number.
[[ -n ${AGOS_LOCKED:-} ]] || { exec 9>/run/agos-activate.lock; flock 9; }
profile=/nix/var/nix/profiles/system
old=$(realpath /run/current-system)
default=$(realpath "$profile")
: >"$log"

# Numbers of the systems that were the default, up to now and after an undo.
generations() { find /nix/var/nix/profiles -name 'system-*-link' -printf '%f\n' | cut -d- -f2 | sort -n; }
current=$(readlink "$profile" | cut -d- -f2 || true)
if [[ $what == --undo ]]; then
  new=$default
  if [[ $old == "$default" ]]; then
    before=$(generations | while read -r n; do ((n >= current)) || echo "$n"; done | tail -n 1)
    [[ -n $before ]] || { echo "agos undo: there is no system before this one" >&2; exit 1; }
    new=$(realpath "$profile-$before-link")
  fi
else
  new=$(realpath "$what")
fi

base_of() { readlink "$1/base" || echo "$1"; }
same_base() { [[ $(base_of "$1") == "$(base_of "$2")" ]]; }
# When only the tools differ, one link is the whole switch.
only_tools=
if same_base "$old" "$new" && [[ $(realpath "$old/etc") == "$(realpath "$new/etc")" ]]; then only_tools=1; fi
switch() {
  if [[ -n $only_tools ]]; then
    ln -sfn "$1" /run/current-system.new && mv -T /run/current-system.new /run/current-system
  else
    timeout 60 "$1/bin/switch-to-configuration" test
  fi
}
# Makes a system the default. The boot menu names the profile, so it changes only with the base. Then it
# first gets the new system by its own path: at no moment does it start the kernel of one system with
# the rest of another.
keep() { # SYSTEM NIX-ENV-ARGUMENTS...
  local system=$1
  shift
  if ! same_base "$(realpath "$profile")" "$system" || ! grep -qs "init=$profile/init" /boot/grub/grub.cfg /boot/loader/entries/*.conf; then
    timeout 60 "$system/bin/switch-to-configuration" boot &&
      nix-env --profile "$profile" "$@" &&
      timeout 60 "$system/bin/switch-to-configuration" boot || return
  else
    nix-env --profile "$profile" "$@" || return
  fi
  # On the disk now: a power cut in the next seconds must not take it back.
  sync "${profile%/*}"
}

if [[ $what == --undo ]]; then
  if { [[ $new == "$default" ]] || keep "$new" --switch-generation "$before"; } >>"$log" 2>&1 && switch "$new" >>"$log" 2>&1; then
    say "back on $new"
    exit 0
  fi
  cat "$log" 2>/dev/null || true
  say "could not go back to $new. A restart starts $(realpath "$profile")"
  exit 1
fi

known=$(systemctl list-units --failed --plain --no-legend | cut -d' ' -f1)
# The new system brings its own check, because it knows its own tools.
try() {
  local undone
  switch "$new" &&
    AGOS_KNOWN_FAILED=$known timeout 60 "$new/sw/bin/agos-check" || return
  # What an undo left is not "before" the next system.
  undone=$(generations | while read -r n; do ((n <= current)) || echo "$n"; done)
  # shellcheck disable=SC2086
  [[ -z $undone ]] || nix-env --profile "$profile" --delete-generations $undone || return
  keep "$new" --set "$new"
}
if try >>"$log" 2>&1; then
  say "now on $new"
  # agOS never changes a running kernel.
  [[ $(realpath /run/booted-system/kernel) == $(realpath "$new/kernel") ]] || say "restart needed for the new kernel"
else
  switch "$old" >>"$log" 2>&1 || true
  if [[ $(realpath "$profile") != "$default" ]]; then keep "$default" --set "$default" >>"$log" 2>&1 || true; fi
  cat "$log" 2>/dev/null || true
  say "$new failed, so this machine is back on $old"
  exit 1
fi
