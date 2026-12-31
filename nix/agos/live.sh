# The steps of the folders in compose/live.blood. A missing file of ours leaves the empty rules of the base.
# shellcheck disable=SC2329
live_ports() {
  agos-load-ports "$1/agos/ports"
}

# After a cut, either system's settings may still be live. Run each changed step just once.
live_folders() { # NEW OLD...
  local new=$1 from folder hash failed=0
  local -A next=() previous=() changed=()
  shift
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
    "live_${folder//\//_}" "$new" || failed=1
  done
  return "$failed"
}
