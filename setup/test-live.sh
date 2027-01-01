#!/usr/bin/env bash
# Which switches have to load the ports: each one that changes them, and no other. Systems are small folders here.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failed=0
base() { mkdir -p "$work/$1/agos"; echo "$1" >"$work/$1.ports"; ln -s "$work/$1.ports" "$work/$1/agos/ports"; }
on_base() { mkdir -p "$work/$1/agos"; ln -s "$work/$2/agos/ports" "$work/$1/agos/ports"; }
own() { mkdir -p "$work/$1/agos"; echo "$2" >"$work/$1/agos/ports"; echo "ports $2" >"$work/$1/agos/live"; }
base closed
base open
on_base closed-tools closed
own web 80
own web-tools 80
# shellcheck source=/dev/null
. nix/agos/live.sh
switch() { # WANTED NEW OLD...
  local wanted=$1 out
  shift
  # Without a PATH, each process that it starts is an error.
  # shellcheck disable=SC2154 # live_diff fills it
  out=$(PATH='' live_diff "${@/#/$work/}" 2>&1 && echo "${changes[ports]+load}") || out+=" and it failed"
  if [[ $out == "$wanted" ]]; then echo "ok   $*"; else echo "FAIL $*: \"$out\", and not \"$wanted\""; failed=1; fi
}
switch load open closed
switch load closed-tools open
switch load open open closed
switch "" closed-tools closed
switch "" web-tools web
switch load web closed
switch load closed web
exit "$failed"
