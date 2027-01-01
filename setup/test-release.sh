#!/usr/bin/env bash
# Can a machine install the newest release today? Gets it as a machine does: without an account, into an empty
# store, and only what our key or the official cache has signed. .github/workflows/nightly.yml runs this,
# because a cache or a download of somebody else can break when nobody here changes anything.
#   AGOS_RELEASES=URL setup/test-release.sh    looks somewhere else, such as file:///tmp/web
set -euo pipefail
cd "$(dirname "$0")/.."
releases=${AGOS_RELEASES:-https://github.com/datamonsterr/agOS/releases}
dir=$(mktemp -d)
clean() { chmod -R u+w "$dir"; rm -rf "$dir"; }
trap clean EXIT
version=$(curl -fsSL --retry 3 --max-time 30 "$releases/latest/download/version.txt")
mkdir "$dir/release"
get() { curl -fsSL --retry 3 "$releases/download/v$version/$1" | zstd -dq | tar -C "$dir/release" --no-same-owner -x; }
get agos.tar.zst
bases=() large=
for file in "$dir"/release/*; do
  [[ $file != *.narinfo && $file != */nix-cache-info && -f $file ]] || continue
  read -r base firmware <"$file"
  large+=$firmware
  [[ $base =~ ^/nix/store/[0-9a-z]{32}-nixos-system-[0-9a-z-]+-(.*)$ && ${BASH_REMATCH[1]} == "$version" ]] ||
    { echo "Release $version has another system for ${file##*/}: $base"; exit 1; }
  bases+=("$base")
done
((${#bases[@]} > 0)) || { echo "Release $version has no base system"; exit 1; }
# Machines from the installer have firmware of ours, in a file of its own.
[[ -z $large ]] || get firmware.tar.zst
# Nothing may be compiled, so there are no jobs.
nix build --no-link --max-jobs 0 --store "$dir/store" --option substituters "file://$dir/release https://cache.nixos.org" \
  --option trusted-public-keys "$(<nix/release.pub) cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=" "${bases[@]}"
echo "ok: release $version installs, with ${#bases[@]} base systems and $(find "$dir/store/nix/store" -maxdepth 1 -name '*-*' | wc -l) store paths"
