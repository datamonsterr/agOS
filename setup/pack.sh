#!/usr/bin/env bash
# Packs finished base systems into one signed file for a release. A machine gets from it what the official
# cache does not have. Our firmware goes to firmware.tar.zst next to it: it is large, few releases change it,
# and a machine downloads that file only when it does not have this firmware.
#   setup/pack.sh KEY_FILE OUT.tar.zst MACHINE=SYSTEM...
set -euo pipefail
key=$1 out=$2
shift 2
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
large=()
for base in "$@"; do
  firmware=$(nix-store --query --requisites "${base#*=}" | grep -e '-linux-firmware-for-pcs$' || true)
  echo "${base#*=}${firmware:+ $firmware}" >"$dir/${base%%=*}"
  [[ -z $firmware || " ${large[*]} " == *" $firmware "* ]] || large+=("$firmware")
done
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
if ((${#large[@]} > 0)); then
  files=()
  for path in "${large[@]}"; do
    name=${path#/nix/store/}
    name=${name%%-*}
    files+=("$name.narinfo" "$(sed -n 's/^URL: //p' "$dir/$name.narinfo")")
  done
  # The files in it are compressed already.
  tar -C "$dir" -c "${files[@]}" | zstd -q -1 -T0 -f -o "$(dirname "$out")/firmware.tar.zst"
  (cd "$dir" && rm "${files[@]}")
fi
# All in one stream, so that what is the same in two bases counts once.
tar -C "$dir" -c . | ZSTD_CLEVEL=${ZSTD_CLEVEL:-19} zstd -q -T0 --long=27 -f -o "$out"
