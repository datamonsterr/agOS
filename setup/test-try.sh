#!/usr/bin/env bash
# dev/try keeps a faster commit, and takes back one that is slower, broken, or only lucky. The checks and
# the VM are replaced by files that say what they answer.
set -euo pipefail
cd "$(dirname "$0")/.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
mkdir -p "$dir/dev" "$dir/docs/goals"
cp dev/try "$dir/dev/"
cp docs/goals/goals.json "$dir/docs/goals/"
cd "$dir"
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@localhost GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@localhost
printf '#!/bin/sh\ncat check; grep -q ok check\n' >dev/check
printf '#!/bin/sh\ncat vm; grep -q ok vm\n' >dev/vm
printf '#!/bin/sh\n[ "$1" = prepare ] || cat "compare$PAIRS"\n' >dev/compare
# "dev/eval compare GOALS": one goal is the one that we want, and many are all others.
printf '#!/bin/sh\n[ "$KEEP_MET" = 1 ] || exit 1; if [ $# = 2 ]; then answer=eval$TURNS; echo "asked for $METRIC"; else answer=others; fi\ncat $answer; ! grep -q FAIL $answer\n' >dev/eval
chmod +x dev/*
echo .agos >.gitignore
echo "ok" | tee check vm >/dev/null
touch compare8 compare24 eval8 eval24 others
git init -q -b main .
git add -A
git commit -q -m start

mkdir -p .agos
failed=0 arguments=() kept=()
try() { # NAME WANTED CHECK COMPARE8 COMPARE24 VM
  local before after
  before=$(git rev-parse HEAD)
  echo "$3" >check; echo "$4" >compare8; echo "$5" >compare24; echo "$6" >vm
  date +%N >change
  git add -A
  git commit -q -m "$1"
  dev/try "${arguments[@]}" >.agos/said 2>&1 || true
  after=$(git rev-parse HEAD)
  if [[ $2 == keep && $after != "$before" || $2 == drop && $after == "$before" ]] && tail -n 1 .agos/tries.tsv | grep -q "	$2	.*	$1$"; then
    echo "ok: $1"
    # The proof of a kept commit stays, and has every step. A dropped one leaves none.
    if [[ $2 == keep ]]; then kept+=(".agos/proof-$(git rev-parse --short HEAD).log"); fi
    if [[ $(printf '%s\n' .agos/proof-*) != "$(printf '%s\n' "${kept[@]}" | sort)" ]]; then echo "wrong: $1. The proofs are: $(echo .agos/proof-*)"; failed=1; fi
  else
    echo "wrong: $1. Wanted $2, and the log says: $(tail -n 1 .agos/tries.tsv)"
    failed=1
  fi
}
all="(p95 of all: 4000 ms, now 3500 ms, better)"
yes="change: -12.3 %, faster in 8 of 8 $all" maybe="change: -4 %, faster in 6 of 8 $all" no="change: 3 %, faster in 3 of 8 $all"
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
  printf '#!/bin/sh\n%s\ncat check\nexit 1\n' "$2" >.agos/busy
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

# For a goal, dev/compare has no say.
arguments=(--goal G5)
try_goal() { # NAME WANTED EVAL8 EVAL24 OTHERS VM
  echo "$3" >eval8; echo "$4" >eval24; echo "$5" >others
  try "$1" "$2" ok "$no" "$no" "$6"
}
ten="ok   G5 ten change: 0 %, faster in 1 of 3 (p95 of all: 4000 ms, now 4000 ms, not better)"
one() { printf 'ok   G5 one %s\n%s\n' "$1" "${2:-$ten}"; }
fine="ok   G6 rm change: 1 %, faster in 2 of 5"
try_goal "G5 faster" keep "$(one "$yes")" none "$fine" ok
try_goal "G5 slower" drop "FAIL G5 one $no" none "$fine" ok
try_goal "G5 not faster" drop "$(one "$no")" none "$fine" ok
try_goal "G5 faster, but its other metric is worse" drop "$(one "$yes" "FAIL ${ten#ok   }")" none "$fine" ok
try_goal "only the second metric is faster" drop "$(one "$no" "ok   G5 ten $yes")" none "$fine" ok
try_goal "G5 faster, but G6 is worse" drop "$(one "$yes")" none "FAIL G6 rm change: 40 %, faster in 0 of 5" ok
try_goal "G5 faster, but the VM fails" drop "$(one "$yes")" none "$fine" "FAIL S8.1"
try_goal "a small gain of G5 that is real" keep "$(one "$maybe")" "$(one "change: -4 %, faster in 23 of 24 $all")" "$fine" ok
try_goal "a small gain of G5 that was luck" drop "$(one "$maybe")" "$(one "change: -1 %, faster in 13 of 24")" "$fine" ok
try_goal "G5 faster, but what was worse in G6 is not measured again" drop "$(one "$yes")" none "--   G6 worktree change: 40 %, faster in 0 of 3"$'\n'"$fine"$'\n'"FAIL G6 worktree: it was worse, and nobody measured it again" ok
try_goal "G5 faster, but G6 misses a target that it met" drop "$(one "$yes")" none "FAIL G6 rm change: 2 %, faster in 2 of 5" ok

worse=${yes/better/not better}
try_goal "G5 faster in each turn, but not over all samples" drop "$(one "$worse")" none "$fine" ok
try_goal "a small gain of G5, but not over all samples" drop "$(one "$maybe")" "$(one "change: -4 %, faster in 23 of 24 ${all/better/not better}")" "$fine" ok
# Two looks, because another metric was worse in the first. Only the second one says how G5 one is.
try_goal "G5 faster only in the first of two looks" drop "$(one "$yes" "--   ${ten#ok   }")"$'\n'"--   G5 one ${no/-/}"$'\n'"$ten" none "$fine" ok
try_goal "G5 faster in the second of two looks" keep "$(one "$no" "--   ${ten#ok   }")"$'\n'"$(one "$yes")" none "$fine" ok

# Nobody reads the log of a commit that stays. So what was too noisy to refuse is said at the end.
noisy="--   G4 edit the slow end is 23 % worse, too noisy to refuse"
try_goal "G5 faster, and maybe a slower end of G4" keep "$(one "$yes")" none "$fine"$'\n'"$noisy" ok
grep -qxF -e "$noisy" .agos/said || { echo "wrong: dev/try keeps a slower end of G4 without a word"; failed=1; }

# A metric that is named must have the gain itself.
arguments=(--goal G5.ten)
try_goal "G5.ten faster" keep "$(one "$no" "ok   G5 ten $yes")" none "$fine" ok
for step in "asked for ten" "== dev/vm test" "G6 rm"; do
  grep -q "$step" "${kept[-1]}" || { echo "wrong: the proof has no '$step'"; failed=1; }
done
try_goal "only G5.one is faster" drop "$(one "$yes")" none "$fine" ok
if dev/try --goal G5.none >/dev/null 2>&1; then echo "wrong: there is no G5.none"; failed=1; fi
if dev/try --goal G99 >/dev/null 2>&1; then echo "wrong: there is no G99"; failed=1; fi
exit "$failed"
