# Believe AGOS_LOCKED only when FD 9 really holds an exclusive flock on the lock file.
has_activate_lock() { # LOCK_FILE
  local lock=$1 fdinfo=''
  if [[ -n ${AGOS_LOCKED:-} && /proc/self/fd/9 -ef $lock ]]; then
    IFS= read -r -d '' fdinfo </proc/self/fdinfo/9 || true
    [[ $fdinfo == *$'\nlock:'*FLOCK*WRITE* ]] && return 0
  fi
  return 1
}

# Look for services with old variables while the switch goes on. A pipe keeps the warnings apart from the log,
# and without the locks a switch that was cut leaves the next one free to start.
env_check_start() { # apply|back NEW OLD...
  exec {env_check}< <(
    exec 9>&-
    [[ -z ${session_lock:-} ]] || exec {session_lock}>&-
    exec python3 -IS "$LIVE_FILES" "$1" env "${@:2}" 2>&1
  )
}
env_check_report() {
  local line
  # No cat here: it would hold the locks as well.
  while IFS= read -r -u "$env_check" line; do echo "$line"; done
  exec {env_check}<&-
}

# After a cut any of these systems can have left changes, including the last default.
declare -A changes=()
live_diff() { # NEW OLD...
  local new=$1 from folder hash
  local -A next=() previous=()
  changes=()
  shift
  # Before agos/live a change of ports left a regular file instead of the link to the base rules.
  for from in "$new" "$@"; do
    [[ -e $from/agos/live || -L $from/agos/ports || -L $from/agos/ports4 ]] || changes[ports]=1
  done
  if [[ -e $new/agos/live ]]; then
    while read -r folder hash; do next[$folder]=$hash; done <"$new/agos/live"
  fi
  for from in "$@"; do
    previous=()
    if [[ -e $from/agos/live ]]; then
      while read -r folder hash; do previous[$folder]=$hash; done <"$from/agos/live"
    fi
    # Without a line, each has the rules of its base, and these bases can differ.
    [[ -n ${next[ports]-}${previous[ports]-} || $new/agos/ports -ef $from/agos/ports ||
       ( $new/agos/ports4 -ef $from/agos/ports4 && $new/agos/ports6 -ef $from/agos/ports6 ) ]] || changes[ports]=1
    for folder in "${!next[@]}" "${!previous[@]}"; do
      [[ ${next[$folder]-} == "${previous[$folder]-}" ]] || changes[$folder]=1
    done
    [[ $from/etc -ef $new/etc ]] && continue
    # Older releases with files have no list. Let setup-etc compare those.
    [[ -e $from/agos/etc && -e $new/agos/etc &&
       $(<"$from/agos/etc") == "$(<"$new/agos/etc")" ]] || changes[etc]=1
  done
}

# setup-etc.pl also reports failed writes with a warning and a zero exit status.
write_etc() {
  local output status=0
  output=$(timeout "$@" 2>&1) || status=$?
  [[ -z $output ]] || echo "$output"
  ((status == 0)) && [[ $output != *'could not'* && $output != *'may fail'* ]]
}

