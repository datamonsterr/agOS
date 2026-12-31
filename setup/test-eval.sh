#!/usr/bin/env bash
# The evals change only on their own branch and with a review, and a result is recorded only for the code
# that it belongs to.
set -euo pipefail
cd "$(dirname "$0")/.."
repo=$PWD dir=$(mktemp -d) failed=0
trap 'rm -rf "$dir"' EXIT
want() { # yes|no NAME COMMAND...
  local wanted=$1 name=$2 got=no
  shift 2
  if "$@" >"$dir/out" 2>&1; then got=yes; fi
  if [[ $got == "$wanted" ]]; then echo "ok: $name"; else echo "wrong: $name"; cat "$dir/out"; failed=1; fi
}

# Who may change what.
changes() { # BRANCH FILE...
  local branch=$1
  shift
  printf '%s\n' "$@" | dev/rules evals "$branch"
}
want yes "any branch changes agOS and the results" changes goal/G5-lock boxes/box.py docs/goals/results.jsonl docs/goals/G5-box-ready.md
want no "a goal branch changes an eval" changes goal/G5-lock boxes/box.py eval/box.blood
want no "a goal branch changes dev/eval" changes goal/G5-lock dev/eval
want no "a goal branch changes how the eval is built" changes goal/G5-lock nix/eval.nix
want no "a goal branch changes a target" changes goal/G5-lock docs/goals/goals.json
want no "a branch without a name changes an eval" changes "" eval/box.blood
want no "a branch that only sounds like it" changes my-fix-eval/x eval/box.blood
want yes "a fix-eval branch changes the evals" changes fix-eval/G5 eval/box.blood dev/eval nix/eval.nix docs/goals/goals.json docs/goals/results.jsonl
want no "a fix-eval branch changes agOS too" changes fix-eval/G5 eval/box.blood boxes/box.py
want no "a fix-eval branch changes dev/evaluate" changes fix-eval/G5 dev/evaluate

# Results stay for ever.
printf '%s\n' one two >"$dir/new"
want yes "a result is added" dev/rules results "$dir/new" <<<one
want yes "two branches added results, and Git changed their order" dev/rules results "$dir/new" <<<$'two\none'
want no "a result is changed" dev/rules results "$dir/new" <<<$'one\n2'
want no "one of two equal results is gone" dev/rules results "$dir/new" <<<$'one\none'

