# The steps of the folders in compose/live.blood. A missing file of ours leaves the empty rules of the base.
# shellcheck disable=SC2329
live_ports() {
  timeout "${limit:-60}" agos-load-ports "$1/agos/ports"
}

# After a cut, either system's settings may still be live. Run each changed step just once.
live_folders() { # NEW OLD...
  local new=$1 from folder hash failed=0
  local -A next=() previous=() changed=()
  shift
  # Before agos/live an open port left a regular file instead of the link to the empty rules.
  for from in "$new" "$@"; do
    [[ -e $from/agos/live || -L $from/agos/ports ]] || changed[ports]=1
  done
  if [[ -e $new/agos/live ]]; then
    while read -r folder hash; do next[$folder]=$hash; done <"$new/agos/live"
  fi
  for from in "$@"; do
    previous=()
    if [[ -e $from/agos/live ]]; then
      while read -r folder hash; do previous[$folder]=$hash; done <"$from/agos/live"
    fi
    for folder in "${!next[@]}" "${!previous[@]}"; do
      [[ ${next[$folder]-} == "${previous[$folder]-}" ]] || changed[$folder]=1
    done
  done
  for folder in "${!changed[@]}"; do
    "live_$folder" "$new" || failed=1
  done
  return "$failed"
}
