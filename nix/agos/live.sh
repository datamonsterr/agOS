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
      ports | etc | modules | sysctl | tmpfiles | udev | dbus | sshd) ;;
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
    [[ -z ${changes[$folder]-} || $folder == sshd && $what == --back ]] || steps+=("$folder")
  done
  # One command that hangs leaves time for the next step, also on the way back.
  ((${#steps[@]} == 0)) || LIVE_SECONDS=$((limit < 40 ? limit / 4 : 10)) limited python3 -IS "$LIVE_FILES" "$mode" "${steps[*]}" "$new" "$@"
}
