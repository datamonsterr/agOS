#!/usr/bin/env bash
# dev/merge merges only what somebody looked at, also when others switch the folder, push or move main meanwhile.
# Each case has a repository of its own with two pull requests: #38 is the branch "mine", #36 is "other". "gh" is
# replaced by a script that knows them and writes down what it is asked. CI is green at once. A file "at-WORD" in the
# folder of the case runs once, right before the git or gh command with this word.
set -euo pipefail
cd "$(dirname "$0")/.."
dir=$(mktemp -d) failed=0
trap 'rm -rf "$dir"' EXIT
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@users.noreply.github.com GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@users.noreply.github.com
# Nothing here must survive a power cut.
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.fsync GIT_CONFIG_VALUE_0=none
export CASE=$dir/case REAL_GIT TMPDIR=$dir/tmp
REAL_GIT=$(command -v git)
mkdir -p "$dir"/{bin,tmp,start/work/dev}
cat >"$dir/bin/git" <<'END_GIT'
#!/usr/bin/env bash
if [[ -e $CASE/at-$1 ]]; then mv "$CASE/at-$1" "$CASE/now"; (cd "$CASE/work" && bash "$CASE/now") >/dev/null 2>&1; fi
exec "$REAL_GIT" "$@"
END_GIT
cat >"$dir/bin/gh" <<'END_GH'
#!/usr/bin/env bash
# As on GitHub, the head of a pull request is the one of its branch in "origin".
set -euo pipefail
echo "$*" >>"$CASE/asked"
says() { cat "$CASE/$1" 2>/dev/null || echo "$2"; }
pull() { # NUMBER|BRANCH
  local number branch
  # A number that is too big is the name of a branch.
  case $1 in 38 | mine | 99999999999999999999) number=38 branch=mine ;; 36 | other) number=36 branch=other ;; *) return 1 ;; esac
  jq -n --argjson number "$(says number "$number")" --arg branch "$(says branch "$branch")" --arg head "$("$REAL_GIT" -C "$CASE/origin" rev-parse "$branch")" \
    --arg state "$(says state OPEN)" --arg base "$(says base main)" --argjson fork "$(says fork false)" \
    '{number: $number, state: $state, baseRefName: $base, isCrossRepository: $fork, headRefName: $branch, headRefOid: $head}'
}
word=$2
[[ $1 != api ]] || word=checks
if [[ -e $CASE/at-$word ]]; then mv "$CASE/at-$word" "$CASE/now"; (cd "$CASE/work" && bash "$CASE/now") >/dev/null 2>&1; fi
all=" $* "
case "$1 $2" in
  pr\ view) pull "$3" | jq -r "${*: -1}" ;;
  pr\ ready) ;;
  pr\ merge)
    head=${all##* --match-head-commit } head=${head%% *}
    [[ ! -e $CASE/main-moves ]] && "$REAL_GIT" -C "$CASE/origin" merge-base --is-ancestor main "$head" || { echo "main has moved" >&2; exit 1; }
    [[ $head == "$(pull "$3" | jq -r .headRefOid)" ]] || { echo "the head has moved" >&2; exit 1; }
    echo "$3 $head" >>"$CASE/merged" ;;
  api\ */check-runs*) says ci success ;;
  run\ list) echo 77 ;;
  *) echo "gh: not here: $*" >&2; exit 1 ;;
