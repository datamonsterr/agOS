#!/usr/bin/env bash
# Prove that every choice makes a config and that the base can find all its packages.
set -euo pipefail
cd "$(dirname "$0")/.."
export LC_ALL=C
index=$(nix build --quiet --no-link --print-out-paths "path:$PWD#dev-index")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cut -f1 "$index" >"$work/names"
jq -r '.[].items[].packages[]' installer/bundle.json | sort -u >"$work/wanted"
comm -23 "$work/wanted" "$work/names" >"$work/missing"
if [[ -s $work/missing ]]; then sed 's/^/Unknown package /' "$work/missing"; exit 1; fi
jq -r '.[].items[].service // empty' installer/bundle.json | while read -r name; do
  grep -Eq "^pub fn $name\([^)]*\) -> Service \{" schema/ready.blood || { echo "Unknown service $name"; exit 1; }
done
