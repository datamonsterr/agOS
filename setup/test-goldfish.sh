#!/usr/bin/env bash
# dev/goldfish refuses a plan that nobody can review, and a pull request that nobody reviewed. Works on a
# small repository of its own.
set -euo pipefail
script=$(cd "$(dirname "$0")/.." && pwd)/dev/goldfish
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cd "$dir"
mkdir -p dev docs/goals
cp "$script" dev/
printf '| S3.4 | Two agents both succeed | ⬜ |\n' >SPEC.md
echo '[{"id": "G5", "title": "Box ready", "metrics": [{"key": "one", "target": 500, "unit": "ms"}]}]' >docs/goals/goals.json
echo .agos >.gitignore
git init -q -b main . && git add -A && git -c user.name=t -c user.email=t@localhost commit -q -m a
failed=0
is() { # NAME WANTED_EXIT WANTED_TEXT COMMAND...
  local name=$1 exit=$2 text=$3 got=0 out
  shift 3
  out=$("$@" 2>&1) || got=$?
  if [[ $got == "$exit" && $out == *"$text"* ]]; then echo "ok: $name"; else
    echo "wrong: $name. Wanted exit $exit and \"$text\", and it is exit $got: $out"; failed=1
  fi
}
good() {
  rm -f .agos/plan.md
  dev/goldfish plan "${1:-S3.4}" >/dev/null
  for part in "Today:dev/goldfish:1 has no lock" "Change:a lock" "Not chosen:a queue" "Risks:none" "Test:two at once"; do
    sed -i "/^## ${part%%:*}\$/a\\\\n${part#*:}" .agos/plan.md
  done
}
change() { good; sed -i "$1" .agos/plan.md; dev/goldfish ask; }
models() { good; WITHOUT=${1:-} dev/goldfish ask | jq -r '[.[].target | .model, .options[].value] | join(" ")'; }
git update-ref refs/remotes/origin/main HEAD
# GitHub, with one open pull request of somebody else and our own.
mkdir bin
cat >bin/gh <<'END'
#!/usr/bin/env bash
[[ -z ${NO_GITHUB:-} ]] || exit 1
echo '[{"number": 7, "headRefName": "s1.1-other", "files": [{"path": "dev/goldfish"}, {"path": "x"}]},
  {"number": 8, "headRefName": "main", "files": [{"path": "dev/goldfish"}]}]' | jq -r "${@: -1}"
END
chmod +x bin/gh
echo bin >>.git/info/exclude
export PATH=$dir/bin:$PATH
text() { printf '%s\n' "$2" | dev/goldfish line "$1"; }

is "no such criterion" 1 "S9.9 is not in SPEC.md" dev/goldfish plan S9.9
is "no plan" 1 "There is no" dev/goldfish ask
good
is "a good plan" 0 "comprehension.md" dev/goldfish ask
is "an old plan stays" 1 "is there already" dev/goldfish plan S3.4
good G5
is "a goal" 0 "gemini-helium" dev/goldfish ask
[[ $(dev/goldfish ask 2>&1) != *"#7"* ]] || { echo "wrong: a file that the plan only names, and does not change"; failed=1; }
sed -i 's|^a lock$|a lock in dev/goldfish.|' .agos/plan.md
is "who else changes the same file" 0 "dev/goldfish is also changed by #7 s1.1-other" dev/goldfish ask
is "GitHub does not answer" 0 "does not show who else" env NO_GITHUB=1 dev/goldfish ask
[[ $(dev/goldfish ask 2>&1) != *"#8"* ]] || { echo "wrong: our own pull request is not somebody else"; failed=1; }
is "for a worker" 0 "implementation_readiness.md" dev/goldfish ask worker
is "both models" 0 "gemini-helium medium gpt-6.1-terra medium" models
is "one without quota" 0 "gemini-helium medium claude-haiku-5-5 medium" models terra
is "a part is empty" 1 '"## Risks" is missing or empty' change '/^none$/d'
is "a criterion in other words" 1 "not word for word" change 's/both succeed/mostly succeed/'
is "a file that is not there" 1 "there is no dev/gone:1" change 's|dev/goldfish:1|dev/gone:1|'
is "a line that is not there" 1 "there is no dev/goldfish:9999" change 's|dev/goldfish:1|dev/goldfish:9999|'
is "no place in the code" 1 "names no file:line" change 's|dev/goldfish:1|it|'
is "too long" 1 "at most 700" change "s/a queue/$(printf 'word %.0s' {1..700})/"
good && dev/goldfish ask >/dev/null
is "goldfish only read" 0 "" dev/goldfish same
echo x >new
is "a goldfish wrote a file" 1 "Files changed" dev/goldfish same

