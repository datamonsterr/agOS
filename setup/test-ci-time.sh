#!/usr/bin/env bash
# S9.1: a slow job fails a pull request, an eval has a limit of its own, and no job is missing. Works on a small
# repository with two VM tests, and one that CI leaves out. "gh" is replaced by a script that gives a made-up list, and "sleep" by nothing.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
mkdir -p "$dir"/{bin,setup,dev/tests}
cp "$here/ci-time.sh" "$dir/setup/"
touch "$dir"/dev/tests/{home,parts,ubuntu-image,remote}.sh
# As the real one, it gives two objects with --paginate, and only the first without. "late" has the first answers, and
# "before" the list of the attempt before, for who does not say which one. With "broken", it fails after the first answers.
cat >"$dir/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
echo >>asked
list=jobs early=
(($(wc -l <asked) > 2)) || early=1
[[ ! -s late || -z $early ]] || list=late
[[ ! -s before || ${*: -1} == */actions/runs/1/attempts/2/jobs\?* ]] || list=before
if [[ " $* " == *" --paginate "* ]]; then cat $list; else head -n 1 $list; fi
[[ ! -e broken || -z $early ]]
GH
echo '#!/bin/sh' >"$dir/bin/sleep"
chmod +x "$dir"/bin/*
export PATH=$dir/bin:$PATH
failed=0
# JOBS: each is NAME=SECONDS or NAME=SECONDS=CONCLUSION. Without SECONDS it has no end. The last one is on page 2
list() {
  printf '%s\n' "$@" | jq -Rnc '[inputs | split("=") | {name: .[0], started_at: "2027-01-01T10:00:00Z"}
      + if .[1] == "" then {conclusion: null, completed_at: null}
        else {conclusion: (.[2] // "success"), completed_at: (1798797600 + (.[1] | tonumber) | todate)} end]
    | length as $n | {total_count: $n, jobs: .[:-1]}, {total_count: $n, jobs: .[-1:]}'
}
run() { # NAME WANTED JOBS
  local name=$1 wanted=$2 now
  shift 2
  list "$@" >"$dir/jobs"
  rm -f "$dir/asked"
  now=$("$dir/setup/ci-time.sh" 1 2>"$dir/log") || now=error
  if [[ $now == "$wanted" ]]; then echo "ok: $name"; else echo "wrong: $name. Wanted \"$wanted\", and it is \"$now\""; cat "$dir/log"; failed=1; fi
}
export GITHUB_RUN_ATTEMPT=2 PARTS='["home","parts","ubuntu-image"]'
export JOBS='rules=success docs=skipped config=success nix=success image=success vm=success ubuntu=success'
ci=("ci=" "docs=900=skipped")
vms=("rules=10" "vm (parts)=230" "vm (home)=90" "vm (ubuntu-image)=120" "config=50" "nix=40" "image=60" "${ci[@]}")
run "no eval" "ok   S9.1  a pull request takes 240 s, limit 240" "${vms[@]}"
run "a slow job on the second page" "FAIL S9.1  a pull request takes 241 s, limit 240" "rules=10" "vm (parts)=230" "vm (home)=90" "vm (ubuntu-image)=120" "config=50" "image=60" "${ci[@]}" "nix=231"
run "image is too slow" "FAIL S9.1  a pull request takes 241 s, limit 240" "${vms[@]/image=60/image=231}"
run "image is not in the list" error "rules=10" "vm (parts)=230" "vm (home)=90" "vm (ubuntu-image)=120" "config=50" "nix=40" "${ci[@]}"
run "image has no end" error "${vms[@]/image=60/image=}"
run "no end for a job" error "rules=10" "vm (parts)=230" "vm (home)=90" "vm (ubuntu-image)=120" "config=50" "image=60" "nix=" "${ci[@]}"
run "a job is not in the list" error "rules=10" "vm (parts)=230" "vm (home)=90" "vm (ubuntu-image)=120" "config=50" "image=60" "${ci[@]}"
run "a VM test is not in the list" error "rules=10" "vm (parts)=230" "vm (ubuntu-image)=120" "config=50" "nix=40" "image=60" "${ci[@]}"
run "an ubuntu VM test is not in the list" error "rules=10" "vm (parts)=230" "vm (home)=90" "config=50" "nix=40" "image=60" "${ci[@]}"
run "no time for the rules" error "${vms[@]:1}"
list "rules=10" "vm (parts)=230" "vm (home)=90" "vm (ubuntu-image)=120" "config=50" "image=60" "nix=" "${ci[@]}" >"$dir/late"
run "the end comes some seconds later" "ok   S9.1  a pull request takes 240 s, limit 240" "${vms[@]}"
list "rules=10" "vm (parts)=230" "vm (home)=90" "vm (ubuntu-image)=120" "config=50" "image=60" "${ci[@]}" >"$dir/late"
run "the job comes some seconds later" "ok   S9.1  a pull request takes 240 s, limit 240" "${vms[@]}"
rm "$dir/late"
list "rules=10" "vm (parts)=30" "vm (home)=90" "vm (ubuntu-image)=120" "config=50" "nix=40" "image=60" "${ci[@]}" >"$dir/before"
run "the list of the attempt before does not count" "ok   S9.1  a pull request takes 240 s, limit 240" "${vms[@]}"
rm "$dir/before"
list "rules=10" "vm (parts)=30" "vm (home)=90" "vm (ubuntu-image)=120" "config=50" "nix=40" "image=60" "${ci[@]}" >"$dir/late"
touch "$dir/broken"
run "an answer that broke off does not count" "ok   S9.1  a pull request takes 240 s, limit 240" "${vms[@]}"
rm "$dir/broken" "$dir/late"
run "only the evals have 8 minutes" "FAIL S9.1  a pull request takes 241 s, limit 240" "${vms[@]}" "eval docs=231"
for PARTS in '' '[]' null '["home","parts"] bad' '{"x": "home", "y": "parts"}'; do run "\"$PARTS\" names no VM test" error "${vms[@]}"; done
PARTS='["home","parts","ubuntu-image"]'
saved_jobs=$JOBS
JOBS=${saved_jobs/image=success /}
run "image is missing from JOBS" error "${vms[@]}"
JOBS=${saved_jobs/ubuntu=success/}
run "ubuntu is missing from JOBS" error "${vms[@]}"
JOBS=$saved_jobs

JOBS+=' eval=success'
run "nobody says which evals ran" error "${vms[@]}" "eval (G6.rm)=150" "eval (G2.see)=150"
export EVALS='["G6.rm","G2.see"]'
run "an eval that measured again" "ok   S9.1  a pull request takes 240 s, limit 240, and its slowest eval 480 s, limit 480: eval (G6.rm)" "${vms[@]}" "eval (G6.rm)=470" "eval (G2.see)=150"
run "an eval that is too slow" "FAIL S9.1  a pull request takes 240 s, limit 240, and its slowest eval 481 s, limit 480: eval (G6.rm)" "${vms[@]}" "eval (G2.see)=150" "eval (G6.rm)=471"
run "a fast eval does not hide a slow job" "FAIL S9.1  a pull request takes 241 s, limit 240, and its slowest eval 160 s, limit 480: eval (G2.see)" "${vms[@]/nix=40/nix=231}" "eval (G6.rm)=140" "eval (G2.see)=150"
run "no eval is in the list" error "${vms[@]}"
run "one eval is not in the list" error "${vms[@]}" "eval (G2.see)=120"
run "an eval that nobody named has 4 minutes" "FAIL S9.1  a pull request takes 241 s, limit 240, and its slowest eval 160 s, limit 480: eval (G6.rm)" "${vms[@]}" "eval (G6.rm)=150" "eval (G2.see)=140" "eval (G9)=231"

# No VM runs, so nobody must name one.
unset PARTS EVALS
JOBS='rules=success docs=success config=skipped nix=skipped image=skipped vm=skipped ubuntu=skipped'
run "only the docs" "ok   S9.1  a pull request takes 40 s, limit 240" "rules=10" "docs=30" "nix=0=skipped" "image=0=skipped" "vm=0=skipped" "vm (ubuntu-image)=0=skipped" "ci="
JOBS='rules=success docs=skipped config=skipped nix=skipped image=skipped vm=skipped ubuntu=skipped'
run "nothing but the rules" "ok   S9.1  a pull request takes 10 s, limit 240" "rules=10" "ci="
JOBS='rules=success docs=success config=skipped nix=skipped vm=skipped ubuntu=skipped'
run "only docs, image is missing from JOBS" error "rules=10" "docs=30" "ci="
JOBS='rules=success docs=success config=skipped nix=skipped image=skipped vm=skipped'
run "only docs, ubuntu is missing from JOBS" error "rules=10" "docs=30" "ci="
for answer in '' '{}' '{"jobs": []}'; do
  echo "$answer" >"$dir/jobs"
  if "$dir/setup/ci-time.sh" 1 >/dev/null 2>&1; then echo "wrong: it takes \"$answer\" for an answer of GitHub"; failed=1; else echo "ok: \"${answer:0:40}\" is no answer"; fi
done
exit "$failed"
