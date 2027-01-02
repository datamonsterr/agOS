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
home_errors=
report_home() { [[ -z $home_errors ]] || echo "$home_errors" >&2 || true; }
say() { echo "agos-activate: $*" 2>/dev/null || true; }
# agos-apply has the lock already, in the same file number. Verify FD 9 actually holds it.
has_activate_lock /run/agos-activate.lock || { exec 9>/run/agos-activate.lock; flock 9; }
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

same_base() {
  local one=$1/base two=$2/base
  [[ -e $one ]] || one=$1
  [[ -e $two ]] || two=$2
  [[ $one -ef $two ]]
}
# The boot menu names the profile, so only a change of the base writes it again.
same_menu() { # SYSTEM
  same_base "$(realpath "$profile")" "$1" && grep -qs "init=$profile/init" /boot/grub/grub.cfg /boot/loader/entries/*.conf
}
# After an install over SSH, the menu of now has the way back to the installer, see confirm.sh. Nobody writes a new one
# before agOS has confirmed itself. 3 is for a cause that can go away: agos-update tries this release again.
if [[ -e /.agos-remote/confirm ]] && ! same_menu "$new"; then
  echo "agos-activate: nothing changed. This agOS has not confirmed itself since its install, and a change of the base would" \
    "delete the way back to the installer. To see why: journalctl -u agos-confirm. When all is well: sudo systemctl restart agos-confirm" >&2 || true
  exit 3
fi
# The system that runs. While a switch works, also the one it goes to: when it fails or is cut off, parts
# of both can run, and the next switch looks at the differences to both.
live=/run/agos-live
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
  ((${#hooks[@]} == 0)) || (umask 022; exec systemctl show -P InvocationID "${!hooks[@]}" >>/run/agos-stopped)
}
# Keep the original state through rollback, even if a drop-in repairs a broken daemon.
declare -A base_state=() running_base=()
deferred=()
report_deferred() {
  local line
  ((${#deferred[@]} == 0)) || say "changes to ${deferred[*]} take effect after a restart"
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
    for path in "$from"/"$dir"/{*.service,*.timer,*.socket,*.path,*.mount,*.swap,*.wants/*}; do
      [[ -e $new/$dir/${path#"$from/$dir/"} ]] && continue
      # Removing a mask brings back a service of the base, such as sshd.
      if [[ $path -ef /dev/null ]]; then restart[${path##*/}]=1
      else gone[${path##*/}]=1
      fi
    done
    for path in "$new"/"$dir"/*.wants/*; do
      [[ -e $from/$dir/${path#"$new/$dir/"} ]] || restart[${path##*/}]=1
    done
    for path in "$new"/"$dir"/*.{service,timer,socket,path,mount,swap}; do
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
# Only an undo may leave a service stopped when its mount protects local files.
report_missing_mounts() {
  local unit required mount_unit state guarded mount_blocked=
  for unit in "$@"; do
    state=$(systemctl show -P ActiveState "$unit") || return 1
    [[ $state != active ]] || continue
    required=$(systemctl show -P Requires "$unit") || return 1
    guarded=
    for mount_unit in $required; do
      [[ $mount_unit == *.mount && -f $new/units/$mount_unit ]] || continue
      [[ $(systemctl show -P ActiveState "$mount_unit") != active ]] || continue
      say "$unit requires mount $mount_unit ($(systemctl show -P Where "$mount_unit"))"
      [[ $(systemctl show -P AssertResult "$mount_unit") == no ]] && guarded=1
    done
    [[ $what == --undo && $state == inactive && -n $guarded ]] || return 1
    mount_blocked=1
  done
  [[ -n $mount_blocked ]]
}
switch() {
  local new=$1 back=${2:-} from path unit systems base=same etc=same units=same home=${AGOS_REPAIR_HOME:-} loaded=() jobs=() job failed=0
  local -A gone=() wanted=() restart=() changed=() dropins=()
  local session_dirty='' mounts_dirty=''
  mapfile -t systems <"$live"
  live_diff "$new" "${systems[@]}" "$default"
  # With "ssh: false" its file changes, but nothing may start it.
  [[ ! $new/units/sshd.service -ef /dev/null ]] || unset 'changes[sshd]'
  [[ -z ${changes[etc]-} ]] || etc=
  if [[ -d $new/home/merge ]] || { local_path ~agent/.local/state/agos/settings && [[ -e ~agent/.local/state/agos/settings ]]; }; then home=1; fi
  if [[ -d $new/home/shell/rc ]] && local_path ~agent/.bashrc && [[ ! -L ~agent/.bashrc && ! -e ~agent/.bashrc ]]; then home=1; fi
  for from in "${systems[@]}"; do
    same_base "$from" "$new" || base=
    # A cut may have left links of any of these systems. Compare names, never the files in the user's home.
    if [[ -d $from/home/merge ]]; then home=1; fi
    if [[ -e $from/agos/home || -e $new/agos/home ]]; then
      [[ ${#systems[@]} == 1 && -e $from/agos/home && -e $new/agos/home && $(<"$from/agos/home") == "$(<"$new/agos/home")" ]] || home=1
    fi
  done
  unit_diff units "$new" "${systems[@]}"
  # Mounts, swap and RAID assembly units have their own steps and never stop or swapoff here.
  local -A mount_managed=()
  for from in "$new" "${systems[@]}"; do
    [[ -f $from/agos/mounts ]] || continue
    while IFS= read -r unit; do [[ -z $unit ]] || mount_managed[$unit]=1; done <"$from/agos/mounts"
  done
  for unit in "${!gone[@]}" "${!restart[@]}" "${!changed[@]}" "${!wanted[@]}"; do
    if [[ $unit == *.mount || $unit == *.swap || -n ${mount_managed[$unit]-} ]]; then
      if [[ $unit == *.mount || ( -n ${mount_managed[$unit]-} && $unit != *.swap ) ]]; then
        [[ -z ${gone[$unit]-}${restart[$unit]-}${changed[$unit]-} ]] || changes["mounts"]=1
      fi
      unset 'gone[$unit]' 'restart[$unit]' 'changed[$unit]' 'wanted[$unit]'
    fi
  done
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
    for path in "$from"/units/*.d/zz-agos-swap.conf "$new"/units/*.d/zz-agos-swap.conf; do
      unit=${path%/zz-agos-swap.conf}
      unit=${unit##*/}
      same_text "$from" "$new" "units/$unit/zz-agos-swap.conf" && continue
      units=
    done
  done
  # daemon-reload can apply RuntimeMaxSec to a running service immediately.
  for unit in "${!dropins[@]}"; do
    [[ -e $new/etc/systemd/system/$unit && -z ${base_state[$unit]-} ]] || continue
    base_state[$unit]=$(systemctl show -P ActiveState "$unit") || failed=1
  done
  ((failed == 0)) || [[ -n $back ]] || return 1
  echo "$new" >>"$live"
  # Only what systemd has: it refuses the whole list when it does not know one of them.
  ((${#gone[@]} == 0)) || mapfile -t loaded < <(systemctl list-units --all --full --plain --no-legend "${!gone[@]}" |
    while read -r unit state _; do [[ $state != loaded ]] || echo "$unit"; done)
  remember_stops "${loaded[@]}" || failed=1
  ((failed == 0)) || [[ -n $back ]] || return 1
  ((${#loaded[@]} == 0)) || timeout 60 systemctl stop "${loaded[@]}" || failed=1
  # A job that a timer started counts as failed when we stop it, and agos-check would refuse the new system.
  ((${#loaded[@]} == 0)) || systemctl reset-failed "${loaded[@]}" 2>/dev/null || true
  ((failed == 0)) || [[ -n $back ]] || return 1
  if [[ -n $base ]]; then
    # Only what we made can differ, so NixOS has nothing to look for.
    ln -sfn "$new" /run/current-system.new && mv -T /run/current-system.new /run/current-system || failed=1
  else
    write_etc 60 "$new/bin/switch-to-configuration" test || failed=1
    etc=same
  fi
  ((failed == 0)) || [[ -n $back ]] || return 1
  # The units and port rules do not need the new /etc links. Wait for all three before starting services.
  [[ -n $etc ]] || { write_etc 10 "$new/agos/setup-etc" "$new/etc" & jobs+=($!); }
  # A pending automatic restart can use the reloaded command immediately.
  # When home links or global env change, wait for setup-etc and the linker before reloading once.
  [[ -n $units || -n $home || -n ${changes[env]-} ]] || { systemctl daemon-reload & jobs+=($!); }
  [[ -z ${changes[ports]-} ]] || agos-load-ports "$new/agos/ports" || failed=1
  for job in "${jobs[@]}"; do wait "$job" || failed=1; done
  # Both activations above and an older base can leave /etc/static on a single generation.
  [[ -n $base && -n $etc && /etc/static -ef /run/current-system/etc ]] || ln -sfnT /run/current-system/etc /etc/static || failed=1
  ((failed == 0)) || [[ -n $back ]] || return 1
  # Services can read their settings from the home folder as soon as they start.
  home_errors=
  if [[ -n $home ]]; then
    # The linker of that release knows the commands of its own compose, also on undo.
    home_errors=$(timeout 60 /run/current-system/sw/bin/agos-home link /run/current-system 2>&1) || {
      [[ -n $home_errors ]] || home_errors="agos-home: could not finish linking home files. Run agos apply again"
      [[ $what == --undo ]] || failed=1
    }
    report_home
    ((failed == 0)) || [[ -n $back ]] || return 1
  fi
  # Reload once after /etc and home links are in place, before live steps or restarts start services.
  if [[ ( -n $home && -z $units ) || -n ${changes[env]-} ]]; then
    systemctl daemon-reload || failed=1
  fi
  # On the way back each step still has to run, even if a previous one failed.
  ((failed == 0)) || [[ -n $back ]] || return 1
  # A device or the bus can start a service immediately. Load its unit first.
  live_folders "${back:-apply}" "$new" "${systems[@]}" "$default" || failed=1
  ((failed == 0)) || [[ -n $back ]] || return 1
  if [[ -n ${changes[sshd]-} ]]; then
    running_base[sshd.service]=1
    unset 'dropins[sshd.service]' # already restarted with the new settings
  fi
  local policy source recover=() retry=() retry_daemon=
  for unit in "${!dropins[@]}"; do
    # NixOS writes these policies in the unit or in overrides.conf, including for aliases.
    source=$new/etc/systemd/system/$unit
    [[ -e $source && ! $new/units/$unit -ef /dev/null ]] || continue
    if grep -qE '^X-(RestartIfChanged=false|ReloadIfChanged=true)$' "$source" "$source.d/"*.conf; then
      deferred+=("$unit")
      continue
    elif (($? != 1)); then failed=1; continue; fi
    # Ask after daemon-reload so a drop-in can set or clear the policy too.
    policy=$(systemctl show -p RefuseManualStop -p Type -p RemainAfterExit "$unit") || { failed=1; continue; }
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
  remember_stops "${!changed[@]}" "${!restart[@]}" || failed=1
  ((failed == 0)) || [[ -n $back ]] || return 1
  # A timer or socket owns the start of its service. An idle one must stay idle.
  # A failed run belongs to the old command. try-restart alone leaves it failed.
  ((${#changed[@]} == 0)) || systemctl reset-failed "${!changed[@]}" 2>/dev/null || true
  # A oneshot job can take hours. Only wait for systemd to accept the restart.
  ((${#changed[@]} == 0)) || timeout 60 systemctl --no-block try-restart "${!changed[@]}" || failed=1
  ((failed == 0)) || [[ -n $back ]] || return 1
  if ((${#recover[@]})); then
    # A service start limit also fails its sockets. That can happen after a
    # successful apply, so an undo or a later change must repair them too.
    local triggers result
    systemctl reset-failed "${recover[@]}" || failed=1
    triggers=$(systemctl show -P TriggeredBy "${recover[@]}") || failed=1
    for unit in $triggers; do
      [[ $unit == *.socket ]] || continue
      result=$(systemctl show -P Result "$unit") || { failed=1; continue; }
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
  ((${#sockets[@]} == 0)) || timeout 60 systemctl restart "${sockets[@]}" || failed=1
  ((failed == 0)) || [[ -n $back ]] || return 1
  # A failed apply may have spent the full 10 s on this daemon. Rollback needs only the restart job.
  local daemon_args=()
  [[ -z $back || $what == --undo ]] || daemon_args=(--no-block)
  if [[ -n ${restart[nix-daemon.service]-} ]]; then
    timeout 10 systemctl "${daemon_args[@]}" restart nix-daemon.service || failed=1
  elif [[ -n $retry_daemon ]]; then
    timeout 10 systemctl "${daemon_args[@]}" restart nix-daemon.service || true
  elif [[ -n ${changes[nix]-} ]]; then
    timeout 10 systemctl "${daemon_args[@]}" try-restart nix-daemon.service || failed=1
  fi
  ((failed == 0)) || [[ -n $back ]] || return 1
  if ((${#others[@]})); then
    if ! timeout 60 systemctl restart "${others[@]}"; then
      [[ -s $new/agos/mounts ]] && report_missing_mounts "${others[@]}" || failed=1
    fi
  fi
  ((${#retry[@]} == 0)) || timeout 60 systemctl restart "${retry[@]}" || true
  # Someone stopped an unchanged service. Try it again, but its failure is not new.
  local start=()
  for unit in "${stopped[@]}"; do
    [[ -z ${wanted[$unit]-} || -n ${restart[$unit]-} ]] || start+=("$unit")
  done
  ((${#start[@]} == 0)) || timeout 60 systemctl start "${start[@]}" || true
  # Mounts run after services, with a 2 s total stop limit and --no-block starts; they never fail a switch.
  if ((failed == 0)) || [[ -n $back ]]; then
    switch_mounts "${back:-apply}" "$new" "${systems[@]}" "$default" || mounts_dirty=1
  fi
  # Advisory check after all restarts finish; runs alongside the user manager update and never fails a switch or undo.
  [[ -z ${changes[env]-} ]] || env_check_start "${back:-apply}" "$new" "${systems[@]}" "$default"
  # Restore the system first. The user manager may itself be what broke.
  if [[ -n $back ]]; then
    prepare_session "$new" back "${systems[@]}" "$default" || session_dirty=1
  fi
  if ! switch_session "$new" "${systems[@]}" "$default"; then
    if [[ -n $back ]]; then session_dirty=1; else failed=1; fi
  fi
  [[ -z ${changes[env]-} ]] || env_check_report
  ((failed == 0)) || return
  # An undo can succeed with a link in the way or a busy mount. The next switch still has work to do.
  [[ -n $home_errors$session_dirty$mounts_dirty ]] || echo "$new" >"$live"
}
# Makes a system the default. A new boot menu first gets the new system by its own path: at no moment does it
# start the kernel of one system with the rest of another.
keep() { # SYSTEM NIX-ENV-ARGUMENTS...
  local system=$1
  shift
  # A cut after changing the default can leave its step list looking unchanged.
  if [[ -f $system/home/steps ]] && ! same_text "$system" "$default" home/steps; then
    : >/run/agos-steps || return 1
  fi
  if ! same_menu "$system"; then
    timeout 60 "$system/bin/switch-to-configuration" boot &&
      nix-env --profile "$profile" "$@" &&
      timeout 60 "$system/bin/switch-to-configuration" boot || return
  else
    nix-env --profile "$profile" "$@" || return
  fi
  # On the disk now: a power cut in the next seconds must not take it back.
  sync "${profile%/*}"
}

mapfile -t ran <"$live"
# A cut during agos-check leaves only the unchecked candidate in agos-live.
# An older system chosen in the boot menu can also be there on its own.
if [[ -e $default/agos && ( $old == "$new" ||
      ( " ${ran[*]} " != *" $default "* && ! $old -ef /run/booted-system ) ) ]]; then
  old=$default
fi
ran+=("$default")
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
  for path in "$new"/units/*.{service,timer,socket,path,mount,swap} "$new"/units/*.d/zz-agos.conf "$new"/units/*.d/zz-agos-swap.conf; do
    unit=${path#"$new/units/"}
    base_unit=${unit%.d/zz-agos.conf}
    base_unit=${base_unit%.d/zz-agos-swap.conf}
    # sshd with "ssh: false". systemd has nothing to read there, also not when it has a drop-in.
    [[ $new/units/$base_unit -ef /dev/null ]] && continue
    for from in "${ran[@]}"; do
      same_text "$from" "$new" "units/$unit" && continue
      verify+=("$base_unit")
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
known='' stopped=() session_started=()
unchanged() {
  local from
  for from in "${ran[@]}"; do same_text "$from" "$new" "units/$1" || return 1; done
}
while read -r unit _ state _; do
  [[ $unit != sshd.service || -z ${changes[sshd]-} ]] || continue
  if [[ -e $new/units/$unit ]]; then
    [[ $unit != *.mount && $unit != *.swap ]] || continue
    unchanged "$unit" || continue
    [[ $state == activating ]] || stopped+=("$unit")
  elif [[ $state != failed ]]; then continue
  fi
  known+=$'\n'$unit
done < <(systemctl list-units --all --state=inactive,failed,activating --full --plain --no-legend)

if [[ $what == --undo ]]; then
  if [[ -n ${changes[mounts]-} ]]; then
    python3 -IS "$LIVE_FILES" back mounts "$new" "${ran[@]}" || exit 1
  fi
  if { [[ $new == "$default" ]] || keep "$new" --switch-generation "$before"; } >>"$log" 2>&1 && switch "$new" back >>"$log" 2>&1; then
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

if ! firewall=$(agos-check --firewall); then
  say "firewall before the switch: $firewall"
  known+=$'\n'$firewall
fi
# Between download attempts a server can be active and still report a failure (nix/server.sh).
for unit in "$new"/units/*.wants/*.service; do
  unit=${unit##*/}
  state=/var/lib/${unit%.service}/agos-state
  if local_path "$state" && [[ -e $state && $(<"$state") != running ]] && unchanged "$unit"; then known+=$'\n'$unit; fi
done
# systemd-analyze also reports warnings with a zero exit code.
if [[ -n $verifier ]] && { ! wait "$verifier" || [[ -s $log ]]; }; then
  say "cannot load ${verify[*]}"
  cat "$log" >&2
  exit 1
fi
live_folders check "$new" "${ran[@]}" || { say "cannot load the new files"; exit 1; }
prepare_session "$new" "" "${ran[@]}" || exit 1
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
if try >>"$log" 2>&1; then
  report_home
  say "now on $new"
  report_deferred
  # agOS never changes a running kernel.
  [[ $(realpath /run/booted-system/kernel) == $(realpath "$new/kernel") ]] || say "restart needed for the new kernel"
  start_steps || true
else
  restored=1
  switch "$old" back >>"$log" 2>&1 || restored=
  [[ -z $home_errors ]] || restored=
  if [[ $(realpath "$profile") != "$default" ]]; then keep "$default" --set "$default" >>"$log" 2>&1 || restored=; fi
  cat "$log" 2>/dev/null || true
  if [[ -n $restored ]]; then say "$new failed, so this machine is back on $old"
  else say "$new failed and rollback was incomplete. Check the errors above and run agos apply again"; fi
  exit 1
fi
