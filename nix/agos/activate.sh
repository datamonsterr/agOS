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
# agos-apply has the lock already, in the same file number. Verify FD 9 actually holds it.
# Only agos-guard --back --unlocked may continue without it when an unkillable holder hangs in the kernel.
if [[ $what == --back && ${3:-} == --unlocked ]]; then
  say "continuing rollback without the switch lock"
else
  has_activate_lock /run/agos-activate.lock || take_lock
fi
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
# Quick ones get a quarter there. Also when systemctl never answers, the first attempt must come to the new link.
quick() { if [[ $what == --back ]]; then timeout "$((limit / 4))" "$@"; else "$@"; fi; }
same_base() {
  local one=$1/base two=$2/base
  [[ -e $one ]] || one=$1
  [[ -e $two ]] || two=$2
  [[ $one -ef $two ]]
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
# The boot menu names the profile, so only a change of the base writes it again, or a menu that starts something else.
same_menu() { # SYSTEM
  same_base "$(realpath "$profile")" "$1" && [[ $(next_start) == "$profile" ]]
}
# After an install over SSH, the menu of now has the way back to the installer, see confirm.sh. Nobody writes a new one
# before agOS has confirmed itself. 3 is for a cause that can go away: agos-update tries this release again. The way back
# of agos-guard goes on: it begins only when somebody has reached this agOS, and now nobody can.
if [[ $what != --back && -e /.agos-remote/confirm ]] && ! same_menu "$new"; then
  echo "agos-activate: nothing changed. This agOS has not confirmed itself since its install, and a change of the base would" \
    "delete the way back to the installer. To see why: journalctl -u agos-confirm. When all is well: sudo systemctl restart agos-confirm" >&2 || true
  exit 3
fi
# The system that runs. While a switch works, also the one it goes to: when it fails or is cut off, parts
# of both can run, and the next switch looks at the differences to both.
live=/run/agos-live
# Has the name of that system when only home links or the user session still need repair.
no_home=/run/agos-no-home
[[ -e $live ]] || realpath /run/booted-system >"$live"
shopt -s nullglob globstar dotglob
same_text() {
  [[ -f $1/$3 && -f $2/$3 && $(<"$1/$3") == "$(<"$2/$3")" ]]
}
# Use the systems from before the switch, even on rollback. The candidate we
# just rejected cannot explain a failure that was already there.
checked_dropin() { # UNIT
  local file=$1.d/zz-agos.conf from
  for from in "${ran[@]}"; do
    [[ $from == "$default" || $from -ef /run/booted-system ]] && continue
    [[ -e $from/units/$file || -e $default/units/$file ]] || continue
    same_text "$from" "$default" "units/$file" || return 1
  done
  return 0
}
# A job we end can fail after the switch releases its lock. Ignore just that invocation,
# whether it was the old or the new unit that named the hook.
remember_stops() {
  local unit from
  local -A hooks=()
  (($#)) || return 0
  while read -r from; do
    for unit in "$@"; do
      [[ ! -e $from/units/agos-failed@$unit ]] || hooks[$unit]=1
    done
  done <"$live"
  # ExecStopPost reads this as the service's user. The IDs are public systemd properties.
  ((${#hooks[@]} == 0)) || (umask 022; quick systemctl show -P InvocationID "${!hooks[@]}" >>/run/agos-stopped)
}
# Keep the original state through rollback, even if a drop-in repairs a broken daemon.
declare -A base_state=() running_base=()
deferred=()
report_deferred() {
  local line
  ((${#deferred[@]} == 0)) || say "changes to ${deferred[*]} take effect after a restart"
  [[ -r $log ]] || return 0
  while IFS= read -r line; do
    [[ $line != 'agos-files: '* ]] || say "${line#agos-files: }"
    [[ $line != 'agos-session: '* ]] || say "${line#agos-session: }"
  done <"$log"
}
# The same comparison for the system and the agent. Each caller owns its sets of jobs.
unit_diff() { # DIR NEW OLD...
  local dir=$1 new=$2 from path unit
  shift 2
  for path in "$new"/"$dir"/*.wants/*; do wanted[${path##*/}]=1; done
  for from in "$@"; do
    for path in "$from"/"$dir"/{*.service,*.timer,*.socket,*.path,*.mount,*.wants/*}; do
      [[ -e $new/$dir/${path#"$from/$dir/"} ]] && continue
      # Removing a mask brings back a service of the base, such as sshd.
      if [[ $path -ef /dev/null ]]; then restart[${path##*/}]=1
      else gone[${path##*/}]=1
      fi
    done
    for path in "$new"/"$dir"/*.wants/*; do
      [[ -e $from/$dir/${path#"$new/$dir/"} ]] || restart[${path##*/}]=1
    done
    for path in "$new"/"$dir"/*.{service,timer,socket,path,mount}; do
      unit=${path##*/}
      if [[ $path -ef /dev/null ]]; then
        [[ $from/$dir/$unit -ef /dev/null ]] || gone[$unit]=1
        continue
      fi
      same_text "$from" "$new" "$dir/$unit" && continue
      units=
      if [[ -n ${wanted[$unit]-} ]]; then restart[$unit]=1
      elif [[ $unit != agos-failed@* && -e $from/$dir/$unit ]]; then changed[$unit]=1
      fi
    done
  done
  # A socket cannot be replaced while the program still holds its old descriptor.
  for unit in "${!restart[@]}" "${!gone[@]}"; do
    [[ $unit == *.socket ]] || continue
    gone[$unit]=1
    gone[${unit%.socket}.service]=1
    gone[agos-proxy@${unit%.socket}.service]=1
  done
  ((${#gone[@]} + ${#restart[@]} == 0)) || units=
}
# With "back" it goes on when a step fails or hangs. The other steps still have to run.
# Compare with Bash alone. A change of the tools comes here too, and 45 processes made it 10% slower.
switch() {
  local new=$1 back=${2:-} from path unit state listed systems base=same etc=same units=same home=${AGOS_REPAIR_HOME:-} loaded=() jobs=() job failed=0 silent=
  local -A gone=() wanted=() restart=() changed=() dropins=()
  local session_dirty=''
  mapfile -t systems <"$live"
  live_diff "$new" "${systems[@]}" "$default"
  # With "ssh: false" its file changes, but nothing may start it.
  [[ ! $new/units/sshd.service -ef /dev/null ]] || unset 'changes[sshd]'
  [[ -z ${changes[etc]-} ]] || etc=
  if [[ -d $new/home/merge || -e ~agent/.local/state/agos/settings ]]; then home=1; fi
  if [[ -d $new/home/shell/rc && ! -e ~agent/.bashrc && ! -L ~agent/.bashrc ]]; then home=1; fi
  for from in "${systems[@]}"; do
    same_base "$from" "$new" || base=
    # A cut may have left links of any of these systems. Compare names, never the files in the user's home.
    if [[ -d $from/home/merge ]]; then home=1; fi
    if [[ -e $from/agos/home || -e $new/agos/home ]]; then
      [[ ${#systems[@]} == 1 && -e $from/agos/home && -e $new/agos/home && $(<"$from/agos/home") == "$(<"$new/agos/home")" ]] || home=1
    fi
  done
  unit_diff units "$new" "${systems[@]}"
  # A cut during agos-check leaves just the candidate in agos-live. Its drop-ins
  # still need a restart and a check against the last system that passed.
  for from in "${systems[@]}" "$default"; do
    for path in "$from"/units/*.d/zz-agos.conf "$new"/units/*.d/zz-agos.conf; do
      unit=${path%/zz-agos.conf}
      unit=${unit##*/}
      same_text "$from" "$new" "units/$unit/zz-agos.conf" && continue
      units=
      # Reload applies slice limits in place. Stopping a user slice would end its sessions.
      [[ $unit != *.service.d ]] || dropins[${unit%.d}]=1
    done
  done
  # daemon-reload can apply RuntimeMaxSec to a running service immediately.
  for unit in "${!dropins[@]}"; do
    [[ -e $new/etc/systemd/system/$unit && -z ${base_state[$unit]-} ]] || continue
    base_state[$unit]=$(quick systemctl show -P ActiveState "$unit") || {
      failed=1
      # On the way back, one question without an answer is enough. Without a state, see below.
      [[ $what != --back ]] || { silent=1; break; }
    }
  done
  ((failed == 0)) || [[ -n $back ]] || return 1
  rm -f "$no_home"
  echo "$new" >>"$live" || [[ -n $back ]] || return 1
  # Only what systemd has: it refuses the whole list when it does not know one of them.
  if ((${#gone[@]})); then
    if listed=$(quick systemctl list-units --all --full --plain --no-legend "${!gone[@]}"); then
      while read -r unit state _; do [[ $state != loaded ]] || loaded+=("$unit"); done <<<"$listed"
    else
      failed=1 loaded=("${!gone[@]}")
    fi
  fi
  [[ -n $silent ]] || remember_stops "${loaded[@]}" || failed=1
  ((failed == 0)) || [[ -n $back ]] || return 1
  ((${#loaded[@]} == 0)) || timeout "$limit" systemctl stop "${loaded[@]}" || {
    failed=1
    # Going back does not wait for one that does not want to end.
    [[ $what != --back ]] || quick systemctl kill --signal=KILL "${loaded[@]}" || true
  }
  # A job that a timer started counts as failed when we stop it, and agos-check would refuse the new system.
  ((${#loaded[@]} == 0)) || quick systemctl reset-failed "${loaded[@]}" 2>/dev/null || true
  ((failed == 0)) || [[ -n $back ]] || return 1
  if [[ -n $base ]]; then
    # Only what we made can differ, so NixOS has nothing to look for.
    ln -sfn "$new" /run/current-system.new && mv -T /run/current-system.new /run/current-system || failed=1
  else
    write_etc "$limit" "$new/bin/switch-to-configuration" test || failed=1
    etc=same
  fi
  ((failed == 0)) || [[ -n $back ]] || return 1
  # The units and port rules do not need the new /etc links. Wait for all three before starting services.
  [[ -n $etc ]] || { write_etc "$([[ $what == --back ]] && echo "$limit" || echo 10)" "$new/agos/setup-etc" "$new/etc" & jobs+=($!); }
  # A pending automatic restart can use the reloaded command immediately.
  # When home links or global env change, wait for setup-etc and the linker before reloading once.
  [[ -n $units || -n $home || -n ${changes[env]-} ]] || { limited systemctl daemon-reload & jobs+=($!); }
  [[ -z ${changes[ports]-} ]] || limited agos-load-ports "$new/agos/ports" || failed=1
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
    ((failed == 0)) || [[ -n $back ]] || return 1
  fi
  # Reload once after /etc and home links are in place, before live steps or restarts start services.
  if [[ ( -n $home && -z $units ) || -n ${changes[env]-} ]]; then
    limited systemctl daemon-reload || failed=1
  fi
  # On the way back each step still has to run, even if a previous one failed.
  ((failed == 0)) || [[ -n $back ]] || return 1
  # A device or the bus can start a service immediately. Load its unit first.
  live_folders "${back:-apply}" "$new" "${systems[@]}" "$default" || failed=1
  ((failed == 0)) || [[ -n $back ]] || return 1
  local policy source recover=() retry=() retry_daemon=
  if [[ -n ${changes[sshd]-} ]]; then
    running_base[sshd.service]=1
    unset 'dropins[sshd.service]' # already restarted with the new settings
    # On the way back, with the other services: nothing that hangs in the steps above may keep it from that.
    if [[ $what == --back ]]; then
      restart[sshd.service]=1
      [[ -n $silent ]] || recover+=(sshd.service)
    fi
  fi
  for unit in "${!dropins[@]}"; do
    # NixOS writes these policies in the unit or in overrides.conf, including for aliases.
    source=$new/etc/systemd/system/$unit
    [[ -e $source && ! $new/units/$unit -ef /dev/null ]] || continue
    if grep -qE '^X-(RestartIfChanged=false|ReloadIfChanged=true)$' "$source" "$source.d/"*.conf; then
      deferred+=("$unit")
      continue
    elif (($? != 1)); then failed=1; continue; fi
    # Ask after daemon-reload so a drop-in can set or clear the policy too.
    if [[ -n $silent ]] || ! policy=$(quick systemctl show -p RefuseManualStop -p Type -p RemainAfterExit "$unit"); then
      failed=1
      # Nobody knows whether it runs. "try-restart" starts only one that does.
      [[ $what != --back ]] || { silent=1; changed[$unit]=1; }
      continue
    fi
    if [[ $policy == *RefuseManualStop=yes* ]]; then
      deferred+=("$unit")
      continue
    fi
    case ${base_state[$unit]} in
      active | reloading)
        # A failed restart can leave a formerly active service stopped.
        [[ -z ${running_base[$unit]-} ]] || recover+=("$unit")
        ;;
      failed | activating | deactivating)
        # Leave a job to its trigger unless it should stay active after it exits.
        [[ $policy != *Type=oneshot* || $policy == *RemainAfterExit=yes* ]] || continue
        recover+=("$unit")
        if checked_dropin "$unit"; then
          # Try to repair an old fault, but let the switch or rollback proceed.
          if [[ $unit == nix-daemon.service ]]; then retry_daemon=1; else retry+=("$unit"); fi
          known+=$'\n'$unit
          continue
        fi
        ;;
      *) continue ;; # Leave an idle service to its trigger.
    esac
    running_base[$unit]=1
    restart[$unit]=1
  done
  ((failed == 0)) || [[ -n $back ]] || return 1
  [[ -n $silent ]] || remember_stops "${!changed[@]}" "${!restart[@]}" || failed=1
  ((failed == 0)) || [[ -n $back ]] || return 1
  # A timer or socket owns the start of its service. An idle one must stay idle.
  # A failed run belongs to the old command. try-restart alone leaves it failed.
  ((${#changed[@]} == 0)) || quick systemctl reset-failed "${!changed[@]}" 2>/dev/null || true
  # A oneshot job can take hours. Only wait for systemd to accept the restart.
  ((${#changed[@]} == 0)) || timeout "$limit" systemctl --no-block try-restart "${!changed[@]}" || failed=1
  ((failed == 0)) || [[ -n $back ]] || return 1
  if ((${#recover[@]})); then
    # A service start limit also fails its sockets. That can happen after a
    # successful apply, so an undo or a later change must repair them too.
    local triggers result
    quick systemctl reset-failed "${recover[@]}" || failed=1
    triggers=$(quick systemctl show -P TriggeredBy "${recover[@]}") || failed=1
    for unit in $triggers; do
      [[ $unit == *.socket ]] || continue
      result=$(quick systemctl show -P Result "$unit") || { failed=1; [[ $what != --back ]] || break; continue; }
      [[ $result != service-start-limit-hit ]] || restart[$unit]=1
    done
  fi
  # systemctl submits a job per unit. A service started first can keep its
  # socket from starting, so wait for the sockets before starting the rest.
  local sockets=() others=()
  for unit in "${!restart[@]}"; do
    case $unit in
      *.socket) sockets+=("$unit") ;;
      nix-daemon.service) ;; # shares the restart below with agos.conf
      *) others+=("$unit") ;;
    esac
  done
  # On the way back, keep time for the services that let somebody in.
  ((${#sockets[@]} == 0)) || quick timeout "$limit" systemctl restart "${sockets[@]}" || failed=1
  ((failed == 0)) || [[ -n $back ]] || return 1
  # A failed apply may have spent the full 10 s on this daemon. Rollback needs only the restart job.
  local daemon_args=()
  [[ -z $back || $what == --undo ]] || daemon_args=(--no-block)
  if [[ -n ${restart[nix-daemon.service]-} ]]; then
    quick timeout 10 systemctl "${daemon_args[@]}" restart nix-daemon.service || failed=1
  elif [[ -n $retry_daemon ]]; then
    quick timeout 10 systemctl "${daemon_args[@]}" restart nix-daemon.service || true
  elif [[ -n ${changes[nix]-} ]]; then
    quick timeout 10 systemctl "${daemon_args[@]}" try-restart nix-daemon.service || failed=1
  fi
  ((failed == 0)) || [[ -n $back ]] || return 1
  ((${#others[@]} == 0)) || timeout "$limit" systemctl restart "${others[@]}" || failed=1
  ((${#retry[@]} == 0)) || quick timeout "$limit" systemctl restart "${retry[@]}" || true
  # Someone stopped an unchanged service. Try it again, but its failure is not new.
  local start=()
  for unit in "${stopped[@]}"; do
    [[ -z ${wanted[$unit]-} || -n ${restart[$unit]-} ]] || start+=("$unit")
  done
  ((${#start[@]} == 0)) || timeout "$limit" systemctl start "${start[@]}" || true
  # Advisory check after all restarts finish; runs alongside the user manager update and never fails a switch or undo.
  [[ -z ${changes[env]-} || $what == --back ]] || env_check_start "${back:-apply}" "$new" "${systems[@]}" "$default"
  # Restore the system first. The user manager may itself be what broke.
  if [[ -n $back ]]; then
    prepare_session "$new" back "${systems[@]}" "$default" || session_dirty=1
  fi
  if ! switch_session "$new" "${systems[@]}" "$default"; then
    if [[ -n $back ]]; then session_dirty=1; else failed=1; fi
  fi
  [[ -z ${changes[env]-} || $what == --back ]] || env_check_report
  ((failed == 0)) || return
  # The guard knows the undo finished. The next apply still has to repair the home or session.
  if [[ -n $home_errors$session_dirty ]]; then echo "$new" >"$no_home"; else echo "$new" >"$live"; fi
}
# After a power cut in "keep", the profile and the menu can name two systems.
is_default() {
  local start
  start=$(next_start)
  # agos-guard says when the menu named the good system before. Then it must do so again.
  [[ $(realpath "$profile") == "$1" && ( -z $start && -z ${AGOS_MENU:-} || $(realpath "${start:-/}") == "$1" ) ]]
}
# Makes a system the default. A new boot menu first gets the new system by its own path: at no moment does it
# start the kernel of one system with the rest of another.
write_menu() { # SYSTEM
  # After a power cut, the first of these stops the builder for ever, and the others fill the small partition.
  rm -f /boot/loader/loader.tmp /boot/{loader/entries,EFI/nixos,kernels}/*.tmp
  timeout "$limit" "$1/bin/switch-to-configuration" boot
}
keep() { # SYSTEM NIX-ENV-ARGUMENTS...
  local system=$1
  shift
  # A cut after changing the default can leave its step list looking unchanged.
  if [[ -f $system/home/steps ]] && ! same_text "$system" "$default" home/steps; then
    : >/run/agos-steps || return 1
  fi
  if ! same_menu "$system"; then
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

known='' stopped=() session_started=()
mapfile -t ran <"$live"
# A cut during agos-check leaves only the unchecked candidate in agos-live.
# An older system chosen in the boot menu can also be there on its own. So can the good system of agos-guard, when
# it is live again and could not become the default: then the default is what locked us out.
if [[ -e $default/agos && ( $old == "$new" ||
      ( " ${ran[*]} " != *" $default "* && ! $old -ef /run/booted-system ) ) ]] &&
    ! grep -qsF "\"good\": \"$old\"" /nix/var/agos-guard/trial.json; then
  old=$default
fi
ran+=("$default")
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
  if ((failed == 0)); then
    say "back on $new"
    start_steps || true
  fi
  exit "$failed"
fi
live_diff "$new" "${ran[@]}"
if [[ -n ${changes[ports]-} ]]; then agos-load-ports "$new/agos/ports" --test || exit 1; fi
# Check home/ssh/config before switching: /etc/ssh/ssh_config includes it, so one bad
# keyword or value breaks every outgoing ssh and Git-over-SSH command on the machine.
validate_ssh_config() {
  local cfg=$1 err line n agent_home agent_uid rc=0
  [[ -f $cfg ]] || return 0
  # Override options that make ssh -G resolve DNS or fail without a command, and set agent's
  # environment so ${HOME}/${XDG_RUNTIME_DIR} expand deterministically (including in agos-update).
  agent_home=~agent
  agent_uid=$(id -u agent) || return 1
  err=$(HOME="$agent_home" XDG_RUNTIME_DIR="/run/user/$agent_uid" \
    timeout 10 ssh -T -G \
    -o CanonicalizeHostname=no \
    -o CanonicalizePermittedCNAMEs=none \
    -o ForkAfterAuthentication=no \
    -F "$cfg" agos-validate 2>&1 >/dev/null) || rc=$?
  ((rc != 0)) || return 0
  err=${err//$'\r'/}
  if ((rc == 124)); then
    say "timed out validating home/ssh/config"
  else
    say "invalid home/ssh/config"
  fi
  printf '%s\n' "$err" >&2 || true
  local -a lines=()
  mapfile -t lines <"$cfg"
  local -A shown=()
  while IFS= read -r line; do
    if [[ $line =~ line\ ([0-9]+): ]]; then
      n=${BASH_REMATCH[1]}
      if [[ -z ${shown[$n]-} ]] && ((n >= 1 && n <= ${#lines[@]})); then
        shown[$n]=1
        printf '  line %d: %s\n' "$n" "${lines[n - 1]}" >&2 || true
      fi
    fi
  done <<<"$err"
  return 1
}

# Check the candidate units together while reading the old system's state.
verify=() verifier=
if [[ $what != --undo ]]; then
  validate_ssh_config "$new/home/ssh/config" || exit 1
  for path in "$new"/units/*.{service,timer,socket,path,mount} "$new"/units/*.d/zz-agos.conf; do
    unit=${path#"$new/units/"}
    # sshd with "ssh: false". systemd has nothing to read there, also not when it has a drop-in.
    [[ $new/units/${unit%.d/zz-agos.conf} -ef /dev/null ]] && continue
    for from in "${ran[@]}"; do
      same_text "$from" "$new" "units/$unit" && continue
      verify+=("${unit%.d/zz-agos.conf}")
      break
    done
  done
  if ((${#verify[@]})); then
    # A command in more can use a tool this change installs or removes. Only the
    # verifier sees the candidate at /run/current-system before the switch.
    (cd "$new/units" && SYSTEMD_UNIT_PATH="$new/units:$new/etc/systemd/system:" \
      exec timeout 60 unshare --mount --propagation private /bin/sh -es -- "$new" "${verify[@]}" <<'VERIFY'
mount --bind "$1" /run/current-system
shift
exec systemd-analyze verify --man=no --recursive-errors=no "$@"
VERIFY
    ) >"$log" 2>&1 &
    verifier=$!
  fi
fi

# Between automatic restarts a service is activating. After a cut, the link alone does not
# tell us whether a service was already broken: its unit must match every system that ran.
unchanged() {
  local from
  for from in "${ran[@]}"; do same_text "$from" "$new" "units/$1" || return 1; done
}
while read -r unit _ state _; do
  [[ $unit != sshd.service || -z ${changes[sshd]-} ]] || continue
  if [[ -e $new/units/$unit ]]; then
    unchanged "$unit" || continue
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
    report_deferred
    start_steps || true
    exit 0
  fi
  cat "$log" 2>/dev/null || true
  say "could not go back to $new. A restart starts $(realpath "$profile")"
  exit 1
fi

# Between download attempts a server can be active and still report a failure (nix/server.sh).
for unit in "$new"/units/*.wants/*.service; do
  unit=${unit##*/}
  state=/var/lib/${unit%.service}/agos-state
  if [[ -e $state && $(<"$state") != running ]] && unchanged "$unit"; then known+=$'\n'$unit; fi
done
# systemd-analyze also reports warnings with a zero exit code. Before the guard begins: a refusal here
# changes nothing, and with a trial of this system the guard would take back the change before it too.
if [[ -n $verifier ]] && { ! wait "$verifier" || [[ -s $log ]]; }; then
  say "cannot load ${verify[*]}"
  cat "$log" >&2
  exit 1
fi
live_folders check "$new" "${ran[@]}" || { say "cannot load the new files"; exit 1; }
prepare_session "$new" "" "${ran[@]}" || exit 1
# With the next check, because it only looks too. The switch waits for it.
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
    AGOS_KNOWN_FAILED=$known AGOS_RESTARTED_BASE="${!running_base[*]}" AGOS_STARTED_USER="${session_started[*]}" \
      timeout 60 "$new/sw/bin/agos-check" || return
  [[ $new != "$default" ]] || return 0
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
  report_deferred
  # agOS never changes a running kernel.
  [[ $(realpath /run/booted-system/kernel) == $(realpath "$new/kernel") ]] || say "restart needed for the new kernel"
  start_steps || true
else
  restored=1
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
