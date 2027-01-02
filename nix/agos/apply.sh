# Makes a config live: a new system from it, a switch, a check. If anything fails, the machine stays as
# it was. Takes the folder of the config, or uses the one that you are in.
#   agos apply [FOLDER]
#   agos apply --base SYSTEM [FOLDER]    also changes to another base system
unset NIX_CONFIG NIX_CONF_DIR NIX_USER_CONF_FILES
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
  # Who can log in now? To ask takes as long as to read the config. During a trial, guard.py knows it already.
  if [[ ! -e /run/agos-guard/trial.json ]]; then
    sudo=() tool=/run/current-system/sw/bin/agos-guard
    [[ $EUID == 0 ]] || sudo=(sudo -n)
    [[ -x $tool ]] || tool=agos-guard
    "${sudo[@]}" "$tool" look </dev/null >/dev/null 2>&1 &
  fi
  fleet=$(AGOS_APPLY_MACHINE=$(</proc/sys/kernel/hostname) agos-evaluate --with-source "${1:-.}")
  # Folders, folder skills, plugins and archives need folders.py as the caller.
  if [[ $fleet =~ \"from\":\"[^\"] || $fleet =~ \"archive\":\{ ]]; then
    # An update has only the saved Blood sources and the paths this system keeps in the store.
    if [[ ${1:-.} -ef /run/current-system/agos/config && ( -f /run/current-system/agos/folders || -f /run/current-system/agos/archives ) ]]; then
      folders='{}'
      [[ ! -f /run/current-system/agos/folders ]] || folders=$(</run/current-system/agos/folders)
      archives='{}'
      [[ ! -f /run/current-system/agos/archives ]] || archives=$(</run/current-system/agos/archives)
      fleet="${fleet%\}},\"folders\":$folders,\"archives\":$archives}"
    else
      extra=$(python3 -IS "$HOME_FOLDERS" "${1:-.}" "$(</proc/sys/kernel/hostname)" <<<"$fleet") || exit $?
      fleet="${fleet%\}},${extra#\{}"
    fi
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

# As in agos-activate: who waits lets agos-guard go first: nobody can log in then. It needs less than 2 minutes.
take_lock() {
  (umask 077; : >>/run/agos-activate.lock)
  # Who can open it can also hold it.
  chmod 600 /run/agos-activate.lock
  exec 9<>/run/agos-activate.lock
  until flock 9 && [[ -z $(find /run/agos-guard/first -mmin -2 2>/dev/null) ]]; do flock -u 9; sleep 0.2; done
}
compose() { "$from/agos/compose" "$from" "$(</proc/sys/kernel/hostname)" "$@" <<<"$fleet" || return 1; }
show_nix() {
  local status=0
  "$from/sw/bin/nix" config show --json >"$1" 2>"$work/errors" || status=$?
  [[ ! -s $work/errors ]] || sed -i "/^warning: you don't have Internet access; disabling some network-dependent features$/d" "$work/errors"
  if ((status != 0)) || [[ -s $work/errors ]]; then
    cat "$work/errors" >&2
    echo "agos apply: cannot use the Nix settings, nothing changed" >&2
    return 1
  fi
}
# get_packages runs outside the lock. Read the two immutable systems, never the live /etc/nix.
check_nix() {
  local caches
  NIX_CONF_DIR=$from/etc/nix
  [[ -s $work/proposed ]] || return 0
  if [[ $now/base -ef $from && -f $now/files/nix/agos.conf && $(<"$now/files/nix/agos.conf") == "$(<"$work/proposed")" ]]; then
    NIX_CONF_DIR=$now/etc/nix
    return 0
  fi
  # Some defaults depend on NIX_CONF_DIR, so use the same directory for both readings.
  NIX_CONF_DIR=$work
  ln -sfn "$from/etc/nix/nix.conf" "$work/nix.conf"
  [[ ! -e $work/agos.conf ]] || rm "$work/agos.conf"
  show_nix "$work/base.json"
  mv "$work/proposed" "$work/agos.conf"
  show_nix "$work/proposed.json"
  python3 -IS "$from/agos/nix.py" "$work/base.json" "$work/proposed.json" >"$work/caches"
  mapfile -t caches <"$work/caches"
  download+=(--option substituters "${caches[0]}" --option trusted-public-keys "${caches[1]}")
}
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
  # A download from its maker counts as a build, even on a machine that sends every build elsewhere.
  [[ $root != own ]] || options=(--option substitute false --option max-jobs 1 --option builders '')
  # Keep Nix's exit code. A failed build or a wrong hash gets 100 or more.
  nix-store --add-root "$work/$root" --realise "${inputs[@]}" "${download[@]}" "${options[@]}" >/dev/null || {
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
# Non-FOD tool outputs needed by archive recipes (e.g. unzip, gnutar, xz.bin, curl.bin, cacert).
# Fetch them in "realise others" so "realise own" stays offline (--option substitute false) and
# never falls back to compiling unpack tools from source. Never returns FOD outputs.
recipe_tools() { # RECIPE_DRVS...
  python3 -IS - "$@" <<'PY'
import json, subprocess, sys

def norm(p):
    return p if p.startswith("/nix/store/") else "/nix/store/" + p

seen = set()
outputs = []
queue = [norm(p) for p in sys.argv[1:]]
while queue:
    batch = []
    for p in queue:
        if p not in seen:
            seen.add(p)
            batch.append(p)
    queue = []
    if not batch:
        break
    data = json.loads(subprocess.check_output(["nix", "derivation", "show", *batch]))
    drvs = data.get("derivations", data)
    by_path = {norm(k): v for k, v in drvs.items()}
    in_map = []
    in_all = set()
    for p in batch:
        d = by_path[p]
        in_drvs = d.get("inputs", {}).get("drvs", d.get("inputDrvs", {}))
        in_map.append(in_drvs)
        for k in in_drvs:
            in_all.add(norm(k))
    if not in_all:
        continue
    cdata = json.loads(subprocess.check_output(["nix", "derivation", "show", *sorted(in_all)]))
    cdrvs = cdata.get("derivations", cdata)
    cby = {norm(k): v for k, v in cdrvs.items()}
    for in_drvs in in_map:
        for k, spec in in_drvs.items():
            cp = norm(k)
            cd = cby[cp]
            outs = cd.get("outputs", {})
            if cd.get("builder") == "builtin:fetchurl" or any(
                isinstance(o, dict) and ("hash" in o or "method" in o) for o in outs.values()
            ):
                if cd.get("builder") != "builtin:fetchurl":
                    queue.append(cp)
                continue
            wanted = spec.get("outputs", spec) if isinstance(spec, dict) else spec
            for name in wanted:
                o = outs.get(name, {})
                op = o.get("path") if isinstance(o, dict) else None
                if op:
                    op = norm(op)
                    if op not in outputs:
                        outputs.append(op)
for op in outputs:
    print(op)
PY
}
# A one-entry manifest asks the registry for this machine's image without fetching its layers.
# Keep it in the temporary folder, away from the images of any generation.
image_digest() {
  local lookup=("$from/sw/bin/podman" --root "$work/store" --runroot "$work/run" --tmpdir "$work/tmp" --storage-driver vfs)
  timeout --foreground -k 2 15 "${lookup[@]}" manifest create localhost/lookup "docker://$1" </dev/null >/dev/null || return
  "${lookup[@]}" manifest inspect localhost/lookup </dev/null | jq -er '.manifests[0].digest'
}
get_images() (
  local image digest name status old tmp='' limit unsynced='' live=''
  local store=/var/lib/agos/containers pulls=/var/lib/agos/image-pulls
  local podman=("$from/sw/bin/podman" --root "$store" --runroot /run/agos-containers --tmpdir /run/agos-containers/libpod)
  # A killed apply can leave a partial layer. Its lock in /run goes away on exit or reboot.
  for old in "$pulls"/agos-apply.*; do
    [[ -d $old ]] || continue
    if [[ ! -d /run/${old##*/} ]] || flock -n 8 8<"/run/${old##*/}"; then rm -rf "$old"; fi
  done
  [[ ! -f $now/agos/images ]] || live=$'\n'$(<"$now/agos/images")$'\n'
  for image in "$@"; do
    if [[ $image != *@sha256:* && ! $image =~ ^(sha256:)?[0-9a-f]{64}$ ]]; then
      if digest=$(image_digest "$image") && [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]]; then
        name=$image
        [[ ${image##*/} != *:* ]] || name=${image%:*}
        echo "agos apply: container image $image has no digest. Use $name@$digest" >&2
        exit 1
      fi
      echo "agos apply: cannot look up $image. Use NAME@sha256:... or a local image ID" >&2
      exit 3
    fi
    if "${podman[@]}" image exists "$image" </dev/null; then
      # A sync waits for everything that agents write, so a live image does not ask for it again.
      [[ $live == *$'\n'"$image"$'\n'* ]] || unsynced=1
      continue
    else status=$?; fi
    ((status == 1)) || exit 1
    if [[ $image != *@* ]]; then
      echo "agos apply: container image $image is not in $store" >&2
      exit 1
    fi
    if [[ -z $tmp ]]; then
      # Lock our unique name before the directory on disk becomes visible to other applies.
      exec 8<"$work"
      flock 8
      tmp=$pulls/${work##*/}
      install -d -m 0700 "$tmp"
      trap 'rm -rf "$tmp"' EXIT
    fi
    TMPDIR=$tmp timeout --foreground -k 5 1h "${podman[@]}" pull --retry 1 "$image" </dev/null >/dev/null || {
      status=$?
      limit=''
      ((status != 124)) || limit=' within 1 h'
      echo "agos apply: could not download $image$limit, nothing changed on $(</proc/sys/kernel/hostname)" >&2
      exit 3
    }
    sync -f "$store"
    unsynced=''
  done
  # Another apply may have finished a pull just before it was killed. Sync local imports too.
  [[ -z $unsynced ]] || sync -f "$store"
)
# Downloads what the machine does not have yet, and keeps it from a cleanup until the end.
get_packages() {
  local path paths=() others=() own=() recipes=() images=() tools_out tool
  local -x NIX_CONF_DIR XDG_CONFIG_HOME=$work XDG_CONFIG_DIRS=$work
  local download=(--option connect-timeout 5 --option stalled-download-timeout 5 --option download-attempts 2)
  now=$(realpath /run/current-system)
  from=${base:-$(readlink "$now/base" || echo "$now")}
  compose --prepare "$work/proposed" >"$work/packages"
  # An older base system does not know this field, and would go on.
  [[ $fleet != '{"problems":['* ]] || { echo "agos apply: the config is wrong, see agos evaluate" >&2; exit 1; }
  check_nix
  mapfile -t paths <"$work/packages"
  for path in "${paths[@]}"; do
    # What is live needs no download, and no second process.
    if [[ $path == "image "* ]]; then
      images+=("${path#image }")
    elif [[ $path == "store "* ]]; then
      others+=("${path#store }")
    elif [[ ! -e $from/agos/downloads/${path##*/} ]] || is_live "$path"; then
      others+=("$path")
    else
      own+=("$path")
      # Skip inspecting recipes whose output is already valid in the store so offline re-adds never need GC'd unpack tools.
      if ! nix-store --check-validity "$path" 2>/dev/null; then
        recipes+=("$(readlink -e "$from/agos/downloads/${path##*/}")")
      fi
    fi
  done
  if ((${#recipes[@]})); then
    tools_out=$(recipe_tools "${recipes[@]}")
    while IFS= read -r tool; do
      [[ -z $tool ]] || others+=("$tool")
    done <<<"$tools_out"
  fi
  # Not in one process: Nix runs a recipe in a fork of itself. What another thread has locked at that moment, for
  # example to copy from the cache, stays locked in the fork, and it waits forever. So in Nix 2.34, 2.35 and 2.36.
  realise others "${others[@]}"
  realise own "${own[@]}"
  ((${#images[@]} == 0)) || get_images "${images[@]}"
}
# If a switch changed the base during a download, the same names can mean other packages.
# Release the lock before trying again. A silent registry must never hold up another switch.
while true; do
  get_packages
  got=$from
  take_lock
  now=$(realpath /run/current-system)
  from=${base:-$(readlink "$now/base" || echo "$now")}
  [[ $from != "$got" ]] || break
  exec 9>&-
done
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
if [[ $new == "$now" && $live == "$new" && ! -e /run/agos-steps && $new == "$(realpath /nix/var/nix/profiles/system)" &&
      ( ! -d $new/home/units || ! -f $new/agos/live || $(<"$new/agos/live") != *"session "* ) ]]; then
  [[ -z $repair ]] || AGOS_REPAIR_HOME=$repair timeout 60 "$now/sw/bin/agos-home" link /run/current-system
  echo "agos apply: this config is live already"
  exit 0
fi
AGOS_LOCKED=1 AGOS_REPAIR_HOME=$repair agos-activate "$new"
