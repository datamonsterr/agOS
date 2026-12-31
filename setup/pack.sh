#!/usr/bin/env bash
# Packs finished base systems into one signed file for a release. A machine gets from it what the official
# cache does not have.
#   setup/pack.sh KEY_FILE OUT.tar.zst MACHINE=SYSTEM...
set -euo pipefail
key=$1 out=$2
shift 2
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
for base in "$@"; do echo "${base#*=}" >"$dir/${base%%=*}"; done
# A Nix cache in a folder. Nix wants everything in it that something refers to. For what is official, a
# description is enough until the end: with the files, this takes 20 s more.
official=()
while IFS=$'\t' read -r path hash size references; do
  name=${path#/nix/store/}
  official+=("$dir/${name%%-*}.narinfo")
  printf 'StorePath: %s\nURL: none\nCompression: none\nNarHash: %s\nNarSize: %s\nReferences: %s\n' \
    "$path" "$hash" "$size" "$references" >"${official[-1]}"
done < <(nix path-info --recursive --json --json-format 1 "${@#*=}" | jq -r 'to_entries[] |
  select(any(.value.signatures[]; startswith("cache.nixos.org-1:"))) |
  [.key, .value.narHash, .value.narSize, (.value.references | map(ltrimstr("/nix/store/")) | join(" "))] | @tsv')
nix copy --quiet --to "file://$dir?compression=none&secret-key=$key" "${@#*=}"
((${#official[@]} == 0)) || rm "${official[@]}"
echo "$(find "$dir" -name '*.narinfo' | wc -l) store paths are ours, $(du -sm "$dir" | cut -f1) MB" >&2
# All in one stream, so that what is the same in two bases counts once.
tar -C "$dir" -c . | ZSTD_CLEVEL=${ZSTD_CLEVEL:-19} zstd -q -T0 --long=27 -f -o "$out"