# shellcheck disable=SC2154 # "what" and "limit" are from activate.sh
live_folders() { # check|apply|back NEW OLD...
  local mode=$1 new=$2 folder from steps=()
  shift 2
  for folder in "${!changes[@]}"; do
    case $folder in
      ports | session | etc | modules | sysctl | tmpfiles | udev | dbus | sshd | nix | env) ;;
      *) echo "unknown live step $folder" >&2; return 1 ;;
    esac
  done
  if [[ $mode == check && -n ${changes[etc]-} && -e $new/agos/etc ]]; then steps+=(etc); fi
  # A new base can reserve a folder that the old one left to the config.
  if [[ $mode == check && -z ${changes[tmpfiles]-} && -d $new/files/tmpfiles.d ]]; then
    for from in "$@"; do
      same_base "$new" "$from" && continue
      steps+=(base_folders)
      break
    done
  fi
  for folder in modules sysctl tmpfiles udev dbus sshd; do
    # On the way back, sshd starts again with the other services, see activate.sh.
    [[ -z ${changes[$folder]-} || $folder == sshd && ${what:-} == --back ]] || steps+=("$folder")
  done
  # One command that hangs leaves time for the next step, also on the way back.
  if ((${#steps[@]})); then
    local run=()
    [[ ${what:-} != --back ]] || run=(timeout "${limit:-8}")
    LIVE_SECONDS=$((${limit:-60} < 40 ? ${limit:-60} / 4 : 10)) "${run[@]}" python3 -IS "$LIVE_FILES" "$mode" "${steps[*]}" "$new" "$@"
  fi
}

# Commands in this manager need the agent's bus and runtime directory.
as_user() { # SECONDS COMMAND...
  local limit=$1
  shift
  if [[ -n ${session_deadline:-} ]]; then
    ((SECONDS < session_deadline)) || return 1
    limit=$((session_deadline - SECONDS))
  fi
  # Inheriting the root profile's XDG directories makes the user verifier search /root.
  runuser -u agent -- timeout -k 1 "$limit" env -i HOME=~agent USER=agent PATH="$PATH" \
    XDG_RUNTIME_DIR="/run/user/$session_uid" "$@"
}

user_ctl() {
  local flags=() action output unit load state remaining timers
  if [[ $1 == --no-block ]]; then flags=("$1"); shift; fi
  action=$1
  shift
  while :; do
    as_user 10 systemctl --user "${flags[@]}" "$action" "$@" && return 0
    # A timer job can finish after the snapshot. systemctl refuses the whole
    # batch for a missing unit (5). Retry only if the list shrinks.
    [[ $? == 5 && $action == stop ]] || break
    output=$(as_user 5 systemctl --user list-units --full --plain --no-legend "$@") || break
    [[ -n $output ]] || return 0
    remaining=() timers=()
    while read -r unit load state _; do
      # The reload marks a removed timer failed when its job has vanished.
      if [[ $unit == *.timer && $load == not-found && $state == failed ]]; then timers+=("$unit")
      else remaining+=("$unit")
      fi
    done <<<"$output"
    ((${#timers[@]} == 0)) || as_user 5 systemctl --user reset-failed "${timers[@]}" || break
    ((${#remaining[@]})) || return 0
    ((${#remaining[@]} < $#)) || break
    set -- "${remaining[@]}"
  done
  echo "agos-session: user manager failed or timed out on $action"
  return 1
}

declare -A user_state=() user_shadow=() user_restore=()
session_uid='' session_deadline='' session_reload='' session_env='' session_ready='' session_steps='' session_verify=()
session_snapshot() {
  local output unit='' state='' path='' key value
  output=$(as_user 5 systemctl --user show --all -p Id,ActiveState,FragmentPath '*.service' '*.timer' '*.socket' '*.path') || return 1
  while IFS='=' read -r key value; do
    case $key in
      Id) unit=$value ;;
      ActiveState) state=$value ;;
      FragmentPath) path=$value ;;
      '')
        [[ -n $unit ]] || continue
        user_state[$unit]=$state
        if [[ $path == /home/agent/.config/systemd/user/* || $path == /dev/null ]]; then user_restore[$unit]=1; fi
        unit='' state='' path=''
        ;;
    esac
  done <<<"$output"$'\n'
}

# A personal unit or mask takes precedence, including when a name is removed from the profile.
user_units() { # SYSTEM BACK FROM...
  local new=$1 back=$2 source from path unit personal known
  shift 2
  local -A seen=()
  for source in "$new" "$@"; do
    for path in "$source/home/units"/*.{service,timer,socket,path}; do
      unit=${path##*/}
      [[ -z ${seen[$unit]-} ]] || continue
      seen[$unit]=1
      personal=~agent/.config/systemd/user/$unit
      if [[ -L $personal || -e $personal ]]; then
        known=
        for from in "$@"; do [[ ! -f $from/home/units/$unit ]] || known=1; done
        if [[ -z $known$back ]]; then
          echo "agos-session: $personal is yours. To use the profile's $unit, move it aside"
          return 1
        fi
        echo "agos-session: leaving $personal alone"
        user_shadow[$unit]=1
        continue
      fi
      [[ -e $new/home/units/$unit ]] || continue
      if [[ -n ${user_restore[$unit]-} ]]; then session_reload=1; fi
      [[ -n $session_reload && -z $back ]] || continue
      for from in "$@"; do
        same_text "$from" "$new" "home/units/$unit" && continue
        session_verify+=("$unit")
        break
      done
    done
  done
}

prepare_session() { # NEW BACK FROM...
  local new=$1 back=$2 from result user_hooks=() environment=home/shell/environment.conf
  shift 2
  session_reload=${changes[session]-} session_env='' session_ready='' session_steps='' session_verify=()
  if [[ -e /run/agos-steps && -f $new/home/steps ]]; then session_steps=1; fi
  if [[ -n $back ]]; then session_deadline=$((SECONDS + 5)); fi
  user_state=() user_shadow=() user_restore=()
  for from in "$@"; do
    if [[ -f $from/$environment || -f $new/$environment ]]; then
      same_base "$from" "$new" && same_text "$from" "$new" "$environment" || session_env=1
    fi
    if [[ -f $from/home/steps || -f $new/home/steps ]]; then
      same_text "$from" "$new" home/units/agos-steps.service || session_reload=1
      if [[ -f $new/home/steps ]] && ! same_text "$from" "$new" home/steps; then session_steps=1; fi
    fi
  done
  [[ -n $session_reload$session_env || -d $new/home/units && -f $new/agos/live && $(<"$new/agos/live") == *"session "* ]] || return 0
  session_uid=$(id -u agent) || return 1
  if [[ -n $session_reload$session_env ]] && ! systemctl is-active --quiet "user@$session_uid.service"; then
    timeout -k 1 5 systemctl start "user@$session_uid.service" || {
      echo "agos-session: could not start the user manager"
      return 1
    }
  fi
  local has_units=''
  for from in "$new" "$@"; do
    [[ ! -d $from/home/units ]] || { has_units=1; break; }
  done
  # Ask the manager now, also without units. Once machine services have started, a refusal is too late.
  if ! if [[ -n $has_units ]]; then session_snapshot; else as_user 5 systemctl --user show -P Version >/dev/null; fi; then
    echo "agos-session: user manager failed or gave no answer in five seconds"
    [[ -z $session_reload$session_env ]]
    return
  fi
  if [[ -n $has_units ]]; then
    user_units "$new" "$back" "$@" || return 1
    if ((${#session_verify[@]})); then
      if ! result=$(as_user 10 env SYSTEMD_UNIT_PATH="$new/home/units:$new/etc/systemd/user:" \
          systemd-analyze --user verify --man=no --recursive-errors=no "${session_verify[@]}" 2>&1) || [[ -n $result ]]; then
        echo "agos-session: cannot load ${session_verify[*]}: $result"
        return 1
      fi
    fi
    for from in "$new" "$@"; do user_hooks+=("$from/home/units"/agos-failed@*.service); done
    if ((${#user_hooks[@]})) && [[ -z ${session_lock:-} ]]; then
      if ! exec {session_lock}>/run/agos-session.lock || ! chmod 0644 /run/agos-session.lock || ! flock -x -w 1 "$session_lock"; then
        echo "agos-session: could not lock /run/agos-session.lock"
        return 1
      fi
    fi
  fi
  session_ready=1
}

# Import simple value changes without reloading the units. Only the generator
# can restore PATH or remove a variable it supplied at manager startup.
session_environment() { # NEW FROM...
  local new=$1
  shift
  if [[ -n $session_env || -f $new/home/shell/box.json ]]; then
    as_user 10 python3 -IS "$USER_VARIABLES" "$session_reload" "$new" "$@" || {
      echo "agos-session: could not update variables in the user manager"
      return 1
    }
  elif [[ -n $session_reload ]]; then
    user_ctl daemon-reload
  fi
}

switch_session() { # NEW FROM...
  local new=$1 unit path loaded=() retry=() sockets=() others=() wait=() failed=0
  # On the way back, queue every job within the same five seconds, even if one is slow.
  [[ -z $session_deadline ]] || wait=(--no-block)
  local -A gone=() wanted=() restart=() changed=()
  shift
  [[ -n $session_ready ]] || return 0
  if [[ -n $session_reload ]]; then
    # The release that booted this machine may predate the tmpfiles rule.
    if [[ -d $new/home/units && ! -e /run/systemd/user && ! -L /run/systemd/user ]]; then
      ln -sT /run/current-system/home/units /run/systemd/user || return 1
    fi
    unit_diff home/units "$new" "$@"
    for unit in "${!user_restore[@]}"; do
      [[ -f $new/home/units/$unit ]] || continue
      if [[ -n ${wanted[$unit]-} ]]; then restart[$unit]=1; else changed[$unit]=1; fi
    done
  else
    for path in "$new/home/units"/*.wants/*; do wanted[${path##*/}]=1; done
  fi
  # A running step must finish, even when it has left the new list.
  user_shadow[agos-steps.service]=1
  for unit in "${!user_shadow[@]}"; do
    unset 'gone[$unit]' 'wanted[$unit]' 'restart[$unit]' 'changed[$unit]'
  done
  if [[ -n $session_reload$session_env ]]; then session_environment "$new" "$@" || return 1; fi
  for unit in "${!gone[@]}"; do
    case ${user_state[$unit]-} in active | activating | reloading | deactivating) loaded+=("$unit") ;; esac
  done
  ((${#loaded[@]} == 0)) || user_ctl "${wait[@]}" stop "${loaded[@]}" || { failed=1; [[ -n $session_deadline ]] || return 1; }
  for unit in "${!changed[@]}"; do
    [[ -z ${gone[$unit]-} && ${user_state[$unit]-} == active ]] || unset 'changed[$unit]'
  done
  ((${#changed[@]} == 0)) || user_ctl --no-block try-restart "${!changed[@]}" || { failed=1; [[ -n $session_deadline ]] || return 1; }
  for unit in "${!wanted[@]}"; do
    [[ -z ${restart[$unit]-} ]] || continue
    case ${user_state[$unit]-} in
      active | reloading) ;;
      failed | activating | deactivating) echo "agos-session: $unit was already ${user_state[$unit]}" ;;
      *) retry+=("$unit") ;;
    esac
  done
  for unit in "${!restart[@]}"; do
    if [[ $unit == *.socket ]]; then sockets+=("$unit"); else others+=("$unit"); fi
    session_started+=("$unit")
  done
  ((${#sockets[@]} == 0)) || user_ctl "${wait[@]}" restart "${sockets[@]}" || { failed=1; [[ -n $session_deadline ]] || return 1; }
  ((${#others[@]} == 0)) || user_ctl "${wait[@]}" restart "${others[@]}" || { failed=1; [[ -n $session_deadline ]] || return 1; }
  ((${#retry[@]} == 0)) || user_ctl "${wait[@]}" start "${retry[@]}" || echo "agos-session: could not start ${retry[*]}"
  ((failed == 0))
}

start_steps() {
  local name names=()
  if [[ -z $session_steps ]]; then
    [[ ! -e /run/agos-steps ]] || rm -f /run/agos-steps
    return
  fi
  if [[ -e ~agent/.config/systemd/user/agos-steps.service || -L ~agent/.config/systemd/user/agos-steps.service ]]; then return 0; fi
  [[ -n $session_uid ]] || session_uid=$(id -u agent) || return 1
  while read -r name _; do names+=("$name"); done <"$new/home/steps"
  if user_ctl --no-block start agos-steps.service; then
    rm -f /run/agos-steps
    say "steps run: ${names[*]}, see agos check"
  else
    say "could not start the home steps, see agos check"
  fi
}
