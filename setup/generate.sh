#!/usr/bin/env bash
# Writes generated/fleet.json from the Blood config. With --check, only says if it is out of date.
set -euo pipefail
cd "$(dirname "$0")/.."
new=$(mktemp)
trap 'rm -f "$new"' EXIT
bash nix/agos/evaluate.sh config | jq . >"$new"
if [ "${1:-}" = --check ]; then
  diff -u generated/fleet.json "$new" || { echo "generated/fleet.json is out of date: run setup/generate.sh" >&2; exit 1; }
else
  cat "$new" >generated/fleet.json
fi
