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
exit "$failed"
