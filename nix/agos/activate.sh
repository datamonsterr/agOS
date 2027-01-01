# Switches this machine to a system and keeps it only if agos-check passes.
#   agos-activate SYSTEM     a store path
#   agos-activate --undo     the system before. It passed the check once, so there is no new check
#   agos-activate --back SYSTEM   only for agos-guard: nobody can log in, so every step has less time
# Until the check passes, a restart still starts the old system. After it, the new one is on trial, see guard.py.
[[ $EUID == 0 ]] || exec sudo -n "$0" "$@"
[[ -e /etc/agos/version ]] || { echo "agos-activate: this is not an agOS machine" >&2; exit 2; }
what=${1:?usage: agos-activate SYSTEM}
# The new system can cut the connection of the caller. Going back must still work, so nothing here
# depends on somebody listening: programs write to a file, and a failed message is ignored.
trap '' HUP PIPE
log=/run/agos-activate.log
home_errors=
report_home() { [[ -z $home_errors ]] || echo "$home_errors" >&2 || true; }
say() { echo "agos-activate: $*" 2>/dev/null || true; }
# Who waits for it lets agos-guard go first: nobody can log in then. It needs less than 2 minutes.
take_lock() {
  (umask 077; : >>/run/agos-activate.lock)
  # Who can open it can also hold it.
  chmod 600 /run/agos-activate.lock
  exec 9<>/run/agos-activate.lock
  until flock 9 && [[ -z $(find /run/agos-guard/first -mmin -2 2>/dev/null) ]]; do flock -u 9; sleep 0.2; done
}
# agos-apply has the lock already, in the same file number.
[[ -n ${AGOS_LOCKED:-} ]] || take_lock
profile=/nix/var/nix/profiles/system
old=$(realpath /run/current-system)
default=$(realpath "$profile")
: >"$log"

# Numbers of the systems that were the default, up to now and after an undo.
generations() { find /nix/var/nix/profiles -name 'system-*-link' -printf '%f\n' | cut -d- -f2 | sort -n; }
current=$(readlink "$profile" | cut -d- -f2 || true)
limit=60
if [[ $what == --back ]]; then
  new=$(realpath "$2") limit=8
elif [[ $what == --undo ]]; then
  new=$default
  if [[ $old == "$default" ]]; then
    before=$(generations | while read -r n; do ((n >= current)) || echo "$n"; done | tail -n 1)
    [[ -n $before ]] || { echo "agos undo: there is no system before this one" >&2; exit 1; }
    new=$(realpath "$profile-$before-link")
  fi
else
  new=$(realpath "$what")
fi

