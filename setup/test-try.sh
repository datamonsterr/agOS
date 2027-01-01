#!/usr/bin/env bash
# dev/try keeps a faster commit, and takes back one that is slower, broken, or only lucky. The checks and
# the VM are replaced by files that say what they answer.
set -euo pipefail
cd "$(dirname "$0")/.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
mkdir "$dir/dev"
cp dev/try "$dir/dev/"
cd "$dir"
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@localhost GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@localhost
printf '#!/bin/sh\ncat check; grep -q ok check\n' >dev/check
printf '#!/bin/sh\ncat vm; grep -q ok vm\n' >dev/vm
printf '#!/bin/sh\n[ "$1" = prepare ] || cat "compare$PAIRS"\n' >dev/compare
chmod +x dev/*
echo .agos >.gitignore
echo "ok" | tee check vm >/dev/null
touch compare8 compare24
git init -q -b main .
git add -A
git commit -q -m start

failed=0
try() { # NAME WANTED CHECK COMPARE8 COMPARE24 VM
  local before after
  before=$(git rev-parse HEAD)
  echo "$3" >check; echo "$4" >compare8; echo "$5" >compare24; echo "$6" >vm
  date +%N >change
  git add -A
  git commit -q -m "$1"
  dev/try >/dev/null 2>&1 || true
  after=$(git rev-parse HEAD)
  if [[ $2 == keep && $after != "$before" || $2 == drop && $after == "$before" ]] && tail -n 1 .agos/tries.tsv | grep -q "	$2	.*	$1$"; then
    echo "ok: $1"
  else
    echo "wrong: $1. Wanted $2, and the log says: $(tail -n 1 .agos/tries.tsv)"
    failed=1
  fi
}
yes="change: -12.3 %, faster in 8 of 8" maybe="change: -4 %, faster in 6 of 8" no="change: 3 %, faster in 3 of 8"
try "faster" keep ok "$yes" none ok
try "slower" drop ok "$no" none ok
try "faster, but a check fails" drop "FAIL lint" "$yes" none ok
try "faster, but the VM fails" drop ok "$yes" none "FAIL S1.1"
try "faster, but the other computer does not answer" drop "No route to host" "$yes" none ok
try "faster, but the VM does not build" drop ok "$yes" none "error: build failed"
try "a small gain that is real" keep ok "$maybe" "change: -4 %, faster in 23 of 24" ok
try "a small gain that was luck" drop ok "$maybe" "change: -1 %, faster in 13 of 24" ok
# Somebody works in the same folder during the test. Nothing of that may be lost.
busy() { # NAME WHAT_THEY_DO CONDITION
  echo "FAIL lint" >check
  date +%N >change
  git add -A
  git commit -q -m "$1"
  printf '#!/bin/bash\n%s\ncat check\nexit 1\n' "$2" >.agos/busy
  cp dev/check .agos/check
  git update-index --assume-unchanged dev/check
  cat .agos/busy >dev/check
  dev/try >.agos/out 2>&1 || true
  cat .agos/check >dev/check
  git update-index --no-assume-unchanged dev/check
  if grep -q "Not taken back" .agos/out && bash -c "$3"; then echo "ok: $1"; else echo "wrong: $1"; cat .agos/out; failed=1; fi
  git reset -q --hard HEAD
}
busy "an edit during the test stays" "echo mine >>change" "grep -q mine change"
busy "a commit during the test stays" "echo mine >theirs; git add theirs; git commit -q -m theirs" "git log -1 --format=%s | grep -qx theirs"
exit "$failed"