# The verdict of the review, as "gh pr view --json comments" gives it.
comments() { # [WHO TEXT]...
  local all='[]'
  while (($#)); do
    all=$(jq --arg who "$1" --arg text "$2" '. + [{authorAssociation: $who, body: $text}]' <<<"$all")
    shift 2
  done
  jq '{comments: .}' <<<"$all" | dev/merge reviewed aaaaaaaaaaaa
}
pass="eval-review: pass aaaaaaaaaaaa commit=1234567" fail="eval-review: fail aaaaaaaaaaaa commit=1234567"
# The example of the skill eval-review, with a real fingerprint and commit.
example='eval-review: pass FINGERPRINT commit=SHA
Author: SESSION, MODEL. Reviewer: SESSION, MODEL
| R1 | 2 | the old eval gave 0 ms for a box that did not start: `dev/eval G5` with ... |
...
Three ways to cheat that I tried: ...'
example=${example/FINGERPRINT/aaaaaaaaaaaa}
want yes "the example of the skill" comments OWNER "${example/SHA/0123456789abcdef0123456789abcdef01234567}"
want no "the example without a commit" comments OWNER "$example"
want yes "a review passed it" comments OWNER "$pass"$'\nAuthor: one. Reviewer: two\n| R1 | 2 | ... |'
want yes "text before the verdict, and line ends of Windows" comments MEMBER $'I looked at it.\r\n'"$pass"$'\r\n'
want no "no comments" comments
want no "a review of older evals or targets" comments OWNER "eval-review: pass cccccccccccc commit=1234567"
want no "the old kind of comment" comments OWNER "eval-review: pass tree=aaaaaaaaaaaa goals=bbbbbbbbbbbb"
want no "a stranger passed it" comments NONE "$pass"
want no "somebody asks for it" comments OWNER "Please write: $pass"
want no "a later review refused it" comments OWNER "$pass" OWNER "$fail"
want yes "a later review passed it" comments OWNER "$fail" OWNER "$pass"

# What looks worse is measured again. Each file is what one look says.
cat >"$dir/judge" <<'END'
folder_old=old folder_new=new looks=0
new_start() { echo "restart $1" >>starts; }
take_turns() { looks=$((looks + 1)); [[ $1$2 == G5ten ]] || touch ../wrong; cat "look$looks"; ! grep -q ^FAIL "look$looks"; }
END
sed -n '/^key_of() /p; /^judge_goal() {/,/^}/p' dev/eval >>"$dir/judge"
cat >>"$dir/judge" <<'END'
wrong() { echo "$*"; touch ../wrong; }
judge_goal G5.ten; status=$?
((looks == $1)) || wrong "$looks looks, and not $1"
[[ $1 == 1 || $(sort starts | paste -sd' ') == "restart new restart old" ]] || wrong "not both VMs have a new start"
exit $status
END
looks() { # LOOKS... each is "METRIC:SIGN" with spaces
  local i=0 look one
  rm -rf "$dir/looks"
  mkdir -p "$dir/looks/.agos"
  cd "$dir/looks"
  for look in "$@"; do
    i=$((i + 1))
    for one in $look; do
      case $one in
        broken) echo "FAIL G5 one: the old one has no number" ;;
        left:*) echo "${one#*:} G5 left change: 100 %, faster in 0 of 3 (0 count, now 3)" ;;
        *) echo "${one#*:} G5 ${one%:*} change: 15 %, faster in 0 of 3 (3187 ms, now 3800)" ;;
      esac
    done >"look$i"
  done
  bash ../judge "$#" >out
}
want yes "nothing is worse, and one look is enough" looks "one:ok ten:ok"
want yes "it was worse only once" looks "one:ok ten:FAIL" "one:ok ten:ok"
want yes "each one was worse once" looks "one:ok ten:FAIL" "one:FAIL ten:ok"
want no "it was worse twice" looks "one:ok ten:FAIL" "one:ok ten:FAIL"
want no "one of two was worse twice" looks "one:FAIL ten:FAIL" "one:ok ten:FAIL"
want no "more is left, and that has one look" looks "one:ok left:FAIL"
want no "more is left at the second look" looks "one:FAIL left:ok" "one:ok left:FAIL"
want no "no number" looks "broken"
want no "no number at the second look" looks "one:FAIL" "broken"
want no "the looks were too many, or without new starts of both VMs" test -e "$dir/wrong"

# A version that does not start, or somebody who ends us, leaves no VM of the other one behind.
mkdir -p "$dir/two/dev" "$dir/two/.agos/base/dev" "$dir/two/bin"
cd "$dir/two"
cp "$repo/dev/eval" dev/
cp -r "$repo/eval" "$repo/nix" .
mkdir docs
cp -r "$repo/docs/goals" docs/
cat >dev/vm <<'END'
#!/usr/bin/env bash
# What a start does: a long process, in a session of its own.
cd "$(dirname "$0")/.."
echo "${1:-start}" >>said
case ${1:-} in
  down) [[ ! -e pid ]] || kill "$(<pid)" 2>/dev/null; rm -f pid ;;
  '') [[ ! -e broken ]] || exit 1
    setsid sleep 987.6 & echo $! >pid; sleep 5 ;;
