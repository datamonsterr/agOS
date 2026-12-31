#!/bin/sh
# Installs the Blood version of blood-toolchain.json on Linux x86-64, after checking its hash.
#   setup/blood.sh DIR    then add DIR to PATH
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
dir=${1:?usage: setup/blood.sh DIR}
version=$(jq -r .version "$here/blood-toolchain.json")
sha256=$(jq -r .sha256 "$here/blood-toolchain.json")
archive=$(mktemp)
trap 'rm -f "$archive"' EXIT
curl -fsSL -o "$archive" "https://github.com/anomalyco/blood/releases/download/v$version/blood-$version-linux-x86_64.tar.gz"
echo "$sha256  $archive" | sha256sum -c - >/dev/null
mkdir -p "$dir"
tar xzf "$archive" -C "$dir" --no-same-permissions
chmod -R go-w "$dir"
