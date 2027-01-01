#!/usr/bin/env bash
# S9.1: a slow job fails a pull request, and an eval has a limit of its own.
set -euo pipefail
time=$(cd "$(dirname "$0")" && pwd)/ci-time.sh
failed=0
run() { # NAME WANTED JOBS: each is NAME=SECONDS or NAME=SECONDS=CONCLUSION
  local name=$1 wanted=$2 now
  shift 2
  now=$(printf '%s\n' "$@" | jq -Rn '{jobs: [inputs | split("=") | {name: .[0], conclusion: (.[2] // "success"),
    started_at: "2027-01-01T10:00:00Z", completed_at: (1798797600 + (.[1] | tonumber) | todate)}]}' | "$time" 2>/dev/null) || now=error
  if [[ $now == "$wanted" ]]; then echo "ok: $name"; else echo "wrong: $name. Wanted \"$wanted\", and it is \"$now\""; failed=1; fi
}
vms=("rules=10" "vm (parts)=230" "config=50" "ci=900" "docs=900=skipped")
run "no eval" "ok   S9.1  a pull request takes 240 s, limit 240" "${vms[@]}"
run "no eval, and a slow job" "FAIL S9.1  a pull request takes 241 s, limit 240" "${vms[@]}" "nix=231"
run "an eval that measured again" "ok   S9.1  a pull request takes 240 s, limit 240, and its slowest eval 480 s, limit 480: eval (G6.rm)" "${vms[@]}" "eval (G6.rm)=470" "eval (G2.see)=150"
run "an eval that is too slow" "FAIL S9.1  a pull request takes 240 s, limit 240, and its slowest eval 481 s, limit 480: eval (G6.rm)" "${vms[@]}" "eval (G2.see)=150" "eval (G6.rm)=471"
run "a fast eval does not hide a slow job" "FAIL S9.1  a pull request takes 241 s, limit 240, and its slowest eval 160 s, limit 480: eval (G2.see)" "${vms[@]}" "nix=231" "eval (G2.see)=150"
run "only the docs" "ok   S9.1  a pull request takes 40 s, limit 240" "rules=10" "docs=30" "nix=0=skipped"
run "nothing but the rules" "ok   S9.1  a pull request takes 10 s, limit 240" "rules=10"
run "no time for the rules" error "${vms[@]:1}"
for answer in '' '{}' '{"jobs": []}'; do
  if "$time" <<<"$answer" >/dev/null 2>&1; then echo "wrong: it takes \"$answer\" for an answer of GitHub"; failed=1; else echo "ok: \"$answer\" is no answer"; fi
done
exit "$failed"
