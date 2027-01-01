#!/usr/bin/env bash
# S9.1: a slow job fails a pull request, an eval has a limit of its own, and no job is missing. Works on a small
# repository with two VM tests. "gh" is replaced by a script that gives a made-up list, and "sleep" by nothing.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
mkdir -p "$dir"/{bin,setup,dev/tests}
cp "$here/ci-time.sh" "$dir/setup/"
touch "$dir"/dev/tests/{home,parts}.sh
# As the real one, it gives two objects with --paginate, and only the first without. "late" has the first answers.
cat >"$dir/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
echo >>asked
list=jobs
[[ ! -s late ]] || (($(wc -l <asked) > 2)) || list=late
if [[ " $* " == *" --paginate "* ]]; then cat $list; else head -n 1 $list; fi
GH
echo '#!/bin/sh' >"$dir/bin/sleep"
chmod +x "$dir"/bin/*
export PATH=$dir/bin:$PATH
failed=0
list() { # JOBS: each is NAME=SECONDS or NAME=SECONDS=CONCLUSION. Without SECONDS it has no end. The last one is on page 2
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
export JOBS='rules=success docs=skipped config=success nix=success vm=success'
ci=("ci=" "docs=900=skipped")
vms=("rules=10" "vm (parts)=230" "vm (home)=90" "config=50" "nix=40" "${ci[@]}")
run "no eval" "ok   S9.1  a pull request takes 240 s, limit 240" "${vms[@]}"
run "a slow job on the second page" "FAIL S9.1  a pull request takes 241 s, limit 240" "rules=10" "vm (parts)=230" "vm (home)=90" "config=50" "${ci[@]}" "nix=231"
run "no end for a job" error "rules=10" "vm (parts)=230" "vm (home)=90" "config=50" "nix=" "${ci[@]}"
run "a job is not in the list" error "rules=10" "vm (parts)=230" "vm (home)=90" "config=50" "${ci[@]}"
run "a VM test is not in the list" error "rules=10" "vm (parts)=230" "config=50" "nix=40" "${ci[@]}"
run "no time for the rules" error "${vms[@]:1}"
list "rules=10" "vm (parts)=230" "vm (home)=90" "config=50" "nix=" "${ci[@]}" >"$dir/late"
run "the end comes some seconds later" "ok   S9.1  a pull request takes 240 s, limit 240" "${vms[@]}"
list "rules=10" "vm (parts)=230" "vm (home)=90" "config=50" "${ci[@]}" >"$dir/late"
run "the job comes some seconds later" "ok   S9.1  a pull request takes 240 s, limit 240" "${vms[@]}"
rm "$dir/late"
run "only the evals have 8 minutes" "FAIL S9.1  a pull request takes 241 s, limit 240" "${vms[@]}" "eval docs=231"

JOBS+=' eval=success'
run "an eval that measured again" "ok   S9.1  a pull request takes 240 s, limit 240, and its slowest eval 480 s, limit 480: eval (G6.rm)" "${vms[@]}" "eval (G6.rm)=470" "eval (G2.see)=150"
run "an eval that is too slow" "FAIL S9.1  a pull request takes 240 s, limit 240, and its slowest eval 481 s, limit 480: eval (G6.rm)" "${vms[@]}" "eval (G2.see)=150" "eval (G6.rm)=471"
run "a fast eval does not hide a slow job" "FAIL S9.1  a pull request takes 241 s, limit 240, and its slowest eval 160 s, limit 480: eval (G2.see)" "${vms[@]/nix=40/nix=231}" "eval (G2.see)=150"
run "no eval is in the list" error "${vms[@]}"

JOBS='rules=success docs=success config=skipped nix=skipped vm=skipped'
run "only the docs" "ok   S9.1  a pull request takes 40 s, limit 240" "rules=10" "docs=30" "nix=0=skipped" "vm=0=skipped" "ci="
JOBS='rules=success docs=skipped config=skipped nix=skipped vm=skipped'
run "nothing but the rules" "ok   S9.1  a pull request takes 10 s, limit 240" "rules=10" "ci="
for answer in '' '{}' '{"total_count": 0, "jobs": []}' '{"total_count": 3, "jobs": [{"name": "rules", "conclusion": "success", "started_at": "2027-01-01T10:00:00Z", "completed_at": "2027-01-01T10:00:10Z"}]}'; do
  echo "$answer" >"$dir/jobs"
  if "$dir/setup/ci-time.sh" 1 >/dev/null 2>&1; then echo "wrong: it takes \"$answer\" for an answer of GitHub"; failed=1; else echo "ok: \"${answer:0:40}\" is no answer"; fi
done
exit "$failed"
