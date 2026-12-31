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
  fleet=$(agos-evaluate --with-source "${1:-.}")
fi
# Not earlier. The caller evaluates, because "blood check" has compiled most of it already, in their cache.
# With the cache of root, the first time takes 2.8 s and not 0.2 s.
[[ $EUID == 0 ]] || exec sudo -n "$0" ${base:+--base "$base"} --evaluated <<<"$fleet"
work=$(mktemp -d -p /run agos-apply.XXXXXX)
trap 'rm -rf "$work"' EXIT

compose() { "$from/agos/compose" "$from" "$(</proc/sys/kernel/hostname)" "$@" <<<"$fleet"; }
# Downloads what the machine does not have yet, and keeps it from a cleanup until the end.
get_packages() {
  now=$(realpath /run/current-system)
  from=${base:-$(readlink "$now/base" || echo "$now")}
  compose >"$work/packages"
  # An older base system does not know this field, and would go on.
  [[ $fleet != *'"problems":['* ]] || { echo "agos apply: the config is wrong, see agos evaluate" >&2; exit 1; }
  # What the cache may not have, such as Claude Code, has a recipe here: a download from its maker.
  while read -r path; do readlink -e "$from/agos/downloads/${path##*/}" || echo "$path"; done <"$work/packages" |
    xargs --no-run-if-empty nix-store --add-root "$work/root" --realise >/dev/null
}
get_packages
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
[[ ! -e $new/agos/home ]] || agos-home check "$new"
# The last one: a switch that was cut off is not finished, see agos-activate.
if [[ $new == "$now" && $new == "$(realpath /nix/var/nix/profiles/system)" && $(cat /run/agos-live 2>/dev/null || echo "$now") == "$new" ]]; then
  echo "agos apply: this config is live already"
  exit 0
fi
AGOS_LOCKED=1 agos-activate "$new"
