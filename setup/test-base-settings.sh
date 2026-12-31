#!/usr/bin/env bash
# flake.nix and dev/vm read one list. Check the fields compiled into compose against it.
set -euo pipefail
root=${AGOS_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}
failed=0
bad() { echo "FAIL $1" >&2; failed=1; }

flake_block=$(awk '
  /notInBase[[:space:]]*=/ { f=1; d=0 }
  f {
    print
    t=$0
    gsub(/[^{[(]/, "", t); d += length(t)
    t=$0
    gsub(/[^}\])]/, "", t); d -= length(t)
    if (d <= 0 && /;[[:space:]]*$/) exit
  }
' "$root/flake.nix")
dev_block=$(awk '/^base_key\(\)/{f=1} f{print; if(/^}[[:space:]]*$/) exit}' "$root/dev/vm")
mapfile -t compose_files < <(find "$root/compose" -maxdepth 1 -name '*.blood' ! -name '*_tests.blood' | sort)
compose_block=$(awk '/fn base_settings\(/{f=1} f{print; if(/^[[:space:]]*}[[:space:]]*$/) { f=0; next }}' "${compose_files[@]}")

[[ -n $flake_block ]] || bad "flake.nix has no notInBase"
[[ -n $dev_block ]] || bad "dev/vm has no base_key"
[[ -n $compose_block ]] || bad "compose has no base_settings"

# The flake and VM read the list directly.
fields=$(jq -r '.[0] | keys | join("|")' "$root/generated/fleet.json")
if grep -qE "\"($fields)\"" <<<"$flake_block"; then
  bad "flake.nix hardcodes its own list of settings in notInBase"
fi
if grep -qE "del\\([^)]*\\.($fields)\\b" <<<"$dev_block"; then
  bad "dev/vm hardcodes its own list of settings in base_key"
fi

# Extract candidate shared data file paths from each consumer.
normalize() {
  sed -E 's|^\./||' |
    grep -vE '^(generated/fleet\.json|flake\.(nix|lock)|blood-toolchain\.json|version\.txt|nix/index\.json|std\.json|machine\.json|config\.json)$' |
    sort -u
}
extract_paths() {
  grep -oE '(\./)?[A-Za-z0-9_./-]+\.(json|txt)' | normalize || true
}

flake_refs=$(extract_paths <<<"$flake_block")
dev_refs=$(grep -v '^[[:space:]]*find ' <<<"$dev_block" | extract_paths || true)
compose_refs=$(extract_paths <"$root/compose/system_tests.blood")

[[ -n $flake_refs ]] || bad "flake.nix notInBase does not read a shared list file"
[[ -n $dev_refs ]] || bad "dev/vm base_key does not read a shared list file"
[[ -n $compose_refs ]] || bad "compose does not test base_settings against the shared list"

# Match exact repo-relative paths.
shared=""
if [[ -n $flake_refs && -n $dev_refs && -n $compose_refs ]]; then
  while read -r path; do
    [[ -n $path ]] || continue
    [[ -f "$root/$path" ]] || continue
    grep -Fxq "$path" <<<"$dev_refs" || continue
    if grep -Fxq "$path" <<<"$compose_refs"; then
      shared=$path
      break
    fi
  done <<<"$flake_refs"
  [[ -n $shared ]] || bad "flake.nix ($flake_refs), dev/vm ($dev_refs) and compose ($compose_refs) do not read one existing file"
  if [[ -n $shared ]]; then
    base=$(grep -oE '\("[a-z_]+"' <<<"$compose_block" | cut -d'"' -f2 | sort)
    expected=$(jq -r --slurpfile live "$root/$shared" '.[0] | keys - $live[0] | .[]' "$root/generated/fleet.json")
    [[ $base == "$expected" ]] || bad "compose base_settings disagrees with $shared"
  fi
fi

exit "$failed"
