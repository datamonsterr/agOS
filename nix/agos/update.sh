# Installs the newest release of agOS, if this machine does not have it. A timer runs this. A release has a
# finished base system, so this machine builds nothing and evaluates no Nix. The config stays the same.
[[ $EUID == 0 ]] || exec sudo -n "$0" "$@"
releases=${AGOS_RELEASES:-https://github.com/datamonsterr/agOS/releases}
current=$(</etc/agos/version)
# A file, and not the API of GitHub: that answers 60 times an hour, for all machines of one home together.
latest=$(curl -fsSL --retry 3 --max-time 30 "$releases/latest/download/version.txt")
[[ $latest =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "agos-update: strange release name" >&2; exit 1; }
if [[ $latest == "$current" ]]; then
  echo "agos-update: $current is the newest"
  exit 0
fi
# A release that failed here is not tried again. The next one is.
failed=/var/lib/agos/failed-release
if [[ -e $failed && $(<"$failed") == "$latest" ]]; then
  echo "agos-update: $latest failed on this machine before, waiting for the next release" >&2
  exit 0
fi
config=/run/current-system/agos/config
[[ -e $config ]] || { echo "agos-update: this machine has no config yet, run agos apply first" >&2; exit 1; }
echo "agos-update: $current -> $latest"

dir=$(mktemp -d -p /var/tmp agos-update.XXXXXX)
trap 'rm -rf "$dir"' EXIT
mkdir "$dir/release"
get() { curl -fsSL --retry 3 "$releases/download/v$latest/$1" | zstd -dq | tar -C "$dir/release" --no-same-owner -x; }
get agos.tar.zst
name=$(</proc/sys/kernel/hostname)
# A machine from the installer has a base that all of them share, for its way to start.
installed=/run/current-system/agos/installed
[[ ! -e $installed ]] || name=base-$(<"$installed")
[[ -e $dir/release/$name ]] || { echo "agos-update: the release has no base system \"$name\"" >&2; exit 1; }
read -r base firmware <"$dir/release/$name"
# The signature is on the store path. So this is the version that it says, and not an old one again.
[[ $base =~ ^/nix/store/[0-9a-z]{32}-nixos-system-[0-9a-z-]+-(.*)$ && ${BASH_REMATCH[1]} == "$latest" ]] ||
  { echo "agos-update: the release has another system in it: $base" >&2; exit 1; }
# Large, and the same in most releases. A machine in config/ has no firmware of ours.
if [[ $firmware == /nix/store/* ]] && ! nix-store --check-validity "$firmware" 2>/dev/null; then
  echo "agos-update: $latest has new firmware"
  get firmware.tar.zst
fi
# Nix takes only what has our signature or that of the official cache.
unset NIX_CONFIG NIX_USER_CONF_FILES NIX_CONF_DIR
official=cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=
nix-store --add-root "$dir/root" --realise "$base" \
  --option substituters "file://$dir/release https://cache.nixos.org/" \
  --option trusted-public-keys "$(</etc/agos/release.pub) $official" >/dev/null
# With the programs of the new release, because they know its settings.
XDG_CACHE_HOME=$dir/cache "$base/sw/bin/agos-apply" --base "$base" "$config" || {
  # A home file in the way or a failed package download can clear up before the next run.
  [[ $? != 3 ]] || exit 3
  mkdir -p "${failed%/*}"
  echo "$latest" >"$failed"
  exit 1
}