is "a result" 0 "" text s3.4-two "**Goldfish:** 9 findings, 6 taken"
is "nothing to decide" 0 "" text goal/g5-lock "Goldfish: none, one line with one obvious way"
is "no result" 1 "nobody else read the plan" text s3.4-two "It works"
is "only the template" 1 "nobody else read the plan" text s3.4-two "**Goldfish:** <!-- Goldfish: 9 findings, 6 taken -->"
is "none, without a reason" 1 "nobody else read the plan" text s3.4-two "Goldfish: none"
is "more taken than found" 1 "nobody else read the plan" text s3.4-two "Goldfish: 1 finding, 6 taken"
is "another branch" 0 "" text docs/a "It works"
is "it reads a long text to the end" 0 "" text docs/a "$(printf 'word %.0s' {1..20000})"

# Nobody makes a criterion easier while building it. A new one and a new mark are fine.
spec() { # SPEC BRANCH TEXT
  printf '%b' "$1" >SPEC.md
  git add SPEC.md && git -c user.name=t -c user.email=t@localhost commit -q -m b
  text "$2" "$3"
  local got=$?
  git reset -q --hard origin/main
  return "$got"
}
reviewed="Goldfish: 2 findings, 1 taken"
is "a new mark and a new criterion" 0 "" spec '| S3.4 | Two agents both succeed | ✅ |\n| S3.5 | New | ⬜ |\n' s3.4-two "$reviewed"
is "easier, while building it" 1 "S3.4" spec '| S3.4 | One agent succeeds | ✅ |\n' s3.4-two "$reviewed"
is "a criterion is gone" 1 "S3.4" spec '' goal/g5-lock "$reviewed"
is "easier and done, from a branch with another name" 1 "S3.4" spec '| S3.4 | One agent succeeds | ✅ |\n' fix/x "$reviewed"
is "done, from a branch with another name" 1 "nobody else read the plan" spec '| S3.4 | Two agents both succeed | ✅ |\n' fix/x "It works"
is "done by hand, from a branch with another name" 1 "nobody else read the plan" spec '| S3.4 | Two agents both succeed | ✋ |\n' fix/x "It works"
is "done and reviewed, from a branch with another name" 0 "" spec '| S3.4 | Two agents both succeed | ✅ |\n' fix/x "$reviewed"
is "a change of its own, not reviewed" 1 "nobody else read the plan" spec '| S3.4 | One agent succeeds | ⬜ |\n' spec/s3.4 "It works"
is "a change of its own, reviewed" 0 "" spec '| S3.4 | One agent succeeds | ⬜ |\n' spec/s3.4 "$reviewed"
# Git also takes a tag for main. This one has the easier criterion, so nothing would look changed.
tagged() { # NAME
  printf '| S3.4 | One agent succeeds | ⬜ |\n' >SPEC.md
  git add SPEC.md && git -c user.name=t -c user.email=t@localhost commit -q --allow-empty -m b && git tag "$1" || return 9
  text s3.4-two "$reviewed"
}
is "a tag has the name origin/main" 1 "S3.4" tagged origin/main
git update-ref -d refs/remotes/origin/main
is "there is no main, and a tag has its whole name" 1 "There is no origin/main" tagged refs/remotes/origin/main
exit "$failed"
