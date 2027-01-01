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
  if "$@" >"$dir/out$BASHPID" 2>&1; then got=yes; fi
  if [[ $got == "$wanted" ]]; then echo "ok: $name"; else echo "wrong: $name"; cat "$dir/out$BASHPID"; failed=1; fi
}
# Most of the time here is waiting. So what waits runs at the same time, each in a folder of its own.
waiting=()
meanwhile() { # yes|no NAME COMMAND...
  (failed=0; want "$@"; exit "$failed") >"$dir/meanwhile${#waiting[@]}" 2>&1 &
  waiting+=($!)
}
all_of_them() {
  local i
  for i in "${!waiting[@]}"; do
    wait "${waiting[i]}" || failed=1
    cat "$dir/meanwhile$i"
  done
}

# Who may change what.
changes() { # BRANCH FILE...
  local branch=$1
  shift
  printf '%s\0' "$@" | dev/rules evals "$branch"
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
want no "a goal branch changes an eval with a name that Git quotes" changes goal/G5-lock eval/é.blood
want no "a goal branch replaces the folder of the evals" changes goal/G5-lock eval
want no "a fix-eval branch changes dev/evaluate" changes fix-eval/G5 dev/evaluate

# Results stay for ever.
printf '%s\n' one two >"$dir/new"
want yes "a result is added" dev/rules results "$dir/new" <<<one
want yes "two branches added results, and Git changed their order" dev/rules results "$dir/new" <<<$'two\none'
want no "a result is changed" dev/rules results "$dir/new" <<<$'one\n2'
want no "one of two equal results is gone" dev/rules results "$dir/new" <<<$'one\none'

# The verdict of the review, as "gh pr view --json comments" gives it. In a repository of its own, because the
# commit must be there. A GitHub that knows nothing else answers.
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@users.noreply.github.com GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@users.noreply.github.com
mkdir -p "$dir/review/dev" "$dir/review/nix" "$dir/review/docs/goals" "$dir/bin"
cp dev/{eval,merge,rules} "$dir/review/dev/"
cp -r eval .gitignore "$dir/review/"
cp nix/eval.nix "$dir/review/nix/"
cp docs/goals/goals.json "$dir/review/docs/goals/"
cat >"$dir/bin/gh" <<'END'
#!/usr/bin/env bash
case "$*" in
  *--json\ comments*) cat comments ;;
  *--json\ number* | pr\ ready*) ;;
  pr\ merge*) touch merged ;;
  *check-runs*) [[ ! -e later ]] || mv later comments; echo success ;;
  *) echo "gh: not here: $*" >&2; exit 1 ;;
