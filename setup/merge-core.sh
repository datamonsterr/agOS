#!/usr/bin/env bash
# Merges a new version of the NixOS core into our fork. Our changes stay.
#   setup/merge-core.sh OLD NEW     two nixpkgs folders. core/ has the same layout
# Fails when upstream and we changed the same lines, and leaves the usual <<<<<<< marks there.
set -euo pipefail
core=${AGOS_CORE:-$(cd "$(dirname "$0")/.." && pwd)/core}
old=$(realpath "$1") new=$(realpath "$2")
cd "$core"
failed=0

# A changed module may point to a file that is new upstream.
add_new_files() { # FILE
  local ref
  while read -r ref; do
    ref=$(realpath -ms --relative-to=. "$(dirname "$1")/$ref")
    if [[ $ref != ..* && -f $new/$ref && ! -e $old/$ref && ! -e $ref ]]; then
      echo "new upstream: $ref, used by $1" >&2
      mkdir -p "$(dirname "$ref")"
      cp --no-preserve=mode "$new/$ref" "$ref"
      add_new_files "$ref"
    fi
  done < <(grep -oE '\.{1,2}/[A-Za-z0-9_./+-]+' "$1" | sort -u || true)
}

while IFS= read -r file; do
  if [[ ! -e $old/$file ]]; then continue; fi # ours only
  if cmp -s "$old/$file" "$new/$file"; then continue; fi
  if [[ ! -e $new/$file ]]; then
    echo "gone upstream: $file. Find what replaced it" >&2
    failed=1
  elif ! git merge-file -L agOS -L "old nixpkgs" -L "new nixpkgs" "$file" "$old/$file" "$new/$file"; then
    echo "conflict: $file" >&2
    failed=1
  else
    add_new_files "$file"
  fi
done < <(find . -type f ! -path ./nixos/modules/module-list.nix)
exit "$failed"
