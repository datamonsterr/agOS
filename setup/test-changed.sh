#!/usr/bin/env bash
# S9.1: docs start no build of the system, and everything else does.
set -euo pipefail
changed=$(cd "$(dirname "$0")/.." && pwd)/dev/changed
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cd "$dir"
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@localhost GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@localhost
git init -q -b main .
mkdir -p docs nix dev/tests
seq 50 | tee nix/machine.nix docs/page.md SPEC.md README.md version.txt >/dev/null
git add -A && git commit -q -m start
failed=0
change() { # WANTED COMMAND
  git checkout -q -B work main
  bash -c "$2" && git add -A && git commit -q -m "$2"
  got=$("$changed" main | paste -sd' ')
  if [[ $got == "$1" ]]; then echo "ok: $2"; else echo "wrong: $2. Wanted $1, and it is $got"; failed=1; fi
}
change "code=false docs=true" "echo more >>docs/page.md"
change "code=false docs=false" "echo more >>README.md"
change "code=false docs=true" "echo 1 >version.txt" # a release
change "code=true docs=true" "echo more >>SPEC.md"
change "code=true docs=false" "echo more >>nix/machine.nix"
change "code=true docs=true" "git mv nix/machine.nix docs/machine.nix"
change "code=true docs=false" "git rm -q nix/machine.nix"
change "code=true docs=true" "echo more | tee -a docs/page.md >dev/tests/new.sh"
change "code=false docs=true" "echo more >docs/tiếng-việt.md"
change "code=true docs=false" "mkdir docs/é && git mv nix/machine.nix docs/é/ && git mv docs/é/machine.nix é.nix"
change "code=true docs=true" "mkdir eval && echo new >eval/results_cases_tests.blood" # the site reads it too
# CI takes all tags along, and Git prefers a tag.
git checkout -q -B work main && echo more >>nix/machine.nix && git commit -q -a -m more
git update-ref refs/remotes/origin/main main && git tag origin/main
got=$("$changed" | paste -sd' ')
if [[ $got == "code=true docs=false" ]]; then echo "ok: a tag with the name origin/main"; else echo "wrong: a tag with the name origin/main hides a change: $got"; failed=1; fi
git update-ref -d refs/remotes/origin/main && git tag refs/remotes/origin/main
if got=$("$changed" 2>&1) || [[ $got != "There is no origin/main"* ]]; then echo "wrong: there is no main, and a tag has its whole name: $got"; failed=1; else echo "ok: there is no main, and a tag has its whole name"; fi

# Has CI done it?
jobs() { # yes|no NAME CODE DOCS RESULTS...
  local wanted=$1 name=$2 got=no
  shift 2
  if "$changed" jobs "$@" >out; then got=yes; fi
  if [[ $got == "$wanted" ]]; then echo "ok: $name"; else echo "wrong: $name"; cat out; failed=1; fi
}
build="config=success nix=success vm=success eval=success" none="config=skipped nix=skipped vm=skipped eval=skipped"
# shellcheck disable=SC2086
{
  jobs yes "code, and every job is green" true false rules=success docs=skipped $build
  jobs yes "code and docs" true true rules=success docs=success $build
  jobs yes "only docs" false true rules=success docs=success $none
  jobs yes "nothing to test" false false rules=success docs=skipped $none
  for job in config nix vm eval; do
    jobs no "code, and $job was skipped" true false rules=success docs=skipped ${build/$job=success/$job=skipped}
    jobs no "code, and $job failed" true false rules=success docs=skipped ${build/$job=success/$job=failure}
    jobs no "only docs, and $job ran" false true rules=success docs=success ${none/$job=skipped/$job=success}
  done
  jobs no "the docs were skipped" false true rules=success docs=skipped $none
  jobs no "the rules were cancelled, so nobody knows what changed" "" "" rules=cancelled docs=skipped $none
}
exit "$failed"