esac
END
chmod +x "$dir/bin/gh"
cd "$dir/review"
printf '%s\n' .agos comments later merged >>.gitignore
printf '#!/bin/sh\n' >dev/vm
chmod +x dev/vm
git init -q -b main .
git config user.email "$GIT_AUTHOR_EMAIL"
git add -A
git commit -q -m start
git init -q --bare "$dir/review-origin"
git remote add origin "$dir/review-origin"
git push -q origin main
git switch -q -c fix-eval/G5
echo >>eval/box.blood
git commit -q -a -m "fix the eval"
sha=$(git rev-parse HEAD) print=$(dev/eval hash HEAD) old=$(git rev-parse main)
write_comments() { # [WHO TEXT]...
  local all='[]'
  while (($#)); do
    all=$(jq --arg who "$1" --arg text "$2" '. + [{authorAssociation: $who, body: $text}]' <<<"$all")
    shift 2
  done
  jq '{comments: .}' <<<"$all"
}
comments() { write_comments "$@" | PATH=$dir/bin:$PATH dev/merge reviewed "$print"; }
pass="eval-review: pass $print commit=${sha:0:7}" fail="eval-review: fail $print commit=${sha:0:7}"
# The example of the skill eval-review, with a real fingerprint and commit.
example='eval-review: pass FINGERPRINT commit=SHA
Author: SESSION, MODEL. Reviewer: SESSION, MODEL
| R1 | 2 | the old eval gave 0 ms for a box that did not start: `dev/eval G5` with ... |
...
Three ways to cheat that I tried: ...'
example=${example/FINGERPRINT/$print}
want yes "the example of the skill" comments OWNER "${example/SHA/$sha}"
want no "the example without a commit" comments OWNER "$example"
want yes "a review passed it" comments OWNER "$pass"$'\nAuthor: one. Reviewer: two\n| R1 | 2 | ... |'
want yes "line ends of Windows" comments MEMBER "$pass"$'\r\nMore\r\n'
want no "text before the verdict" comments MEMBER $'I looked at it.\n'"$pass"
want no "a refusal that quotes how a pass looks" comments OWNER $'Not yet. Only this would pass it:\n\n'"$pass"
want no "no comments" comments
want no "a review of older evals or targets" comments OWNER "eval-review: pass cccccccccccc commit=$sha"
want no "the old kind of comment" comments OWNER "eval-review: pass tree=$print goals=bbbbbbbbbbbb"
want no "a commit that does not exist" comments OWNER "eval-review: pass $print commit=1234567"
want no "a commit with other evals" comments OWNER "eval-review: pass $print commit=$old"
want no "a stranger passed it" comments NONE "$pass"
want no "somebody asks for it" comments OWNER "Please write: $pass"
want no "a later review refused it" comments OWNER "$pass" OWNER "$fail"
want no "a later review refused it, without a commit" comments OWNER "$pass" OWNER "eval-review: fail $print"
want yes "a later review passed it" comments OWNER "$fail" OWNER "$pass"

# The whole way into main. The answers of GitHub can change while CI runs.
merge() { rm -f merged; PATH=$dir/bin:$PATH dev/merge && [[ -e merged ]]; }
write_comments OWNER "$pass" >comments
want yes "a review passed it, and CI is green" merge
write_comments OWNER "$pass" OWNER "$fail" >later
want no "a review refused it while CI was running" merge
want no "and it is not merged" test -e merged
# main moves, and the rebase changes the commit but not the evals.
git switch -q main
git commit -q --allow-empty -m more
git push -q origin main
git switch -q fix-eval/G5
write_comments OWNER "$pass" >comments
want yes "a rebase that leaves the evals alone keeps the review" merge
want no "the reviewed commit is another one now" test "$(git rev-parse HEAD)" = "$sha"
branch() { # NAME FILE
  git switch -q -c "$1" main
  mkdir -p "$(dirname "$2")"
  echo >>"$2"
  git add -A
  git commit -q -m "$1"
}
branch goal/plain boxes.py
want yes "a goal branch without a change of the evals" merge
want yes "the rule alone says the same" dev/rules protected goal/plain
branch goal/quoted eval/é.blood
want no "Git quotes the name of an eval" dev/rules protected goal/quoted
want no "dev/merge looks for itself" merge
branch goal/line $'eval/a\nb'
want no "a name with two lines" dev/rules protected goal/line
branch fix-eval/both $'docs/goals/x\ny' && echo >>é.py && git add -A && git commit -q -m more
want no "a fix-eval branch changes a file with a quoted name" dev/rules protected fix-eval/both
want no "there is nothing to compare with" env BASE=origin/none dev/rules protected goal/plain
cd "$repo"

# What looks worse is measured again. Each file is what one look says.
cat >"$dir/judge" <<'END'
folder_old=old folder_new=new looks=0
# The new one takes longer, and each start has a process of its own in the background, as in "go".
new_start() { if [[ $2 == new ]]; then sleep 0.3 & else sleep 0 & fi; wait $!; echo "restart $1" >>starts; }
take_turns() { looks=$((looks + 1)); [[ $looks == 1 || $(wc -l <starts) == 2 ]] || wrong "the second look did not wait for both new starts"; [[ $1$2 == G5ten ]] || touch ../wrong; cat "look$looks"; ! grep -q ^FAIL "look$looks"; }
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
echo "${*:-start}" >>said
# The other version has its VM in the folder of ours.
[[ $PWD != */.agos/base || $AGOS_STATE == "${PWD%/.agos/base}/vm/other" ]] || { echo "wrong folder: ${AGOS_STATE:-}" >>said; exit 1; }
stop() { [[ ! -e $1/pid ]] || kill "$(<"$1/pid")" 2>/dev/null; rm -f "$1/pid"; }
case "${*:-}" in
  state) echo "$PWD/vm" ;;
  down) stop .agos/base; stop . ;;
  "down other") stop .agos/base ;;
  '') [[ ! -e broken ]] || exit 1
    setsid sleep 987.6 & echo $! >pid; [[ -e quick ]] || sleep 5 ;;
  # Everything in the VM hangs, or fails at once.
  ssh) [[ ! -e hangs ]] || sleep 987.6; exit 1 ;;
