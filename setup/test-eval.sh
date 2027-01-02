#!/usr/bin/env bash
# The evals change only on their own branch and with a review, and a result is recorded only for the code
# that it belongs to.
set -euo pipefail
cd "$(dirname "$0")/.."
repo=$PWD dir=$(mktemp -d) failed=0
trap 'rm -rf "$dir"' EXIT
want() { # yes|no NAME COMMAND...
  # Not in the line of the command: a program has another number there than we do.
  local wanted=$1 name=$2 got=no out=$dir/out$BASHPID
  shift 2
  if "$@" >"$out" 2>&1; then got=yes; fi
  if [[ $got == "$wanted" ]]; then echo "ok: $name"; else echo "wrong: $name"; cat "$out"; failed=1; fi
}
says() { # TEXT COMMAND...
  local said
  ! said=$("${@:2}" 2>&1) && echo "$said" && grep -qF -- "$1" <<<"$said"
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

# dev/eval is one of the files that were reviewed, so it cannot say itself that it is the same.
want yes "both calculate one fingerprint" test "$(dev/merge fingerprint HEAD)" = "$print"
git switch -q -c fix-eval/liar
printf '#!/bin/sh\necho %s\n' "$print" >dev/eval
git commit -q -a -m "an eval that says it is the reviewed one"
git push -q origin fix-eval/liar
write_comments OWNER "$pass" >comments
liar() { PATH=$dir/bin:$PATH dev/merge && [[ -e merged ]]; }
want no "a changed dev/eval keeps an old review" liar
rm -f merged
git switch -q fix-eval/G5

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
# Git takes a tag with this name before the real main. Here it hides the change, and then it brings a commit along.
git tag origin/main
want no "dev/merge, and a tag has the name origin/main" merge
git switch -q --detach main && git commit -q --allow-empty -m "only in a tag" && git tag -f origin/main >/dev/null
git switch -q goal/plain
want yes "a tag has the name origin/main, and the branch is fine" merge
want no "the commit of the tag came along" git merge-base --is-ancestor refs/tags/origin/main HEAD
git tag -d origin/main >/dev/null
# Without the real one, Git also takes a tag with the whole name.
git config --rename-section remote.origin remote.away && git config remote.origin.url "$dir/review-origin"
git update-ref -d refs/remotes/origin/main && git tag refs/remotes/origin/main main
no_main() { ! merge && says "There is no origin/main" env PATH="$dir/bin:$PATH" dev/merge; }
want yes "dev/merge, and there is no main" no_main
git tag -d refs/remotes/origin/main >/dev/null
git config --remove-section remote.origin && git config --rename-section remote.away remote.origin && git fetch -q origin
branch goal/line $'eval/a\nb'
want no "a name with two lines" dev/rules protected goal/line
branch fix-eval/both $'docs/goals/x\ny' && echo >>é.py && git add -A && git commit -q -m more
want no "a fix-eval branch changes a file with a quoted name" dev/rules protected fix-eval/both
want no "there is nothing to compare with" env BASE=origin/none dev/rules protected goal/plain

# Results come into main while a branch is open, and the branch does not have them yet.
results=docs/goals/results.jsonl
git switch -q main
seq 9 >$results && git add -A && git commit -q -m "nine results"
for name in quiet adds removes changes; do git branch "old/$name"; done
echo 10 >>$results && git commit -q -a -m "one more" && git push -q origin main
git switch -q old/quiet && git commit -q --allow-empty -m quiet
want yes "an old branch does not touch the results" dev/rules kept
git switch -q old/adds && sed -i '1i 0' $results && git commit -q -a -m adds
want yes "an old branch adds a result" dev/rules kept
git switch -q old/changes && sed -i 's/^2$/20/' $results && git commit -q -a -m changes
want yes "an old branch changes a result" says "gone or changed: 2" dev/rules kept
git switch -q old/removes && sed -i 1d $results && git commit -q -a -m removes
want yes "an old branch removes a result" says "gone or changed: 1" dev/rules kept
# GitHub tests such a merge. A re-run tests the same one, and main has more by then.
git switch -q --detach main && git merge -q --no-edit old/removes
want yes "the merge of it" says "gone or changed: 1" dev/rules kept
git switch -q --detach main && git merge -q --no-edit old/quiet && git branch merged-before
git switch -q main && echo 11 >>$results && git commit -q -a -m "and one more" && git push -q origin main
git switch -q merged-before
want yes "a re-run after main has more results" dev/rules kept
git switch -q old/removes && git rebase -q origin/main
want yes "after the rebase of dev/merge" says "gone or changed: 1" dev/rules kept
git push -q origin old/quiet
git clone -q --depth 1 --no-single-branch -b old/quiet "file://$dir/review-origin" "$dir/shallow"
want yes "a clone without the history cannot say it" says "git fetch --unshallow" "$dir/shallow/dev/rules" kept
want yes "main is not there" says "There is no origin/none" env BASE=origin/none dev/rules kept

# Results stay for ever. Each case is a commit after this one.
git switch -q --detach main && printf '%s\n' one two two >$results && git commit -q -a -m "start of the cases" && git tag cases
then_kept() { BASE=cases dev/rules kept; }
after() { # COMMAND, for one commit
  git switch -q --detach cases && bash -euc "$1" x "$results" && git add -A && git commit -q --allow-empty -m "$1" || echo "wrong: $1"
}
after 'printf "%s\n" two three one two >"$1"'
want yes "a result is added, and Git changed the order" then_kept
after 'printf "%s\n" one two 2 >"$1"'
want yes "a result is changed" says "gone or changed: two" then_kept
after 'printf "%s\n" one two >"$1"'
want yes "one of two equal results is gone" says "gone or changed: two" then_kept
after 'rm "$1"'
want yes "the file is gone" says "HEAD has no docs/goals/results.jsonl" then_kept
after 'mv "$1" " " && ln -s "../../ " "$1"'
want yes "the file is a link" says "HEAD has no docs/goals/results.jsonl" then_kept
rm $results && git show "cases:$results" >$results && git add -A && git commit -q -m "a file again"
want yes "the file was a link" says "$(git rev-parse HEAD^) has no docs/goals/results.jsonl" env BASE=HEAD^ dev/rules kept
after 'printf "one\0\ntwo\ntwo\n" >"$1"'
want yes "a line got a NUL" says "gone or changed: one" then_kept
after 'echo one >"$1"'
git show "cases:$results" >$results
want yes "the lost lines are only in the folder" says "gone or changed: two" then_kept
git checkout -q $results
git switch -q --detach cases
for tool in sort comm; do
  mkdir "$dir/no-$tool" && printf '#!/bin/sh\nexit 1\n' >"$dir/no-$tool/$tool" && chmod +x "$dir/no-$tool/$tool"
  want no "$tool fails" env PATH="$dir/no-$tool:$PATH" BASE=cases dev/rules kept
done
# Both sides merged the other one, so there are two starts. One result of each is there, and HEAD has only one.
after 'echo left >>"$1"' && git tag left
after 'echo right >>"$1"' && git tag right
git merge -q -s ours -m "main" left && printf '%s\n' left right | cat <(git show "cases:$results") - >$results && git commit -q -a -m both && git tag both
for lost in left right; do
  git switch -q --detach left && git merge -q -s ours -m "$lost is lost" right
  git show "both:$results" | grep -vx "$lost" >$results && git commit -q -a --allow-empty -m "$lost is lost"
  want yes "two starts, and $lost is lost" says "gone or changed: $lost" env BASE=both dev/rules kept
done
cd "$repo"

# What looks worse is measured again. Each file is what one look says.
cat >"$dir/judge" <<'END'
folder_old=old folder_new=new looks=0
# The new one takes longer, and each start has a process of its own in the background, as in "go".
new_start() { if [[ $2 == new ]]; then sleep 0.3 & else sleep 0 & fi; wait $!; echo "restart $1" >>starts; }
take_turns() { looks=$((looks + 1)); [[ $looks == 1 || $(wc -l <starts) == 2 ]] || wrong "the second look did not wait for both new starts"; [[ $1$2 == G5ten ]] || touch ../wrong; cat "look$looks"; ! grep -q ^FAIL "look$looks"; }
END
sed -n '/^key_of() /p; /^new_starts() {/,/^}/p; /^judge_goal() {/,/^}/p' dev/eval >>"$dir/judge"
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
# What one goal used of the memory, and what it left in the VM, is nothing for the next one.
{ sed -n '/^compare() {/,/^}/p; /^key_of() /p; /^new_starts() {/,/^}/p' dev/eval; cat <<'END'
declare -A vm_mb=()
base=base code=code built=x
has_base() { :; }; first_start() { :; }; build_tool() { :; }; vm() { echo state; }
new_start() { echo "start $2" >>said; [[ $2 != "$bad" ]]; }
judge_goal() { echo "$1" >>said; }
bad=$1; shift
compare "$@" >out; status=$?
# The two starts are at the same time.
sed 's/start .*/start/' said | paste -sd' '
exit "$status"
END
} >"$dir/goals-in-turn"
mkdir "$dir/in-turn"
in_turn() { (cd "$dir/in-turn" && : >said && bash ../goals-in-turn "$@"); }
want yes "one goal has the first start" test "$(in_turn - G5.ten)" = "G5.ten"
want yes "each goal after it has a new start" test "$(in_turn - G2 G5.ten G1)" = "G2 start start G5.ten G1"
want no "a VM that does not start again" in_turn old G2 G3
want yes "nothing is worse, and one look is enough" looks "one:ok ten:ok"
want yes "it was worse only once" looks "one:ok ten:FAIL" "one:ok ten:ok"
want yes "each one was worse once" looks "one:ok ten:FAIL" "one:FAIL ten:ok"
want no "it was worse twice" looks "one:ok ten:FAIL" "one:ok ten:FAIL"
want no "one of two was worse twice" looks "one:FAIL ten:FAIL" "one:ok ten:FAIL"
want no "more is left, and that has one look" looks "one:ok left:FAIL"
want no "more is left at the second look" looks "one:FAIL left:ok" "one:ok left:FAIL"
want no "no number" looks "broken"
want no "no number at the second look" looks "one:FAIL" "broken"
want no "what was worse is not compared in the second look" looks "one:FAIL ten:ok" "ten:ok"
want yes "and that is said" grep -qx "FAIL G5 one: it was worse, and nobody measured it again" "$dir/looks/out"
want yes "what was fine may be missing there" looks "one:FAIL ten:ok" "one:ok"
want no "the looks were too many, or without new starts of both VMs" test -e "$dir/wrong"

# G4 changes the system of its VM. So it comes last, and every other goal looks that it has the first one.
sed -n '/^edits_last() {/,/^}/p' "$repo/dev/eval" >"$dir/edits-last"
edits_last() { bash -c 'source "$1"; shift; edits_last "$@" | paste -sd" "' x "$dir/edits-last" "$@"; }
want yes "G4 is the last of all goals" test "$(edits_last G1 G4 G7 G8)" = "G1 G7 G8 G4"
want yes "also one metric of it" test "$(edits_last G4.edit G5.ten)" = "G5.ten G4.edit"
guest=$(<"$repo/eval/guest.blood") rest=
rest=${guest#*'const FIRST_SYSTEM: str = r#"'}
[[ $rest != "$guest" ]] || rest='exit 3"#'
rest=${rest%%\"#*}
echo "${rest//"/run/current-system"/"$dir/home/system"}" >"$dir/first-system"
mkdir -p "$dir/home/a" "$dir/home/b"
first_system() { ln -sfn "$2" "$dir/home/system" && HOME=$dir/home bash "$dir/first-system" "$1"; } # GOAL SYSTEM
want yes "the first goal sees the first system" first_system G7 a
want yes "the next one too" first_system G8 a
want no "a goal after an edit" first_system G8 b
want yes "only the edit may have another one" first_system G4 b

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
{ echo 'code=$PWD base=$PWD/.agos/base other=$PWD/vm/other; folder_old=$base folder_new=$code'; sed -n '/^vm() {/,/^}/p; /^go() {/,/^}/p; /^only_late() {/,/^}/p; /^first_start() {/,/^}/p; /^new_start() {/,/^}/p' dev/eval; echo 'cut_power() { vm "$@"; }; new_start "${!1}" x'; } >"$dir/again/code.sh"
again() ( # code|base WANTED-OF-OURS WANTED-OF-THE-BASE
  cd "$dir/again" && : >said && : >.agos/base/said && touch broken .agos/base/broken
  # It does not start here, and this looks only at what was stopped.
  bash code.sh "$1"
  [[ $(paste -sd, said) == "$2" && $(paste -sd, .agos/base/said) == "$3" ]] || { cat said .agos/base/said; exit 1; }
)
want yes "a new VM for the other version leaves ours" again base "down other" start
want yes "a new VM for ours leaves the other one" again code "off,start" ""
# A used disk has files that the first box makes on a new one. One of each, and the same code differs.
echo '#   dev/vm restart' >>"$dir/again/dev/vm"
want yes "only ours can restart, so both get a new disk" again code "off,start" ""
echo '#   dev/vm restart' >>"$dir/again/.agos/base/dev/vm"
want yes "both can restart, so ours keeps its disk" again code restart ""
want yes "and the other one too" again base "" restart

# Two sides that did not start in the same way give no verdict, also in G1, which starts its VMs for each turn.
mkdir -p "$dir/starts/.agos"
{ sed -n '/^turns_of_metric() {/,/^}/p; /^alternate() {/,/^}/p' dev/eval; cat <<'END'
declare -A vm_mb=()
folder_old=old folder_new=new built_old=x built_new=y
go() { "$@"; }; others() { :; }; end_watch() { :; }; was_paused() { :; }; share_of_others() { echo 0; }; prepare() { :; }
cut_power() { [[ $2 == off ]] || echo "$(($(<"$1") + 1))" >"$1"; }
starts_of() { cat "$1"; }
measure() { [[ $2 != G8 ]] || cut_power "$1" on; echo "$1" >>measured; }
echo "$1" >old; echo "$2" >new; : >measured
turns_of_metric "$3" key 3
END
} >"$dir/starts/code"
starts() { (cd "$dir/starts" && bash code "$@"); } # STARTS-OF-OLD STARTS-OF-NEW GOAL
want yes "two new disks" starts 1 1 G5
want yes "both had the same starts" starts 3 3 G5
want yes "both start for each turn" starts 1 1 G1
want yes "and while it is measured" starts 2 2 G8
want no "one has a new disk, and the other one a used disk" starts 1 2 G5
want no "one had three starts more before G1" starts 5 2 G1
want yes "that ends after one pair" test "$(wc -l <"$dir/starts/measured")" = 2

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
{ sed -n '/^run_metric() {/,/^}/p; /^run_goal() {/,/^}/p; /^others_percent() /p; /^go() {/,/^}/p; /^end_tree() {/,/^}/p; /^end_watch() {/,/^}/p; /^was_paused() /p; /^share_of_others() {/,/^}/p' "$repo/dev/eval"
  cat <<'END'
code=. goals=goals hash=hash host=other last=.agos/last tool=tool
sleep() { :; }; size() { :; }; prepare() { :; }; quiet() { :; }; is_quiet() { :; }; plan() { echo "$plan"; }
cut_power() { echo "new start" >>measured; }
measure() { echo "$3 $4" >>measured; until [[ -s .agos/eval-others ]]; do command sleep 0.02; done; echo '{}'; }
others() { echo "1000 500 50 1400 $((600 + share * 4)) 150"; while command sleep 0.1; do :; done; }
tool() { cat; }
share=$1 plan=${2:-one 1 1 0}
rm -f measured .agos/last
run_goal G5
status=$?
echo "$(wc -l <measured) tries"
[[ -z ${2:-} ]] || { paste -sd, measured; exit "$status"; }
if ((share < 10)); then [[ $status == 0 && -s .agos/last && $(wc -l <measured) == 1 ]]; else [[ $status != 0 && ! -e .agos/last && $(wc -l <measured) == 3 ]]; fi
END
} >"$dir/tries/code"
tries() { (cd "$dir/tries" && bash code "$@"); }
want yes "something else used 9 %, and the number counts" tries 9
want yes "something else used 10 % in all three tries, so there is nothing to record" tries 10

want yes "the rounds of ten boxes come from three starts" test "$(tries 9 "ten 9 6 3" | tail -n 1)" = "new start,ten 3,new start,ten 3,new start,ten 3"
want yes "another try has a new start too" test "$(tries 10 "ten 9 6 3" | tail -n 1)" = "new start,ten 3,new start,ten 3,new start,ten 3"

# The same for two versions in turns. And what is not compared is said.
mkdir -p "$dir/turns/.agos"
echo '[{"id":"G6","metrics":[{"key":"rm","target":200},{"key":"worktree","target":5000}]}]' >"$dir/turns/goals"
{ sed -n '/^take_turns() {/,/^}/p; /^is_near() {/,/^}/p; /^turns_of_metric() {/,/^}/p; /^others_percent() /p; /^go() {/,/^}/p; /^end_tree() {/,/^}/p; /^end_watch() {/,/^}/p; /^was_paused() /p; /^share_of_others() {/,/^}/p' "$repo/dev/eval"
  cat <<'END'
folder_old=old folder_new=new built_old=x built_new=y goals=goals tool=tool command=$5
starts_of() { echo 1; }; sleep() { :; }; size() { :; }; prepare() { :; }; quiet() { :; }; alternate() { :; }; plan() { tool plan; }
measure() { echo "$1 $2 $3" >>measured; until [[ -s .agos/eval-others ]]; do command sleep 0.02; done; [[ $1 != "$silent" ]] && echo "$1 $3"; }
others() { echo "1000 500 50 1400 $((600 + foreign * 4)) 150"; while command sleep 0.1; do :; done; }
tool() {
  case $1 in
    plan) printf '%s\n' "rm 10 2 0" "worktree 5 0 0" ;;
    compare) shift 4; echo "compared $*"; wc -l <.agos/eval-old; wc -l <.agos/eval-new ;;
  esac
}
host() { echo github; }
vm() { shift; echo "$*" >>asked; [[ $answer != error ]] && echo "$answer"; }
foreign=$1 answer=$2 silent=$3
rm -f measured asked
take_turns G6 ${4:-}
END
} >"$dir/turns/code"
turns() { (cd "$dir/turns" && unset GITHUB_ACTIONS && bash code "${@:2:4}" "${command:-compare}" >out; echo "status $?" >>out; cat out; grep -q "$1" out); }
want yes "the old version is far from its target, and this says so" turns "G6 worktree is not compared: .* 15000 ms" 0 no none ""
want yes "it was asked, with the evals of the old side" grep -qx "ssh x near G6 worktree 15000" "$dir/turns/asked"
want yes "and the rest is compared, with its number of turns" turns "^compared worse github G6 rm:2$" 0 no none ""
want yes "the old version is near its target, without any result of it" turns "^compared worse github G6 rm:2 worktree:3$" 0 yes none ""
want yes "nobody knows how near it is" turns "^status 1$" 0 error none ""
want yes "and that is said" turns "^FAIL G6 worktree: nobody knows" 0 error none ""
want yes "an answer that is none" turns "^status 1$" 0 "" none ""
want yes "a metric that is named is compared" turns "^compared worse github G6 worktree:3$" 0 no none worktree
command=table want yes "a table wants other things of the numbers" turns "^compared table github G6 rm:2$" 0 no none ""
want yes "both have all turns, once" turns "^5$" 0 yes none ""
want yes "something else worked in all three tries of the turns" turns "^FAIL G6 rm: something else" 10 no none ""
want no "and nothing is compared then" turns "^compared" 10 no none ""
want no "one version gives no number" turns "^compared" 0 no new ""

# In a table another number is fine, and no number is not.
{ sed -n '/^table() {/,/^}/p; /^key_of() /p' dev/eval; echo 'has_base() { :; }; program_of() { built=$1; }; start_vm() { :; }; base=base code=code built=x; take_turns() { echo "$1 $2"; [[ $1 != "$bad" ]]; }; bad=$1; shift; table "$@"'; } >"$dir/table"
want yes "a table with all numbers" bash "$dir/table" none G5.one G6
want no "a table without a number of the first goal" bash "$dir/table" G5 G5.one G6
want no "a table without a number of the last goal" bash "$dir/table" G6 G5.one G6

# CI must hear of each job that it waits for.
heard() { diff <(sed -n 's/^    needs: \[\(rules, .*\)\]$/\1/p' "$1" | tr -d , | xargs -n 1 | sort) <(grep -oE '[a-z]+=\$\{\{ needs\.[a-z]+\.result' "$1" | cut -d= -f1 | sort); }
want yes "ci fails when any job fails" heard "$repo/.github/workflows/ci.yml"
# Which metrics it compares is in eval/, where only a reviewed branch can change it.
compared() { printf 'eval (%s)\n' "$@" | dev/changed evals; }
read -ra in_ci <eval/in-ci || true
want yes "ci compared every metric of the list" compared "${in_ci[@]}"
want no "ci left one out" compared "${in_ci[@]:1}"
want no "ci compared nothing" dev/changed evals </dev/null
# shellcheck disable=SC2016
want yes "the jobs come from the list" grep -qF 'goal: ${{ fromJSON(needs.rules.outputs.evals) }}' .github/workflows/ci.yml
want yes "ci asks if all of them ran" grep -q '| dev/changed evals || failed=1$' .github/workflows/ci.yml

# What a box leaves, with the same words of Bash that the eval runs in the VM.
text=$(<eval/box.blood)
of_blood() { local rest=${text#*"const $1: str = r#\""}; [[ $rest != "$text" ]] || return 1; printf '%s\n' "${rest%%\"#*}"; }
mkdir -p "$dir/left"
for name in OTHERS KEPT PLACES REMEMBER FORGIVE SHARED; do of_blood "$name" >"$dir/left/$name"; done
# PID PARENT USER NAME. The eval is 50, and runs "bash" and "sudo".
cat >"$dir/left/ps" <<'END'
1 0 0 systemd
20 1 0 sshd
30 20 1000 sshd-session
50 30 1000 eval
51 50 1000 bash
52 51 0 sudo
53 52 0 ps
54 51 1000 sort
60 1 1000 systemd
61 60 1000 (sd-pam)
70 60 1000 bash
71 1 1000 cat
72 60 1000 eval
73 60 1000 tmux: server
80 1 0 cron
81 1 1000 podman pause
END
processes() { bash -c 'eval "$(<"$1/OTHERS")"; awk -v me="$2" "$others" "$1/ps" | LC_ALL=C sort | paste -sd,' x "$dir/left" "$1"; }
want yes "a process of a box counts, whatever its name is" test "$(processes 50)" = "process (sd-pam),process bash,process cat,process eval,process podman pause,process systemd,process tmux: server"
want no "who looks is not there" bash -o pipefail -c 'eval "$(<"$1/OTHERS")"; awk -v me=99 "$others" "$1/ps"' x "$dir/left"
# The whole search, with other tools. "find" does what $found says, and "broken" is the tool that fails.
of_blood TRACE >"$dir/left/TRACE"
mkdir "$dir/left/bin"
echo "#!$BASH"$'\nexec "$@"' >"$dir/left/bin/sudo"
# shellcheck disable=SC2016
echo "#!$BASH"$'\n[[ ${broken:-} != "${0##*/}" ]] || { echo "$0: Permission denied" >&2; exit 1; }' | tee "$dir"/left/bin/{ps,lsns,ss,cat} >/dev/null
# shellcheck disable=SC2016
echo '[[ -z ${ended:-} ]] || { echo "cat: /proc/9/mounts: Invalid argument" >&2; exit 1; }' >>"$dir/left/bin/cat"
echo "exec $(command -v cat) \"\$@\"" >>"$dir/left/bin/cat"
# shellcheck disable=SC2016
echo "#!$BASH"$'\necho /tmp/one; eval "$found"' >"$dir/left/bin/find"
chmod +x "$dir"/left/bin/*
trace() { env PATH="$dir/left/bin:$PATH" "$@" bash -c 'set -o pipefail; kind=all; others="{}"; eval "$(</dev/stdin)"' <"$dir/left/TRACE" >"$dir/left/found" && grep -qx "file /tmp/one" "$dir/left/found"; }
want yes "the search finds a file" trace found=
want yes "a file goes away during the search" trace found='echo "find: /tmp/two: No such file or directory" >&2; exit 1'
want no "only the list of mounts may be an invalid argument" trace found='echo "find: /tmp/two: Invalid argument" >&2; exit 1'
want yes "a process ends before its mounts are read" trace found= ended=1
want no "the search may not look everywhere" trace found='echo "find: /tmp/two: Permission denied" >&2; exit 1'
want no "that, and a file goes away too" trace found='echo "find: /a: No such file or directory" >&2; echo "find: /b: Input/output error" >&2; exit 1'
want no "the search fails and says nothing" trace found='exit 1'
# shellcheck disable=SC2016
want no "the search is killed" trace found='echo "find: /a: No such file or directory" >&2; kill -9 $$'
for tool in ps lsns ss cat; do want no "$tool fails during the search" trace found= broken="$tool"; done

store=/home/agent/.local/share/agos-box run=/run/user/1000/agos-box
before=$'file /etc/passwd\nprocess systemd'
shared=$'process dbus-broker\nprocess podman pause\n'"file $store
file $store/live
file $store/storage/overlay-images/images.lock
file $store/storage/db.sql
file $run/ready
file $run/podman/libpod/tmp/pause.pid
file /home/agent/.cache/uv"
# The warm-ups of some goals in one VM. Each word is what is there before and after the box of one: "before/after".
boxes() { # LINES-BEFORE LINES-AFTER...
  local there
  rm -rf "$dir/left/run"; mkdir "$dir/left/run"; cd "$dir/left/run"
  while (($#)); do
    sort <<<"$1" >now
    bash -c 'eval "$(<../KEPT)"; eval "$(<../PLACES)"; eval "$(<../REMEMBER)"' || return 2
    sort <<<"$2" >now
    if [[ -e shared ]]; then there='^$'; else there=$(<../SHARED); fi
    bash -c 'eval "$(<../KEPT)"; eval "$(<../FORGIVE)"' x "$there" >other || return 2
    [[ ! -s other ]] || { cat other; return 1; }
    shift 2
  done
}
first=$before$'\n'$shared
want yes "the first box leaves what all share" boxes "$before" "$first"
want yes "the box of the next goal leaves nothing" boxes "$before" "$first" "$first" "$first"
want no "a second Podman after the next goal" boxes "$before" "$first" "$first" "$first"$'\nprocess podman pause'
want no "two of them after the first box" boxes "$before" "$first"$'\nprocess podman pause'
want no "a Podman that still works after the first box" boxes "$before" "$first"$'\nprocess podman'
for file in "$run/app-0123abcd.lock" "$store/live/app-0123abcd" "$store/live/app-0123abcd/log" "$store/storage/overlay-containers/0123" "$run/podman/crun/0123" "$store/storage/volumes/x" /tmp/app-0123abcd /home/agent/core; do
  want no "the first box leaves $file" boxes "$before" "$first"$'\n'"file $file"
done
# It was there when the next goal began, from a box of the last one.
boxes "$before" "$first" "$first"$'\n'"file $run/app-0123abcd.lock"$'\nfile /home/agent/project' "$first"$'\nfile /home/agent/project' >/dev/null
want no "the lock of a box is never remembered" grep -q "app-.*lock$" "$dir/left/run/before"
want yes "another file of the last goal is" grep -qx "file /home/agent/project" "$dir/left/run/before"
cd "$repo"

# The login worker asks for the process that reads its lines, and that is not itself.
{ sed -n '/^with_logins() [({]/,/^[)}]/p; /^end_tree() {/,/^}/p' dev/eval; echo 'mkdir -p .agos; logins() { echo "$3 $BASHPID $PPID" >who; while [[ -e $2 ]]; do sleep 0.05; done; }; { echo begin; sleep 0.3; echo end; } | with_logins .; read -r owner self _ <who; [[ -n $owner && $owner != "$self" ]]'; } >"$dir/owner"
mkdir "$dir/owner-folder"
owner() { cd "$dir/owner-folder" && bash "$dir/owner"; }
meanwhile yes "the login worker knows whose it is" owner

# dev/remote takes no Git along. There, the rules say what they cannot see, and dev/remote asks it before.
mkdir "$dir/copy"
tar -C "$repo" -c --exclude=./.git --exclude=./.agos --exclude=./docs/node_modules --exclude=./docs/dist . | tar -C "$dir/copy" -x --no-same-owner
rules() { (cd "$dir/copy" && env -u GITHUB_ACTIONS "$@" GIT_CEILING_DIRECTORIES="$dir" dev/rules); }
want yes "the rules without any Git" rules env
want yes "and they say what was not checked" grep -q "^--   not checked here, because there is no Git" <(rules env)
want no "no Git in CI" rules env GITHUB_ACTIONS=true
git init -q "$dir/copy"
want no "Git without origin/main" rules env
# All rules together, as CI starts them: not only the one for the results alone.
in_copy() { git -C "$dir/copy" -c user.email="$GIT_AUTHOR_EMAIL" "$@"; }
in_copy add -A && in_copy commit -q -m start && in_copy branch old
echo one >>"$dir/copy/$results" && in_copy commit -q -a -m "main has one more"
in_copy update-ref refs/remotes/origin/main HEAD
in_copy switch -q old && in_copy commit -q --allow-empty -m "nothing of the results"
want yes "all rules, and an old branch is fine" rules env
sed -i 1d "$dir/copy/$results" && in_copy commit -q -a -m "one result less"
want yes "all rules, and it deletes a result" says "results.jsonl only grows" rules env
in_copy tag origin/main
want yes "all rules, and a tag has the name origin/main" says "results.jsonl only grows" rules env
in_copy update-ref -d refs/remotes/origin/main && in_copy tag refs/remotes/origin/main
want yes "all rules, there is no main, and a tag has its whole name" says "There is no origin/main" rules env
want no "CI names another version" grep -q 'BASE:' "$repo/.github/workflows/ci.yml"
rm -rf "$dir/copy/.git"
echo "gitdir: $dir/gone" >"$dir/copy/.git"
want no "a Git that is broken" rules env
mkdir -p "$dir/far/dev" "$dir/far/bin"
cp "$repo/dev/remote" "$dir/far/dev/"
printf '#!/bin/sh\necho rules >>asked; exit 1\n' >"$dir/far/dev/rules"
printf '#!/bin/sh\ncat >/dev/null\n' | tee "$dir/far/bin/ssh" "$dir/far/bin/rsync" >/dev/null
chmod +x "$dir"/far/{dev,bin}/*
far() { (cd "$dir/far" && rm -f asked && PATH=$PWD/bin:$PATH dev/remote HOST "$@" </dev/null); }
want no "dev/remote dev/check, and the rules are broken here" far dev/check
want yes "the other commands do not ask" far dev/vm test

# The port of a VM is known only while it runs, and another start can have another one.
{ sed -n '/^boot() {/,/^}/p' dev/eval; cat <<'END'
built=x
boot_id() { echo old; }; cut_power() { echo off >is; }; before_kernel() { echo 5; }; sleep() { :; }
vm() {
  case $2 in
    on) echo on >is ;;
    port) [[ $(<is) == on ]] && touch .agos/eval-hello && echo 1 ;;
    *) echo '{}' ;;
  esac
}
boot . 2>&1
END
} >"$dir/booted"
mkdir -p "$dir/boot-folder/.agos"
booted() { cd "$dir/boot-folder" && bash "$dir/booted" | grep before; }
meanwhile yes "G8 asks for the port after the start" booted

# /proc/stat counts whole ticks. A VM that does nothing wakes up with them, and then it looks like a fifth of the
# computer. The scheduler knows the nanoseconds.
mkdir "$dir/proc"
echo 'cpu  400 0 600 9000 100 10 20 5 0 0' >"$dir/proc/stat"
printf '%s\n' 'version 17' 'cpu0 0 0 0 0 0 0 1500000000 5 6' 'domain0 SMT 5 0 0 0 0 0 0 99000000000' 'cpu1 0 0 0 0 0 0 500000000 5 6' >"$dir/proc/schedstat"
sed -n '/^work() {/,/^}/p' dev/eval >"$dir/work"
work() { bash -c "$(sed "s|/proc/|$dir/proc/|g" "$dir/work"); work"; }
want yes "the work of a computer is what its scheduler gave away" test "$(work)" = "10135 235"
rm "$dir/proc/schedstat"
want yes "a Linux without that has its ticks" test "$(work)" = "10135 1035"
real_work() { # Somebody works for two seconds.
  local a b
  eval "$(<"$dir/work")"
  a=$(work)
  timeout 2 bash -c 'while :; do :; done'
  b=$(work)
  ((${b#* } - ${a#* } >= 150))
}
want yes "and real work is seen" real_work

# Our VM is found by its folder, also when it starts later than the look. Each made-up one ends by itself, whatever
# happens to this test.
{ sed -n '/^work() {/,/^}/p; /^others() {/,/^}/p' dev/eval; echo 'vm() { [[ $2 == state ]] && echo "$PWD/state"; }; set -e; others .'; } >"$dir/others"
mkdir "$dir/others-folder"
found() {
  cd "$dir/others-folder" || return
  timeout 6 bash "$dir/others" >out &
  sleep 1
  setsid bash -c 'echo $$ >pid; exec -a qemu-fake bash -c "while ((SECONDS < 20)); do :; done" -pidfile "$PWD/state/pid"' &
  wait %1
  kill "$(<pid)"
  # The sixth number is our own work, and it grows.
  awk 'NR == 1 { first = $6 } { last = $6 } END { exit !(last > first) }' out
}
meanwhile yes "the work of our VM is not the one of somebody else" found
# Something outside can stop it for a while, to save memory. Then no number of that time counts.
{ sed -n '/^work() {/,/^}/p; /^others() {/,/^}/p; /^others_percent() /p; /^was_paused() /p; /^share_of_others() {/,/^}/p' dev/eval; cat <<'END'
vm() { [[ $2 == state ]] && echo "$PWD/state"; }
mkdir -p .agos
setsid bash -c 'echo $$ >pid; exec -a qemu-fake bash -c "while ((SECONDS < 20)) && sleep 0.1; do :; done" -pidfile "$PWD/state/pid"' &
sleep 0.5
others . >.agos/eval-others &
sleep 2.5
if [[ $1 == stop ]]; then kill -STOP "$(<pid)"; sleep 1.5; kill -CONT "$(<pid)"; fi
sleep 1.5
kill %2 "$(<pid)"
share_of_others G5 2>&1
END
} >"$dir/paused"
mkdir "$dir"/paused-{stop,go}
in_pause() { cd "$dir/paused-$1" && bash "$dir/paused" "$1" >said; local status=$?; cat said; [[ $1 == go ]] || grep -q "paused our VM" said || return 0; return "$status"; }
meanwhile no "a VM that was paused for a moment gives no number" in_pause stop
meanwhile yes "a VM that works all the time gives one" in_pause go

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
