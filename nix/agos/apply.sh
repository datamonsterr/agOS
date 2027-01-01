# Makes a config live: a new system from it, a switch, a check. If anything fails, the machine stays as
# it was. Takes the folder of the config, or uses the one that you are in.
#   agos apply [FOLDER]
#   agos apply --base SYSTEM [FOLDER]    also changes to another base system
base=
if [[ ${1:-} == --base ]]; then
  base=$(realpath "$2")
  # Only the new release knows all its settings and switch steps.
  [[ $0 -ef $base/sw/bin/agos-apply ]] || exec "$base/sw/bin/agos-apply" --base "$base" "${@:3}"
  shift 2
fi
intact=
if [[ ${1:-} == --evaluated ]]; then
  fleet=$(cat)
  intact=${2:-}
else
  fleet=$(agos-evaluate --with-source "${1:-.}")
  # Folders and folder skills have a nonempty "from". folders.py ignores MCP keys.
  if [[ $fleet =~ \"from\":\"[^\"] ]]; then
    # An update has only the saved Blood sources and the paths this system keeps in the store.
    if [[ ${1:-.} -ef /run/current-system/agos/config && -f /run/current-system/agos/folders ]]; then
      folders=$(</run/current-system/agos/folders)
    else
      folders=$(python3 -IS "$HOME_FOLDERS" "${1:-.}" "$(</proc/sys/kernel/hostname)" <<<"$fleet")
    fi
    # Keep the original number tokens in settings.
    fleet="${fleet%\}},\"folders\":$folders}"
  fi
fi
# Not earlier. The caller evaluates, because "blood check" has compiled most of it already, in their cache.
# With the cache of root, the first time takes 2.8 s and not 0.2 s.
if [[ $EUID != 0 ]]; then
  # As the agent, with bash alone. Only trust this shortcut for the same system under the lock below.
  if [[ -r /run/agos-live && -e /run/current-system/agos/home ]]; then
    intact=$(</run/agos-live)
    while IFS= read -r path; do
      [[ -L $HOME/$path && $HOME/$path -ef /run/current-system/home/files/$path ]] || { intact=; break; }
    done </run/current-system/agos/home
  fi
  exec sudo -n "$0" ${base:+--base "$base"} --evaluated "$intact" <<<"$fleet"
fi
work=$(mktemp -d -p /run agos-apply.XXXXXX)
trap 'rm -rf "$work"' EXIT

compose() { "$from/agos/compose" "$from" "$(</proc/sys/kernel/hostname)" "$@" <<<"$fleet" || return 1; }
# What the cache may not have, such as Claude Code, has a recipe here: a download from its maker.
realise() { # NAME OF THE ROOT, PATHS...
  local root=$1 path recipe missing inputs=() options=()
  shift
  (($#)) || return 0
  for path in "$@"; do
    recipe=$from/agos/downloads/${path##*/}
    # Only this process may run a recipe. What was live and is gone now ends the apply. The next one gets it when another
    # system is live by then, as after an undo. In a damaged store nothing here repairs it.
    [[ $root != own ]] || path=$(readlink -e "$recipe")
    inputs+=("$path")
  done
  # No cache has these, and who asks one has a thread for it when Nix forks, see below.
  [[ $root != own ]] || options=(--option substitute false)
  # Keep Nix's exit code. A failed build or a wrong hash gets 100 or more.
  nix-store --add-root "$work/$root" --realise "${inputs[@]}" "${options[@]}" >/dev/null || {
    [[ $? == 1 ]] || exit 1
    missing=$(nix-store --check-validity --print-invalid "$@") || exit 1
    [[ -n $missing ]] || exit 1
    while read -r path; do
      echo "agos apply: could not download $path, nothing changed on $(</proc/sys/kernel/hostname)" >&2
    done <<<"$missing"
    exit 3
  }
}
# The live system links to it: in the tools, or in the programs of a service. Only these links count. A config can name
# it in a comment too. And that a file is there proves nothing: a download with a wrong hash stays in the store.
is_live() {
  [[ -n $(find "$now/tools/bin/" "$now/programs/" \( -lname "$1" -o -lname "$1/*" \) -print -quit 2>/dev/null) ]]
}
# Downloads what the machine does not have yet, and keeps it from a cleanup until the end.
get_packages() {
  local path paths=() others=() own=()
  now=$(realpath /run/current-system)
  from=${base:-$(readlink "$now/base" || echo "$now")}
  compose >"$work/packages"
  # An older base system does not know this field, and would go on.
  [[ $fleet != '{"problems":['* ]] || { echo "agos apply: the config is wrong, see agos evaluate" >&2; exit 1; }
  mapfile -t paths <"$work/packages"
  for path in "${paths[@]}"; do
    # What is live needs no download, and no second process.
    if [[ ! -e $from/agos/downloads/${path##*/} ]] || is_live "$path"; then
      others+=("$path")
    else
      own+=("$path")
    fi
  done
  # Not in one process: Nix runs a recipe in a fork of itself. What another thread has locked at that moment, for
  # example to copy from the cache, stays locked in the fork, and it waits forever. So in Nix 2.34, 2.35 and 2.36.
  realise others "${others[@]}"
  realise own "${own[@]}"
}
get_images() {
  local img store=(--root /var/lib/agos/containers --runroot /run/agos-containers --tmpdir /run/agos-containers/libpod)
  local host repo tag digest pulled=0 images=()
  [[ $fleet != '{"problems":['* ]] || return 0
  mapfile -t images < <(jq -r --arg h "$(</proc/sys/kernel/hostname)" '.machines[] | select(.name == $h) | .parts[]?.images[]?' <<<"$fleet" | awk '!seen[$0]++')
  ((${#images[@]})) || return 0
  mkdir -p /var/lib/agos/containers /run/agos-containers/libpod
  for img in "${images[@]}"; do
    if [[ $img =~ ^(sha256:)?[0-9a-f]{64}$ ]]; then
      if ! podman "${store[@]}" image exists "$img" </dev/null >/dev/null 2>&1; then
        echo "agos apply: container image $img is not in /var/lib/agos/containers" >&2
        exit 1
      fi
    elif [[ $img != *@sha256:* ]]; then
      host=${img%%/*}
      repo=${img#*/}
      if [[ $repo == *:* ]]; then tag=${repo##*:} repo=${repo%:*}; else tag=latest; fi
      digest=$(curl -sSI --max-time 10 -H 'Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' "http://$host/v2/$repo/manifests/$tag" | tr -d '\r' | awk 'tolower($1)=="docker-content-digest:"{print $2}' | head -n 1 || true)
      if [[ -n $digest ]]; then
        echo "agos apply: container image $img has no digest; use ${img%:*}@$digest" >&2
      else
        echo "agos apply: container image $img has no digest; pin it as NAME@sha256:..." >&2
      fi
      exit 1
    elif ! podman "${store[@]}" image exists "$img" </dev/null >/dev/null 2>&1; then
      if ! podman "${store[@]}" pull "$img" </dev/null >/dev/null; then
        echo "agos apply: could not download $img, nothing changed on $(</proc/sys/kernel/hostname)" >&2
        exit 3
      fi
      pulled=1
    fi
  done
  ((pulled == 0)) || sync /var/lib/agos/containers
}
get_packages
get_images
got=$from
# From here on alone, because the base must stay the same until the end. A download can take minutes, so
# it comes before. When the base has changed since, the same names can be other packages.
exec 9>/run/agos-activate.lock
flock 9
now=$(realpath /run/current-system)
from=${base:-$(readlink "$now/base" || echo "$now")}
[[ $from == "$got" ]] || get_packages
new=$(compose "$work/system")
# The check reads the files of the new system before either system link changes.
if [[ $new != "$now" ]]; then
  nix-store --option fsync-store-paths true --import <"$work/system" >/dev/null
fi
live=$now
[[ ! -e /run/agos-live ]] || live=$(</run/agos-live)
repair=''
# The program can change a key even when the whole system is the same. A release from before
# merges leaves the list alone on undo, so the next release must also look for that list.
if [[ -d $new/home/merge || -d $now/home/merge || -e ~agent/.local/state/agos/settings ]]; then
  repair=1
elif [[ -d $new/home/shell/rc && ! -e ~agent/.bashrc && ! -L ~agent/.bashrc ]]; then
  repair=1
elif [[ $live != "$now" ]]; then
  repair=1
elif [[ -e $now/agos/home || -e $new/agos/home ]]; then
  [[ $intact == "$now" && -e $new/agos/home && $(<"$now/agos/home") == "$(<"$new/agos/home")" ]] || repair=1
fi
start=$new/home/shell/start.json
previous=$now/home/shell/start.json
if [[ -n $repair || -f $start && ( ! -f $previous || $(<"$start") != "$(<"$previous")" ) ]]; then
  timeout 60 "$new/sw/bin/agos-home" check "$new" || {
    status=$?
    echo "agos apply: nothing changed on $(</proc/sys/kernel/hostname)" >&2
    exit "$status"
  }
fi
# A switch that was cut off is not finished, see agos-activate.
if [[ $new == "$now" && $live == "$new" && $new == "$(realpath /nix/var/nix/profiles/system)" ]]; then
  [[ -z $repair ]] || AGOS_REPAIR_HOME=$repair timeout 60 "$now/sw/bin/agos-home" link /run/current-system
  echo "agos apply: this config is live already"
  exit 0
fi
AGOS_LOCKED=1 AGOS_REPAIR_HOME=$repair agos-activate "$new"
