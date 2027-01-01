#!/usr/bin/env bash
# dev/goals decides when an agent is done, so it must not say yes too early. Works on a small repository
# with its own criteria, milestones and results.
set -euo pipefail
# One character for each mark, also where the language is not set.
export LC_ALL=C.UTF-8
# In CI, dev/goals does not ask who works on what.
unset CI
goals=$(cd "$(dirname "$0")/.." && pwd)/dev/goals
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cd "$dir"
mkdir -p dev docs nix/agos .github/workflows .agos
cp "$goals" dev/
# What reports an ID.
echo 'start S1.1 a; start S1.2 b; expect S2.1 c' >dev/check
echo 'echo "ok   S9.1 time"' >.github/workflows/ci.yml
mkdir boxes && echo a | tee boxes/a.md boxes/b docs/a.md README.md >/dev/null
git init -q -b main . && git init -q --bare server && git remote add origin server
failed=0
now() { # NAME WANTED_EXIT WANTED_TEXT MARKS RESULTS ARGUMENTS...
  local name=$1 exit=$2 text=$3 marks=$4 results=$5 got=0 id i=0
  shift 5
  {
    echo '| **M0 a** | date | S1, S9.1 |'
    echo '| **M1 b** | date | S1.1, S2.1 to S2.2 |'
  } >docs/milestones.md
  {
    for id in S1.1 S1.2 S2.1 S2.2 S9.1; do echo "| $id | text of $id | ${marks:i++:1} |"; done
  } >SPEC.md
  rm -f .agos/*
  [[ -z $results ]] || printf '%b\n' "code $(dev/goals code)" "$results" end >.agos/check
  eval "${change:-}"
  dev/goals "$@" >.agos/out 2>&1 || got=$?
  if [[ $got == "$exit" ]] && grep -qF -- "$text" .agos/out; then echo "ok: $name"; else
    echo "wrong: $name. Wanted exit $exit and \"$text\", and it is exit $got:"; cat .agos/out; failed=1
  fi
}
all='ok   S1.1  a\nok   S1.2  b\nok   S9.1  time'
now "all is there" 0 "M0: 3 of 3" ✅✅⬜⬜✅ "$all" M0
now "a skipped test is not a passing one" 1 "without a result here: S1.2" ✅✅⬜⬜✅ 'ok   S1.1  a\nok   S9.1  time' M0
now "one of two tests failed" 1 "M0: 2 of 3" ✅✅⬜⬜✅ "$all\nFAIL S1.2  b2\nok   S1.2  b3" M0
now "not built" 1 "⬜    S2.2 text of S2.2" ✅✅⬜⬜✅ "$all" M1
now "built, and the mark is old" 1 "S2.1 passes: mark it" ✅✅⬜⬜✅ "$all\nok   S2.1  c"
now "a failure without an ID" 1 "FAIL  - lint" ✅✅⬜⬜✅ "$all\nFAIL -     lint"
now "all marks are true" 0 "M1: 1 of 3" ✅✅⬜⬜✅ "$all"
now "no test for it" 1 "none  S2.2 text" ✅✅⬜⬜✅ "" tests M1
# The mark ✋ is for a test that takes too long for a pull request.
now "by hand, and no result here" 0 "M0: 2 of 3" ✅✋⬜⬜✅ 'ok   S1.1  a\nok   S9.1  time'
now "by hand, and it passed" 0 "M0: 3 of 3" ✅✋⬜⬜✅ "$all"
now "by hand, and the milestone needs it" 1 "✋    S1.2 text of S1.2  [run its test by hand]" ✅✋⬜⬜✅ 'ok   S1.1  a\nok   S9.1  time' M0
now "by hand, and it failed" 1 "FAIL  S1.2 b" ✅✋⬜⬜✅ "FAIL S1.2  b"
now "by hand, but there is no test" 1 "none  S2.2 text" ✅✅⬜✋✅ "" tests
git -c user.name=t -c user.email=t@localhost commit -q --allow-empty -m a && git push -q origin main:s2.2-somebody
now "somebody works on it" 1 "S2.2 text of S2.2  [on branch s2.2-somebody]" ✅✅⬜⬜✅ "$all" M1
old="the code has changed since .agos/check"
change='echo b >boxes/b' now "the result of older code" 1 "$old" ✅✅⬜⬜✅ "$all" M0
change="sed -i '\$d' .agos/check" now "a test that still runs" 1 "has no end" ✅✅⬜⬜✅ "$all" M0
change='rm boxes/b' now "a file is gone" 1 "$old" ✅✅⬜⬜✅ "$all" M0
change='echo c >boxes/a.md' now "a page that goes into the system" 1 "$old" ✅✅⬜⬜✅ "$all" M0
change='echo c >docs/a.md; echo c >README.md' now "only docs changed" 0 "M0: 3 of 3" ✅✅⬜⬜✅ "$all" M0
exit "$failed"
