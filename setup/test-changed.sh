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

# Has CI done it?
jobs() { # yes|no NAME CODE DOCS RESULTS...
  local wanted=$1 name=$2 got=no
  shift 2
  if "$changed" jobs "$@" >out; then got=yes; fi
  if [[ $got == "$wanted" ]]; then echo "ok: $name"; else echo "wrong: $name"; cat out; failed=1; fi
}
build="config=success nix=success image=success vm=success ubuntu=success eval=success" none="config=skipped nix=skipped image=skipped vm=skipped ubuntu=skipped eval=skipped"
# shellcheck disable=SC2086
{
  jobs yes "code, and every job is green" true false rules=success docs=skipped $build
  jobs yes "code and docs" true true rules=success docs=success $build
  jobs yes "only docs" false true rules=success docs=success $none
  jobs yes "nothing to test" false false rules=success docs=skipped $none
  for job in config nix image vm ubuntu eval; do
    jobs no "code, and $job was skipped" true false rules=success docs=skipped ${build/$job=success/$job=skipped}
    jobs no "code, and $job failed" true false rules=success docs=skipped ${build/$job=success/$job=failure}
    jobs no "only docs, and $job ran" false true rules=success docs=success ${none/$job=skipped/$job=success}
  done
  for job in image ubuntu; do
    mapfile -t missing_code < <(tr ' ' '\n' <<<"$build" | grep -v "^$job=")
    jobs no "code, and $job is missing" true false rules=success docs=skipped "${missing_code[@]}"
    mapfile -t missing_docs < <(tr ' ' '\n' <<<"$none" | grep -v "^$job=")
    jobs no "only docs, and $job is missing" false true rules=success docs=success "${missing_docs[@]}"
  done
  jobs no "the docs were skipped" false true rules=success docs=skipped $none
  jobs no "the rules were cancelled, so nobody knows what changed" "" "" rules=cancelled docs=skipped $none
}
exit "$failed"
