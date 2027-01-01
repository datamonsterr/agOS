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
pair() { # NAME BASE4 BASE6
  mkdir -p "$work/$1/agos"
  ln -s "$work/$2.ports" "$work/$1/agos/ports4"
  ln -s "$work/$3.ports" "$work/$1/agos/ports6"
}
pair both open open
pair same open open
pair v4 open closed
pair v6 closed open
pair with-files open open
echo 'sysctl hash' >"$work/with-files/agos/live"
mkdir -p "$work/legacy/agos"
echo old >"$work/legacy/agos/ports"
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
switch "" both same
switch "" both with-files
switch load both v4
switch load both v6
switch load both same v4
switch load both open
switch load open both
switch load legacy both
switch load both legacy
exit "$failed"