same_base() {
  local one=$1/base two=$2/base
  [[ -e $one ]] || one=$1
  [[ -e $two ]] || two=$2
  [[ $one -ef $two ]]
}
# The system that runs. While a switch works, also the one it goes to: when it fails or is cut off, parts
# of both can run, and the next switch looks at the differences to both.
live=/run/agos-live
[[ -e $live ]] || realpath /run/booted-system >"$live"
shopt -s nullglob
# Goes on when a step fails or hangs: on the way back, the other steps are still right. It compares with bash alone
# where it can: a change of the tools comes here too, and 45 processes made it 10% slower.
switch() {
  local new=$1 from unit state listed systems base=same etc=same ports=same units=same home=${AGOS_REPAIR_HOME:-} jobs=() job failed=0
  local start=("$1"/units/*.wants/*) loaded=()
  local -A gone=() restart=()
  start=("${start[@]##*/}")
  mapfile -t systems <"$live"
  for from in "${systems[@]}"; do
    for unit in "$from"/units/{*.service,*.timer,*.wants/*}; do
      [[ -e $new/units/${unit#"$from/units/"} ]] || gone[${unit##*/}]=1
    done
    for unit in "${start[@]}"; do cmp -s "$from/units/$unit" "$new/units/$unit" || restart[$unit]=1; done
    [[ ! -e $from/units && ! -e $new/units ]] || diff -rq "$from/units" "$new/units" >/dev/null 2>&1 || units=
    same_base "$from" "$new" || base=
    [[ $from/etc -ef $new/etc ]] || etc=
    [[ $from/agos/ports -ef $new/agos/ports ]] || cmp -s "$from/agos/ports" "$new/agos/ports" || ports=
    # A cut may have left links of any of these systems. Compare names, never the files in the user's home.
    if [[ -e $from/agos/home || -e $new/agos/home ]]; then
      [[ ${#systems[@]} == 1 && -e $from/agos/home && -e $new/agos/home && $(<"$from/agos/home") == "$(<"$new/agos/home")" ]] || home=1
    fi
  done
  echo "$new" >>"$live"
  # Only what systemd has: it refuses the whole list when it does not know one of them.
  if ((${#gone[@]})); then
    if listed=$(timeout "$limit" systemctl list-units --all --full --plain --no-legend "${!gone[@]}"); then
      while read -r unit state _; do [[ $state != loaded ]] || loaded+=("$unit"); done <<<"$listed"
    else
      failed=1 loaded=("${!gone[@]}")
    fi
  fi
  ((${#loaded[@]} == 0)) || timeout "$limit" systemctl stop "${loaded[@]}" || {
    failed=1
    # Going back does not wait for one that does not want to end.
    [[ $what != --back ]] || timeout "$limit" systemctl kill --signal=KILL "${loaded[@]}" || true
  }
  # A job that a timer started counts as failed when we stop it, and agos-check would refuse the new system.
  ((${#loaded[@]} == 0)) || timeout "$limit" systemctl reset-failed "${loaded[@]}" 2>/dev/null || true
  if [[ -n $base ]]; then
    # Only what we made can differ, so NixOS has nothing to look for.
    ln -sfn "$new" /run/current-system.new && mv -T /run/current-system.new /run/current-system || failed=1
  else
    timeout "$limit" "$new/bin/switch-to-configuration" test || failed=1
    etc=same
  fi
  # At once, because they do not need each other. This is half of the time of a switch.
  [[ -n $etc ]] || { timeout "$limit" "$new/agos/setup-etc" "$new/etc" & jobs+=($!); }
  [[ -n $units ]] || { timeout "$limit" systemctl daemon-reload & jobs+=($!); }
  [[ -n $ports ]] || { timeout "$limit" agos-load-ports "$new/agos/ports" & jobs+=($!); }
  # Services can read their settings from the home folder as soon as they start.
  home_errors=
  if [[ -n $home ]]; then
    home_errors=$(timeout "$limit" agos-home link /run/current-system 2>&1) || {
      [[ -n $home_errors ]] || home_errors="agos-home: could not finish linking home files. Run agos apply again"
      [[ $what == --undo || $what == --back ]] || failed=1
    }
    report_home
  fi
  for job in "${jobs[@]}"; do wait "$job" || failed=1; done
  ((${#restart[@]} == 0)) || timeout "$limit" systemctl restart "${!restart[@]}" || failed=1
  # Does nothing for what runs already.
  ((${#start[@]} == 0)) || timeout "$limit" systemctl start "${start[@]}" || failed=1
  ((failed == 0)) || return
  # An undo can succeed with a link in the way. The next switch still has work to do. Twice the same name at the end
  # says that this one is complete.
  if [[ -n $home_errors ]]; then echo "$new" >>"$live"; else echo "$new" >"$live"; fi
}
# Makes a system the default. The boot menu names the profile, so it changes only with the base. Then it
# first gets the new system by its own path: at no moment does it start the kernel of one system with
# the rest of another.
keep() { # SYSTEM NIX-ENV-ARGUMENTS...
  local system=$1
  shift
  if ! same_base "$(realpath "$profile")" "$system" || ! grep -qs "init=$profile/init" /boot/grub/grub.cfg /boot/loader/entries/*.conf; then
    timeout "$limit" "$system/bin/switch-to-configuration" boot &&
      timeout "$limit" nix-env --profile "$profile" "$@" &&
      timeout "$limit" "$system/bin/switch-to-configuration" boot || return
  else
    timeout "$limit" nix-env --profile "$profile" "$@" || return
  fi
  # On the disk now: a power cut in the next seconds must not take it back.
  timeout "$limit" sync "${profile%/*}"
}

if [[ $what == --back ]]; then
  # The number that it has already, so that the next undo goes to the one before it, and never to what locked us out.
  before=$(generations | while read -r n; do [[ $(realpath "$profile-$n-link") != "$new" ]] || echo "$n"; done | tail -n 1)
  failed=0
  if [[ $new != "$default" ]]; then
    if [[ -n $before ]]; then keep "$new" --switch-generation "$before"; else keep "$new" --set "$new"; fi
  fi || { say "could not make $new the default"; failed=1; }
  switch "$new" || { say "not every step of going back worked"; failed=1; }
  ((failed)) || say "back on $new"
  exit "$failed"
fi
# It sees when nobody can log in any more, also when this program is gone by then. During a trial it is the one of the
# good system, and else the one that runs: the new one can be broken.
guard() { # SYSTEM apply|undo
  local tool
  for tool in {/nix/var/agos-guard/tools,/run/current-system/sw/bin}/agos-guard; do [[ ! -x $tool ]] || break; done
  [[ -x $tool ]] || tool=agos-guard
  AGOS_ACTIVATE=$0 "$tool" begin "$@"
}
if [[ $what == --undo ]]; then
  guard "$new" undo || say "nobody looks whether you can still log in after this"
  if { [[ $new == "$default" ]] || keep "$new" --switch-generation "$before"; } >>"$log" 2>&1 && switch "$new" >>"$log" 2>&1; then
    report_home
    say "back on $new"
    exit 0
  fi
  cat "$log" 2>/dev/null || true
  say "could not go back to $new. A restart starts $(realpath "$profile")"
  exit 1
fi

# With the next checks, because it only looks too. The switch waits for it.
guard "$new" apply &
guarded=$!
known=$(systemctl list-units --failed --plain --no-legend | cut -d' ' -f1)
if ! firewall=$(agos-check --firewall); then
  say "firewall before the switch: $firewall"
  known+=$'\n'$firewall
fi
# Also a service that did not run before and stays the same: it must not stop another change.
for unit in "$new"/units/*.wants/*; do
  unit=${unit##*/}
  ! cmp -s "$old/units/$unit" "$new/units/$unit" || systemctl is-active --quiet "$unit" || known+=$'\n'$unit
done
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
# True when somebody has to show that they have a new key, see judge in guard.py.
new_keys() {
  local line file=etc/ssh/authorized_keys.d/agent had=
  [[ -s $old/$file && ! -s /home/agent/.ssh/authorized_keys ]] || return
  while read -r _ line _; do
    [[ -z $line ]] || had=1
    [[ -z $line || $(cat "$new/$file" 2>/dev/null) != *"$line"* ]] || return
  done <"$old/$file"
  [[ -n $had ]]
}
wait "$guarded" || { say "nothing has changed"; exit 1; }
if try >>"$log" 2>&1; then
  report_home
  say "now on $new"
  ! new_keys || say "none of the SSH keys from before opens this machine any more. Log in with a new one in 45 seconds, or this change goes back"
  # agOS never changes a running kernel.
  [[ $(realpath /run/booted-system/kernel) == $(realpath "$new/kernel") ]] || say "restart needed for the new kernel"
else
  restored=1
  guard "$old" undo || say "nobody looks whether you can still log in after this"
  switch "$old" >>"$log" 2>&1 || restored=
  # The change may have stopped something of the base, such as sshd.
  agos-guard restore >>"$log" 2>&1 || restored=
  [[ -z $home_errors ]] || restored=
  if [[ $(realpath "$profile") != "$default" ]]; then keep "$default" --set "$default" >>"$log" 2>&1 || restored=; fi
  cat "$log" 2>/dev/null || true
  if [[ -n $restored ]]; then say "$new failed, so this machine is back on $old"
  else say "$new failed and rollback was incomplete. Check the errors above and run agos apply again"; fi
  exit 1
fi
