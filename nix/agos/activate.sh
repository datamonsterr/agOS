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
# A full /run must not stop the way back.
{ : >"$log"; } 2>/dev/null || true

# Numbers of the systems that were the default, up to now and after an undo.
generations() { find /nix/var/nix/profiles -name 'system-*-link' -printf '%f\n' | cut -d- -f2 | sort -n; }
current=$(readlink "$profile" | cut -d- -f2 || true)
limit=60
if [[ $what == --back ]]; then
  new=$(realpath "$2") limit=${AGOS_STEP:-8}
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

# A step that hangs must not stop the way back. Else it is a process less for each step.
limited() { if [[ $what == --back ]]; then timeout "$limit" "$@"; else "$@"; fi; }
same_base() {
  local one=$1/base two=$2/base
  [[ -e $one ]] || one=$1
  [[ -e $two ]] || two=$2
  [[ $one -ef $two ]]
}
# The system that runs. While a switch works, also the one it goes to: when it fails or is cut off, parts
# of both can run, and the next switch looks at the differences to both.
live=/run/agos-live
# Has the name of that system when the switch to it is done, and only links in the home folder are missing.
no_home=/run/agos-no-home
[[ -e $live ]] || realpath /run/booted-system >"$live"
shopt -s nullglob globstar dotglob
# The links in /etc follow /run/current-system. Only a new or missing name needs setup-etc.
same_files() {
  local file old_files=("$1"/files/**/*) new_files=("$2"/files/**/*)
  ((${#old_files[@]} == ${#new_files[@]})) || return 1
  for file in "${old_files[@]}"; do [[ -e $2/files/${file#"$1/files/"} ]] || return 1; done
}
same_unit() {
  [[ -f $1/units/$3 && -f $2/units/$3 && $(<"$1/units/$3") == "$(<"$2/units/$3")" ]]
}
# With "back" it goes on when a step fails or hangs: on the way back, the other steps are still right. Compare with
# Bash alone. A change of the tools comes here too, and 45 processes made it 10% slower.
switch() {
  local new=$1 back=${2:-} from path unit state listed systems base=same etc=same units=same home=${AGOS_REPAIR_HOME:-} loaded=() jobs=() job failed=0
  local -A gone=() wanted=() restart=() changed=()
  for path in "$new"/units/*.wants/*; do wanted[${path##*/}]=1; done
  mapfile -t systems <"$live"
  if [[ -d $new/home/merge || -e ~agent/.local/state/agos/settings ]]; then home=1; fi
  for from in "${systems[@]}"; do
    for path in "$from"/units/{*.service,*.timer,*.socket,*.path,*.mount,*.wants/*}; do
      [[ -e $new/units/${path#"$from/units/"} ]] || gone[${path##*/}]=1
    done
    for path in "$new"/units/*.wants/*; do
      [[ -e $from/units/${path#"$new/units/"} ]] || restart[${path##*/}]=1
    done
    for path in "$new"/units/*.{service,timer,socket,path,mount}; do
      unit=${path##*/}
      same_unit "$from" "$new" "$unit" && continue
      units=
      if [[ -n ${wanted[$unit]-} ]]; then restart[$unit]=1
      elif [[ -e $from/units/$unit ]]; then changed[$unit]=1
      fi
    done
    same_base "$from" "$new" || base=
    [[ $from/etc -ef $new/etc ]] || same_files "$from" "$new" || etc=
    # A cut may have left links of any of these systems. Compare names, never the files in the user's home.
    if [[ -d $from/home/merge ]]; then home=1; fi
    if [[ -e $from/agos/home || -e $new/agos/home ]]; then
      [[ ${#systems[@]} == 1 && -e $from/agos/home && -e $new/agos/home && $(<"$from/agos/home") == "$(<"$new/agos/home")" ]] || home=1
    fi
  done
  ((${#gone[@]} + ${#restart[@]} == 0)) || units=
  rm -f "$no_home"
  echo "$new" >>"$live" || [[ -n $back ]] || return 1
  # Only what systemd has: it refuses the whole list when it does not know one of them.
  if ((${#gone[@]})); then
    if listed=$(limited systemctl list-units --all --full --plain --no-legend "${!gone[@]}"); then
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
  ((${#loaded[@]} == 0)) || limited systemctl reset-failed "${loaded[@]}" 2>/dev/null || true
  ((failed == 0)) || [[ -n $back ]] || return 1
  if [[ -n $base ]]; then
    # Only what we made can differ, so NixOS has nothing to look for.
    ln -sfn "$new" /run/current-system.new && mv -T /run/current-system.new /run/current-system || failed=1
  else
    timeout "$limit" "$new/bin/switch-to-configuration" test || failed=1
    etc=same
  fi
  ((failed == 0)) || [[ -n $back ]] || return 1
  # The units and port rules do not need the new /etc links. Wait for all three before starting services.
  [[ -n $etc ]] || { limited "$new/agos/setup-etc" "$new/etc" & jobs+=($!); }
  [[ -n $units ]] || { limited systemctl daemon-reload & jobs+=($!); }
  live_folders "$new" "${systems[@]}" || failed=1
  for job in "${jobs[@]}"; do wait "$job" || failed=1; done
  # Both activations above and an older base can leave /etc/static on a single generation.
  [[ -n $base && -n $etc && /etc/static -ef /run/current-system/etc ]] || ln -sfnT /run/current-system/etc /etc/static || failed=1
  ((failed == 0)) || [[ -n $back ]] || return 1
  # Services can read their settings from the home folder as soon as they start.
  home_errors=
  if [[ -n $home ]]; then
    # The linker of that release knows the commands of its own compose, also on undo.
    home_errors=$(timeout "$limit" /run/current-system/sw/bin/agos-home link /run/current-system 2>&1) || {
      [[ -n $home_errors ]] || home_errors="agos-home: could not finish linking home files. Run agos apply again"
      [[ $what == --undo || $what == --back ]] || failed=1
    }
    report_home
  fi
  # On the way back each step still has to run, even if a previous one failed.
  ((failed == 0)) || [[ -n $back ]] || return 1
  # A timer or socket owns the start of its service. An idle one must stay idle.
  # A failed run belongs to the old command. try-restart alone leaves it failed.
  ((${#changed[@]} == 0)) || limited systemctl reset-failed "${!changed[@]}" 2>/dev/null || true
  # A oneshot job can take hours. Only wait for systemd to accept the restart.
  ((${#changed[@]} == 0)) || timeout "$limit" systemctl --no-block try-restart "${!changed[@]}" || failed=1
  ((failed == 0)) || [[ -n $back ]] || return 1
  ((${#restart[@]} == 0)) || timeout "$limit" systemctl restart "${!restart[@]}" || failed=1
  # Someone stopped an unchanged service. Try it again, but its failure is not new.
  local start=()
  for unit in "${stopped[@]}"; do
    [[ -z ${wanted[$unit]-} || -n ${restart[$unit]-} ]] || start+=("$unit")
  done
  ((${#start[@]} == 0)) || timeout "$limit" systemctl start "${start[@]}" || true
  ((failed == 0)) || return
  # An undo can succeed with a link in the way. Then the next switch still has work to do.
  if [[ -n $home_errors ]]; then echo "$new" >"$no_home"; else echo "$new" >"$live"; fi
}
# Where the default entry of the boot menu starts: in the profile, or in one system. Nothing when we cannot know it.
next_start() {
  local file=/boot/grub/grub.cfg name='' word rest found
  if [[ ! -e $file && -e /boot/loader/loader.conf ]]; then
    while read -r word rest; do [[ $word != preferred && $word != default || $rest == *\** ]] || name=$rest; done </boot/loader/loader.conf
    # With a count of its starts, an entry has a longer name. With none left, the newest entry starts.
    for file in "/boot/loader/entries/${name:-none}" "/boot/loader/entries/${name%.conf}"+[1-9]*.conf; do [[ ! -e $file ]] || break; done
  fi
  found=$(grep -s -m 1 -o 'init=[^ ]*/init' "$file") || return 0
  found=${found#init=}
  echo "${found%/init}"
}
# After a power cut in "keep", the profile and the menu can name two systems.
is_default() {
  local start
  start=$(next_start)
  # agos-guard says when the menu named the good system before. Then it must do so again.
  [[ $(realpath "$profile") == "$1" && ( -z $start && -z ${AGOS_MENU:-} || $(realpath "${start:-/}") == "$1" ) ]]
}
# Makes a system the default. The boot menu names the profile, so it changes only with the base. Then it
# first gets the new system by its own path: at no moment does it start the kernel of one system with
# the rest of another.
write_menu() { # SYSTEM
  # After a power cut, the first of these stops the builder for ever, and the others fill the small partition.
  rm -f /boot/loader/loader.tmp /boot/{loader/entries,EFI/nixos,kernels}/*.tmp
  timeout "$limit" "$1/bin/switch-to-configuration" boot
}
keep() { # SYSTEM NIX-ENV-ARGUMENTS...
  local system=$1
  shift
  if ! same_base "$(realpath "$profile")" "$system" || [[ $(next_start) != "$profile" ]]; then
    write_menu "$system" && limited nix-env --profile "$profile" "$@" && write_menu "$system" || return
  else
    limited nix-env --profile "$profile" "$@" || return
  fi
  # On the disk now: a power cut in the next seconds must not take it back.
  limited sync "${profile%/*}"
}

# The menu has only the newest numbers. So an old system gets a new one, and all from its old one on go away.
renumber() {
  keep "$new" --set "$new" || return
  local n now taken=()
  now=$(readlink "$profile" | cut -d- -f2)
  for n in $(generations); do ((n < ${before:-now} || n == now)) || taken+=("$n"); done
  ((${#taken[@]} == 0)) || limited nix-env --profile "$profile" --delete-generations "${taken[@]}"
}

known='' stopped=()
if [[ $what == --back ]]; then
  # First what lets somebody in. After a power cut before the rest, agos-guard goes on.
  failed=0
  switch "$new" back || { say "not every step of going back worked"; failed=1; }
  # The number that it has already, so that the next undo goes to the one before it, and never to what locked us out.
  before=$(generations | while read -r n; do [[ $(realpath "$profile-$n-link") != "$new" ]] || echo "$n"; done | tail -n 1)
  if ! is_default "$new"; then
    # An entry that has no starts left gets new ones.
    for file in /boot/loader/entries/*+0{,-*}.conf; do
      [[ ! -e $file ]] || ! grep -q "init=$new/init" "$file" || mv "$file" "${file%+*}.conf" || true
    done
    if [[ -z $before ]]; then keep "$new" --set "$new"; else keep "$new" --switch-generation "$before"; fi &&
      { is_default "$new" || renumber; } && is_default "$new"
  fi || { say "could not make $new the default"; failed=1; }
  ((failed)) || say "back on $new"
  exit "$failed"
fi
# Between automatic restarts a service is activating. After a cut, the link alone does not
# tell us whether a service was already broken: its unit must match every system that ran.
mapfile -t ran <"$live"
# During agos-check the live file already names only the new system. The default passed its check.
ran+=("$default")
while read -r unit _ state _; do
  if [[ -e $new/units/$unit ]]; then
    for from in "${ran[@]}"; do same_unit "$from" "$new" "$unit" || continue 2; done
    [[ $state == activating ]] || stopped+=("$unit")
  elif [[ $state != failed ]]; then continue
  fi
  known+=$'\n'$unit
done < <(systemctl list-units --all --state=inactive,failed,activating --full --plain --no-legend)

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
  [[ -e $new/sw/bin/agos-guard ]] || say "$new has no agos-guard. After a restart, nobody takes this undo back"
  if { is_default "$new" || keep "$new" --switch-generation "${before:-$current}"; } >>"$log" 2>&1 && switch "$new" back >>"$log" 2>&1; then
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
if ! firewall=$(agos-check --firewall); then
  say "firewall before the switch: $firewall"
  known+=$'\n'$firewall
fi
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
# 3: the updater tries it again later. This says nothing about the new system.
wait "$guarded" || { say "nothing has changed"; exit 3; }
if try >>"$log" 2>&1; then
  report_home
  say "now on $new"
  # agOS never changes a running kernel.
  [[ $(realpath /run/booted-system/kernel) == $(realpath "$new/kernel") ]] || say "restart needed for the new kernel"
else
  restored=1
  # A retry after a cut can already point at the system that just failed its check.
  if [[ $old == "$new" && -e $default/agos ]]; then old=$default; fi
  guard "$old" undo || say "nobody looks whether you can still log in after this"
  switch "$old" back >>"$log" 2>&1 || restored=
  # The change may have stopped something of the base, such as sshd.
  agos-guard restore >>"$log" 2>&1 || restored=
  [[ -z $home_errors ]] || restored=
  if ! is_default "$default"; then keep "$default" --set "$default" >>"$log" 2>&1 || restored=; fi
  cat "$log" 2>/dev/null || true
  if [[ -n $restored ]]; then say "$new failed, so this machine is back on $old"
  else say "$new failed and rollback was incomplete. Check the errors above and run agos apply again"; fi
  exit 1
fi
