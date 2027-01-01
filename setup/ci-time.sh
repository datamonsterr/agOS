#!/usr/bin/env bash
# S9.1: how long each job of a CI run took, with the job rules before it. It counts our work: waiting for a free
# computer is not a reason to refuse a change.
#   JOBS='rules=success docs=skipped ...' setup/ci-time.sh RUN
# An eval has its own limit: on a slow computer it starts new VMs and measures again before it refuses a change.
set -euo pipefail
cd "$(dirname "$0")/.."
must=()
for job in $JOBS; do
  case $job in
    *=skipped) ;;
    vm=*) for part in dev/tests/*.sh; do must+=("vm ($(basename "$part" .sh))"); done ;;
    *) must+=("${job%%=*}") ;;
  esac
done
# "eval" is there when any "eval (GOAL)" is, and the count says that none of them is missing.
line() {
  jq -rs --argjson limit 240 --argjson evals 480 '
    [.[].jobs[]] as $all
    | if ($all | length) != .[0].total_count then error("GitHub gave \($all | length) of \(.[0].total_count) jobs") else . end
    | [$all[] | select(.name != "ci" and .conclusion != "skipped")]
    | (map(select(.completed_at | not).name) + ($ARGS.positional - map(.name, (.name | sub(" \\(.*"; ""))))) as $open
    | if $open != [] then error("GitHub gave no time for \($open | join(", "))") else . end
    | map({name, seconds: ((.completed_at | fromdate) - (.started_at | fromdate))})
    | (map(select(.name == "rules"))[0].seconds) as $rules
    | map(select(.name != "rules") | .seconds += $rules)
    | (map(select(.name | startswith("eval (") | not).seconds) | max // $rules) as $seconds
    | (map(select(.name | startswith("eval ("))) | max_by(.seconds)) as $eval
    | (if $seconds <= $limit and ($eval.seconds // 0) <= $evals then "ok  " else "FAIL" end)
      + " S9.1  a pull request takes \($seconds) s, limit \($limit)"
      + (if $eval then ", and its slowest eval \($eval.seconds) s, limit \($evals): \($eval.name)" else "" end)' --args "${must[@]}"
}
# The list can be some seconds behind.
for try in 1 2 3 4 5 6; do
  ((try == 1)) || sleep 5
  ! gh api --paginate "repos/{owner}/{repo}/actions/runs/$1/jobs?per_page=100" | line || exit 0
done
exit 1
