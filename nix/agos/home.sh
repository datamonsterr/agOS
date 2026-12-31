# agos-home check SYSTEM   report every file that would be in the way
# agos-home link SYSTEM    also used on the way back, when one conflict must not stop the rest
[[ $EUID != 0 ]] || exec runuser -u agent -- "$0" "$@"
[[ $(id -un) == agent ]] || { echo "agos-home: run as agent" >&2; exit 2; }
[[ $# == 2 && ( $1 == check || $1 == link ) && -d $2 ]] ||
  { echo "usage: agos-home check|link SYSTEM" >&2; exit 2; }
mode=$1
files=$(realpath -e "$2")/home/files
live=/run/current-system/home/files
state=.local/state/agos/home
cd "$HOME" || exit
export LC_ALL=C

# Paths in a profile cannot contain a line break.
wanted=
if [[ -d $files ]]; then wanted=$(find "$files" -type f -printf '%P\n' | sort); fi
[[ -n $wanted || -e $state || -L $state ]] || exit 0

ours() {
  local to
  [[ -L $1 ]] && IFS= read -r -d '' to < <(readlink -z -- "$1") && [[ $to == "$live/$1" ]]
}
blocked() {
  echo "agos-home: $1 is in the way of $2" >&2
  if [[ $mode == check ]]; then failed=1; fi
}
parents() {
  local dir=$1
  while [[ $dir == */* ]]; do
    dir=${dir%/*}
    if [[ -L $dir || -e $dir && ! -d $dir ]]; then
      # A link we are about to remove can give way to a folder.
      if [[ $mode == check && $1 != "$state" ]] && ours "$dir"; then continue; fi
      blocked "$dir" "$1"
      return 1
    fi
  done
}

# Replace the list as a whole. A restart must find it before it can find any new link.
save() {
  local tmp
  mkdir -p "${state%/*}"
  tmp=$(mktemp "$state.XXXXXX")
  printf '# agos-home\n%s\n' "$1" >"$tmp"
  sync "$tmp"
  mv -T "$tmp" "$state"
  sync "${state%/*}"
}
failed=0 old=
if ! parents "$state"; then
  failed=1
elif [[ -L $state || -e $state ]]; then
  if [[ ! -L $state && -f $state ]] && IFS= read -r header <"$state" && [[ $header == '# agos-home' ]]; then
    old=$(tail -n +2 "$state")
  else
    blocked "$state" "the list of home files"
    failed=1
  fi
fi
if [[ $mode == link ]]; then
  ((failed == 0)) || exit 1
  if [[ $old != "$wanted" ]]; then
    # Keep both lists until the old links are gone, even across a power cut.
    all=$(printf '%s\n' "$old" "$wanted" | sort -u)
    all=${all#$'\n'}
    if [[ $all != "$old" ]]; then save "$all"; fi
    while IFS= read -r path; do
      [[ -n $path && $path != /* && /$path/ != */../* && ! -f $files/$path ]] || continue
      if parents "$path" && ours "$path"; then
        rm -- "$path" && sync -- "$(dirname -- "$path")" || failed=1
      fi
    done <<<"$old"
    if [[ $failed == 0 && $all != "$wanted" ]]; then save "$wanted"; fi
  fi
fi

while IFS= read -r path; do
  [[ -n $path ]] || continue
  parents "$path" || continue
  if [[ $path == "$state" || $path == "$state/"* || $state == "$path/"* ]]; then
    blocked "$state" "$path"
  elif ours "$path"; then
    continue
  elif [[ -L $path || -e $path ]]; then
    blocked "$path" "the home profile"
  elif [[ $mode == link ]]; then
    mkdir -p -- "$(dirname -- "$path")" && ln -sT -- "$live/$path" "$path" || failed=1
  fi
done <<<"$wanted"
exit "$failed"