esac
END
cp dev/vm .agos/base/dev/
printf '#!/bin/sh\nsleep 1; mkdir -p "$PWD/built/bin"; echo x >"$PWD/built/bin/eval"; [ ! -e "$PWD/unbuildable" ] && echo "$PWD/built"\n' >bin/nix
chmod +x dev/vm .agos/base/dev/vm bin/nix
# Whoever runs this test can have the real lock.
export AGOS_SHARED_LOCK=$dir/none AGOS_TIMING_LOCK=$dir/timing
two() { # BROKEN, or "" to end it when both start
  local ours pid i
  rm -f broken unbuildable .agos/base/broken said .agos/base/said
  [[ -z $1 ]] || touch "$1"
  PATH=$PWD/bin:$PATH dev/eval compare G5 >log 2>&1 &
  pid=$!
  if [[ -z $1 ]]; then
    for ((i = 0; i < 300; i++)); do ! { grep -qs start said && grep -qs start .agos/base/said; } || break; sleep 0.1; done
    sleep 0.5
    kill "$pid"
  fi
  wait "$pid" && return 1
  sleep 0.3
  ours=$(for pid in $(pgrep -f '^sleep 987.6$'); do [[ $(readlink "/proc/$pid/cwd") != "$dir/two"* ]] || echo "$pid"; done)
  [[ -z $ours && $(tail -n 1 said) == down && $(tail -n 1 .agos/base/said) == down ]] || { cat log said .agos/base/said; echo "still there: $ours"; return 1; }
}
want yes "the old version does not start" two .agos/base/broken
want yes "the new version does not start" two broken
want yes "the evals do not build" two unbuildable
want yes "somebody ends it during the start" two ""
cd "$repo"

# Somebody else works here all the time.
{ echo 'wait_limit=$1 timing_lock=$2; sleep() { SECONDS=$((SECONDS + $1)); }; is_quiet() { busy=22; return 1; }'; sed -n '/^quiet() {/,/^}/p; /^busiest() /p' dev/eval; echo quiet; } >"$dir/quiet"
want no "a busy computer has no number" env -u GITHUB_ACTIONS bash "$dir/quiet" 60 "$dir/timing"
want yes "a busy computer of GitHub is still ours" env GITHUB_ACTIONS=true bash "$dir/quiet" 60 "$dir/timing"
sed -n '/^only_late() {/,/^}/p' dev/eval >"$dir/late"
late() { bash -c 'source "$1"; only_late "$2"' late "$dir/late" <(printf '%s\n' "$@"); }
slow="FAIL S1.1  boot and check a new VM (56495 ms, limit 45 s)"
want yes "the VM runs, and only its download was slow" late "ok   S4.1  ssh" "$slow"
want no "a check in the VM fails" late "FAIL S4.1  ssh" "$slow"
want no "the VM did not start" late "FAIL S1.1  the VM did not start. The end of its console:"
want no "the VM fails without a reason" late "error: build"
sed -n '/^measure() {/,/^}/p' dev/eval >"$dir/measure"
edits() { bash -c 'source "$1"; answer=$2; edit() { eval "$answer"; }; measure . G4 edit 3' edits "$dir/measure" "$1"; }
want yes "three edits" edits "echo 1800"
want no "an edit fails, and that is no number" edits "return 1"