esac
# It said something, and then it broke.
[[ ! -e $CASE/breaks-$word ]] || exit 1
END_GH
cat >"$dir/bin/sleep" <<'END_SLEEP'
#!/usr/bin/env bash
cd "$CASE/work" && bash ../at-sleep
END_SLEEP
chmod +x "$dir"/bin/*
export PATH=$dir/bin:$PATH

git init -q --bare -b main "$dir/start/origin"
cp dev/{merge,rules} "$dir/start/work/dev/"
cd "$dir/start/work"
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "%s $*" >>"$CASE/asked"\n' dev/vm >dev/vm
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "%s $*" >>"$CASE/asked"\n' dev/why >dev/why
chmod +x dev/vm dev/why
printf '%s\n' one two three four five six seven eight nine >list
git init -q -b main .
git config user.email "$GIT_AUTHOR_EMAIL"
git remote add origin ../origin
git add -A
git commit -q -m start
git switch -q -c other
echo other >other
git add -A
git commit -q -m other
git switch -q -c mine main
sed -i 's/five/FIVE/' list
git commit -q -a -m mine
git push -q origin main mine other
mine=$(git rev-parse mine) other=$(git rev-parse other)

main_changes() { # SED: what somebody else brings into main
  echo "git clone -q ../origin ../clone && cd ../clone && sed -i '$1' list && git commit -q -a -m more && git push -q origin main && cd ../work && rm -rf ../clone"
}
heads() { git -C ../origin for-each-ref --format='%(refname) %(objectname)' refs/heads/mine refs/heads/other; }
merged() { cut -d' ' -f2 ../merged; }
asked() { { grep -sE -- "$1" ../asked || true; } | wc -l; }
try() { # NAME WANTED PREPARE ARGUMENT...: WANTED is the number that is merged, or a part of what it says when it refuses
  local name=$1 wanted=$2 prepare=$3 now='' problem='' out code=0
  shift 3
  rm -rf "$CASE"
  cp -r "$dir/start" "$CASE"
  cd "$CASE/work"
  git remote set-url origin "$CASE/origin"
  eval "$prepare"
  eval "set -- $*"
  before=$(heads) here=$(git rev-parse HEAD)
  out=$(dev/merge "$@" 2>&1) || code=$?
  [[ ! -e ../merged ]] || now=$(<../merged)
  if [[ $wanted =~ ^[0-9]+$ ]]; then
    [[ $code == 0 && $now == "$wanted "* && $now != *$'\n'* ]] || problem="merged is \"$now\", exit $code"
    [[ $(asked "^pr merge .* --author-email $GIT_AUTHOR_EMAIL") != 0 ]] || problem+=" Without the noreply address"
  else
    [[ $code != 0 && -z $now && $out == *"$wanted"* ]] || problem="wanted a refusal with \"$wanted\". Merged is \"$now\", exit $code"
  fi
  # Nothing of its own stays, and it leaves this folder alone.
  [[ -z $(ls "$TMPDIR") && $(git worktree list | wc -l) == 1 ]] || problem+=" It left its folder"
  [[ -n $switched || $(git rev-parse HEAD) == "$here" ]] || problem+=" It changed the branch here"
  # What is refused before CI has changed nothing.
  [[ $name != kept:* || $(heads) == "$before" ]] || problem+=" It changed GitHub"
  [[ $name != start:* ]] || [[ $(heads) == "$before" && $(asked check-runs) == 0 ]] || problem+=" It went on"
  [[ -z $also ]] || eval "$also" || problem+=" Not true: $also"
  if [[ -z $problem ]]; then echo "ok: $name"; else printf 'wrong: %s: %s\n%s\n' "$name" "$problem" "$out"; failed=1; fi
  also='' switched=''
}
# What else must be true after the next case, and whether its preparation switches this folder on purpose.
also='' switched=''
on_main='git merge-base --is-ancestor "$(git -C ../origin rev-parse main)" "$(git -C ../origin rev-parse mine)" && [[ $(merged) == "$(git -C ../origin rev-parse mine)" ]]'

far=$(main_changes '1s/$/ and more/')
also='[[ $(merged) == $mine ]]' try "the approved commit" 38 : 38 "$mine"
also=$on_main try "main moved" 38 "$far" 38 "$mine"
also=$on_main try "main changed the lines next to it" 38 "$(main_changes '3s/^/  /')" 38 "$mine"
also="$on_main && [[ \$(asked check-runs) == 2 ]]" try "main moves right before the merge" 38 "echo \"$far\" >../at-ready" 38 "$mine"
also='[[ $(asked "^pr merge") == 3 ]]' try "main moves each time" "three times" "touch ../main-moves" 38 "$mine"
also='[[ $(merged) == $mine && $(asked "dev/vm down") == 1 ]]' try "your own" 38 :
also=$on_main try "your own, and main moved" 38 "$far"
also='[[ $(merged) == "$(git rev-parse mine)" ]]' try "your own, with a commit that is not pushed" 38 "echo more >more; git add -A; git commit -q -m more"
also=$on_main try "your own, with another commit after a rebase and a red CI" 38 "$far; echo failure >../ci; ! dev/merge >/dev/null 2>&1; rm ../ci ../asked; echo more >more; git add -A; git commit -q -m more"

# This folder is not looked at again, and for an approved commit not at all.
also='[[ $(merged) == $mine && $(asked "dev/vm") == 0 ]]' try "another branch is checked out" 38 "git switch -q other" 38 "$mine"
also='[[ $(merged) == $mine ]]' try "no branch is checked out, and the commit is not here" 38 "git switch -q --detach main; git branch -q -D mine; git reflog expire --expire=now --all; rm -rf .git/refs/remotes; git gc -q --prune=now" 38 "$mine"
for word in fetch rebase merge-tree push checks ready; do
  switched=1 also=$on_main try "your own, and somebody switches the folder at $word" 38 "$far; echo 'git switch -q other' >../at-$word"
done
# A branch and a tag can have the name of the one that is asked for.
also='! git -C ../origin cat-file -e "$(merged):other" 2>/dev/null' try "a branch with the name origin/main" 38 "$far; git branch origin/main other" 38 "$mine"
also=$on_main try "origin/main is never brought up to date" 38 "$far; git config remote.origin.fetch +refs/heads/other:refs/remotes/origin/other" 38 "$mine"

try "start: the number of another pull request" "the last commit of #36" : 36 "$mine"
try "start: no such pull request" "for 99" : 99 "$mine"
try "start: GitHub shows another number" "shows #36" "echo 36 >../number" 38 "$mine"
try "start: the commit of another pull request" "not $other" : 38 "$other"
try "start: the head moved" "not $mine" "git commit -q --allow-empty -m more; git push -q origin mine; git reset -q --hard $mine" 38 "$mine"
try "start: a branch whose name is the number" "the last commit of #36" "echo 36 >../number; echo 38 >../branch" 38 "$mine"
try "start: GitHub broke off" "no pull request for 38" "touch ../breaks-view" 38 "$mine"
try "start: it goes into another branch" "into next" "echo next >../base" 38 "$mine"
try "start: another repository" "another repository" "$far; echo true >../fork" 38 "$mine"
try "start: 39 characters" usage : 38 "${mine:0:39}"
try "start: a number that is a branch for gh" usage : 99999999999999999999 "$mine"
try "start: only a number" usage : 38
try "start: only a commit" usage : "$mine"
try "start: a private address" noreply "git config user.email me@localhost" 38 "$mine"
try "start: your own, and no branch is checked out" "on a branch" "git switch -q --detach"
try "start: your own, and not everything is committed" "on a branch" "echo >>list"
try "start: your own, and somebody else pushed" "not made of it" "git push -q -f origin other:mine; git fetch -q origin"
try "start: your own, and somebody pushed after a rebase" "not made of it" "$far; echo failure >../ci; ! dev/merge >/dev/null 2>&1; rm ../ci ../asked; git push -q -f origin other:mine"

twice="$(main_changes 's/five/FIVE/'); $(main_changes 's/FIVE/five/')"
for arguments in "38 $mine" ""; do
  # shellcheck disable=SC2086 # two arguments or none
  {
    try "start: [$arguments] it is closed" CLOSED "echo CLOSED >../state" $arguments
    try "kept: [$arguments] a conflict" "in the way, in: list" "$(main_changes 's/five/5/')" $arguments
    # The rebase leaves out what main had once. Then it is not what was approved.
    try "kept: [$arguments] main had the change, and took it back" "not what a merge" "echo more >more; git add -A; git commit -q -m more; git push -q origin mine; $twice" ${arguments:+38 '$(git rev-parse mine)'}
    also='[[ $(git -C ../origin rev-parse mine) == $other ]]' try "[$arguments] somebody pushes right before we do" "somebody else pushed" "$far; echo 'git push -q -f origin other:mine; git fetch -q origin' >../at-push" $arguments
    try "[$arguments] somebody pushes while CI runs" "not $mine" "echo 'git push -q -f origin other:mine' >../at-checks" $arguments
    try "[$arguments] it is closed while CI runs" CLOSED "echo 'echo CLOSED >../state' >../at-checks" $arguments
    try "[$arguments] GitHub breaks off after CI" "no pull request for 38" "echo 'touch ../breaks-view' >../at-checks" $arguments
    try "[$arguments] GitHub breaks off and says that CI is green" "ci: failure" "touch ../breaks-checks; echo 'rm ../breaks-checks; echo failure >../ci' >../at-sleep" $arguments
    also='[[ $(asked "dev/why 77") == 1 ]]' try "[$arguments] CI is red" "ci: failure" "echo failure >../ci" $arguments
  }
done
exit "$failed"
