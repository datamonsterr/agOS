#!/usr/bin/env bash
# Moves one pinned version to the newest, for the weekly pull requests. Prints the new version.
#   setup/update.sh nixpkgs
#   setup/update.sh blood
set -euo pipefail
cd "$(dirname "$0")/.."
case ${1:-} in
  nixpkgs)
    fetched() { nix flake prefetch --json "github:NixOS/nixpkgs/$1" | jq -er .storePath; }
    nix flake update nixpkgs >&2
    rev=$(jq -er .nodes.nixpkgs.locked.rev flake.lock)
    old=$(fetched "$(<core/UPSTREAM)")
    new=$(fetched "$rev")
    setup/merge-core.sh "$old" "$new" >&2
    # Last: after a conflict, core/ still belongs to the old version.
    echo "$rev" >core/UPSTREAM
    jq -r '.nodes.nixpkgs.locked | "\(.rev[:12]) (\(.lastModified | todate[:10]))"' flake.lock
    ;;
  blood)
    release=$(gh api repos/anomalyco/blood/releases/latest)
    version=$(jq -r '.tag_name | ltrimstr("v")' <<<"$release")
    name=blood-$version-linux-x86_64.tar.gz
    sha256=$(jq -er --arg n "$name" '.assets[] | select(.name == $n).digest | ltrimstr("sha256:")' <<<"$release")
    jq -n --arg version "$version" --arg sha256 "$sha256" '{$version, $sha256}' >blood-toolchain.json
    sed -i -E "s/^( *toolchain: )\"[^\"]*\"/\1\"$version\"/" config/package.blood
    # The skill for agents comes from the same archive, so it fits the compiler.
    dir=$(mktemp -d)
    trap 'rm -rf "$dir"' EXIT
    setup/blood.sh "$dir" >&2
    rm -rf .agents/skills/blood
    cp -r "$dir/share/skill" .agents/skills/blood
    cp "$dir/LICENSE" .agents/skills/blood/LICENSE
    echo "$version"
    ;;
  *) sed -n '2,4p' "$0"; exit 2 ;;
esac