esac
END
cp dev/vm .agos/base/dev/
printf '#!/bin/sh\nsleep 1; mkdir -p "$PWD/built/bin"; echo x >"$PWD/built/bin/eval"; [ ! -e "$PWD/unbuildable" ] && echo "$PWD/built"\n' >bin/nix
chmod +x dev/vm .agos/base/dev/vm bin/nix
# Whoever runs this test can have the real lock.
export AGOS_SHARED_LOCK=$dir/none
in_copy() { # NAME COMMAND...
  { mkdir "$dir/two-$1" && cp -r "$dir/two/." "$dir/two-$1" && cd "$dir/two-$1"; } || return 2
  export AGOS_TIMING_LOCK=$dir/two-$1.timing
  "${@:2}"
}
nobody_left() { # FOLDER
  local pid ours
  ours=$(for pid in $(pgrep -f '^sleep 987.6$'); do [[ $(readlink "/proc/$pid/cwd") != "$1"?(/*) ]] || echo "$pid"; done)
  [[ -z $ours ]] || { echo "still there: $ours"; return 1; }
}
one() { # fails|hangs
  local pid i
  touch quick
  [[ $1 != hangs ]] || touch hangs
  PATH=$PWD/bin:$PATH dev/eval G5 >log 2>&1 &
  pid=$!
  if [[ $1 == hangs ]]; then
    for ((i = 0; i < 100; i++)); do ! grep -qs ssh said || break; sleep 0.1; done
    sleep 0.3
    kill "$pid"
    # It must not wait for the command in the VM.
    for ((i = 0; i < 50; i++)); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
    if ((i == 50)); then echo "it does not end"; pkill -P "$pid"; kill -9 "$pid"; fi
  fi
  wait "$pid" && return 1
  rm -f quick
  sleep 0.3
  { grep -q ssh said && nobody_left "$PWD" && [[ $(tail -n 1 said) == down ]]; } || { cat log said; return 1; }
}
two() { # BROKEN, or "" to end it when both start
  local pid i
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
  # Our dev/vm stops both. The one of the other version can have a fault in its "down".
  { nobody_left "$PWD" && [[ $(tail -n 1 said) == down ]] && grep -q start .agos/base/said && ! grep -E 'down|wrong' .agos/base/said; } || { cat log said .agos/base/said; return 1; }
}
meanwhile yes "the old version does not start" in_copy old two .agos/base/broken
meanwhile yes "the new version does not start" in_copy new two broken
meanwhile yes "the evals do not build" in_copy unbuildable two unbuildable
meanwhile yes "somebody ends it during the start" in_copy start two ""
meanwhile yes "a goal cannot be prepared" in_copy fails one fails
meanwhile yes "somebody ends it while the VM works" in_copy hangs one hangs
cd "$repo"

# The second look at a version that has no "dev/vm restart": each gets a new VM, and the other one goes on.
mkdir -p "$dir/again/dev" "$dir/again/.agos/base/dev"
cp "$dir/two/dev/vm" "$dir/again/dev/"
cp "$dir/two/dev/vm" "$dir/again/.agos/base/dev/"
{ echo 'code=$PWD base=$PWD/.agos/base other=$PWD/vm/other'; sed -n '/^vm() {/,/^}/p; /^go() {/,/^}/p; /^only_late() {/,/^}/p; /^first_start() {/,/^}/p; /^new_start() {/,/^}/p' dev/eval; echo 'new_start "${!1}" x'; } >"$dir/again/code.sh"
again() ( # code|base WANTED-OF-OURS WANTED-OF-THE-BASE
  cd "$dir/again" && : >said && : >.agos/base/said && touch broken .agos/base/broken
  # It does not start here, and this looks only at what was stopped.
  bash code.sh "$1"
  [[ $(paste -sd, said) == "$2" && $(paste -sd, .agos/base/said) == "$3" ]] || { cat said .agos/base/said; exit 1; }
)
want yes "a new VM for the other version leaves ours" again base "down other" start
want yes "a new VM for ours leaves the other one" again code "off,start" ""

# Somebody else works here all the time.
{ echo 'wait_limit=$1 timing_lock=$2; go() { "$@"; }; sleep() { SECONDS=$((SECONDS + $1)); }; is_quiet() { busy=22; return 1; }'; sed -n '/^quiet() {/,/^}/p; /^busiest() /p' dev/eval; echo quiet; } >"$dir/quiet"
want no "a busy computer has no number" env -u GITHUB_ACTIONS bash "$dir/quiet" 60 "$dir/timing"
want yes "a busy computer of GitHub is still ours" env GITHUB_ACTIONS=true bash "$dir/quiet" 60 "$dir/timing"
{ echo 'set -euo pipefail; ps() { seq 100000; }'; cat "$dir/quiet"; } >"$dir/many"
want yes "also with a list of processes that is long" env GITHUB_ACTIONS=true bash "$dir/many" 60 "$dir/timing"

# One dev/vm deletes the VMs of folders that are gone, while another one starts.
mkdir -p "$dir/vms/agos-vm-$EUID-"{live,starting,gone}
echo "$dir" >"$dir/vms/agos-vm-$EUID-live/path"
echo "$dir/not-there" >"$dir/vms/agos-vm-$EUID-gone/path"
: >"$dir/vms/agos-vm-$EUID-starting/path"
{ echo "set -eu; state=mine vms=$dir/vms/agos-vm-$EUID; running() { return 1; }"; sed -n '/^halt() {/,/^}/p; /^halt_other() /p; /^down() {/,/^}/p; /^down_orphans() {/,/^}/p' dev/vm; echo down_orphans; } >"$dir/orphans"
want yes "looking for the VMs of folders that are gone" bash "$dir/orphans"
want yes "only the VM of a folder that is gone goes" test "$(cd "$dir/vms" && echo *)" = "agos-vm-$EUID-live agos-vm-$EUID-starting"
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
mkdir -p "$dir/no-list"
cp -r "$repo"/{workspace.blood,config,schema,compose} "$dir/no-list/"
edit() { (cd "$dir/edit" && bash -o pipefail code good "$1"); }
want yes "the list of tools is there" edit "$repo"
want no "the list of tools is missing" edit "$dir/no-list"
edit() { (cd "$dir/edit" && bash code "$1" "$repo"); }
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
logins() { bash -c 'source "$1"; ids=$2; sleep() { :; }; cd "$(mktemp -d -p "$3")"; vm() { echo x >>n; local n; n=$(wc -l <n); ((n < 3)) || rm -f busy; [[ $ids == new ]] && echo "$n" || echo 7; }; touch busy; logins . busy $$' logins "$dir/logins" "$1" "$dir"; }
want yes "each login is new" logins new
want no "all logins share one connection" logins shared
# Its worker must not stay, whatever happens to the rest.
{ echo 'mkdir -p .agos; set -o pipefail'; sed -n '/^with_logins() [({]/,/^[)}]/p; /^logins() {/,/^}/p; /^end_tree() {/,/^}/p' dev/eval; } >"$dir/pipeline"
cat >>"$dir/pipeline" <<'END'
kind=$1
vm() { echo x >>tries; case $kind in gone) return 255 ;; *) sleep 987.6 ;; esac; }
exec 7>lock
flock 7
case $kind in
  gone) { echo begin; sleep 3; echo end; } | with_logins . ;;
  half) { echo begin; sleep 0.5; } | with_logins . ;;
  killed) { echo begin; exec sleep 5; } | with_logins . & sleep 0.5; pkill -P $! -f pipeline; pkill -P $! sleep; wait $! ;;
esac
END
worker() { # KIND
  local pid status=0
  mkdir "$dir/worker-$1"
  cd "$dir/worker-$1"
  timeout 8 bash "$dir/pipeline" "$1" || status=$?
  for pid in $(pgrep -f '^sleep 987.6$|^bash .*/pipeline '"$1"'$'); do
    [[ $(readlink "/proc/$pid/cwd") != "$dir/worker-$1" ]] || { echo "still there: $pid"; kill "$pid"; return 1; }
  done
  # Neither endless, nor a success.
  ((status != 0 && status != 124)) || { echo "status $status"; return 1; }
  flock -n lock true || { echo "the lock is not free"; return 1; }
}
meanwhile yes "the VM is gone, and nobody logs in for ever" worker gone
meanwhile yes "the ten agents end without a word" worker half
meanwhile yes "somebody ends the reader of the agents" worker killed

# Two seconds of 4 processors: ours used 150 of 800 ticks, and all together 270.
sed -n '/^others_percent() /p' "$repo/dev/eval" >"$dir/others"
rest() { bash -c 'source "$1"; [[ $(others_percent <<<"$2") == "$3" ]]' rest "$dir/others" "$@"; }
want yes "what something else has used" rest $'1000 500 50 1400 700 150\n1400 700 150 1800 770 200' 15
want yes "only our VM worked" rest "1000 500 50 1400 700 250" 0
want yes "the VM started again and again" rest "" 0

# Three tries on a computer where something else works, and no number.
mkdir -p "$dir/tries/.agos"
{ sed -n '/^run_metric() {/,/^}/p; /^run_goal() {/,/^}/p; /^others_percent() /p; /^go() {/,/^}/p; /^end_tree() {/,/^}/p; /^end_watch() {/,/^}/p; /^share_of_others() {/,/^}/p' "$repo/dev/eval"
  cat <<'END'
code=. goals=goals hash=hash host=other last=.agos/last tool=tool
sleep() { :; }; size() { :; }; prepare() { :; }; quiet() { :; }; is_quiet() { :; }; plan() { echo "one 1 1"; }
measure() { echo measured >>measured; until [[ -s .agos/eval-others ]]; do command sleep 0.02; done; echo '{}'; }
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

# The same for two versions in turns. And what is not compared is said.
mkdir -p "$dir/turns/.agos"
{ sed -n '/^take_turns() {/,/^}/p; /^turns_of_metric() {/,/^}/p; /^others_percent() /p; /^go() {/,/^}/p; /^end_tree() {/,/^}/p; /^end_watch() {/,/^}/p; /^share_of_others() {/,/^}/p' "$repo/dev/eval"
  cat <<'END'
folder_old=old folder_new=new built_old=x built_new=y goals=goals results=results tool=tool
sleep() { :; }; size() { :; }; prepare() { :; }; quiet() { :; }; alternate() { :; }; plan() { tool plan; }
measure() { echo "$1 $2 $3" >>measured; until [[ -s .agos/eval-others ]]; do command sleep 0.02; done; [[ $1 != "$silent" ]] && echo "$1 $3"; }
others() { echo "1000 500 50 1400 $((600 + foreign * 4)) 150"; while command sleep 0.1; do :; done; }
tool() {
  case $1 in
    plan) printf '%s\n' "rm 10 2" "worktree 5 0" ;;
    met) echo "$is_met" ;;
    compare) shift 4; echo "compared $*"; wc -l <.agos/eval-old; wc -l <.agos/eval-new ;;
  esac
}
foreign=$1 is_met=$2 silent=$3
rm -f measured
take_turns G6 ${4:-}
END
} >"$dir/turns/code"
turns() { (cd "$dir/turns" && unset GITHUB_ACTIONS && bash code "${@:2}" >out; cat out; grep -q "$1" out); }
want yes "a target that is not met takes too long, and this says so" turns "G6 worktree is not compared" 0 no none
want yes "and the rest is compared, with its number of turns" turns "^compared - G6 rm:2$" 0 no none
want yes "a target that is met is compared" turns "^compared - G6 rm:2 worktree:3$" 0 yes none
want yes "a metric that is named is compared" turns "^compared - G6 worktree:3$" 0 no none worktree
want yes "both have all turns, once" turns "^5$" 0 yes none
want yes "something else worked in all three tries of the turns" turns "^FAIL G6 rm: something else" 10 no none
want no "and nothing is compared then" turns "^compared" 10 no none
want no "one version gives no number" turns "^compared" 0 no new

# CI must hear of each job that it waits for.
heard() { diff <(sed -n 's/^    needs: \[\(rules, .*\)\]$/\1/p' "$1" | tr -d , | xargs -n 1 | sort) <(grep -oE '[a-z]+=\$\{\{ needs\.[a-z]+\.result' "$1" | cut -d= -f1 | sort); }
want yes "ci fails when any job fails" heard "$repo/.github/workflows/ci.yml"

# Recording. The hashes of a folder without Git must be the ones that Git has.
mkdir -p "$dir/git/dev" "$dir/git/nix" "$dir/git/.agos" "$dir/git/docs/goals"
cd "$dir/git"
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
all_of_them
exit "$failed"
