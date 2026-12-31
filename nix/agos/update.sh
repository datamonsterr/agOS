# Installs the newest release of agOS, if this machine does not have it. A timer runs this.
repo=datamonsterr/agOS
config=
if [[ -f /run/current-system/agos/installed ]]; then
  case $(</run/current-system/agos/installed) in
    bios) target=base-bios ;;
    uefi) target=base-uefi ;;
    *) echo "agos-update: unknown boot method" >&2; exit 1 ;;
  esac
  config=/home/agent/agos/config
  echo "agos-update: $target with $config"
else
  target=nixosConfigurations.$(</proc/sys/kernel/hostname).config.system.build.toplevel
fi
current=v$(cat /etc/agos/version)
latest=$(curl -fsSL --retry 3 --max-time 30 "${AGOS_API:-https://api.github.com}/repos/$repo/releases/latest" | jq -er .tag_name)
[[ $latest =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "agos-update: strange release name" >&2; exit 1; }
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
echo "agos-update: $current -> $latest"
system=$(nix build --no-link --print-out-paths "github:$repo/$latest#$target")
if [[ -z $config ]]; then
  config=$(nix flake prefetch --json "github:$repo/$latest" | jq -er .storePath)/config
fi
agos-apply --base "$system" "$config" || {
  mkdir -p "${failed%/*}"
  echo "$latest" >"$failed"
  exit 1
}
