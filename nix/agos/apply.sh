# Makes a config live: a new system from it, a switch, a check. If anything fails, the machine stays as
# it was. Takes the folder of the config, or uses the one that you are in.
#   agos apply [FOLDER]
#   agos apply --base SYSTEM [FOLDER]    also changes to another base system
base=
if [[ ${1:-} == --base ]]; then
  base=$(realpath "$2")
  shift 2
fi
if [[ ${1:-} == --evaluated ]]; then
  fleet=$(cat)
else
  folder=${1:-.}
  [[ -e $folder/package.blood ]] || { echo "agos apply: there is no config in $folder" >&2; exit 2; }
  fleet=$(cd "$folder" && blood run)
fi
# Not earlier. The caller evaluates, because "blood check" has compiled most of it already, in their cache.
# With the cache of root, the first time takes 2.8 s and not 0.2 s.
[[ $EUID == 0 ]] || exec sudo -n "$0" ${base:+--base "$base"} --evaluated <<<"$fleet"
work=$(mktemp -d -p /run agos-apply.XXXXXX)
trap 'rm -rf "$work"' EXIT

# From here on alone, because the base must stay the same until the end.
exec 9>/run/agos-activate.lock
flock 9
now=$(realpath /run/current-system)
[[ -n $base ]] || base=$(readlink "$now/base" || echo "$now")
new=$("$base/agos/compose" "$base" "$(</proc/sys/kernel/hostname)" "$work/system" <<<"$fleet")
if [[ $new == "$now" && $new == "$(realpath /nix/var/nix/profiles/system)" ]]; then
  echo "agos apply: this config is live already"
  exit 0
fi
# On the disk before anything names it, so that a power cut leaves no broken system.
nix-store --option fsync-store-paths true --import <"$work/system" >/dev/null
AGOS_LOCKED=1 agos-activate "$new"