# G4 takes its own time and looks for itself. This VM says "ready" in many ways.
mkdir -p "$dir/edit/.agos"
sed -n '/^edit() {/,/^}/p; /^edit_is_live() {/,/^}/p; /^checks() /p' dev/eval >"$dir/edit/code"
cat >>"$dir/edit/code" <<'END'
passed=$'ok   S4.1  ssh (180 ms)\nok   S4.2  tools (300 ms)'
vm() { # FOLDER WORDS...
  shift
  [[ $1 == ssh ]] || { touch asked-dev-vm; echo 1; return; }
  if [[ $2 == agos-check ]]; then echo "$passed"; [[ $kind != unhealthy ]]; return; fi
  word=$(tar -xO config/eval_edit.blood | sed -n 's/.*echo \([0-9a-f]*\).*/\1/p')
  case $kind in
    good | unhealthy) echo "$word"; echo "$passed" ;;
    nothing) echo "$passed" ;;
    old) echo 0123456789abcdef; echo "$passed" ;;
    unchecked) echo "$word" ;;
    half) echo "$word"; head -n 1 <<<"$passed" ;;
    failed) echo "$word"; sed 's/^ok   S4.2/FAIL S4.2/' <<<"$passed" ;;
    broken) return 1 ;;
  esac
}
kind=$1
ms=$(edit "$2") && [[ $ms =~ ^[0-9]+$ && ! -e asked-dev-vm ]]
END
edit() { (cd "$dir/edit" && bash code "$1" "$repo"); }
want yes "an edit that is live and checked" edit good
want no "an edit that does nothing" edit nothing
want no "the program of an older edit" edit old
want no "an edit without agos-check" edit unchecked
want no "an edit with some of the checks" edit half
want no "an edit with a check that failed" edit failed
want no "an edit that fails" edit broken
want no "a machine that is broken after the edit" edit unhealthy

# Who says that the VM started again, and when?
sed -n '/^before_kernel() {/,/^}/p' dev/eval >"$dir/kernel"
kernel() { bash -c 'source "$1"; shift; [[ $(before_kernel "$@") == 1200 ]]' kernel "$dir/kernel" "$@"; }
want yes "a new start" kernel old 13200 $'new\n12.00 30.10'
want no "the same start" kernel old 13200 $'old\n12.00 30.10'
want no "no answer" kernel old 13200 ""
kernel() { bash -c 'source "$1"; shift; before_kernel "$@"' kernel "$dir/kernel" "$@"; }
want no "the kernel started long after the VM" kernel old 20000 $'new\n12.00 30.10'
want no "the kernel started before the VM" kernel old 11000 $'new\n12.00 30.10'

# A login of G1 is a new connection.
sed -n '/^logins() {/,/^}/p' dev/eval >"$dir/logins"
logins() { bash -c 'source "$1"; ids=$2; cd "$(mktemp -d -p "$3")"; vm() { echo x >>n; local n; n=$(wc -l <n); ((n < 3)) || rm -f busy; [[ $ids == new ]] && echo "$n" || echo 7; }; touch busy; logins . busy' logins "$dir/logins" "$1" "$dir"; }
want yes "each login is new" logins new
want no "all logins share one connection" logins shared

# Two seconds of 4 processors: ours used 150 of 800 ticks, and all together 270.
sed -n '/^others_percent() /p' "$repo/dev/eval" >"$dir/others"
rest() { bash -c 'source "$1"; [[ $(others_percent <<<"$2") == "$3" ]]' rest "$dir/others" "$@"; }
want yes "what something else has used" rest $'1000 500 50 1400 700 150\n1400 700 150 1800 770 200' 15
want yes "only our VM worked" rest "1000 500 50 1400 700 250" 0
want yes "the VM started again and again" rest "" 0

# Three tries on a computer where something else works, and no number.
mkdir -p "$dir/tries/.agos"
{ sed -n '/^run_metric() {/,/^}/p; /^run_goal() {/,/^}/p; /^others_percent() /p' "$repo/dev/eval"
  cat <<'END'
code=. goals=goals hash=hash host=other last=.agos/last tool=tool
sleep() { :; }; size() { :; }; prepare() { :; }; quiet() { :; }; is_quiet() { :; }; plan() { echo "one 1 1"; }
measure() { echo measured >>measured; command sleep 0.2; echo '{}'; }
others() { echo "1000 500 50 1400 $((600 + share * 4)) 150"; while command sleep 0.1; do :; done; }
tool() { cat; }
share=$1
rm -f measured .agos/last
run_goal G5
status=$?
echo "$(wc -l <measured) tries"
if ((share < 10)); then [[ $status == 0 && -s .agos/last && $(wc -l <measured) == 1 ]]; else [[ $status != 0 && ! -e .agos/last && $(wc -l <measured) == 3 ]]; fi
END
} >"$dir/tries/code"
tries() { (cd "$dir/tries" && bash code "$1"); }
want yes "something else used 9 %, and the number counts" tries 9
want yes "something else used 10 % in all three tries, so there is nothing to record" tries 10

