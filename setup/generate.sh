#!/bin/sh
# Writes generated/fleet.json from the Blood config. With --check, only says if it is out of date.
set -eu
cd "$(dirname "$0")/.."
new=$(mktemp)
trap 'rm -f "$new"' EXIT
(cd config && blood run) >"$new"
if [ "${1:-}" = --check ]; then
  diff -u generated/fleet.json "$new" || { echo "generated/fleet.json is out of date: run setup/generate.sh" >&2; exit 1; }
else
  cat "$new" >generated/fleet.json
fi