# CI must hear of each job that it waits for.
heard() { diff <(sed -n 's/^    needs: \[\(rules, .*\)\]$/\1/p' "$1" | tr -d , | xargs -n 1 | sort) <(grep -oE '[a-z]+=\$\{\{ needs\.[a-z]+\.result' "$1" | cut -d= -f1 | sort); }
want yes "ci fails when any job fails" heard "$repo/.github/workflows/ci.yml"

# Recording. The hashes of a folder without Git must be the ones that Git has.
mkdir -p "$dir/git/dev" "$dir/git/nix" "$dir/git/.agos" "$dir/git/docs/goals"
cd "$dir/git"
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@localhost GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@localhost
git init -q -b main .
cp "$repo/dev/eval" dev/
cp "$repo/nix/eval.nix" nix/
cp -r "$repo/eval" "$repo/.gitignore" .
git add -A
git commit -q -m code
git rev-parse 'HEAD^{tree}' | cut -c1-12 >.agos/eval-code
cp "$repo/docs/goals/goals.json" docs/goals/
git add -A
git commit -q -m docs
git init -q --bare "$dir/origin"
git remote add origin "$dir/origin"
git push -q origin main
print=$(git rev-parse HEAD:eval HEAD:dev/eval HEAD:nix/eval.nix HEAD:docs/goals/goals.json | git hash-object --stdin | cut -c1-12)
want yes "the fingerprint of a folder" test "$(dev/eval hash)" = "$print"
want yes "the fingerprint of a commit" test "$(dev/eval hash HEAD)" = "$print"
want no "there are no results" dev/eval record
echo '{"time":"2027-01-01T02:00:00Z","commit":"","eval":"abc","host":"other","goal":"G5","metric":"one","unit":"ms","of":"p95","value":718.0,"samples":[691.0,718.0]}' >.agos/eval-last
echo x >new
want no "record with files that are not committed" dev/eval record
rm new
git commit -q --allow-empty -m branch
want no "record a commit that is not on main" dev/eval record
git reset -q --hard HEAD~1
want yes "record" dev/eval record
commit=$(git rev-parse HEAD)
line='{"time":"2027-01-01T02:00:00Z","commit":"'$commit'","eval":"abc","host":"other","goal":"G5","metric":"one","unit":"ms","of":"p95","value":718,"samples":[691,718]}'
want yes "the line has the commit, and the rest is the same" diff <(echo "$line") docs/goals/results.jsonl
git add -A
git commit -q -m results
git push -q origin main
want no "record the same again" dev/eval record

# Status, with a program that says what we want: the rest is a question to Git.
tool=.agos/eval-tool-$(git rev-parse HEAD:eval HEAD:dev/eval HEAD:nix/eval.nix | git hash-object --stdin | cut -c1-12)
answers() { printf '#!/bin/sh\necho "%s"\nexit %s\n' "$1" "$2" >"$tool"; chmod +x "$tool"; }
answers "All goals are met by $commit" 0
want yes "all goals are met, and only docs came after it" dev/eval status
answers "G5 Box ready: Missed" 1
want no "a goal is not met" dev/eval status
answers "All goals are met by 0123456" 0
want no "met by a commit of another branch" dev/eval status
answers "All goals are met by $commit" 0
echo change >flake.nix
git add -A
git commit -q -m agos
want no "agOS has changed since then" dev/eval status
git push -q origin main

sed -i s/02:00/03:00/ .agos/eval-last
want no "record results of other code" dev/eval record
exit "$failed"
